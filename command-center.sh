#!/usr/bin/env bash
# Command center: a touch screen dashboard for the control panels on all your Pis.
# Run it on the Pi from your normal account:  bash command-center.sh
# Remove it:                                  bash command-center.sh --uninstall
set -euo pipefail
id=command-center

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }
need_pi_os() { command -v apt-get >/dev/null || fail "this needs Raspberry Pi OS, or another Debian-based system."; }

# Installs packages. The first one belongs to this project, so remember whether
# it was already here: uninstalling must not take away something you had before.
add_packages() {
  install -d -m 755 /etc/pi-library
  if [ ! -e "/etc/pi-library/$id.package" ]; then
    if [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; then
      echo keep > "/etc/pi-library/$id.package"
    else
      echo remove > "/etc/pi-library/$id.package"
    fi
  fi
  apt-get update -q
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
}
remove_package() {
  if [ "$(cat "/etc/pi-library/$id.package" 2>/dev/null)" = keep ]; then
    echo "Leaving $1 in place, because it was on this Pi before."
  else
    DEBIAN_FRONTEND=noninteractive apt-get purge -y -q "$1"
  fi
  rm -f "/etc/pi-library/$id.package"
}
# Prints the group that may use the pins: gpio on Raspberry Pi OS, dialout on Ubuntu.
pin_group() {
  local group
  compgen -G '/dev/gpiochip*' >/dev/null || fail "this computer has no pins that Linux can use."
  group=$(stat -c %G /dev/gpiochip* | grep -vx -e root -e UNKNOWN | sort -u | head -n1 || true)
  if [ -z "$group" ]; then  # only root may use them here, so set up a group
    group=gpio
    getent group gpio >/dev/null || groupadd --system gpio
    echo 'SUBSYSTEM=="gpio", KERNEL=="gpiochip*", GROUP="gpio", MODE="0660"' > /etc/udev/rules.d/60-pi-library-gpio.rules
    udevadm control --reload
    udevadm trigger --settle --subsystem-match=gpio
  fi
  echo "$group"
}

# Reads the program from standard input and runs it as a background service.
# Settings come from /etc/pi-library/<project>.env.
install_service() {
  local group user_lines="DynamicUser=yes"
  if [ "${2:-}" = root ]; then
    user_lines="User=root"
  elif [ "${2:-}" != no-pins ]; then
    group=$(pin_group)
    user_lines="$user_lines
SupplementaryGroups=$group"
  fi
  install -d -m 755 /opt/pi-library
  cat > "/opt/pi-library/$id.py"
  cat > "/etc/systemd/system/pi-$id.service" <<UNIT
[Unit]
Description=$1
After=network-online.target
Wants=network-online.target

[Service]
EnvironmentFile=/etc/pi-library/$id.env
Environment=GPIOZERO_PIN_FACTORY=lgpio PYTHONUNBUFFERED=1
ExecStart=/usr/bin/python3 /opt/pi-library/$id.py
$user_lines
RuntimeDirectory=pi-$id
WorkingDirectory=/run/pi-$id
StateDirectory=pi-$id
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable "pi-$id"
  systemctl restart "pi-$id"
  say "Checking that it is running"
  sleep 4
  if ! systemctl is-active --quiet "pi-$id"; then
    journalctl -u "pi-$id" -n 12 --no-pager || true
    systemctl disable --now "pi-$id" || true
    fail "it did not start. The lines above say why. \"GPIO busy\" means another project uses that pin."
  fi
}
remove_service() {
  systemctl disable --now "pi-$id" 2>/dev/null || true
  rm -f "/etc/systemd/system/pi-$id.service" "/opt/pi-library/$id.py" "/etc/pi-library/$id.env" "/etc/pi-library/$id.package"
  rm -rf "/var/lib/private/pi-$id" "/var/lib/pi-$id"
  systemctl daemon-reload
}

[ "$(id -u)" -eq 0 ] || exec sudo bash "$0" "$@"
owner="${SUDO_USER:-root}"
[ "$owner" != root ] || fail "run this from your normal account, not as root."
home=$(getent passwd "$owner" | cut -d: -f6)
autostart="$home/.config/labwc/autostart"
opener=/usr/local/bin/pi-command-center
as_owner() { sudo -u "$owner" -H "$@"; }

if [ "${1:-}" = --uninstall ]; then
  say "Removing it, with its list of Pis"
  remove_service
  rm -f "$opener"
  if [ -e "$autostart" ]; then sed -i '/pi-command-center/d' "$autostart"; fi
  as_owner rm -rf "$home/.config/pi-command-center"
  say "Removed. The normal desktop is back after the next restart. The control panels on your other Pis are unchanged."
  exit 0
fi

say "Installing the command center"
need_pi_os
add_packages python3 curl avahi-daemon
password=$(sed -n 's/^PASSWORD=//p' "/etc/pi-library/$id.env" 2>/dev/null || true)
password="${password:-$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')}"
printf 'PASSWORD=%s\nPORT=8081\n' "$password" > "/etc/pi-library/$id.env"
chmod 600 "/etc/pi-library/$id.env"

install_service "Command center" no-pins <<'PYTHON'
import base64, glob, hmac, json, os, shutil, signal, socket, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

class Bad(Exception): """A mistake to explain to the person using the page."""

def text(value, what):
    value = str(value or "").strip()[:40]
    if not value: raise Bad(f"Give the {what} a name.")
    return value

def num(value, low, high, what):
    try: value = float(value)
    except (TypeError, ValueError): raise Bad(f"{what} must be a number.")
    if not low <= value <= high: raise Bad(f"{what} must be between {low:g} and {high:g}.")
    return value

def load(path, config):
    try:
        with open(path) as f: config.update(json.load(f))
    except FileNotFoundError: pass

def save(path, config):
    with open(path + ".new", "w") as f:
        json.dump(config, f, indent=1); f.flush(); os.fsync(f.fileno())
    os.replace(path + ".new", path)

CPU = os.environ.get("CPU_SENSOR", "/sys/class/thermal/thermal_zone0/temp")
UNITS, CGROUPS, OWN_CGROUP = "/etc/systemd/system", "/sys/fs/cgroup", "/proc/self/cgroup"

def has_processes(group):
    """Whether systemd's control group for a service has anything running in it."""
    for root in (CGROUPS, CGROUPS + "/systemd", CGROUPS + "/unified"):
        try:
            with open(f"{root}/{group}/cgroup.procs") as f:
                if f.read().strip(): return True
        except OSError: pass
    return False

def library_projects():
    """The library's background projects on this Pi, and whether each is running.

    This reads the kernel's own records. Asking systemctl can fail for a service with
    limited rights like this one, and a failed question must not look like a stopped project.
    """
    try:
        with open(OWN_CGROUP) as f: own = [line.strip().split(":", 2)[2].lstrip("/") for line in f]
    except (OSError, IndexError): own = []
    own = next((g for g in own if g.endswith(".service")), None)
    # This program is running, so if even its own record can't be found, nothing here can be trusted.
    if not own or not has_processes(own): return []
    names = sorted(os.path.basename(path)[:-8] for path in glob.glob(UNITS + "/pi-*.service"))
    return [{"name": n[3:].replace("-", " ").capitalize(), "running": has_processes(f"{os.path.dirname(own)}/{n}.service")} for n in names]

def system():
    memory = {k: int(v.split()[0]) for k, v in (line.split(":") for line in open("/proc/meminfo"))}
    disk = shutil.disk_usage("/")
    try: chip = int(open(CPU).read()) / 1000
    except (OSError, ValueError): chip = None
    return {"host": socket.gethostname(), "chip": chip, "memory": round(100 - 100 * memory["MemAvailable"] / memory["MemTotal"]),
            "load": min(100, round(os.getloadavg()[0] / os.cpu_count() * 100)), "disk": round(100 * disk.used / disk.total),
            "up": int(float(open("/proc/uptime").read().split()[0])), "projects": library_projects()}

class Handler(BaseHTTPRequestHandler):
    def allowed(self):
        # The Pi's own screen needs no password. Checking the name as well as the address
        # stops a web page elsewhere from pretending to be it.
        if self.client_address[0] == "127.0.0.1" and self.headers.get("Host", "") == f"localhost:{self.server.server_port}": return True
        wanted = "Basic " + base64.b64encode(("pi:" + os.environ["PASSWORD"]).encode()).decode()
        if hmac.compare_digest(self.headers.get("Authorization", "").encode(), wanted.encode()): return True
        self.reply(401, "text/plain", b"Password needed", {"WWW-Authenticate": 'Basic realm="Pi"'})
        return False

    def reply(self, code, kind, body, extra={}):
        self.send_response(code)
        for k, v in {"Content-Type": kind, "Content-Length": str(len(body)), "Cache-Control": "no-store", **extra}.items(): self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def json(self, code, value): self.reply(code, "application/json", json.dumps(value).encode())

    def do_GET(self):
        if not self.allowed(): return
        if self.path == "/": self.reply(200, "text/html; charset=utf-8", self.server.page.encode())
        elif self.path == "/state":
            self.json(200, self.server.state())
        else: self.reply(404, "text/plain", b"Not found")

    def do_POST(self):
        if not self.allowed(): return
        # Other websites cannot send this header, so they cannot flip switches through your browser.
        if self.headers.get("X-Panel") != "1": return self.reply(403, "text/plain", b"Forbidden")
        action = self.server.actions.get(self.path.lstrip("/"))
        if not action: return self.reply(404, "text/plain", b"Not found")
        try:
            size = int(self.headers.get("Content-Length") or 0)
            if not 0 <= size <= 10000: raise Bad("That request is too large.")
            q = json.loads(self.rfile.read(size) or b"{}")
            if not isinstance(q, dict): raise ValueError
            action(q)
            self.json(200, self.server.state())
        except Bad as error: self.json(400, {"error": str(error)})
        except (ValueError, TypeError, KeyError, AttributeError): self.json(400, {"error": "That request was not understood."})

    def log_message(self, *_): pass

def serve(page, state, actions):
    server = ThreadingHTTPServer(("0.0.0.0", int(os.environ["PORT"])), Handler)
    server.page, server.state, server.actions = page, state, actions
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))  # a clean exit switches any pins off
    server.serve_forever()
