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
  if [ -n "${3:-}" ]; then user_lines="$user_lines
SupplementaryGroups=$3"; fi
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

# Lets this project start a system update, a reboot or its own update. The project itself has
# no rights to change the system: it can only knock on a socket, and systemd then runs one
# fixed script.
root_script() {  # name; a new file each time, because the old one may be running
  cat > "/opt/pi-library/$1.new"
  mv "/opt/pi-library/$1.new" "/opt/pi-library/$1"
}
knock_socket() {  # name, what it does, the script and its fixed arguments
  cat > "/etc/systemd/system/pilibrary-$1.socket" <<UNIT
[Unit]
Description=$2

[Socket]
ListenStream=/run/pi-library-$1.sock
SocketGroup=pi-library
SocketMode=0660
Accept=yes
MaxConnections=1

[Install]
WantedBy=sockets.target
UNIT
  cat > "/etc/systemd/system/pilibrary-$1@.service" <<UNIT
[Unit]
Description=$2
CollectMode=inactive-or-failed

[Service]
ExecStart=/bin/bash /opt/pi-library/$3
StandardInput=null
StandardOutput=socket
StandardError=journal
RuntimeDirectory=pi-library-update
RuntimeDirectoryPreserve=yes
UNIT
  systemctl daemon-reload
  systemctl enable "pilibrary-$1.socket"
  # During an update from the screen, the sockets are in use and stay as they are.
  if [ "${PI_LIBRARY_UPDATE:-}" = yes ]; then systemctl start "pilibrary-$1.socket"; else systemctl restart "pilibrary-$1.socket"; fi
}
remove_socket() {
  systemctl disable --now "pilibrary-$1.socket" 2>/dev/null || true
  rm -f "/etc/systemd/system/pilibrary-$1.socket" "/etc/systemd/system/pilibrary-$1@.service"
}
install_updater() {
  getent group pi-library >/dev/null || groupadd --system pi-library
  install -d -m 755 /opt/pi-library
  root_script system-update.sh <<'UPDATE'
#!/usr/bin/env bash
# Updates this Pi, the same as: sudo apt-get update && sudo apt-get upgrade -y
# It takes no input, so whoever starts it cannot make it do anything else. They get the
# answer "ok" or the reason it will not run.
set -uo pipefail
dir="${UPDATE_DIR:-/run/pi-library-update}"
log="$dir/log"

exec 9>> "$dir/lock"
flock -n 9 || { echo "This Pi is busy with another update."; exit 0; }

state() { echo "$1" > "$dir/state.new" && mv "$dir/state.new" "$dir/state"; }
ended=failed
trap 'state "$ended"' EXIT
trap 'exit 1' TERM INT

: > "$log"
state running
echo ok
exec > "$log" 2>&1

export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
# Ubuntu's needrestart would restart the control panel, and switch things off, mid-update.
export NEEDRESTART_SUSPEND=1

dpkg --configure -a  # finishes an earlier update that lost power
for try in 1 2 3 4 5 6; do
  if apt-get update -q; then break; fi
  [ "$try" -lt 6 ] || exit 1
  sleep "${UPDATE_WAIT:-20}"  # the system's own daily check may be busy
done
# Nobody is there to answer questions, so settings files you changed are kept.
apt-get upgrade -y -q -o DPkg::Lock::Timeout=900 \
  -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold || exit 1

if [ -e /run/reboot-required ] || grep -qE '^Setting up (linux-image|raspi-firmware|rpi-eeprom|libc6|systemd|dbus)' "$log"; then
  touch "$dir/restart"  # stays until the Pi restarts, which empties /run
fi
ended="done"
UPDATE
  root_script system-reboot.sh <<'REBOOT'
#!/usr/bin/env bash
# Restarts this Pi, unless software is being installed. It takes no input, and
# answers whoever asked with "ok" or the reason it will not.
set -uo pipefail
exec 9>> "${UPDATE_DIR:-/run/pi-library-update}/lock"
flock -n 9 || { echo "An update is running. Reboot when it has finished."; exit 0; }
# apt and dpkg hold this lock, so it also covers updates started somewhere else.
python3 -c 'import fcntl; fcntl.lockf(open("/var/lib/dpkg/lock-frontend", "a"), fcntl.LOCK_EX | fcntl.LOCK_NB)' 2>/dev/null ||
  { echo "This Pi is installing software. Try again in a few minutes."; exit 0; }
echo ok
sleep 1  # lets the answer reach the screen first
exec systemctl reboot
REBOOT
  root_script library-update.sh <<'LIBRARY'
#!/usr/bin/env bash
# Updates one library project on this Pi, from the project's own GitHub repository.
# systemd starts it with the project's name. Whoever asked can't choose anything, and
# gets the answer "ok" or the reason it will not run.
set -uo pipefail
base="${PI_LIBRARY_URL:-https://raw.githubusercontent.com/danijuan4/pi-project-library/main}"
dir="${UPDATE_DIR:-/run/pi-library-update}"
backup=/var/lib/pi-library-backup

state() { printf '%s\n' "$@" > "$dir/$id.state.new" && mv "$dir/$id.state.new" "$dir/$id.state"; }
stop() { ended=("failed" "$1"); exit 1; }
start_service() { systemctl daemon-reload; systemctl enable "pi-$id"; systemctl restart "pi-$id"; }
run_installer() { bash "$1" < /dev/null 9>&-; }

# Whether the program answers with real readings, not only whether it has started.
healthy() {
  local port try
  port=$(sed -n 's/^PORT=//p' "/etc/pi-library/$id.env")
  for try in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    if curl -fs --noproxy '*' --max-time 5 "http://localhost:$port/state" | grep -q '"system"'; then return 0; fi
    sleep "${UPDATE_WAIT:-2}"
  done
  return 1
}

kept_files() {
  local file
  for file in /opt/pi-library "/etc/pi-library/$id.env" "/etc/systemd/system/pi-$id.service" \
    /etc/systemd/system/pilibrary-* "/var/lib/private/pi-$id"; do
    if [ -e "$file" ]; then echo "${file#/}"; fi
  done
}

main() {
  id="$1"
  exec 9>> "$dir/lock"
  flock -n 9 || { echo "This Pi is busy with another update."; exit 0; }
  state running
  echo ok
  ended=("failed" "it stopped early")
  work=$(mktemp -d)
  trap 'state "${ended[@]}"; rm -rf "$work"' EXIT
  trap 'exit 1' TERM INT
  rm -f "$dir/$id.log"
  (umask 077; : > "$dir/$id.log")  # the installer prints the password
  exec > "$dir/$id.log" 2>&1

  curl -fsSL --retry 2 --max-time 60 "$base/$id.sh" -o "$work/$id.sh" ||
    stop "it could not be downloaded. Check the internet connection"
  # bash would run a file that was cut short, so its last line has to be there too.
  if ! grep -qx "id=$id" "$work/$id.sh" || [ "$(tail -n 1 "$work/$id.sh")" != "# End of $id" ] || ! bash -n "$work/$id.sh"; then stop "the downloaded file is damaged. Try again later"; fi
  if [ "$(sha256sum < "$work/$id.sh")" = "$(cat "/opt/pi-library/$id.version" 2>/dev/null)" ]; then
    ended=("current"); exit 0
  fi

  rm -rf "$backup"
  install -d -m 700 "$backup"
  kept_files > "$work/list"
  tar -C / -cpf "$backup/$id.tar" -T "$work/list" || stop "the working version could not be saved first. Is the storage full?"

  export NEEDRESTART_SUSPEND=1 PI_LIBRARY_UPDATE=yes
  SUDO_USER=$(cat "/etc/pi-library/$id.owner" 2>/dev/null || true)
  export SUDO_USER
  if run_installer "$work/$id.sh" && healthy; then
    rm -rf "$backup"
    ended=("done"); exit 0
  fi

  echo "Putting the previous version back."
  tar -C / -xpf "$backup/$id.tar"
  start_service
  if healthy; then rm -rf "$backup"; stop "the new version did not work, so the previous one is back"; fi
  stop "neither the new version nor the previous one starts. Install it again from the menu"
}
# A function is read in full before it runs, so replacing this file midway is safe.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; exit; fi
LIBRARY
  knock_socket update "System update, started from the Pi project library" system-update.sh
  knock_socket reboot "Reboot, started from the Pi project library" system-reboot.sh
  knock_socket "$id" "Update of $id, started from the Pi project library" "library-update.sh $id"
}
# Lets the next update see whether there is anything new.
remember_version() {
  rm -f "/opt/pi-library/$id.version"
  if [ -f "$0" ]; then sha256sum < "$0" > "/opt/pi-library/$id.version"; fi
}
# Control panel and Command center share the scripts, so the last one out removes them.
remove_updater() {
  remove_socket "$id"
  rm -f "/opt/pi-library/$id.version" "/etc/pi-library/$id.owner"
  if [ ! -e /opt/pi-library/control-panel.py ] && [ ! -e /opt/pi-library/command-center.py ]; then
    remove_socket update
    remove_socket reboot
    rm -f /opt/pi-library/system-update.sh /opt/pi-library/system-reboot.sh /opt/pi-library/library-update.sh
  fi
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
  remove_updater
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
echo "$owner" > "/etc/pi-library/$id.owner"  # updates from the screen need it

install_updater
install_service "Command center" no-pins pi-library <<'PYTHON'
import base64, glob, hashlib, hmac, json, os, re, shutil, signal, socket, sys, threading, time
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

RUN = "/run"
REBOOT_SOCKET = "/run/pi-library-reboot.sock"
UPDATE_SOCKET, UPDATE_DIR = "/run/pi-library-update.sock", "/run/pi-library-update"
update_asked = -1e9

def update_status():
    """What the system updater is doing, in words for the page. None if it is not installed."""
    if not os.path.exists(UPDATE_SOCKET): return None
    def read(name):
        try:
            with open(f"{UPDATE_DIR}/{name}", errors="replace") as f: return f.read()
        except OSError: return ""
    state, log = read("state").strip() or "idle", read("log")
    counts = re.search(r"^(\d+) upgraded, (\d+) newly installed, \d+ to remove and (\d+) not upgraded", log, re.M)
    total = int(counts[1]) + int(counts[2]) if counts else 0
    unreachable = "\nW: Some index files failed to download" in log
    if state == "running":
        done = len(re.findall(r"^Setting up ", log, re.M))
        words = "Checking for updates" if not counts else f"Installing updates, {min(done, total)} of {total} done" if "\nUnpacking " in log else f"Downloading {total} updates"
    elif time.monotonic() - update_asked < 5: state, words = "running", "Starting the update"
    elif state == "done" and unreachable and not total:
        state, words = "failed", "Update failed: the package lists could not be refreshed. Check the internet connection"
    elif state == "done":
        words = f"{total} updates installed" if total else "Already up to date"
        words += time.strftime(" at %H:%M", time.localtime(os.path.getmtime(UPDATE_DIR + "/state")))
        if int(counts[3]) if counts else 0: words += f", {counts[3]} held back by the system"
        if unreachable: words += ", but some package lists could not be refreshed"
    elif state == "failed":
        reason = re.search(r"^E: (.*)", log, re.M)
        words = "Update failed: " + (reason[1][:160] if reason else "it stopped early")
    else: words = ""
    return {"state": state, "text": words, "restart": state != "running" and os.path.exists(UPDATE_DIR + "/restart")}

def app_status():
    """How this program's own update is going. None if it can't be updated from here."""
    if not os.path.exists(RUN + f"/pi-library-{APP}.sock"): return None
    name, path = APP.replace("-", " ").capitalize(), f"{UPDATE_DIR}/{APP}.state"
    try:
        with open(path) as f: how, *reason = f.read().splitlines()
        when = os.path.getmtime(path)
    except (OSError, ValueError): return {"name": name, "state": "idle", "text": ""}
    age, clock = time.time() - when, time.strftime(" at %H:%M", time.localtime(when))
    if how == "running": return {"name": name, "state": how, "text": f"Updating {name}"}
    if how == "failed" and age < 86400: return {"name": name, "state": how, "text": f"{name} update failed{clock}: " + " ".join(reason)}
    if how in ("done", "current") and age < 600: return {"name": name, "state": "done", "text": name + (" updated" if how == "done" else " is already up to date, checked") + clock}
    return {"name": name, "state": "idle", "text": ""}

def knock(path):
    """Ask systemd to run one of the fixed scripts. It answers "ok" or why it will not."""
    if not os.path.exists(path): raise Bad("Install this project again from the menu to turn this on.")
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(4); s.connect(path); answer = s.recv(500).decode(errors="replace").strip()
    except OSError as error: raise Bad(f"It could not be started ({error.strerror or error}).")
    if answer != "ok": raise Bad(answer or "This Pi is busy with another update.")

def start_update(_):
    global update_asked
    knock(UPDATE_SOCKET)
    update_asked = time.monotonic()

def start_reboot(_): knock(REBOOT_SOCKET)

def start_app_update(_): knock(RUN + f"/pi-library-{APP}.sock")

MODEL = "/proc/device-tree/model"

def model():
    try:
        with open(MODEL) as f: return f.read().strip("\0\n ")
    except (OSError, ValueError): return ""

def machine():
    """The same on every project of one Pi. The name is included because copied SD cards share an ID."""
    try:
        with open("/etc/machine-id") as f: return hashlib.sha256(f"pi-library {f.read().strip()} {socket.gethostname()}".encode()).hexdigest()[:16]
    except OSError: return ""

def system():
    memory = {k: int(v.split()[0]) for k, v in (line.split(":") for line in open("/proc/meminfo"))}
    disk = shutil.disk_usage("/")
    try: chip = int(open(CPU).read()) / 1000
    except (OSError, ValueError): chip = None
    return {"id": machine(), "host": socket.gethostname(), "model": model(), "chip": chip, "memory": round(100 - 100 * memory["MemAvailable"] / memory["MemTotal"]),
            "load": min(100, round(os.getloadavg()[0] / os.cpu_count() * 100)), "disk": round(100 * disk.used / disk.total),
            "up": int(float(open("/proc/uptime").read().split()[0])), "projects": library_projects(), "update": update_status(), "reboot": os.path.exists(REBOOT_SOCKET), "app": app_status()}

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
    version = hashlib.sha256(page.encode()).hexdigest()[:12]  # an open page reloads itself when this changes
    server.page, server.state, server.actions = page, lambda: {**state(), "version": version}, actions
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))  # a clean exit switches any pins off
    server.serve_forever()
