#!/usr/bin/env bash
# Command center beta: a new look for Command center, next to the regular one.
# Run it on the Pi from your normal account:  bash command-center-beta.sh
# Remove it:                                  bash command-center-beta.sh --uninstall
set -euo pipefail
id=command-center-beta
center=/etc/pi-library/command-center.env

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
SupplementaryGroups=$3
UMask=0077
CapabilityBoundingSet=
ProtectHome=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictNamespaces=yes
LockPersonality=yes
SystemCallArchitectures=native"; fi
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
chmod 600 "$dir/lock"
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
chmod 600 "${UPDATE_DIR:-/run/pi-library-update}/lock"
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
  local port password answer
  port=$(sed -n 's/^PORT=//p' "/etc/pi-library/$id.env")
  password=$(sed -n 's/^PASSWORD=//p' "/etc/pi-library/$id.env")
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
    # The password goes in through a pipe, because other programs can see the command itself.
    answer=$(printf 'user = "pi:%s"\n' "$password" | curl -fs -K - --noproxy '*' --max-time 5 "http://localhost:$port/state")
    if [[ "$answer" = *'"system": {'* ]]; then return 0; fi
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
  chmod 600 "$dir/lock"  # or any program here could hold it and block updates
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

if [ "${1:-}" = --uninstall ]; then
  say "Removing the beta"
  remove_service
  remove_updater
  say "Removed. The regular Command center is unchanged, with its settings, sign-ins and history."
  exit 0
fi

say "Installing the Command center beta"
need_pi_os
if [ ! -e "$center" ] || [ ! -e /opt/pi-library/command-center.py ]; then
  fail "install the regular Command center on this Pi first. The beta shows its readings."
fi
# Nothing is changed in the regular version. The beta signs in to it with its password, and you use the same one here.
add_packages python3 curl openssl avahi-daemon
password=$(sed -n 's/^PASSWORD=//p' "$center")
port=$(sed -n 's/^PORT=//p' "$center")
[ -n "$password" ] || fail "the regular Command center has no password. Install it again from the menu first."
(umask 077; printf 'PASSWORD=%s\nPORT=8082\nCENTER_PASSWORD=%s\nCENTER_PORT=%s\n' "$password" "$password" "${port:-8081}" > "/etc/pi-library/$id.env")
chmod 600 "/etc/pi-library/$id.env"
echo "${SUDO_USER:-root}" > "/etc/pi-library/$id.owner"  # updates from the page need it

install_updater
install_service "Command center beta" no-pins pi-library <<'PYTHON'
import base64, glob, hashlib, hmac, ipaddress, json, os, re, shutil, signal, socket, ssl, subprocess, sys, threading, time
from urllib.parse import parse_qs
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

os.umask(0o077)  # everything this program saves is for itself alone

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
        os.chmod(path, 0o600)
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
VERSION = "1.1"  # goes up with every release of this project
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

def app_status(app=None):
    """How a project's own update is going. None if it can't be updated from here."""
    app = app or APP
    if not os.path.exists(RUN + f"/pi-library-{app}.sock"): return None
    name, path = app.replace("-", " ").capitalize(), f"{UPDATE_DIR}/{app}.state"
    try:
        with open(path) as f: how, *reason = f.read().splitlines()
        when = os.path.getmtime(path)
    except (OSError, ValueError): return {"name": name, "state": "idle", "text": ""}
    age, clock = time.time() - when, time.strftime(" at %H:%M", time.localtime(when))
    if how == "running": return {"name": name, "state": how, "text": f"Updating {name}"}
    if how == "failed" and age < 86400: return {"name": name, "state": how, "text": f"{name} update failed{clock}: " + " ".join(reason)}
    if how in ("done", "current") and age < 600: return {"name": name, "state": "done", "text": name + (" updated" if how == "done" else " is already up to date, checked") + clock}
    return {"name": name, "state": "idle", "text": ""}

PROGRAMS = "/opt/pi-library"
center_seen = {"at": None, "version": None}

def center_status():
    """Command center, if it is on this Pi too, so that one on another Pi can show and update it."""
    if APP == "command-center": return None
    try:
        path = PROGRAMS + "/command-center.py"
        at = os.stat(path).st_mtime_ns
        if at != center_seen["at"]:
            with open(path) as f: found = re.search(r'^VERSION = "([\d.]+)"', f.read(), re.M)
            center_seen.update(at=at, version=found and found[1])
    except (OSError, ValueError): return None
    status = app_status("command-center")
    return status and {**status, "version": center_seen["version"]}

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

def start_center_update(_): knock(RUN + "/pi-library-command-center.sock")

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

NET, NET_PROC = "/sys/class/net", "/proc/net"
net_lock = threading.Lock()
net_last = {"card": None, "at": 0, "bytes": None, "rate": (None, None)}

def default_route():
    """The network card and router this Pi uses for everything outside, as (card, address)."""
    try:
        with open(NET_PROC + "/route") as f: rows = [line.split() for line in f][1:]
    except OSError: return None, None
    ways = [r for r in rows if len(r) > 7 and r[1] == "00000000" and int(r[3], 16) & 2]
    if not ways: return None, None
    best = min(ways, key=lambda r: int(r[6]))
    return best[0], socket.inet_ntoa(bytes.fromhex(best[2])[::-1])

def signal_strength(card):
    """Wi-Fi signal in dBm, from the kernel, or from iw where the kernel no longer lists it."""
    try:
        with open(NET_PROC + "/wireless") as f: found = re.search(rf"^\s*{re.escape(card)}:\s+\S+\s+\S+\s+(-?\d+)", f.read(), re.M)
        if not found: found = re.search(r"signal: (-?\d+) dBm", subprocess.run(["iw", "dev", card, "link"], capture_output=True, text=True, timeout=3).stdout)
    except (OSError, subprocess.SubprocessError): found = None
    return int(found[1]) if found and -120 <= int(found[1]) < 0 else None

def network():
    card, router = default_route()
    if not card: return {"address": None, "kind": None, "signal": None, "down": None, "up": None}
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s: s.connect((router, 9)); address = s.getsockname()[0]  # sends nothing
    except OSError: address = None
    wifi = any(os.path.exists(f"{NET}/{card}/{name}") for name in ("wireless", "phy80211"))
    with net_lock:
        try: count = [int(open(f"{NET}/{card}/statistics/{way}_bytes").read()) for way in ("rx", "tx")]
        except (OSError, ValueError): count = None
        now, last = time.monotonic(), net_last
        passed = now - last["at"]
        if count and (passed >= 1.5 or last["card"] != card):  # several screens may ask at once, so keep each measurement for a moment
            same = last["card"] == card and last["bytes"] and passed < 15
            last["rate"] = tuple(round(max(0, new - old) * 8 / passed) for new, old in zip(count, last["bytes"])) if same else (None, None)
            last.update(card=card, at=now, bytes=count)
        down, up = last["rate"]
    return {"address": address, "kind": "wifi" if wifi else "cable", "signal": signal_strength(card) if wifi else None, "down": down, "up": up}

def system():
    memory = {k: int(v.split()[0]) for k, v in (line.split(":") for line in open("/proc/meminfo"))}
    disk = shutil.disk_usage("/")
    try: chip = int(open(CPU).read()) / 1000
    except (OSError, ValueError): chip = None
    return {"version": VERSION, "id": machine(), "host": socket.gethostname(), "model": model(), "chip": chip, "memory": round(100 - 100 * memory["MemAvailable"] / memory["MemTotal"]),
            "load": min(100, round(os.getloadavg()[0] / os.cpu_count() * 100)), "disk": round(100 * disk.used / disk.total),
            "up": int(float(open("/proc/uptime").read().split()[0])), "projects": library_projects(), "update": update_status(), "reboot": os.path.exists(REBOOT_SOCKET), "app": app_status(), "center": center_status(), "network": network()}

def certificate():
    """This Pi's own certificate, made once. The key stays the same for good, so other Pis can recognize it."""
    folder = os.environ.get("STATE_DIRECTORY", ".")
    key, cert = os.path.join(folder, "tls.key"), os.path.join(folder, "tls.crt")
    run = lambda *words: subprocess.run(["openssl", *words], check=True, capture_output=True, timeout=60)
    if not os.path.exists(key):
        run("ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", key + ".new"); os.replace(key + ".new", key)
    if not os.path.exists(cert) or subprocess.run(["openssl", "x509", "-checkend", "5000000", "-noout", "-in", cert], capture_output=True).returncode:
        host = re.sub(r"[^A-Za-z0-9-]", "", socket.gethostname()) or "pi"
        run("req", "-x509", "-new", "-key", key, "-sha256", "-days", "800", "-subj", f"/CN={host}.local", "-addext", f"subjectAltName=DNS:{host}.local,DNS:{host}",
            "-addext", "extendedKeyUsage=serverAuth", "-out", cert + ".new"); os.replace(cert + ".new", cert)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.minimum_version = ssl.TLSVersion.TLSv1_2
    context.load_cert_chain(cert, key)
    return context

class Guesses:
    """Ten wrong passwords from one address in five minutes, and it has to wait five minutes."""
    def __init__(self): self.lock, self.wrong = threading.Lock(), {}
    def recent(self, who): return [t for t in self.wrong.get(who, []) if time.monotonic() - t < 300]
    def blocked(self, who):
        with self.lock: return len(self.recent(who)) >= 10
    def add(self, who):
        with self.lock:
            self.wrong[who] = self.recent(who) + [time.monotonic()]
            for old in [w for w in self.wrong if not self.recent(w)]: del self.wrong[old]
guesses = Guesses()

def at_home(address):
    """Only home networks and private VPNs, in case the router ever lets the internet through."""
    ip = ipaddress.ip_address(address)
    return ip.is_private or ip.is_loopback or ip.is_link_local or ip in ipaddress.ip_network("100.64.0.0/10")

class Server(ThreadingHTTPServer):
    daemon_threads = True
    room = threading.BoundedSemaphore(64)
    def verify_request(self, request, client): return at_home(client[0])
    def process_request(self, request, client):
        if self.room.acquire(blocking=False): super().process_request(request, client)
        else: self.shutdown_request(request)
    def process_request_thread(self, request, client):
        try: super().process_request_thread(request, client)
        finally: self.room.release()
    def handle_error(self, request, client):
        if not isinstance(sys.exc_info()[1], OSError): super().handle_error(request, client)

LOCKED = b"""<!DOCTYPE html><meta charset="utf-8"><meta http-equiv="refresh" content="5"><title>Locked</title><body style="margin:0;background:#1c0a12;color:#ffeaf0;font:24px/1.5 system-ui,sans-serif;padding:40px">
<h1>This screen is locked</h1><p>Restart this Pi to unlock it. From another device, open this page with the Pi's own name and sign in.</p>"""
PAGE_RULES = "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"