import re, urllib.error, urllib.request

SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "center.json")
lock = threading.RLock()
config = {"pis": [], "next": 1}
seen = {}  # Pi id -> {"state": its panel's last answer, "error": ...}

def ask(pi, path, body=None):
    """Talk to the control panel on another Pi."""
    login = base64.b64encode(("pi:" + pi["password"]).encode()).decode()
    request = urllib.request.Request(f"http://{pi['address']}/{path}", None if body is None else json.dumps(body).encode(),
                                     {"Authorization": "Basic " + login, "X-Panel": "1"})
    try:
        with urllib.request.urlopen(request, timeout=5) as answer: value = json.loads(answer.read(1000000))
    except urllib.error.HTTPError as error:
        if error.code == 401: raise Bad("The password is not right.")
        try: raise Bad(str(json.loads(error.read(10000))["error"]))
        except (ValueError, KeyError, TypeError): raise Bad(f"Unexpected answer ({error.code}).")
    except (OSError, ValueError): raise Bad("Not answering. Is it on, with the control panel installed?")
    if not isinstance(value, dict) or "devices" not in value or "system" not in value: raise Bad("That is not a control panel, or it needs updating.")
    return value

def look(pi):
    try: result = {"state": ask(pi, "state"), "error": None}
    except Bad as error: result = {"state": None, "error": str(error)}
    with lock:
        if pi in config["pis"]: seen[pi["id"]] = result