APP = "command-center"
import urllib.error, urllib.request

SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "center.json")
lock = threading.RLock()
config = {"pis": [], "next": 1, "updates": {}}  # updates: Pi id -> how its last update went
rebooting = {}  # Pi id -> when it was asked
updating = {}  # Pi id -> when its control panel was last seen updating itself
running = set()  # Pi ids with an update going on
seen = {}  # Pi id -> {"state": its panel's last answer, "error": ...}

def ask(pi, path, body=None):
    """Talk to the control panel on another Pi."""
    login = base64.b64encode(("pi:" + pi["password"]).encode()).decode()
    request = urllib.request.Request(f"http://{pi['address']}/{path}", None if body is None else json.dumps(body).encode(),
                                     {"Authorization": "Basic " + login, "X-Panel": "1"})
    try:
        with urllib.request.urlopen(request, timeout=5) as answer: value = json.loads(answer.read(1000000))
    except urllib.error.HTTPError as error:
        if error.code == 404: raise Bad("Install Control panel again on that Pi to use this.")
        if error.code == 401: raise Bad("The password is not right.")
        try: raise Bad(str(json.loads(error.read(10000))["error"]))
        except (ValueError, KeyError, TypeError): raise Bad(f"Unexpected answer ({error.code}).")
    except (OSError, ValueError): raise Bad("Not answering. Is it on, with the control panel installed?")
    if not isinstance(value, dict) or "devices" not in value or "system" not in value: raise Bad("That is not a control panel, or it needs updating.")
    return value