class Handler(BaseHTTPRequestHandler):
    server_version, sys_version, timeout, taken = "Pi", "", 15, False

    def setup(self):
        # Encrypted and plain connections share one port. The first byte tells them apart.
        self.request.settimeout(self.timeout)
        self.encrypted = self.request.recv(1, socket.MSG_PEEK) == b"\x16"
        if self.encrypted: self.request = self.server.tls.wrap_socket(self.request, server_side=True)
        super().setup()

    def finish(self):
        try: super().finish()
        finally:
            if self.encrypted: self.request.close()

    def on_this_pi(self):
        # Checking the name as well as the address stops a web page elsewhere from pretending to be this Pi.
        return self.client_address[0] == "127.0.0.1" and self.headers.get("Host", "") == f"localhost:{self.server.server_port}"

    def is_screen(self):
        """The Pi's own screen has a pass that only its user can read, so other programs here can't use it."""
        wanted = os.environ.get("SCREEN_TOKEN", "")
        given = re.search(r"(?:^|; )screen=([0-9a-f]+)", self.headers.get("Cookie", ""))
        return bool(wanted and given and self.on_this_pi() and hmac.compare_digest(given[1], wanted))

    def allowed(self):
        if self.is_screen(): return True
        if self.on_this_pi():
            if self.headers.get("Authorization") is None:
                if self.command == "GET" and self.path == "/": self.reply(200, "text/html; charset=utf-8", LOCKED)
                elif self.command == "GET" and self.path == "/state": self.json(200, {"system": None, "locked": True})
                else: self.reply(403, "text/plain", b"Locked")
                return False
        elif not self.encrypted:  # a password is never accepted over an open connection
            host = self.headers.get("Host", "")
            if self.command == "GET" and self.path == "/" and re.fullmatch(r"[A-Za-z0-9.-]+(:\d+)?", host): self.reply(302, "text/plain", b"Use https", {"Location": f"https://{host}/"})
            else: self.reply(403, "text/plain", b"Use https")
            return False
        who = self.client_address[0]
        if guesses.blocked(who):
            self.reply(429, "text/plain", b"Too many wrong passwords. Try again in five minutes.", {"Retry-After": "300"})
            return False
        given = self.headers.get("Authorization")
        wanted = "Basic " + base64.b64encode(("pi:" + os.environ["PASSWORD"]).encode()).decode()
        if given and hmac.compare_digest(given.encode(), wanted.encode()): return True
        if given: guesses.add(who)
        self.reply(401, "text/plain", b"Password needed", {"WWW-Authenticate": 'Basic realm="Pi"'})
        return False

    def reply(self, code, kind, body, extra={}):
        # Closing with part of a request unread can cut off the answer.
        if self.command == "POST" and not self.taken and self.headers.get("Content-Length", "0") != "0": self.rfile.read1(10000)
        self.taken = False
        self.send_response(code)
        for k, v in {"Content-Type": kind, "Content-Length": str(len(body)), "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY",
                     "Referrer-Policy": "no-referrer", "Content-Security-Policy": PAGE_RULES, **extra}.items(): self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def json(self, code, value): self.reply(code, "application/json", json.dumps(value).encode())

    def do_GET(self):
        if not self.allowed(): return
        if self.path == "/": self.reply(200, "text/html; charset=utf-8", self.server.page.encode())
        elif self.path == "/state": self.json(200, self.server.state())
        else: self.reply(404, "text/plain", b"Not found")

    def body(self):
        size = int(self.headers.get("Content-Length") or 0)
        if not 0 <= size <= 10000: raise Bad("That request is too large.")
        self.taken = True
        return self.rfile.read(size)

    def unlock(self):
        """The screen's own starter hands in its pass here, and gets it back as a cookie."""
        try: given = parse_qs(self.body().decode())["token"][0]
        except (Bad, ValueError, KeyError): given = ""
        wanted = os.environ.get("SCREEN_TOKEN", "")
        if not (wanted and self.on_this_pi() and hmac.compare_digest(given.encode(), wanted.encode())): return self.reply(403, "text/plain", b"Forbidden")
        self.reply(303, "text/plain", b"", {"Location": "/", "Set-Cookie": f"screen={wanted}; HttpOnly; SameSite=Lax; Path=/"})

    def do_POST(self):
        if self.path == "/screen": return self.unlock()
        if not self.allowed(): return
        # Other websites cannot send this header, so they cannot flip switches through your browser.
        if self.headers.get("X-Panel") != "1": return self.reply(403, "text/plain", b"Forbidden")
        name = self.path.lstrip("/")
        action = self.server.actions.get(name)
        if not action: return self.reply(404, "text/plain", b"Not found")
        if name in self.server.only_here and not self.is_screen(): return self.reply(403, "text/plain", b"Only on the Pi itself")
        try:
            q = json.loads(self.body() or b"{}")
            if not isinstance(q, dict): raise ValueError
            action(q)
            self.json(200, self.server.state())
        except Bad as error: self.json(400, {"error": str(error)})
        except (ValueError, TypeError, KeyError, AttributeError): self.json(400, {"error": "That request was not understood."})

    def log_message(self, *_): pass

def serve(page, state, actions, only_here=()):
    server = Server(("0.0.0.0", int(os.environ["PORT"])), Handler)
    version = hashlib.sha256(page.encode()).hexdigest()[:12]  # an open page reloads itself when this changes
    server.page, server.state, server.actions, server.only_here = page, lambda: {**state(), "version": version}, actions, only_here
    server.tls = certificate()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))  # a clean exit switches any pins off
    server.serve_forever()
APP = "command-center-beta"
import http.client
# The beta reads nothing by itself. It asks the regular Command center on this Pi, as any signed-in
# visitor could, so there is one set of sign-ins, one history, and one place that talks to your devices.
CENTER = int(os.environ.get("CENTER_PORT", "8081"))
# What this page may ask for. All of it also works for a signed-in phone on the regular version.
# What is only for the Pi's own screen, such as sign-ins and Wi-Fi, is not here, and the regular
# version would refuse it anyway, because the beta never has that screen's pass.
PASSED = ("thermostat", "thermostat-dismiss", "arlo-picture", "arlo-live", "set", "update", "reboot", "update-app", "update-center", "update-all")
FILES = re.compile(r"/dash\.min\.js|/camera/[0-9a-f]{12}|/live/[0-9a-f]{12}/[!-~]{1,2000}")
PASS = "Basic " + base64.b64encode(("pi:" + os.environ["CENTER_PASSWORD"]).encode()).decode()
GONE = "The regular Command Center on this Pi is not answering. The beta shows its readings, so it needs it."
WRONG = "The regular Command Center has a new password. Install the beta again from the Pi library menu."
asked = {"at": -1e9, "state": None, "refused": -1e9}
asking = threading.Lock()

class Away(Bad): """The regular version can't be asked right now."""

def ask_center(path, body=None, span=None, wait=15):
    """(status, kind, data, range) from the regular Command center."""
    # Ten wrong passwords would lock every program on this Pi out of it for a while, its updater included.
    if time.monotonic() - asked["refused"] < 600: raise Away(WRONG)
    headers = {"Host": f"localhost:{CENTER}", "Authorization": PASS, **({"X-Panel": "1"} if body is not None else {}), **({"Range": span} if span else {})}
    link = http.client.HTTPConnection("127.0.0.1", CENTER, timeout=wait)
    try:
        link.request("GET" if body is None else "POST", path, body, headers)
        answer = link.getresponse()
        data = answer.read(30000000)
    except (OSError, http.client.HTTPException): raise Away(GONE)
    finally: link.close()
    if answer.status == 401: asked["refused"] = time.monotonic(); raise Away(WRONG)
    return answer.status, answer.getheader("Content-Type", "text/plain"), data, answer.getheader("Content-Range")

def pass_on(name):
    def action(q):
        status, _, data, _ = ask_center("/" + name, json.dumps(q).encode(), wait=60)
        try: answer = json.loads(data)
        except ValueError: answer = None
        if status != 200 or not isinstance(answer, dict): raise Bad(str(answer.get("error")) if isinstance(answer, dict) and answer.get("error") else "The regular Command Center did not accept that.")
        with asking: asked.update(at=time.monotonic(), state=answer)
    return action

def center_state():
    with asking:  # several open pages share one answer
        if time.monotonic() - asked["at"] > 1:
            status, _, data, _ = ask_center("/state")
            try: now = json.loads(data)
            except ValueError: now = None
            if status != 200 or not isinstance(now, dict) or not isinstance(now.get("system"), dict) or "pis" not in now: raise Away(GONE)
            asked.update(at=time.monotonic(), state=now)
        return asked["state"]

def state():
    beta = {"version": VERSION, "app": app_status(), "port": CENTER}
    try: return {**center_state(), "beta": beta}
    except Away as error: return {"system": system(), "time": time.strftime("%H:%M"), "away": str(error), "beta": beta}

class Passing(Handler):
    """The page's usual server, with camera pictures and live video passed on, behind the same sign-in."""
    def do_GET(self):
        if not FILES.fullmatch(self.path): return super().do_GET()
        if not self.allowed(): return
        try: status, kind, data, part = ask_center(self.path, span=self.headers.get("Range"), wait=60)
        except Away as error: status, kind, data, part = 502, "text/plain", str(error).encode(), None
        try: self.reply(status, kind, data, {"Content-Range": part} if part else {})
        except OSError: pass  # the viewer left