def watch(pi):
    """Each Pi has its own watcher, so one that is off does not slow down the rest."""
    while True:
        with lock:
            if pi not in config["pis"]: return
        look(pi)
        time.sleep(2)

def add_pi(q):
    address = str(q.get("address") or "").strip().lower().removeprefix("http://").rstrip("/")
    if not re.fullmatch(r"[a-z0-9.-]+(:\d{1,5})?", address): raise Bad("Give the Pi's address, such as garage.local or 192.168.1.20.")
    if ":" not in address: address += ":8080"
    pi = {"name": text(q.get("name"), "Pi"), "address": address, "password": str(q.get("password") or "").strip()}
    answer = ask(pi, "state")
    with lock:
        if any(p["address"] == address for p in config["pis"]): raise Bad("That Pi is already here.")
        pi["id"] = config["next"]; config["next"] += 1
        config["pis"].append(pi); seen[pi["id"]] = {"state": answer, "error": None}
        save(SAVE, config)
    threading.Thread(target=watch, args=(pi,), daemon=True).start()

def remove_pi(q):
    with lock:
        config["pis"] = [p for p in config["pis"] if p["id"] != q.get("id")]
        seen.pop(q.get("id"), None); save(SAVE, config)

def set_value(q):
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    answer = ask(pi, "set", {"id": q.get("id"), "value": q.get("value")})
    with lock: seen[pi["id"]] = {"state": answer, "error": None}