def remember(pi_id, system):
    """Keep how the last update went, because a Pi forgets it when it restarts."""
    now, key = system.get("update"), str(pi_id)
    if not now or now["state"] == "idle": return
    with lock:
        if now["state"] == "running": running.add(key); return
        # The day is only certain when the update was seen running from here.
        day = time.strftime("%Y-%m-%d") if key in running else None
        if day is None and config["updates"].get(key, {}).get("text") == now["text"]: return
        running.discard(key)
        config["updates"][key] = {"state": now["state"], "text": now["text"], "day": day}
        try: save(SAVE, config)
        except OSError as error: print("could not save:", error, flush=True)

def with_last_update(pi_id, system):
    now, last = system.get("update"), config["updates"].get(str(pi_id))
    if not now or now["state"] == "running": return system
    if not last: words, how = "No system update from here yet", "idle"
    else:
        day = last["day"] and time.strptime(last["day"], "%Y-%m-%d")
        when = "" if not day else " today" if last["day"] == time.strftime("%Y-%m-%d") else time.strftime(" on %B ", day) + str(day.tm_mday)
        how = last["state"]
        words = last["text"].replace("Update failed", "Last update failed" + when, 1) if how == "failed" else f"Last update{when}: {last['text']}"
    return {**system, "update": {**now, "state": how, "text": words}}