Handler = Passing  # serve() uses this one
PAGE_RULES = PAGE_RULES.replace("script-src", "script-src 'self'").replace("img-src", "font-src data:; media-src blob:; img-src")
LOCKED = b"""<!DOCTYPE html><meta charset="utf-8"><title>Command Center Beta</title><body style="margin:0;background:#17182f;color:#fff;font:24px/1.5 system-ui,sans-serif;padding:40px">
<h1>Open the beta from another device</h1><p>Use this Pi's own name instead of localhost, and sign in.</p>"""

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Command Center Beta</title><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><meta name="theme-color" content="#17182f"><meta name="apple-mobile-web-app-title" content="Center Beta"><style>/* The font is Hanken Grotesk, under the SIL Open Font License 1.1. Its license is in font-license.txt, next to this project on GitHub. */
@font-face{font-family:Hanken;src:url(data:font/woff2;base64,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) format("woff2");font-weight:100 900}
*{box-sizing:border-box;min-width:0;min-height:0;margin:0;-webkit-tap-highlight-color:transparent}
html,body{height:100%}@supports(height:100dvh){html,body{height:100dvh}}html{font-size:16px}[hidden]{display:none!important}
body{background:var(--g);color:var(--i);font:500 1rem/1.3 Hanken,system-ui,sans-serif;overflow:hidden;-webkit-user-select:none;user-select:none;font-feature-settings:"tnum"}
button{font:inherit;color:inherit;background:none;border:0;padding:0;text-align:inherit;cursor:pointer}
:focus-visible{outline:3px solid var(--i);outline-offset:2px}
svg{display:block}.dim{color:var(--d)}.warn{color:var(--w)}.bad{color:var(--b)}
b,h1,h2,strong{font-weight:700}h1{font-size:1.5rem;letter-spacing:-.02em}
#app{height:100%;display:grid;grid-template-columns:5.1rem minmax(0,1fr);padding:env(safe-area-inset-top,0) env(safe-area-inset-right,0) env(safe-area-inset-bottom,0) env(safe-area-inset-left,0)}
main{display:grid;grid-template-rows:auto minmax(0,1fr);height:100%;overflow:hidden}
nav{background:var(--t);display:flex;flex-direction:column;justify-content:space-between;padding:.3rem 0}
nav button{flex:1;max-height:5rem;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:.2rem;font-size:.81rem;font-weight:600;color:var(--d)}
nav svg{width:1.5rem;height:1.5rem}nav .on{background:var(--i);color:var(--g)}
svg.ic{fill:none;stroke:currentColor;stroke-width:1.9;stroke-linecap:round;stroke-linejoin:round}
header{display:flex;align-items:center;gap:1rem;padding:.5rem 1rem .4rem;min-height:3.6rem}
header .host{display:block;font-size:.81rem;line-height:1;color:var(--d)}header .time{font-size:1.75rem;line-height:1.05;font-weight:700;letter-spacing:-.03em}
header .date{min-height:2.75rem;color:var(--d)}header .wx{margin-left:auto;min-height:2.75rem;font-weight:600;padding:0 .3rem}
.gear{display:none}
#view{padding:0 1rem 1rem;height:100%;overflow:hidden;display:flex;flex-direction:column;gap:.7rem}
/* Home */
#tiles{flex:1;display:grid;grid-template-columns:1.25fr 1fr 1fr;grid-template-rows:repeat(2,minmax(0,1fr));gap:.6rem}
.card{position:relative;background:var(--t);border-radius:1rem;overflow:hidden;padding:.8rem .9rem;display:flex;flex-direction:column;cursor:pointer}
.card.lead{grid-row:span 2;padding:1.1rem 1.2rem}.card>*{position:relative}
.card .name{font-weight:600;font-size:.95rem;color:var(--d)}
.card .big{font-size:2.5rem;line-height:1;font-weight:700;letter-spacing:-.045em;margin-top:.25rem;white-space:nowrap}.lead .big{font-size:5.6rem;margin-top:.5rem}
.card .foot{margin-top:auto;font-size:.95rem}.lead .foot{font-size:1.15rem}
.lvl{position:absolute!important;inset:auto 0 0 0;background:var(--f)}
.flow{display:flex;justify-content:space-between;gap:.5rem}.flow+.flow{margin-top:.15rem}
.step{display:flex;gap:.5rem;margin-top:.4rem}.step button,.pm{flex:1;height:2.75rem;border-radius:.7rem;background:var(--f);font-size:1.5rem;font-weight:600;text-align:center;line-height:1}
.pr{display:grid;grid-template-columns:4.1rem minmax(0,1fr) auto;gap:.5rem;align-items:center}.card .rows{margin:auto 0 0;display:grid;gap:.45rem}.lead .rows{margin:auto 0;gap:1.5rem;font-size:1.2rem}.lead .pr{grid-template-columns:5rem minmax(0,1fr) auto}
.bar{height:.4rem;border-radius:1rem;background:var(--f);overflow:hidden;display:block}.bar i{display:block;height:100%;border-radius:1rem;background:currentColor}
.card.cam{padding:0}.cam svg{position:absolute;inset:0;width:100%;height:100%}.cam p{position:absolute;left:0;right:0;bottom:0;padding:1.5rem .9rem .6rem;color:#fff;font-weight:600;background:linear-gradient(#0000,#000b)}
.leadcol{grid-row:span 2;display:flex;flex-direction:column;gap:.6rem}.leadcol .lead{flex:1}.leadcol.hasalert .lead .big{font-size:3.2rem}
.alert{background:var(--ab);color:#2a0d08;border-radius:1rem;padding:.9rem 1rem}.alert b{font-size:1.25rem;line-height:1.1;display:block}.alert p{margin:.2rem 0 .6rem}.alert div{display:flex;gap:.5rem}
.alert button{min-height:2.75rem;padding:0 1rem;border-radius:.7rem;background:#2a0d08;color:#fff;font-weight:600}.alert button+button{background:#2a0d0822;color:#2a0d08}
.cl{display:flex;justify-content:space-between;align-items:center;gap:.5rem}.do{font-size:.95rem;text-align:right;line-height:1.15}.lead .cl{display:block}.lead .do{font-size:1.25rem;font-weight:600}.left{font-size:1.25rem;font-weight:600}.hasalert .left{font-size:1rem;position:absolute;right:1.2rem;top:1.1rem}.leadcol.hasalert .lead .big{margin-top:0}.hasalert .lead .foot{font-size:1rem}
.ok{color:var(--ok)}.sp{width:100%;flex:1;min-height:1.6rem;margin-top:.5rem}.grow{flex:1}.met{display:flex;flex-direction:column}.sb{flex:1;display:flex;flex-direction:column}.two.low{flex:none}.two.low .list{justify-content:start}
/* Pages */
.head{display:flex;align-items:center;gap:.6rem;flex-wrap:wrap}.head h1{margin-right:auto}.back{min-width:2.75rem;min-height:2.75rem;border-radius:.7rem;background:var(--t);text-align:center;font-size:1.4rem;line-height:1}
.btn{min-height:2.75rem;padding:0 1rem;border-radius:.7rem;background:var(--f);font-weight:600;text-align:center}.btn.hot{background:var(--ab);color:#2a0d08}.btn.full{background:var(--i);color:var(--g)}
.seg{display:inline-flex;background:var(--t);border-radius:.8rem;padding:.2rem}.seg button{min-height:2.6rem;padding:0 .9rem;border-radius:.65rem;font-weight:600;text-align:center}.seg .on{background:var(--i);color:var(--g)}
.box{background:var(--t);border-radius:1rem;padding:.9rem 1rem}
.sank{flex:1;display:grid;grid-template-columns:8.6rem minmax(0,1fr) 7rem minmax(0,1fr) 8.6rem;align-items:stretch}
.sank .col{display:grid;gap:.5rem}.sank .col button{background:var(--t);border-radius:.9rem;padding:.5rem .8rem;display:flex;flex-direction:column;justify-content:center}.sank .col b{font-size:1.5rem;letter-spacing:-.03em;line-height:1.1}
.sank svg{width:100%;height:100%}.sank small,.small{font-size:.875rem;color:var(--d)}
.batt{position:relative;background:var(--t);border-radius:1.1rem;overflow:hidden;display:flex;flex-direction:column;align-items:center;justify-content:center;text-align:center}.batt>*{position:relative}.batt b{font-size:2.3rem;letter-spacing:-.04em;line-height:1}
.two{flex:1;display:grid;grid-template-columns:1fr 1.15fr;gap:.7rem}.dial{display:flex;flex-direction:column;justify-content:space-between}
.dial .set{display:flex;align-items:center;justify-content:space-between;gap:.5rem}.dial .set b{font-size:6rem;line-height:.95;letter-spacing:-.06em}.pm{flex:none;width:4rem;height:4rem;border-radius:1.1rem;font-size:2rem}
.list{display:flex;flex-direction:column;gap:.7rem;justify-content:space-between}.row{display:flex;align-items:center;justify-content:space-between;gap:.6rem;min-height:3rem}
.chain{display:grid;grid-template-columns:auto minmax(2rem,1fr) auto minmax(2rem,1fr) auto;align-items:center;gap:.7rem}.node{background:var(--t);border-radius:1rem;padding:.9rem 1.1rem;text-align:center}.node b{display:block;font-size:1.25rem}
.link{text-align:center;font-size:.95rem}.link::after{content:"";display:block;height:.45rem;border-radius:1rem;background:var(--ok);margin-top:.3rem}.link.cut::after{background:repeating-linear-gradient(90deg,var(--b) 0 .6rem,#0000 .6rem 1.1rem)}
.g3{flex:1;display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:.7rem}.g4{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:.7rem}
.pi{display:flex;flex-direction:column;justify-content:space-between;gap:.5rem;cursor:pointer}.pi h2{font-size:1.35rem;letter-spacing:-.02em}.m{display:block;width:100%}.m span{display:flex;justify-content:space-between;margin-bottom:.25rem}
.met b{display:block;font-size:1.6rem;letter-spacing:-.03em;line-height:1.15}.met{text-align:left}
.cams{flex:1;display:grid;grid-template-columns:2fr 1fr;grid-template-rows:1fr 1fr;gap:.6rem}.cams .card:first-child{grid-row:span 2}.cams.one{display:block}.cams.one .card{height:100%}
.sw{width:3.4rem;height:2rem;border-radius:2rem;background:var(--f);position:relative;flex:none}.sw::after{content:"";position:absolute;left:.25rem;top:.25rem;width:1.5rem;height:1.5rem;border-radius:50%;background:var(--i)}.sw.on{background:var(--i)}.sw.on::after{left:1.65rem;background:var(--g)}
/* Tall: phones and upright tablets */
.tall #app{grid-template-columns:minmax(0,1fr);grid-template-rows:minmax(0,1fr) auto}.tall main{order:0}.tall nav{order:1;flex-direction:row;padding:0}.tall nav button{height:3.9rem;gap:.1rem;max-height:none}.tall nav .set{display:none}.tall .gear{display:block;min-width:2.75rem;min-height:2.75rem;padding:.6rem}.tall .gear svg{width:1.55rem}
.tall header{padding:.6rem 1rem .4rem;gap:.7rem}.tall header .wx{text-align:right}.tall #view{padding-bottom:.7rem}
.tall #tiles{grid-template-columns:1fr 1fr;grid-template-rows:1.35fr 1fr 1fr}.tall .lead,.tall .leadcol{grid-row:auto;grid-column:span 2}.tall .leadcol .card.lead{grid-column:auto}
.tall #tiles:has(.hasalert){grid-template-rows:2fr 1fr 1fr}.tall #view.scrolls,.short #view.scrolls{overflow-y:auto;scrollbar-width:none;overscroll-behavior:contain;-webkit-overflow-scrolling:touch}.tall .scrolls>*{flex:none}
.tall .sank{grid-template-columns:5.9rem minmax(0,1fr) 5.2rem minmax(0,1fr) 5.9rem;height:24rem}.tall .sank .col button{padding:.5rem .6rem}.tall .sank .col b{font-size:1.25rem}.tall .batt b{font-size:1.8rem}
.tall .two,.tall .g3{grid-template-columns:minmax(0,1fr)}.tall .g4{grid-template-columns:1fr 1fr}.tall .list{justify-content:start}.tall .row{flex-wrap:wrap}.tall .dial{gap:.8rem}
.tall .chain{grid-template-columns:minmax(0,1fr);gap:.4rem}.tall .link::after{width:.45rem;height:1.6rem;margin-inline:auto}.tall .link{display:flex;align-items:center;justify-content:center;gap:.7rem;flex-direction:row-reverse}.tall .link::after{margin:0}.tall .link.cut::after{background:repeating-linear-gradient(var(--b) 0 .4rem,#0000 .4rem .7rem)}
.tall .cams{grid-template-columns:minmax(0,1fr);grid-template-rows:repeat(3,1fr)}.tall .cams .card:first-child{grid-row:auto}

.short nav button{font-size:0;gap:0}.short header{min-height:2.9rem;padding-block:.1rem}.short header .time{font-size:1.4rem}.short .card{padding:.5rem .8rem}.short .card .big{font-size:1.7rem;margin:0}.short .lead .big{font-size:3.6rem}.short .foot{font-size:.9rem}.short .step{margin-top:.25rem}.short #view{gap:.4rem;padding-bottom:.6rem}.short .scrolls>*{flex:none}.short .scrolls .sank{height:15rem}
.tall .hasalert .left{position:static}.tall .sp{min-height:2.6rem}.tall .scrolls .sb{height:7.5rem}.short .scrolls .sb{height:6rem}.tall .scrolls .grow .met{min-height:8rem}
.tall .hasalert .lead .big{font-size:2.6rem}.tall .hasalert .lead{padding:.7rem 1rem}.tall .hasalert .left{position:absolute;right:1rem;top:.8rem}.tall .hasalert .lead .big{margin-top:0}
.tall .left,.tall .hasalert .left{position:absolute;right:1.2rem;top:1rem;font-size:1.1rem}.tall .lead .big{margin-top:.1rem;font-size:4.6rem}.tall .hasalert .lead .foot{display:none}.tall .hasalert .lead .big{font-size:2.6rem}.tall .hasalert .lead{justify-content:center;flex:none;height:5.4rem}.tall .alert{flex:1}.tall .cam p{white-space:nowrap;font-size:.95rem;padding-inline:.7rem}
.low .card{padding:.55rem .8rem}.low .card .big{font-size:1.9rem;margin-top:.1rem}.low .lead .big{font-size:3.2rem}.low .card .name{font-size:.875rem;line-height:1.1}.low .foot,.low .do{font-size:.9rem}.low .step{margin-top:.2rem}.low .pr{grid-template-columns:3.6rem minmax(0,1fr) auto;font-size:.95rem}.low .card .rows{gap:.2rem}.low #view{gap:.4rem;padding-bottom:.4rem}.low #tiles{gap:.45rem}.low nav button{height:3.4rem}.low header{padding-block:.35rem .2rem;min-height:3.2rem}
.low .alert{padding:.6rem .8rem;flex:none}.low .alert p{margin:.1rem 0 .4rem;font-size:.95rem;line-height:1.2}.low .hasalert .lead{flex:1;height:auto;min-height:3rem;flex-direction:row;align-items:center;justify-content:start;gap:.8rem}.low .hasalert .lead .big{font-size:1.9rem;margin:0}.low .hasalert .left{position:relative;right:auto;top:auto;margin-left:auto}
header *{white-space:nowrap}@media(max-width:385px){.tall header{gap:.45rem}.tall header .time{font-size:1.5rem}.tall header .date{font-size:.9rem}.tall .gear{padding:.4rem}}
@media(max-height:590px){.low .hasalert .lead{display:none}}
.hasalert .lead .flow:not(:last-child){display:none}

/* Beta 1 */
.tall .leadcol.hasalert .alert{flex:none}.tall .leadcol.hasalert .lead{flex:1;height:auto}.tall #tiles:has(.hasalert){grid-template-rows:auto 1fr 1fr}.tall .hasalert .lead{min-height:5.4rem}.tall nav:empty{display:none}
.btn{white-space:nowrap;flex:none}.wide .lots .pi .small{display:none}
.sw,.sw.on{background:none;height:2.75rem}.sw::before{content:"";position:absolute;inset:.375rem 0;border-radius:2rem;background:var(--f)}.sw.on::before{background:var(--i)}.sw::after{top:.625rem}.tall .seg{flex-wrap:wrap}.tall .seg button{white-space:nowrap}
.notes{display:grid;gap:0 1.5rem;align-content:start}.wide .notes{grid-template-columns:1fr 1fr}.wide .notes .small{display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden}
#cap{display:flex;align-items:center;gap:.6rem;min-height:2.75rem;width:100%;font-size:.95rem}#cap span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}#cap .go{margin-left:auto;flex:none}
.n0 .leadcol{grid-column:1/-1}.n1 .card:not(.lead){grid-column:span 2;grid-row:span 2}.n2 .card:not(.lead){grid-column:span 2}.n3 .card:last-child:not(.lead){grid-column:span 2}
.tall .n0{grid-template-rows:1fr!important}.tall .n1,.tall .n2{grid-template-rows:1.35fr 1fr!important}.tall .n1 .card:not(.lead){grid-row:auto}.tall .n2 .card:not(.lead){grid-column:auto}
.card.cam img,.card.cam video{position:absolute;inset:0;width:100%;height:100%;object-fit:cover}.cams.one img,.cams.one video{object-fit:contain;background:#000}.nopic{position:absolute;inset:0;display:grid;place-content:center;color:var(--d)}
.card .say{margin:auto 0;color:var(--d);font-size:.95rem}.hasalert .lead .say{margin:0}
.cams.c1{grid-template-columns:1fr;grid-template-rows:1fr}.cams.c2{grid-template-columns:1fr 1fr;grid-template-rows:1fr}.cams.c2 .card:first-child{grid-row:auto}.cams.many{grid-template-columns:repeat(3,1fr);grid-template-rows:none;grid-auto-rows:minmax(0,1fr)}.cams.many .card:first-child{grid-row:auto}
.tall .cams.c1,.tall .cams.c2{grid-template-columns:1fr;grid-template-rows:none;grid-auto-rows:minmax(0,1fr)}.tall .cams.many{grid-template-columns:1fr 1fr}
.acts{display:flex;gap:.5rem;flex-wrap:wrap}.dev{display:flex;align-items:center;justify-content:space-between;gap:.6rem;min-height:2.75rem}.dev .step{margin:0}.dev .step button{width:2.75rem;flex:none}
.say2{font-size:.95rem}.g3.two2{grid-template-columns:repeat(2,minmax(0,1fr))}.g3.one1{grid-template-columns:minmax(0,1fr)}.tall .g3{grid-template-columns:minmax(0,1fr)!important}
.g3.lots{grid-auto-rows:minmax(0,1fr);gap:.5rem}.lots .pi{padding:.55rem .8rem;gap:.2rem}.wide .lots .pi>.ver{display:none}
#toast{position:fixed;left:50%;bottom:5.2rem;transform:translateX(-50%);background:var(--i);color:var(--g);border-radius:.8rem;padding:.7rem 1rem;font-weight:600;max-width:90vw;z-index:5}
.empty{flex:1;display:flex;flex-direction:column;justify-content:center;align-items:flex-start;gap:.8rem;max-width:34rem}.empty h2{font-size:1.5rem;letter-spacing:-.02em}a{color:inherit}a.btn{display:inline-flex;align-items:center;text-decoration:none}
.node.off b{color:var(--b)}.pair{display:grid;gap:.5rem}.pair .set b{font-size:3.1rem}.pair .pm{width:3.3rem;height:3.3rem}.note{display:flex;align-items:center;justify-content:space-between;gap:.6rem;min-height:3.2rem;width:100%}
.build{background:var(--f);border-radius:.5rem;padding:.1rem .5rem;font-size:.81rem;font-weight:600;color:var(--i)}
.wide .two .list .row{min-height:2.9rem}.sank .col>div{background:var(--t);border-radius:.9rem;padding:.5rem .8rem;display:flex;flex-direction:column;justify-content:center}.tall .sank .col>div{padding:.5rem .6rem}
.g4.c3{grid-template-columns:repeat(3,minmax(0,1fr))}.g4.c2{grid-template-columns:repeat(2,minmax(0,1fr))}.tall .g4{grid-template-columns:1fr 1fr}
</style></head><body><div id="app"><nav id="nav" aria-label="Pages"></nav><main><header id="top"></header><div id="view"></div></main></div><div id="toast" role="status" hidden></div>
<script>
const $=i=>document.getElementById(i),root=document.documentElement,keep=(k,v)=>{try{if(v===undefined)return localStorage["beta-"+k];localStorage["beta-"+k]=v}catch{}};
const esc=t=>String(t??"").replace(/[&<>"']/g,c=>"&#"+c.charCodeAt(0)+";");
let S=null,offline=false;const st={page:"home",trail:[],lead:keep("lead")||"power",theme:keep("theme")||"sky",later:"",sure:"",want:null,pics:{},live:null,sound:keep("sound")=="on"};
const I={home:"M4 11 12 4l8 7v9H4z",power:"M13 3 5 14h6l-1 7 8-11h-6z",climate:"M12 3a2 2 0 0 1 2 2v9a4 4 0 1 1-4 0V5a2 2 0 0 1 2-2z",network:"M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM3 12h18M12 3c-5 6-5 12 0 18M12 3c5 6 5 12 0 18",pis:"M7 7h10v10H7zM10 3v4M14 3v4M10 17v4M14 17v4M3 10h4M3 14h4M17 10h4M17 14h4",cameras:"M3 7h12v10H3zM15 11l6-3v8l-6-3",settings:"M4 7h9M17 7h3M4 17h3M11 17h9M15 5v4M9 15v4"},ic=k=>`<svg class="ic" viewBox="0 0 24 24" aria-hidden="true"><path d="${I[k]}"/></svg>`;
// What the regular version calls its tabs, and the page each one is on here.
const FROM={power:"power",thermostat:"climate",network:"network",starlink:"network",pis:"pis",cameras:"cameras"},TAB={power:"power",climate:"thermostat",network:"network",pis:"pis",cameras:"cameras"},WORDS={home:"Home",power:"Power",climate:"Climate",network:"Network",pis:"Pis",cameras:"Cameras",settings:"Settings"};
const shows=t=>t=="pis"||S.settings[t]!==false,order=()=>[...new Set(S.tabs.filter(shows).map(t=>FROM[t]).filter(Boolean))],nameOf=k=>S?.names?.[TAB[k]]||WORDS[k];
const old=(hash="")=>`https://${location.hostname}:${S?.beta?.port||8081}/${hash}`,regular=(hash,words="Open The Regular Version")=>`<a class="btn" href="${old(hash)}" target="_blank" rel="noopener">${words}</a>`;
// Colors. Sky follows the sun where you are, when the weather is set up.
const hex=c=>[1,3,5].map(i=>parseInt(c.slice(i,i+2),16)),mix=(a,b,f)=>"#"+hex(a).map((v,i)=>Math.round(v+(hex(b)[i]-v)*f).toString(16).padStart(2,"0")).join("");
const hour=t=>{const m=/^(\d\d?):(\d\d)/.exec(t||"");return m?+m[1]+m[2]/60:null};
function sky(h){const d=S?.weather?.reading,up=Math.min(hour(d?.sunrise)??7.2,10),down=Math.max(hour(d?.sunset)??17.5,14),n="#17182f",all=[[0,n],[up-1.2,n],[up,"#704255"],[up+1.7,"#1b5c86"],[down-1.8,"#17587f"],[down-.1,"#8a4534"],[down+1.3,"#3f2a52"],[Math.min(23.9,down+3.2),n],[24.1,n]],i=all.findIndex(s=>s[0]>h),[a,x]=all[i-1],[b,y]=all[i];return mix(x,y,(h-a)/(b-a))}
const THEMES={sky:"Sky",midnight:"Midnight",daylight:"Daylight"};
function paint(){const now=new Date,g={midnight:"#000000",daylight:"#f1f2f4"}[st.theme]||sky(hour(S?.time)??now.getHours()+now.getMinutes()/60),lite=st.theme=="daylight",m=st.theme=="midnight",i=lite?"#14171c":"#ffffff";
 const v={g,i,t:lite?"#ffffff":m?"#1a1b1e":mix(g,"#000000",.3),f:lite?"#dde1e7":m?"#34363b":mix(g,"#ffffff",.13),d:lite?"#4b525c":mix(i,g,.2),w:lite?"#8a5a00":"#ffd75e",b:lite?"#b3261e":"#ff8f7a",ab:lite?"#ff8a75":"#ff8f7a",ok:lite?"#1d7a49":"#8fe3b0",c1:lite?"#0b6fb8":"#8fd0ff"};for(const k in v)root.style.setProperty("--"+k,v[k]);root.style.colorScheme=lite?"light":"dark";document.querySelector("meta[name=theme-color]").content=g}
// Words and units. Everything arrives in metric.
const unit=()=>S.settings.unit||S.pis.find(p=>p.state)?.state.unit||"F",far=c=>unit()=="F"?c*9/5+32:c,deg=(c,fine)=>c==null?"--":(unit()=="C"&&fine?far(c).toFixed(1):Math.round(far(c)))+"°",pct=v=>v==null?"--":Math.round(v)+"%",watts=v=>v==null?"--":Math.round(v).toLocaleString("en-US")+" W",speed=k=>k==null?"--":Math.round(unit()=="F"?k*.621371:k)+(unit()=="F"?" mph":" km/h");
const clock=t=>S.settings.clock==24?String(t??""):String(t??"").replace(/\b([01]?\d|2[0-3]):([0-5]\d)\b/g,(_,h,m)=>(h%12||12)+":"+m+(h<12?" AM":" PM")),lasts=m=>m>=2880?Math.round(m/1440)+" days":m>=60?Math.floor(m/60)+"h"+(m%60>=1?" "+Math.round(m%60)+"m":""):m<1?"under 1 min":Math.round(m)+" min",rate=b=>b==null?"--":b>=1e6?(b/1e6).toFixed(b>=1e7?0:1)+" Mbps":b>=1000?Math.round(b/1000)+" kbps":b?"Under 1 kbps":"0 kbps";
const cap=t=>String(t||"").replace(/^./,c=>c.toUpperCase()),title=t=>String(t||"").replace(/\b[a-z]/g,c=>c.toUpperCase()),signal=v=>v==null?"--":v>=-60?"Strong":v>=-70?"Fair":"Weak",model=m=>(m||"").replace(/^Raspberry /,"").replace(/ Rev .*/,"").replace(/ Plus/,"+");
// Chip limits in °C, the same as in the regular version. A model that is not here gets no colors.
const steps=m=>/^Raspberry Pi 3 Model [AB] Plus/.test(m)?[60,80]:/^Raspberry Pi 5 Model/.test(m)?[75,80]:/^Raspberry Pi (Model|Zero|[1-4] Model|Compute Module|400|500)/.test(m)?[80,80]:null,level=(v,at)=>v==null||!at?"":v>=at[1]?"bad":v>=at[0]?"warn":"ok";
// Every Pi, and this one too when it is not on the list. Its number is 0 then.
const pis=()=>{const own=S.system.id&&S.pis.some(p=>p.state?.system.id==S.system.id);return[...S.pis,...(own?[]:[{id:0,name:S.system.host||"This Pi",state:{system:S.system,devices:[]}}])]},waiting=p=>!p.state&&/^(Reboot|Updat|Connect)/.test(p.error||"");
// Everything that needs a look, the worst first, as in the regular version: how bad, the words, what to do, and its page.
function troubles(){const all=[],say=(n,words,more,page)=>all.push({n,words,more,page}),down=S.internet?.up===false,off=(name,problem,page)=>{if(problem&&!down)say(1,name+" can't be reached",String(problem),page)};
 for(const p of pis()){const at="pi/"+p.id,s=p.state?.system;if(!s){if(!waiting(p))say(3,p.name+(/^Not answering/.test(p.error||"")?" is offline":" needs a look"),/^Not answering/.test(p.error||"")?(down?"":"Check its power and its network."):p.error,at);continue}
  for(const x of s.projects)if(!x.running)say(3,x.name+" stopped on "+p.name,"Rebooting that Pi often helps.",at);if(level(s.chip,steps(s.model))=="bad")say(3,p.name+" is hot, "+deg(s.chip),"Check its fan and the air around it.",at);if(s.disk>=90)say(3,p.name+" storage is "+s.disk+"% full","",at);if(s.memory>=90)say(1,p.name+" memory is "+s.memory+"% full","",at);for(const d of p.state.devices)if(d.kind=="contact"&&d.value)say(1,d.name+" is open","",at)}
 if(down&&shows("network"))say(3,"The internet is down",WHY[S.internet.router]||"","network");
 if(shows("power")&&S.ecoflow){const e=S.ecoflow,r=e.reading;off("EcoFlow",e.problem,"power");if(r?.battery!=null&&r.battery<=20&&r.way!="charging")say(r.battery<=10?3:1,"EcoFlow battery is at "+r.battery+"%","","power")}
 if(shows("starlink")&&S.starlink){const r=S.starlink.reading;if(!r){if(S.starlink.problem)say(1,"The Starlink dish can't be reached","","network")}else{if(!r.online)say(3,"Starlink is offline",r.why?cap(r.why):"","network");for(const x of r.alerts||[])say(1,"Starlink: "+x,"","network");if(r.blocked_now)say(1,"Something is in the way of Starlink","","network")}}
 if(shows("thermostat")&&S.thermostat?.signed){const t=S.thermostat,r=t.reading;off("The thermostat",t.problem,"climate");if(r&&!r.connected)say(1,"The thermostat is not connected","","climate");if(r?.alert)say(1,"The thermostat has a message",r.alert.text,"climate")}
 if(shows("cameras")&&S.arlo?.signed){off("Arlo",S.arlo.problem,"cameras");for(const c of S.arlo.cameras){if(c.online===false)say(1,c.name+" is not connected","","cameras/"+c.id);else if(c.battery!=null&&c.battery<=20&&!c.charging)say(1,c.name+" battery is at "+c.battery+"%","","cameras/"+c.id)}}
 return all.sort((a,b)=>b.n-a.n)}
const WHY={up:"Your router still answers, so the problem is beyond it.",down:"Your router does not answer either.",none:"This Pi has no network connection."};
const bar=(v,c,max=100)=>`<span class="bar ${c}"><i style="width:${v==null?0:Math.max(0,Math.min(100,v/max*100)).toFixed(1)}%"></i></span>`,flow=(a,b,c="")=>`<div class="flow"><span>${a}</span><b class="${c}">${b}</b></div>`;
// Power
const left=r=>r.way=="charging"?r.minutes?lasts(r.minutes)+" to full":"Charging":r.way=="discharging"?r.minutes?lasts(r.minutes)+" left":"In use":r.battery>=99?"Full":r.way=="idle"?"Idle":"";
// Climate. Taps add up for a moment before they are sent.
const heatOf=what=>{const r=S.thermostat.reading,v=st.want?.what==what?st.want.value:null;return v??(r[what]==null?null:unit()=="F"?Math.round(far(r[what])):Math.round(r[what]*2)/2)},goal=what=>{const v=heatOf(what);return v==null?"--":(unit()=="C"?v.toFixed(1):v)+"°"},single=r=>["heat","cool","aux"].includes(r.mode);
function doing(r){if(!r.connected)return"Not connected";if(r.mode=="off")return"Off";const to=r.mode=="auto"?goal("heat")+" to "+goal("cool"):goal("target"),on={heating:"Heating",cooling:"Cooling",fan:"Fan running",extra:"Extra heat"}[r.doing];return on=="Fan running"?"Fan on, set to "+to:(on||"Set")+" to "+to}
const pm=(what,d)=>`<button class="pm" data-a="goal:${what}:${d}" aria-label="${what=="heat"?"Heat to, ":what=="cool"?"Cool to, ":""}${d<0?"cooler":"warmer"}">${d<0?"−":"+"}</button>`;
// Cameras
const shot=c=>{if(!c.picture)return'<span class="nopic">No picture yet</span>';const have=st.pics[c.id];if(have?.key!=c.picture&&!(have?.asking==c.picture))look(c);return have?.data?`<img src="${have.data}" alt="">`:'<span class="nopic">Loading</span>'};
async function look(c){const was=st.pics[c.id]||{},key=c.picture;st.pics[c.id]={...was,asking:key};try{const r=await fetch("/camera/"+c.id);if(!r.ok)throw 0;const blob=await r.blob(),data=await new Promise((yes,no)=>{const f=new FileReader;f.onload=()=>yes(f.result);f.onerror=no;f.readAsDataURL(blob)});st.pics[c.id]={key,data};draw()}catch{setTimeout(()=>{if(st.pics[c.id]?.asking==key)delete st.pics[c.id].asking},8000)}}
const told=c=>c.off?["Switched off in the Arlo app",1]:c.online===false?["Not connected",1]:c.note?[c.note,1]:c.taking?["Taking a picture"]:[c.at?clock(c.at):"",0];
const camera=(c,go,cls="")=>{const[t,bad]=told(c);return`<button class="card cam ${cls}" data-a="go:${go}" aria-label="${esc(c.name)}">${shot(c)}<p>${esc(c.name)} <span style="opacity:.9;font-weight:500">${bad?"⚠ ":""}${esc(t)}</span></p></button>`};
// Home cards. Each one works small, or as the large lead card.
const none=t=>`<p class="say">${t}</p>`;
const CARD={
 power(b){const e=S.ecoflow,r=e?.reading;if(!r)return none(!e?"EcoFlow is not set up yet":esc(e.problem||"Waiting for the first reading"));return`<div class="lvl" style="height:${r.battery??0}%"></div><span class="name">${esc(nameOf("power"))}</span><span class="big">${pct(r.battery)}</span>${b?`<span class="left">${left(r)}</span>`:""}<div class="foot">${b?flow("Solar",watts(r.solar))+(r.wall?flow("Wall",watts(r.wall)):"")+flow("Using",watts(r.out)):left(r)}</div>`},
 climate(b){const t=S.thermostat,r=t?.reading;if(!r)return none(t?.signed?"Waiting for the thermostat":"No thermostat is signed in");return`<span class="name">${esc(nameOf("climate"))}</span><div class="cl"><span class="big">${deg(r.inside)}</span><span class="do">${doing(r).replace(/ (?=\d)/,b?" ":"<br>")}</span></div><div class="foot">${single(r)&&r.connected?`<div class="step">${pm("target",-1)}${pm("target",1)}</div>`:""}</div>`},
 network(){const i=S.internet,d=shows("starlink")?S.starlink?.reading:null;return`<span class="name">${esc(nameOf("network"))}</span><span class="big ${i?.up===false?"bad":""}">${i?.up==null?"--":i.up?"Up":"Down"}</span><div class="foot">${flow("Response",i?.ms?i.ms+" ms":"--")}${shows("starlink")?flow("Starlink",d?d.online?rate(d.down):"Offline":"--",d&&!d.online?"bad":""):""}</div>`},
 pis(b){const all=pis(),n=b?6:3,some=all.length>n?[...all].sort((x,y)=>!!x.state-!!y.state).slice(0,n-1):all;return`<span class="name">${esc(nameOf("pis"))}</span><div class="rows">${some.map(p=>{const s=p.state?.system,c=s?level(s.chip,steps(s.model)):"";return`<div class="pr"><span>${esc(p.name)}</span>${bar(s?.chip==null?null:s.chip-15,c=="ok"?"":c,70)}<b class="${s?c=="ok"?"":c:waiting(p)?"":"bad"}">${s?deg(s.chip):waiting(p)?"...":"Off"}</b></div>`}).join("")}${some.length<all.length?`<span class="small">and ${all.length-some.length} more</span>`:""}</div>`},
 cameras(){const a=S.arlo;return none(!a?.signed?"Arlo is not signed in":"Every camera is hidden")}};
const first=()=>[...(S.arlo?.signed?S.arlo.cameras:[])].sort((a,b)=>(b.newest||0)-(a.newest||0))[0];
const card=(k,b)=>{if(k=="cameras"&&first())return camera(first(),"cameras",b?"lead":"");const html=CARD[k](b);return`<div class="card ${b?"lead":""}" role="button" tabindex="0" data-a="go:${k}" aria-label="Open ${esc(nameOf(k))}">${html.startsWith("<p")?`<span class="name">${esc(nameOf(k))}</span>`:""}${html}</div>`};
const head=(t,x="",b=st.trail.length)=>`<div class="head">${b?'<button class="back" data-a="back" aria-label="Back">‹</button>':""}<h1>${esc(t)}</h1>${x}</div>`,seg=(a,list,on,label)=>`<div class="seg" role="group" aria-label="${label}">${list.map(([v,n])=>`<button class="${v==on?"on":""}" aria-pressed="${v==on}" data-a="${a}:${esc(v)}">${esc(n)}</button>`).join("")}</div>`,empty=(t,p,x="")=>`<div class="empty"><h2>${t}</h2><p>${p}</p>${x}</div>`;
// A step that can't be taken back at once needs a second tap within five seconds.
const sure=(path,pi,words,again,cls="")=>{const k=path+":"+pi,on=st.sure==k;return`<button class="btn ${on?"hot":cls}" data-a="sure:${k}">${on?again:words}</button>`};
const newer=(v,top)=>v&&top&&v.split(".").map(Number).reduce((r,n,i)=>r||Math.sign((+top.split(".")[i]||0)-n),0)>0;
const METERS=[["chip","Chip"],["load","Busy"],["memory","Memory"],["disk","Storage"]],meters=s=>METERS.map(([k,n])=>{const v=s?.[k],c=k=="chip"?level(v,steps(s?.model)):level(v,[75,90]);return`<div class="m"><span>${n}<b class="${c}">${k=="chip"?deg(v):pct(v)}</b></span>${bar(v==null?null:k=="chip"?v-15:v,c||"",k=="chip"?70:100)}</div>`}).join("");
const versions=(p,s)=>{const own=s.id==S.system.id,a=p.id?s.version:null,c=own?S.system.version:s.center?.version,top=S.newest||{},old=newer(a,top["control-panel"])||newer(c,top["command-center"]);return[a?"Control Panel "+a:"",c?"Command Center "+c:""].filter(Boolean).join(", ")+(old?'. <b class="warn">Update ready</b>':top["control-panel"]?", newest":"")};
const ribbon=(list,y2,flip)=>`<svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">${list.map(([y,w],i)=>{const h=!w||w<1?.6:Math.max(2,Math.min(46,w/1000*46)),a=flip?y2(i):y,b=flip?y:y2(i);return`<path d="M0 ${a-h/2}C50 ${a-h/2} 50 ${b-h/2} 100 ${b-h/2}V${b+h/2}C50 ${b+h/2} 50 ${a+h/2} 0 ${a+h/2}Z" fill="${flip?"var(--c1)":st.theme=="daylight"?"#e0a800":"#ffd75e"}" opacity="${!w||w<1?.35:.85}"/>`}).join("")}</svg>`;
const PAGE={
 home(){const on=order(),lead=on.includes(st.lead)?st.lead:on[0],rest=on.filter(k=>k!=lead),all=troubles(),hot=all.filter(t=>t.n>2),bad=hot.find(t=>!st.later.split("|").includes(t.words)),notes=all.length,tell=all[0];
  return`<div id="tiles" class="n${rest.length}"><div class="leadcol ${bad?"hasalert":""}">${bad?`<div class="alert" role="alert"><b>${esc(bad.words)}</b><p>${esc(bad.more||"")}</p><div><button data-a="go:${bad.page}">Open</button><button data-a="later:${esc(bad.words)}">Later</button></div></div>`:""}${lead?card(lead,1):""}</div>${rest.map(k=>card(k)).join("")}</div>${notes?`<button id="cap" data-a="go:notes"><span><b class="${hot.length?"bad":""}">${notes==1?"1 thing":notes+" things"} to look at</b> <span class="dim">· ${esc(tell.words)}</span></span><b class="go">See All ›</b></button>`:`<div id="cap"><span><b>All good</b> <span class="dim">· ${pis().length==1?"1 Pi":"All "+pis().length+" Pis"} online</span></span></div>`}`},
 notes(){const all=troubles();return head("To Look At")+(all.length?`<div class="box notes">${all.slice(0,12).map(t=>`<button class="note" data-a="go:${t.page}"><span><b class="${t.n>2?"bad":""}">${esc(t.words)}</b>${t.more?`<br><span class="small">${esc(t.more)}</span>`:""}</span><span>›</span></button>`).join("")}</div>`:empty("All Good","Nothing needs you right now."))},
 power(){const e=S.ecoflow,r=e?.reading,n=(k,w)=>`<div><span>${w}</span><b>${watts(r[k])}</b></div>`;if(!r)return head(nameOf("power"))+(e?empty("No Reading Right Now",esc(e.problem||"Waiting for the first reading.")+(e.at?" The last one came at "+clock(e.at)+".":"")):empty("EcoFlow Is Not Set Up","You add its keys once, in the regular version. This page then shows it too.",regular("#power")));
  return head(nameOf("power"),`<span class="dim">In ${watts(r.in)}, Out ${watts(r.out)}</span>`)+`<div class="sank"><div class="col">${n("solar","Solar")}${n("wall","Wall")}</div>${ribbon([[25,r.solar],[75,r.wall]],i=>i?60:42)}<div class="batt"><div class="lvl" style="height:${r.battery??0}%"></div><b>${pct(r.battery)}</b><span class="small" style="color:inherit">${left(r)}</span></div>${ribbon([[16,r.ac],[50,r.usb],[84,r.dc]],i=>[40,52,62][i],1)}<div class="col">${n("ac","AC Outlets")}${n("usb","USB Ports")}${n("dc","12V Socket")}</div></div><p class="small">${esc(e.name)}, read at ${clock(e.at)}. Wider bands carry more power. ${`<a href="${old("#power")}" target="_blank" rel="noopener">Charts are in the regular version</a>`}</p>`},
 climate(){const t=S.thermostat,r=t?.reading,w=S.weather?.reading;if(!r)return head(nameOf("climate"))+(t?.signed?empty("No Reading Right Now",esc(t.problem||"Waiting for the thermostat.")):empty("No Thermostat Is Signed In","You sign in to ecobee once, on the screen of the Pi that runs Command Center. This page then shows it too.",regular("#thermostat")));
  const row=(what,l)=>`<div class="set">${pm(what,-1)}<span style="text-align:center"><span class="small">${l}</span><br><b>${goal(what)}</b></span>${pm(what,1)}</div>`,hold=r.hold=="vacation"?"Vacation"+(r.until?" until "+clock(r.until):""):r.hold?r.until=="never"?"Held until you resume":r.until?"Held until "+clock(r.until):"Held":"On your schedule";
  return head(nameOf("climate"),`<span class="dim">${esc(t.name)}</span>`)+`<div class="two"><div class="box dial"><span>${doing(r)}</span>${!r.connected?`<p>The thermostat is not connected to ecobee right now.</p>`:r.mode=="off"?`<div class="set"><b>Off</b></div>`:r.mode=="auto"?`<div class="pair">${row("heat","Heat to")}${row("cool","Cool to")}</div>`:`<div class="set">${pm("target",-1)}<b>${goal("target")}</b>${pm("target",1)}</div>`}<div class="flow"><span><span class="small">Inside</span><br><b>${deg(r.inside,1)}</b></span><span><span class="small">Humidity</span><br><b>${pct(r.humidity)}</b></span><span><span class="small">Outside</span><br><b>${deg(w?.temp)}</b></span></div></div><div class="list"><div class="box"><div class="row">Mode ${seg("heat:mode",r.modes.map(m=>[m,m=="aux"?"Extra":cap(m)]),r.mode,"Mode")}</div>${r.comforts.length?`<div class="row">Comfort ${seg("heat:comfort",r.comforts.slice(0,4).map(c=>[c.ref,c.name]),r.comfort,"Comfort")}</div>`:""}<div class="row">Fan ${seg("heat:fan",[["auto","Auto"],["on","On"]],r.fan,"Fan")}</div><div class="row"><span>${esc(hold)}</span>${r.hold?`<button class="btn" data-a="heat:resume:">Resume Schedule</button>`:""}</div></div>${r.alert?`<div class="box row"><span><b>${esc(r.alert.text)}</b><br><span class="small">Message from your ecobee</span></span><button class="btn" data-a="dismiss:${esc(r.alert.ref)}">Dismiss</button></div>`:""}</div></div>`},
 network(){const i=S.internet||{},own=S.system.network||{},d=S.starlink,r=d?.reading,a=i.up===false&&i.router!="up",b=i.up===false&&i.router=="up",cards=[];
  if(shows("starlink"))cards.push(`<div class="box met"><span>Starlink</span><b class="${r&&!r.online?"bad":""}">${r?r.online?rate(r.down):"Offline":"--"}</b><span class="small">${r?r.online?"Receiving. Sending "+rate(r.up)+(r.ms?", "+r.ms+" ms":""):esc(cap(r.why||"No connection")):d?.problem?"The dish can't be reached":"Looking for the dish"}</span></div>`);
  for(const p of pis()){const n=p.state?.system.network;cards.push(`<button class="box met" data-a="go:pi/${p.id}"><span>${esc(p.name)}</span><b class="${p.state||waiting(p)?"":"bad"}">${!p.state?waiting(p)?"Waiting":"Offline":!n?"--":n.kind=="wifi"?signal(n.signal):n.kind=="cable"?"Cable":"None"}</b><span class="small">${!p.state?esc(p.error||"Not answering"):!n?"Update its Control Panel":(n.signal!=null?"Wi-Fi, "+n.signal+" dBm. ":"")+"Receiving "+rate(n.down)}</span></button>`)}
  const c=cards.length,at=clock(i.drop).replace(/^Today/,"today"),drop=i.drop?(i.over?"Last drop: "+(i.minutes==null?"":lasts(i.minutes)+", ")+at:"Down since "+at)+".":"No drops seen"+(i.since?" since "+clock(i.since):"")+".";
  return head(nameOf("network"))+`<div class="chain"><div class="node"><b>${esc(S.system.host||"This Pi")}</b><span class="small">This Pi</span></div><div class="link ${a?"cut":""}">${own.kind=="wifi"?signal(own.signal)+" Wi-Fi":own.kind=="cable"?"Cable":"No link"}</div><div class="node ${a?"off":""}"><b>Router</b><span class="small">${i.up==null?"Checking":a?"Not answering":"Answering"}</span></div><div class="link ${a||b?"cut":""}">${i.ms?i.ms+" ms":"--"}</div><div class="node ${i.up===false?"off":""}"><b>Internet</b><span class="small">${i.up==null?"Checking":i.up?"Up":"Down"}</span></div></div><p class="small">${i.up===false?(WHY[i.router]||"")+" ":""}${drop}</p><div class="g4 grow ${c<4?"c"+c:""}">${cards.join("")}</div>`},
 pis(){const all=pis(),a=S.all||{rows:[]},bad=a.rows.filter(r=>r.state=="failed"),say=a.busy?a.rows.filter(r=>r.state=="running").map(r=>r.name+": "+r.text)[0]||"Updating":a.say||(bad.length?bad.map(r=>r.name+": "+r.text).join(". "):a.at?(a.rows.some(r=>r.text=="Updated")?"All updated at ":"All up to date, checked at ")+clock(a.at):"");
  return head(nameOf("pis"),`<span class="say2 ${!a.busy&&(a.say||bad.length)?"bad":"dim"}" role="status">${esc(say)}</span>${a.busy||!S.pis.length?"":sure("update-all","","Update All Pis","Tap Again To Update All","full")}`)+`<div class="g3 ${all.length==1?"one1":all.length==2?"two2":all.length>3?"lots":""}">${all.map(p=>{const s=p.state?.system;return`<div class="box pi" data-a="go:pi/${p.id}" role="button" tabindex="0" aria-label="Open ${esc(p.name)}"><div><h2>${esc(p.name)}</h2><span class="small ${s||waiting(p)?"":"bad"}">${s?esc(model(s.model)):esc(p.error||"Not answering")}</span></div>${meters(s)}<span class="small ver">${s?versions(p,s)+" ›":"Open ›"}</span></div>`}).join("")}</div>`},
 pi(id){const p=pis().find(p=>p.id==id),s=p?.state?.system;if(!p)return head("Pi")+empty("That Pi Is Not On The List","It may have been removed in the regular version.");if(!s)return head(p.name)+empty(waiting(p)?"One Moment":"No Answer From "+esc(p.name),esc(p.error||"Not answering."),regular("#pis"));
  const u=s.update,own=s.id==S.system.id,center=own?S.system.app:s.center,app=p.id?s.app:null,busy=u?.state=="running"||app?.state=="running"||center?.state=="running",lines=[[u?.text,u?.state=="failed"],[u?.restart&&"Reboot to finish",1],[app?.text,app?.state=="failed"],[center?.text,center?.state=="failed"]].filter(x=>x[0]),n=s.network||{};
  const device=d=>{const v=d.value,say=v==null?"--":d.kind=="temperature"?deg(v,1):d.kind=="motion"?v?"Moving":"Quiet":d.kind=="contact"?v?"Open":"Closed":d.kind=="switch"?v?"On":"Off":v?v+"%":"Off";return`<div class="dev"><span>${esc(d.name)}</span>${d.kind=="switch"?`<button class="sw ${v?"on":""}" role="switch" aria-checked="${!!v}" aria-label="${esc(d.name)}" data-a="set:${p.id}:${d.id}:${v?0:100}"></button>`:d.kind=="speed"?`<div class="step" style="align-items:center"><button data-a="set:${p.id}:${d.id}:${Math.max(0,(v||0)-25)}" aria-label="${esc(d.name)} slower">−</button><b>${say}</b><button data-a="set:${p.id}:${d.id}:${Math.min(100,(v||0)+25)}" aria-label="${esc(d.name)} faster">+</button></div>`:`<b class="${d.kind=="contact"&&v?"warn":""}">${say}</b>`}</div>`};
  return head(p.name,`<span class="dim">${esc(model(s.model))}</span>`)+`<div class="two"><div class="box list">${meters(s)}<span class="small">On for ${lasts(s.up/60)}. ${n.address?esc(n.address)+", "+(n.kind=="wifi"?signal(n.signal)+" Wi-Fi":"cable"):""}</span></div><div class="list">${p.state.devices.length?`<div class="box">${p.state.devices.map(device).join("")}</div>`:""}<div class="box"><p class="small">${versions(p,s)}</p>${lines.map(([t,bad])=>`<p class="${bad?"bad":"small"}">${esc(clock(t))}</p>`).join("")}${busy?"":`<div class="acts" style="margin-top:.6rem">${u?sure("update",p.id,"Update System","Tap Again To Update"):""}${app?sure("update-app",p.id,"Update Control Panel","Tap Again To Update",newer(s.version,S.newest?.["control-panel"])?"full":""):""}${center?sure(own?"update-app":"update-center",own?0:p.id,"Update Command Center","Tap Again To Update",newer(own?S.system.version:s.center.version,S.newest?.["command-center"])?"full":""):""}${s.reboot?sure("reboot",p.id,"Reboot","Tap Again To Reboot"):""}</div>`}</div></div></div>`},
 cameras(id){const a=S.arlo,c=id&&a?.cameras.find(c=>c.id==id);if(!a?.signed)return head(nameOf("cameras"))+empty("Arlo Is Not Signed In",esc(a?.busy||"You sign in once, on the screen of the Pi that runs Command Center. This page then shows your cameras too."),regular("#cameras"));
  if(c){const v=st.live?.id==id?st.live:null,can=a.live&&!c.off&&c.online!==false;return head(c.name,`<span id="told" role="status"></span><button class="btn" id="loud" data-a="loud" hidden></button>${!can?"":`<button class="btn" id="again" data-a="live:${c.id}" hidden>Go Live</button><button class="btn" id="pic" data-a="picture:${c.id}" hidden>New Picture</button>`}`,1)+`<div class="cams one"><div class="card cam" id="film">${shot(c)}</div></div>`}
  const n=a.cameras.length;return head(nameOf("cameras"),a.problem?`<span class="bad">${esc(a.problem)}</span>`:a.live?"":`<span class="dim">Connecting to Arlo</span>`)+(n?`<div class="cams ${n==1?"c1":n==2?"c2":n>3?"many":""}">${a.cameras.map(c=>camera(c,"cameras/"+c.id)).join("")}</div>`:empty("Every Camera Is Hidden","You can show them again in the settings of the regular version.",regular("#settings")))},
 weather(){const w=S.weather,r=w?.place&&w.reading;if(!r)return head("Weather")+(w?.place?empty("No Weather Right Now",esc(w.problem||"Waiting for the first report.")):empty("No Place Is Set","Add a ZIP code in the settings of the regular version.",regular("#settings")));
  return head("Weather",`<span class="dim">${esc(w.place)}</span>`)+`<div class="two"><div class="box dial"><span style="font-size:1.25rem">${esc(cap(r.sky))}</span><b style="font-size:6rem;line-height:1;letter-spacing:-.06em">${deg(r.temp)}</b><div class="flow"><span>Feels like ${deg(r.feels)}</span><span>Wind ${speed(r.wind)}</span></div><div class="flow dim"><span>Sunrise ${clock(r.sunrise)}</span><span>Sunset ${clock(r.sunset)}</span></div></div><div class="box list">${r.days.slice(0,5).map(d=>`<div class="pr" style="grid-template-columns:6.5rem minmax(0,1fr) auto"><span>${esc(d.day)}</span><span class="${d.rain>=50?"":"dim"}">${d.rain>=10?d.rain+"% rain":esc(cap(d.sky))}</span><b>${deg(d.high)} <span class="dim">${deg(d.low)}</span></b></div>`).join("")}</div></div>`},
 settings(){const b=S.beta,a=b.app;return head("Settings")+`<div class="list" style="justify-content:start"><div class="box"><div class="row">Large Card ${seg("lead",order().map(k=>[k,nameOf(k)]),order().includes(st.lead)?st.lead:order()[0],"Large card")}</div><div class="row">Colors ${seg("theme",Object.entries(THEMES),st.theme,"Colors")}</div><p class="small">These two are kept on this device. Sky follows the sun through the day.</p></div><div class="box"><div class="row"><span><b>Everything else</b><br><span class="small">Names, order, units, sign-ins and history are in the regular version, and count here too.</span></span>${regular("#settings","Open Settings")}</div></div><div class="box"><div class="row"><span><b>Command Center Beta ${esc(b.version)}</b><br><span class="small ${a?.state=="failed"?"bad":""}">${esc(clock(a?.text||"To remove it, use the pi-library menu."))}</span></span>${a&&a.state!="running"?sure("update-beta","","Update Beta","Tap Again To Update"):""}</div></div></div>`}};
function top_(){if(!S)return;const w=S.weather?.reading,small=innerWidth<600,d=S.date||"",short=d.replace(/^(\w{3})\w*, (\w{3})\w*/,"$1, $2");put("top",`<button data-a="go:settings" aria-label="Settings"><span class="host">${esc(S.system.host||"")}</span><span class="time">${clock(S.time)}</span></button><a class="date" style="display:flex;align-items:center;text-decoration:none" href="${old("#calendar")}" target="_blank" rel="noopener" aria-label="Calendar, in the regular version">${esc(small?short:d)}</a><button class="wx" data-a="go:weather">${w?deg(w.temp)+" "+esc(small?title(w.sky).split(" ").pop():title(w.sky)):"Weather"}</button><button class="gear" data-a="nav:settings" aria-label="Settings">${ic("settings")}</button>`)}
// Puts new words on the page only where something changed, and never under a finger.
const shown={};let held=false,stale=false;
function put(id,html){if(shown[id]===html)return false;shown[id]=html;$(id).innerHTML=html;return true}
function draw(){if(held){stale=true;return}stale=false;const w=innerWidth,h=innerHeight,tall=w<700&&h>w||h>w*1.1,short=!tall&&h<430;for(const[k,on]of Object.entries({tall,short,low:tall&&h<720,wide:!tall}))root.classList.toggle(k,on);root.style.fontSize=16*(tall?Math.max(1,Math.min(1.5,w/540)):short?.95:Math.max(1,Math.min(1.7,Math.min(w/800,h/480))))+"px";
 paint();const[k,x]=st.page.split("/"),on=S&&!S.away?order():[],main={pi:"pis",weather:"",notes:"home"}[k]??k;
 put("nav",["home",...on,"settings"].map(n=>`<button class="${n==main?"on":""} ${n=="settings"?"set":""}" data-a="nav:${n}" aria-label="${esc(nameOf(n))}" ${n==main?'aria-current="page"':""}>${ic(n)}${WORDS[n]}</button>`).join(""));
 if(!S){put("view",offline?empty("Not Answering","The beta on this Pi can't be reached. It tries again by itself."):"");return}
 if(S.away){put("nav","");put("top",`<span class="time">Command Center Beta</span>`);$("view").className="scrolls";put("view",empty("The Regular Version Is Not Answering",esc(S.away)+" This page comes back by itself.",regular()));return}
 top_();$("view").className=["home","cameras"].includes(k)?"":"scrolls";$("view").dataset.page=k;
 if(k=="cameras"&&x&&S.arlo?.signed&&S.arlo.cameras.some(c=>c.id==x)){if(st.live?.id!=x)goLive(x)}else if(st.live)stopLive();
 // A playing video stops when its page is drawn again, so then only the words around it change.
 const html=(offline?`<div class="alert" role="alert"><b>Not Answering</b><p>These are the last readings. It tries again by itself.</p></div>`:"")+PAGE[k](x);if(st.live?.shown&&$("film")){shown.view=""}else if(put("view",html)&&st.live)$("film")?.append(st.live.video);filming()}
function filming(){const v=st.live,t=$("told");if(!v||!t)return;const c=S.arlo.cameras.find(c=>c.id==v.id);if(!c)return;const[say,bad]=told(c);t.textContent=(v.say||say||"")+(c.battery!=null?" · Battery "+c.battery+"%":"");t.className=v.bad||bad&&!v.on?"bad":"dim";const b=(id,on)=>{if($(id))$(id).hidden=!on};b("loud",v.on&&v.shown);b("again",!v.on);b("pic",!v.on);if($("pic"))$("pic").disabled=c.taking;$("loud").textContent=v.quiet?"No Sound":v.video.muted?"Sound On":"Sound Off";$("loud").disabled=!!v.quiet}
// Live video. It ends by itself after five minutes, because it drains the camera's battery.
let player=null;const getPlayer=()=>player??=new Promise((yes,no)=>{const s=document.createElement("script");s.src="/dash.min.js";s.onload=()=>yes(window.dashjs);s.onerror=()=>{player=null;s.remove();no(Error("the video player is missing. Update the regular Command Center to get it"))};document.head.append(s)});
function stopLive(){const v=st.live;if(!v)return;st.live=null;v.end();shown.view=""}
function goLive(id){if(st.live)stopLive();const c=S.arlo.cameras.find(c=>c.id==id),video=document.createElement("video"),v=st.live={id,video,on:false,shown:false,say:""};Object.assign(video,{muted:true,playsInline:true,disableRemotePlayback:true});video.style.opacity=0;
 v.end=()=>{v.on=v.shown=false;clearTimeout(v.timer);video.remove();try{v.dash?.reset()}catch{}v.dash=null};if(!S.arlo.live||c.off||c.online===false||document.hidden)return;
 const stop=(say,bad)=>{if(st.live!=v||!v.on)return;v.end();Object.assign(v,{say,bad});shown.view="";draw()},fail=why=>stop("No live video: "+why,true);v.on=true;v.say="Starting live video";
 video.addEventListener("playing",()=>{if(!v.on||v.shown)return;v.shown=true;v.say="Live";video.style.opacity=1;try{v.quiet=!v.dash.getTracksFor("audio").length}catch{}clearTimeout(v.timer);v.timer=setTimeout(()=>stop("Live video paused to save the battery"),3e5);filming()});
 video.addEventListener("pause",()=>{if(v.on&&!video.muted){video.muted=true;video.play().catch(()=>{});filming()}});
 (async()=>{try{v.timer=setTimeout(()=>fail("the camera may be busy or out of reach"),6e4);const dash=await getPlayer();if(!v.on)return;const r=await fetch("/arlo-live",{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify({id})});if(!r.ok)throw Error((await r.json()).error.replace(/\.$/,""));if(!v.on)return;
  const d=v.dash=dash.MediaPlayer().create();d.updateSettings({debug:{logLevel:0},streaming:{utcSynchronization:{enabled:false},timeShiftBuffer:{calcFromSegmentTimeline:true},manifestRequestTimeout:40000,buffer:{bufferTimeAtTopQuality:8,bufferToKeep:4}}});
  d.on("error",e=>{const x=e.error||{},code=x.code??"";fail([32,33,34].includes(code)||/codec|supported/i.test(x.message||"")?"this browser can't play the camera's video format (code "+code+")":"the video stopped (code "+code+")")});d.initialize(video,"/live/"+id+"/start.mpd",true)}catch(e){fail(e instanceof TypeError?"the beta is not answering":e.message)}})()}
// Talking to this Pi
let toasted=0;function toast(t){$("toast").textContent=t;$("toast").hidden=false;clearTimeout(toasted);toasted=setTimeout(()=>$("toast").hidden=true,7000)}
let turn=0;async function call(path,body){const mine=++turn;try{const r=await fetch("/"+path,body?{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify(body)}:{}),j=await r.json();if(!r.ok)throw Error(j.error||"That did not work.");if(S?.version&&j.version!=S.version&&!body){location.reload();return true}offline=false;if(mine==turn||body)S=j;draw();return true}
 catch(e){if(body)toast(e instanceof TypeError||e instanceof SyntaxError?"The beta is not answering.":e.message);else{offline=true;draw()}return false}}
const go=p=>{if(p!=st.page)st.trail.push(st.page);open(p)},open=p=>{st.page=p;st.sure="";shown.view="";draw();$("view").scrollTop=0};
const ACT={go,nav(p){st.trail=[];open(p)},back(){open(st.trail.pop()||"home")},later(w){st.later+="|"+w;draw()},lead(k){keep("lead",st.lead=k);draw()},theme(k){keep("theme",st.theme=k);draw()},
 goal(a){const[what,d]=a.split(":"),v=heatOf(what);if(v==null)return;if(st.want&&st.want.what!=what)sendGoal();clearTimeout(st.want?.timer);st.want={what,value:v+ +d*(unit()=="F"?1:.5),timer:setTimeout(sendGoal,900)};draw()},
 heat(a){const[what,value]=a.split(":");call("thermostat",{what,value:value||undefined})},dismiss:ref=>call("thermostat-dismiss",{ref}),set(a){const[pi,id,value]=a.split(":");call("set",{pi:+pi,id:+id||id,value:+value})},
 sure(k){const[path,pi]=k.split(":");if(st.sure==k){st.sure="";draw();call(path,pi===""?{}:{pi:+pi});return}st.sure=k;draw();setTimeout(()=>{if(st.sure==k){st.sure="";draw()}},5000)},
 live:goAgain,picture(id){if(st.live){st.live.say="";st.live.bad=false}call("arlo-picture",{id})},loud(){const v=st.live;if(!v)return;v.video.muted=!v.video.muted;filming()}};
function goAgain(id){goLive(id);shown.view="";draw()}
async function sendGoal(){const w=st.want;if(!w)return;clearTimeout(w.timer);if(w.sent)return;w.sent=true;await call("thermostat",{what:w.what,value:unit()=="F"?(w.value-32)*5/9:w.value});if(st.want===w){st.want=null;draw()}}
addEventListener("click",e=>{const b=e.target.closest("[data-a]");if(!b||b.disabled)return;const i=b.dataset.a.indexOf(":"),a=i<0?b.dataset.a:b.dataset.a.slice(0,i);ACT[a]?.(i<0?"":b.dataset.a.slice(i+1))});
addEventListener("keydown",e=>{if((e.key=="Enter"||e.key==" ")&&e.target.matches("div[data-a]")){e.preventDefault();e.target.click()}});
const free=()=>{held=false;if(stale)setTimeout(draw,60)};addEventListener("pointerdown",()=>{held=true;clearTimeout(st.hold);st.hold=setTimeout(free,1500)});for(const k of["pointerup","pointercancel"])addEventListener(k,()=>setTimeout(free,0));
let size="";addEventListener("resize",()=>{if(size!=(size=innerWidth+"x"+innerHeight)){held=false;draw()}});
document.addEventListener("visibilitychange",()=>{if(document.hidden)stopLive();else call("state")});
draw();(async()=>{while(true){if(!document.hidden)await call("state");await new Promise(f=>setTimeout(f,2500))}})();
</script></body></html>
"""

def main(): serve(PAGE, state, {**{name: pass_on(name) for name in PASSED}, "update-beta": start_app_update})

if __name__ == "__main__": main()
PYTHON
remember_version

cat <<DONE

The beta is running, next to your regular Command center.

  Beta        https://$(hostname).local:8082
  Or          https://$(hostname -I | awk '{print $1}'):8082
  Regular     https://$(hostname).local:${port:-8081}
  Name        pi
  Password    the same as for your regular Command center

The browser warns about the certificate once more, because the beta has its own. In
Safari, tap Show Details, then visit this website.

To remove the beta, choose it in the pi-library menu. The regular version stays as it is.
DONE
# End of command-center-beta