def state():
    own = system()
    with lock: return {"system": own, "time": time.strftime("%H:%M"), "date": time.strftime("%A, %B ") + str(time.localtime().tm_mday),
        "pis": [{"id": p["id"], "name": p["name"], "address": p["address"], **seen.get(p["id"], {"state": None, "error": "Connecting..."})} for p in config["pis"]]}

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Command center</title><style>
:root{color-scheme:dark;--bg:#1a0a11;--tile:#331621;--ink:#fff1f5;--soft:#d8a9b8;--red:#ff6f93;--off:#6b3a4b;--good:#6fdc9d}
*{box-sizing:border-box;min-width:0}html,body{height:100%}body{margin:0;background:var(--bg);color:var(--ink);font:18px/1.35 system-ui,sans-serif;-webkit-user-select:none;user-select:none;touch-action:manipulation}
header{background:#a80f38;padding:10px 18px;display:flex;align-items:center;gap:18px;position:sticky;top:0;z-index:1}#time{font-size:40px;font-weight:800;line-height:1;font-variant-numeric:tabular-nums}#date{flex:1}
main{padding:4px 14px 30px}.pi{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 16px;margin:16px 4px 10px}h2{font-size:24px;margin:0}.stat{color:var(--soft);font-size:16px}.hot{color:#ffd166;font-weight:700}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,180px),1fr));gap:12px}
.tile{background:var(--tile);border-radius:14px;padding:14px;min-height:112px;display:flex;flex-direction:column;justify-content:space-between;gap:8px;overflow-wrap:anywhere;font-size:18px;text-align:left}
.big{font-size:38px;font-weight:800;line-height:1}button.tile{border:0;color:var(--ink);font:inherit;cursor:pointer}button.tile[aria-pressed=true]{background:#e02a5c}
.steps .big{font-size:27px;white-space:nowrap}.steps{display:grid;grid-template-columns:48px 1fr 48px;align-items:center;text-align:center;gap:6px}.btn{font:inherit;font-weight:700;min-height:48px;border:0;border-radius:10px;background:var(--off);color:var(--ink);cursor:pointer;padding:8px 14px}
.on .btn{background:#e02a5c}.alert{background:#ffd166;color:#2a1600}input{font:inherit;min-height:48px;border-radius:10px;border:1px solid var(--soft);background:var(--bg);color:var(--ink);padding:8px 12px;width:100%;-webkit-user-select:text;user-select:text}
form{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,200px),1fr));gap:12px;align-items:end;max-width:900px;margin:12px 4px}label{display:grid;gap:4px;font-size:16px}
#msg{color:#ffd166;font-weight:700;margin:8px 4px}#msg:empty{display:none}[hidden]{display:none!important}:focus-visible{outline:3px solid #fff;outline-offset:2px}.row{display:flex;justify-content:space-between;align-items:center;gap:12px;margin:8px 4px;max-width:900px}
</style></head><body><header><div id="time"></div><div id="date"></div><button class="btn" id="edit">Edit Pis</button></header><main><p id="msg" role="status"></p>
<section id="manage" hidden><div id="list"></div><form id="f"><label>Name<input name="name" id="name" maxlength="40" placeholder="Garage" required></label><label>Address<input name="address" id="address" placeholder="garage.local" autocapitalize="off" autocorrect="off" required></label><label>Control panel password<input name="password" id="password" autocapitalize="off" autocorrect="off" required></label><button class="btn">Add this Pi</button></form></section>
<div id="pis"></div></main><script>
"use strict";
const $=i=>document.getElementById(i);let S,busy=false,shown="";
const el=(tag,props={},...kids)=>{const e=document.createElement(tag);Object.assign(e,props);e.append(...kids);return e};
async function call(path,body){busy=true;try{const r=await fetch("/"+path,body?{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify(body)}:{}),j=await r.json();if(!r.ok)throw Error(j.error);S=j;$("msg").textContent="";draw();return true}
 catch(e){$("msg").textContent=e instanceof TypeError?"The command center is not answering.":e.message;return false}finally{busy=false}}
const temp=(c,u)=>c==null?"--":Math.round((u=="F"?c*9/5+32:c)*10)/10+"\u00b0"+u;
const up=s=>s>=172800?Math.floor(s/86400)+" days":s>=7200?Math.floor(s/3600)+" hours":Math.floor(s/60)+" minutes";
function tile(pi,d,u){const v=d.value,set=value=>call("set",{pi:pi.id,id:d.id,value}),name=el("span",{textContent:d.name});
 if(d.kind=="switch"){const b=el("button",{className:"tile",onclick:()=>set(v?0:100)},name,el("span",{className:"big",textContent:v==null?"--":v?"On":"Off"}));b.setAttribute("aria-pressed",!!v);return b}
 if(d.kind=="speed"){const step=n=>{const b=el("button",{className:"btn",textContent:n>0?"+":"\u2212",onclick:()=>set(Math.max(0,Math.min(100,(v||0)+n)))});b.setAttribute("aria-label",d.name+(n>0?" faster":" slower"));return b};return el("div",{className:"tile"+(v?" on":"")},name,el("div",{className:"steps"},step(-25),el("span",{className:"big",textContent:v==null?"--":v?v+"%":"Off"}),step(25)))}
 const words=v==null?"--":d.kind=="temperature"?temp(v,u):d.kind=="motion"?(v?"Moving":"Quiet"):(v?"Open":"Closed");return el("div",{className:"tile"+(d.kind=="contact"&&v?" alert":"")},name,el("span",{className:"big",textContent:words}))}
function health(name,s,u){const down=s.projects.filter(p=>!p.running).map(p=>p.name),bits=[["Chip "+temp(s.chip,u),s.chip>=75],["Memory "+s.memory+"%",s.memory>=90],["Busy "+s.load+"%",s.load>=95],["Storage "+s.disk+"%",s.disk>=90],["On for "+up(s.up),false]];
 if(down.length)bits.push(["Stopped: "+down.join(", "),true]);return el("div",{className:"pi"},el("h2",{textContent:name}),...bits.map(([t,h])=>el("span",{className:h?"hot":"stat",textContent:t})))}
function draw(){$("time").textContent=S.time;$("date").textContent=S.date;const key=JSON.stringify([S.pis,S.system.chip,S.system.memory,S.system.load]);if(key==shown)return;shown=key;const kids=[];let u="F";
 for(const p of S.pis){if(!p.state){kids.push(el("div",{className:"pi"},el("h2",{textContent:p.name}),el("span",{className:"hot",textContent:p.error})));continue}
  u=p.state.unit;kids.push(health(p.name,p.state.system,u));kids.push(p.state.devices.length?el("div",{className:"grid"},...p.state.devices.map(d=>tile(p,d,u))):el("p",{className:"stat",style:"margin:4px",textContent:"No devices yet. Add them on this Pi's control panel."}))}
 if(!S.pis.length)kids.push(el("p",{style:"margin:16px 4px",textContent:"No Pis yet. Tap Edit Pis to add one. It is easiest from your phone."}));
 kids.push(health("This screen",S.system,u));$("pis").replaceChildren(...kids);
 $("list").replaceChildren(...S.pis.map(p=>{let armed=false;const b=el("button",{className:"btn",textContent:"Remove",onclick(){if(armed)return call("remove-pi",{id:p.id});armed=true;b.textContent="Tap again to remove"}});return el("div",{className:"row"},el("span",{textContent:p.name+" ("+p.address+")"}),b)}))}
$("edit").onclick=()=>{$("manage").hidden=!$("manage").hidden;$("edit").textContent=$("manage").hidden?"Edit Pis":"Done"};
$("f").onsubmit=async e=>{e.preventDefault();if(await call("add-pi",Object.fromEntries(new FormData($("f")))))$("f").reset()};
call("state");setInterval(()=>{if(!busy)call("state")},2000);
</script></body></html>
"""

def main():
    load(SAVE, config)
    for pi in config["pis"]: threading.Thread(target=watch, args=(pi,), daemon=True).start()
    serve(PAGE, state, {"add-pi": add_pi, "remove-pi": remove_pi, "set": set_value})

if __name__ == "__main__": main()
PYTHON

screen=no
if command -v labwc >/dev/null; then
  screen=yes
  if ! command -v chromium >/dev/null && ! command -v chromium-browser >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q chromium
  fi
  cat > "$opener" <<'PROGRAM'
#!/usr/bin/env bash
# Waits for the command center, then shows it full screen.
until curl -fs http://localhost:8081/ >/dev/null; do sleep 2; done
browser=$(command -v chromium || command -v chromium-browser)
exec "$browser" --kiosk --noerrdialogs --disable-infobars --no-first-run --password-store=basic \
  --ozone-platform=wayland --user-data-dir="$HOME/.config/pi-command-center" http://localhost:8081/
PROGRAM
  chmod 755 "$opener"
  as_owner mkdir -p "$(dirname "$autostart")"
  as_owner touch "$autostart"
  grep -q pi-command-center "$autostart" || echo "$opener &" >> "$autostart"
fi

cat <<DONE

The command center is running. Open it on your phone to add your Pis:

  Address     http://$(hostname).local:8081
  Or          http://$(hostname -I | awk '{print $1}'):8081
  Name        pi
  Password    $password

For each Pi, install Control panel on it, then add its address and password here.
DONE
if [ "$screen" = yes ]; then
  printf '\nIt fills this screen after the next restart:  sudo reboot\nTo leave it, press Alt+F4 on a keyboard, or uninstall it from another device.\n'
else
  printf '\nThis Pi has no desktop that can show it full screen, so use it from a web browser.\n'
fi