def use_machine_name(pi, system):
    """Phones capitalize what you type, so take the spelling from the Pi itself when it is the same name."""
    plain = lambda name: re.sub(r"[^a-z0-9]", "", name.lower())
    host = str(system.get("host") or "")[:40]
    if plain(host) and pi["name"] != host and plain(pi["name"]) == plain(host):
        pi["name"] = host
        return True
    return False

def look(pi):
    try: result = {"state": ask(pi, "state"), "error": None}
    except Bad as error: result = {"state": None, "error": str(error)}
    with lock:
        if pi in config["pis"]:
            seen[pi["id"]] = result
            if result["state"] and (result["state"]["system"].get("app") or {}).get("state") == "running": updating[pi["id"]] = time.monotonic()
            elif result["state"]: updating.pop(pi["id"], None)
            if result["state"] and use_machine_name(pi, result["state"]["system"]):
                try: save(SAVE, config)
                except OSError as error: print("could not save:", error, flush=True)
            if result["state"]: remember(pi["id"], result["state"]["system"])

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
    use_machine_name(pi, answer["system"])
    with lock:
        if any(p["address"] == address for p in config["pis"]): raise Bad("That Pi is already here.")
        pi["id"] = config["next"]; config["next"] += 1
        config["pis"].append(pi); seen[pi["id"]] = {"state": answer, "error": None}
        save(SAVE, config)
    threading.Thread(target=watch, args=(pi,), daemon=True).start()

def remove_pi(q):
    with lock:
        config["pis"] = [p for p in config["pis"] if p["id"] != q.get("id")]
        seen.pop(q.get("id"), None); rebooting.pop(q.get("id"), None); config["updates"].pop(str(q.get("id")), None); save(SAVE, config)

def set_value(q):
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    answer = ask(pi, "set", {"id": q.get("id"), "value": q.get("value")})
    with lock: seen[pi["id"]] = {"state": answer, "error": None}

def update_pi(q):
    if q.get("pi") == 0: return start_update(q)  # the Pi this screen is on
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    answer = ask(pi, "update", {})
    with lock: seen[pi["id"]] = {"state": answer, "error": None}

def reboot_pi(q):
    if q.get("pi") == 0: return start_reboot(q)
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    ask(pi, "reboot", {})
    with lock: rebooting[pi["id"]] = time.monotonic()

def update_app(q):
    if q.get("pi") == 0: return start_app_update(q)
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    answer = ask(pi, "update-app", {})
    with lock: seen[pi["id"]] = {"state": answer, "error": None}; updating[pi["id"]] = time.monotonic()

def still_rebooting(pi_id, now):
    """From the tap until the Pi answers again. Gives up if it never went off, or stays off."""
    if pi_id not in rebooting: return False
    waited = time.monotonic() - rebooting[pi_id]
    back = now["state"] and (now["state"]["system"]["up"] < waited or waited > 45)
    if back or waited > 300: del rebooting[pi_id]; return False
    return True

def state():
    own = system()
    remember(0, own)
    def shown(p):
        now = seen.get(p["id"], {"state": None, "error": "Connecting..."})
        if still_rebooting(p["id"], now): return {"state": None, "error": "Rebooting. This takes a minute or two."}
        # It goes quiet for a moment when the new version starts.
        if not now["state"] and time.monotonic() - updating.get(p["id"], -1e9) < 180: return {"state": None, "error": "Updating Control panel. This takes a minute or two."}
        return now if not now["state"] else {**now, "state": {**now["state"], "system": with_last_update(p["id"], now["state"]["system"])}}
    with lock: return {"system": with_last_update(0, own), "time": time.strftime("%H:%M"), "date": time.strftime("%A, %B ") + str(time.localtime().tm_mday),
        "pis": [{"id": p["id"], "name": p["name"], "address": p["address"], **shown(p)} for p in config["pis"]]}

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Command center</title><style>
:root{color-scheme:dark;--bg:#1a0a11;--tile:#331621;--ink:#fff1f5;--soft:#d8a9b8;--red:#ff6f93;--off:#6b3a4b;--good:#6fdc9d}
*{box-sizing:border-box;min-width:0}html,body{height:100%}body{margin:0;background:var(--bg);color:var(--ink);font:18px/1.35 system-ui,sans-serif;-webkit-user-select:none;user-select:none;touch-action:manipulation}
header{background:#a80f38;padding:10px 18px;display:flex;align-items:center;gap:18px;position:sticky;top:0;z-index:1}#time{font-size:40px;font-weight:800;line-height:1;font-variant-numeric:tabular-nums}#date{flex:1}
main{padding:4px 14px 30px}.pi{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 16px;margin:16px 4px 10px}h2{font-size:24px;margin:0}.stat{color:var(--soft);font-size:16px}.hot{color:#ffd166;font-weight:700}.lv{font-weight:700;color:#6fdc97}.lv1{color:#ffd166}.lv2{color:#ff9d4d}.lv3{color:#ff7b7b}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,180px),1fr));gap:12px}
.tile{background:var(--tile);border-radius:14px;padding:14px;min-height:112px;display:flex;flex-direction:column;justify-content:space-between;gap:8px;overflow-wrap:anywhere;font-size:18px;text-align:left}
.big{font-size:38px;font-weight:800;line-height:1}button.tile{border:0;color:var(--ink);font:inherit;cursor:pointer}button.tile[aria-pressed=true]{background:#e02a5c}
.steps .big{font-size:22px;white-space:nowrap}.steps{display:grid;grid-template-columns:48px 1fr 48px;align-items:center;text-align:center;gap:6px}.btn{font:inherit;font-weight:700;min-height:48px;border:0;border-radius:10px;background:var(--off);color:var(--ink);cursor:pointer;padding:8px 14px}
.on .btn{background:#e02a5c}.acts{display:flex;flex-wrap:wrap;gap:10px;flex-basis:100%}.small{min-height:44px;font-size:16px;align-self:center}.sure{background:#ffd166;color:#2a1600}.alert{background:#ffd166;color:#2a1600}input{font:inherit;min-height:48px;border-radius:10px;border:1px solid var(--soft);background:var(--bg);color:var(--ink);padding:8px 12px;width:100%;-webkit-user-select:text;user-select:text}
form{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,200px),1fr));gap:12px;align-items:end;max-width:900px;margin:12px 4px}label{display:grid;gap:4px;font-size:16px}
#msg{color:#ffd166;font-weight:700;margin:8px 4px}#msg:empty{display:none}[hidden]{display:none!important}:focus-visible{outline:3px solid #fff;outline-offset:2px}.row .btn{flex:none}.row{display:flex;justify-content:space-between;align-items:center;gap:12px;margin:8px 4px;max-width:900px}
</style></head><body><header><div id="time"></div><div id="date"></div><button class="btn" id="edit">Edit Pis</button></header><main><p id="msg" role="status"></p>
<section id="manage" hidden><div id="list"></div><form id="f"><label>Name<input name="name" id="name" maxlength="40" autocapitalize="none" placeholder="garage" required></label><label>Address<input name="address" id="address" placeholder="garage.local" autocapitalize="off" autocorrect="off" required></label><label>Control panel password<input name="password" id="password" autocapitalize="off" autocorrect="off" required></label><button class="btn">Add This Pi</button></form></section>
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
let armed={key:null,until:0};
function sureButton(id,path,label,again,on=id){const key=path+id,sure=armed.key===key&&Date.now()<armed.until,b=el("button",{className:"btn small"+(sure?" sure":""),textContent:sure?again:label});b.setAttribute("aria-label",b.textContent+", "+(on?S.pis.find(p=>p.id==on).name:"this screen"));
 b.onclick=()=>{shown="";if(sure){armed.key=null;call(path,{pi:id})}else{armed={key,until:Date.now()+5000};draw();setTimeout(()=>{shown="";draw()},5100)}};return b}
function updater(id,s){const up=s.update,own=!id||S.system.id&&s.id==S.system.id,apps=[[id,s.app]],out=[];if(id&&own)apps.push([0,S.system.app]);
 const note=(t,hot)=>out.push(el("span",{className:hot?"hot":"stat",textContent:t}));
 if(up?.text)note(up.text,up.state=="failed");if(up?.restart)note("Reboot to finish",true);for(const[,a]of apps)if(a?.text)note(a.text,a.state=="failed");
 if(up?.state=="running"||apps.some(([,a])=>a?.state=="running"))return out;
 if(id&&!("app"in s))note("Install Control panel again on this Pi to get all the buttons");
 const buttons=[];if(up)buttons.push(sureButton(id,"update","Update System","Tap Again To Update"));for(const[n,a]of apps)if(a)buttons.push(sureButton(n,"update-app","Update "+a.name.replace(/\b[a-z]/g,c=>c.toUpperCase()),"Tap Again To Update",id));if(s.reboot)buttons.push(sureButton(id,"reboot","Reboot","Tap Again To Reboot"));
 if(buttons.length)out.push(el("div",{className:"acts"},...buttons));return out}
// Chip limits in °C, checked against the Raspberry Pi documentation (frequency management and
// cooling) in December 2026. The first match wins. A model that is not here gets no colors.
const HARDWARE=[
 {is:/^Raspberry Pi 3 Model [AB] Plus/,steps:[60,80,85],first:"slows down slightly"},
 {is:/^Raspberry Pi 5 Model/,steps:[75,80,85],first:"its fan runs at full speed"},
 {is:/^Raspberry Pi (Model|Zero|[1-4] Model|Compute Module|400|500)/,steps:[80,80,85]}];
const chipSteps=m=>HARDWARE.find(h=>h.is.test(m||""))?.steps,level=(v,steps)=>steps.filter(x=>v>=x).length;
const shortModel=m=>m.replace(/^Raspberry /,"").replace(/ Rev .*/,"").replace(/ Plus/,"+");
function limits(s,u){const m=s?.model,h=HARDWARE.find(h=>h.is.test(m||"")),t=c=>temp(c,u);if(!m)return"Model not known yet. Tap Update Control Panel on this Pi.";if(!h)return shortModel(m)+": no verified temperature limits, so its chip has no color.";
 return shortModel(m)+": "+(h.first?"yellow from "+t(h.steps[0])+" ("+h.first+"), ":"")+"orange from "+t(80)+" (slows down), red from "+t(85)+" (its limit)."}
function reading(label,words,n,names){const say=n?" "+names[n-1]:"";return el("span",{className:"stat"},label+" ",el("span",{className:"lv lv"+n,textContent:words+say}))}
function health(id,name,s,u){const down=s.projects.filter(p=>!p.running).map(p=>p.name),use=(label,v)=>reading(label,v+"%",[0,1,3][level(v,[75,90])],["High","","Very High"]),bits=[
  s.chip==null?el("span",{className:"stat",textContent:"Chip --"}):chipSteps(s.model)?reading("Chip",temp(s.chip,u),level(s.chip,chipSteps(s.model)),["Warm","Hot, Slowed","Too Hot"]):el("span",{className:"stat",textContent:"Chip "+temp(s.chip,u)}),
  use("Memory",s.memory),use("Busy",s.load),use("Storage",s.disk),el("span",{className:"stat",textContent:"On for "+up(s.up)})];
 if(down.length)bits.push(el("span",{className:"hot",textContent:"Stopped: "+down.join(", ")}));return el("div",{className:"pi"},el("h2",{textContent:name}),...(s.model?[el("span",{className:"stat",textContent:shortModel(s.model)})]:[]),...bits,...updater(id,s))}
function draw(){if(S.version!=(window.V??=S.version))return location.reload();$("time").textContent=S.time;$("date").textContent=S.date;const key=JSON.stringify([S.pis,S.system.chip,S.system.memory,S.system.load,S.system.disk,S.system.update,S.system.app]);if(key==shown)return;shown=key;const kids=[];let u="F";
 for(const p of S.pis){if(!p.state){kids.push(el("div",{className:"pi"},el("h2",{textContent:p.name}),el("span",{className:"hot",textContent:p.error})));continue}
  u=p.state.unit;kids.push(health(p.id,p.name,p.state.system,u));if(p.state.devices.length)kids.push(el("div",{className:"grid"},...p.state.devices.map(d=>tile(p,d,u))))}
 if(!S.pis.length)kids.push(el("p",{style:"margin:16px 4px",textContent:"No Pis yet. Tap Edit Pis to add one. It is easiest from your phone."}));
 if(!S.system.id||!S.pis.some(p=>p.state?.system.id==S.system.id))kids.push(health(0,"This screen",S.system,u));$("pis").replaceChildren(...kids);
 $("list").replaceChildren(...S.pis.map(p=>{let armed=false;const b=el("button",{className:"btn",textContent:"Remove",onclick(){if(armed)return call("remove-pi",{id:p.id});armed=true;b.textContent="Tap Again To Remove"}});return el("div",{className:"row"},el("span",{},p.name+" ("+p.address+")",el("br"),el("span",{className:"stat",textContent:p.state?limits(p.state.system,p.state.unit):p.error})),b)}))}
$("edit").onclick=()=>{$("manage").hidden=!$("manage").hidden;$("edit").textContent=$("manage").hidden?"Edit Pis":"Done"};
$("f").onsubmit=async e=>{e.preventDefault();if(await call("add-pi",Object.fromEntries(new FormData($("f")))))$("f").reset()};
call("state");setInterval(()=>{if(!busy)call("state")},2000);
</script></body></html>
"""

def main():
    load(SAVE, config)
    for pi in config["pis"]: threading.Thread(target=watch, args=(pi,), daemon=True).start()
    serve(PAGE, state, {"add-pi": add_pi, "remove-pi": remove_pi, "set": set_value, "update": update_pi, "reboot": reboot_pi, "update-app": update_app})

if __name__ == "__main__": main()
PYTHON
remember_version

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
# End of command-center
