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
token=$(sed -n 's/^SCREEN_TOKEN=//p' "$center")  # so that it also opens on this Pi's own screen
(umask 077; printf 'PASSWORD=%s\nPORT=8082\nCENTER_PASSWORD=%s\nCENTER_PORT=%s\nSCREEN_TOKEN=%s\n' "$password" "$password" "${port:-8081}" "$token" > "/etc/pi-library/$id.env")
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
VERSION = "1.4"  # goes up with every release of this project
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
import http.client, urllib.parse
# Apart from the speed test, the beta reads nothing by itself. It asks the regular Command center on this Pi, as any signed-in
# visitor could, so there is one set of sign-ins, one history, and one place that talks to your devices.
CENTER = int(os.environ.get("CENTER_PORT", "8081"))
# What this page may ask for. All of it also works for a signed-in phone on the regular version.
# What is only for the Pi's own screen, such as sign-ins and Wi-Fi, is not here. The beta knows that screen's
# pass, so that it opens there without a password. It never hands it on, so the regular version would refuse.
PASSED = ("thermostat", "thermostat-dismiss", "arlo-picture", "arlo-live", "set", "update", "reboot", "update-app", "update-center", "update-all")
FILES = re.compile(r"/dash\.min\.js|/camera/[0-9a-f]{12}|/live/[0-9a-f]{12}/[!-~]{1,2000}|/history(?:/[0-9]{9,10}/[0-9]{9,10}/[0-9]{2,3}/[A-Za-z0-9_.,-]{1,4000})?")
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
    beta = {"version": VERSION, "app": app_status(), "port": CENTER, "speed": {"agreed": speeds["agreed"], "list": speeds["list"][:5], "stage": testing["stage"], "bps": testing["bps"], "error": testing["error"]}}
    try: return {**center_state(), "beta": beta}
    except Away as error: return {"system": system(), "time": time.strftime("%H:%M"), "away": str(error), "beta": beta}

# The internet speed test. It moves data to and from Cloudflare, only after you agreed to what the page
# explains, and only when someone taps the button. The results stay on this Pi.
SPEED_URL = os.environ.get("SPEED_URL", "https://speed.cloudflare.com")
SPEED_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "speed.json")
MOST = {"down": 200000000, "up": 60000000}  # bytes in one test
speeds = {"agreed": False, "list": []}
testing = {"stage": None, "bps": None, "error": None, "ended": -1e9}
speed_lock = threading.Lock()

class Enough(Exception): """This part of the test is over."""

def speed_link():
    where = urllib.parse.urlsplit(SPEED_URL)
    kind = http.client.HTTPSConnection if where.scheme == "https" else http.client.HTTPConnection
    return kind(where.hostname, where.port, timeout=10)

def speed_answer(link):
    answer = link.getresponse()
    if answer.status in (401, 403, 429): raise Bad("Cloudflare refused the test for now. Try again later.")
    if answer.status != 200: raise Bad(f"Cloudflare answered with an error ({answer.status}).")
    return answer

def response_time():
    """The middle of several short requests on one connection, in ms."""
    link, times = speed_link(), []
    try:
        for _ in range(9):
            start = time.monotonic()
            link.request("GET", "/__down?bytes=0")
            answer = speed_answer(link)
            took = (time.monotonic() - start) * 1000
            answer.read()
            busy = re.search(r"cfReqDur;dur=([0-9.]+)", answer.getheader("Server-Timing", ""))  # Cloudflare's own time
            times.append(max(0, took - (float(busy[1]) if busy else 0)))
    finally: link.close()
    return round(sorted(times[1:])[4])  # the first one also opened the connection

def transfer(way, seconds=8, skip=2):
    """(bits a second, bytes) over four connections at once. The first seconds don't count, while it speeds up."""
    moved, problems, count, over = [0], [], threading.Lock(), threading.Event()
    def add(n):
        with count: moved[0] += n
        if moved[0] >= MOST[way]: over.set()
        if over.is_set(): raise Enough
    block = os.urandom(65536)
    def body(size):
        for at in range(0, size, len(block)):
            part = block[:size - at]
            yield part
            add(len(part))
    def work():
        link = speed_link()
        try:
            while not over.is_set():
                if way == "down":
                    link.request("GET", "/__down?bytes=25000000")
                    answer = speed_answer(link)
                    while data := answer.read1(65536): add(len(data))
                else:
                    link.request("POST", "/__up?bytes=10000000", body(10000000), {"Content-Type": "application/octet-stream", "Content-Length": "10000000"})
                    speed_answer(link).read()
        except Enough: pass
        except (Bad, OSError, http.client.HTTPException) as error: problems.append(error)
        finally: link.close()
    workers = [threading.Thread(target=work, daemon=True) for _ in range(4)]
    start = time.monotonic()
    for worker in workers: worker.start()
    first = None
    while time.monotonic() - start < seconds and not over.is_set() and any(w.is_alive() for w in workers):
        over.wait(.25)
        now = time.monotonic()
        if first is None and now - start >= skip: first = (now, moved[0])
        if first and now > first[0]: testing["bps"] = round((moved[0] - first[1]) * 8 / (now - first[0]))
    end, total = time.monotonic(), moved[0]
    over.set()
    for worker in workers: worker.join(12)
    if problems and (len(problems) == 4 or not total):
        raise problems[0] if isinstance(problems[0], Bad) else Bad("The connection to Cloudflare broke off. Check the internet, then try again.")
    since, before = first if first and end - first[0] > .5 else (start, 0)
    return round((total - before) * 8 / max(.001, end - since)), total

def speed_test():
    try:
        ms = response_time()
        testing["stage"] = "down"; down, used = transfer("down")
        testing.update(stage="up", bps=None); up, sent = transfer("up")
        speeds["list"] = [{"at": round(time.time()), "down": down, "up": up, "ms": ms, "used": used + sent}] + speeds["list"][:19]
        save(SPEED_SAVE, speeds)
    except Bad as error: testing["error"] = str(error)
    except (OSError, http.client.HTTPException): testing["error"] = "Cloudflare can't be reached. Check the internet, then try again."
    except Exception as error: testing["error"] = "The test stopped early."; print("Speed test:", repr(error), flush=True)
    finally: testing.update(stage=None, bps=None, ended=time.monotonic())

def start_speed_test(q):
    with speed_lock:
        if not speeds["agreed"]:
            if q.get("agreed") is not True: raise Bad("Read what the speed test does first.")
            speeds["agreed"] = True
            save(SPEED_SAVE, speeds)
        if testing["stage"]: raise Bad("A speed test is already running.")
        if time.monotonic() - testing["ended"] < 15: raise Bad("Wait a few seconds before the next test.")
        testing.update(stage="ms", bps=None, error=None)
    threading.Thread(target=speed_test, daemon=True).start()

class Passing(Handler):
    """The page's usual server, with history, camera pictures and live video passed on, behind the same sign-in."""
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

/* Beta 2: color, light and charts */
body{background:var(--g)}#paper,#front{position:fixed;inset:0;pointer-events:none}#paper{z-index:-3;background:var(--paper)}#sky{position:fixed;left:0;top:0;z-index:-2;pointer-events:none}#front{z-index:-1}
nav{background:color-mix(in srgb,var(--t) 70%,transparent)}nav button{--h:var(--h0);position:relative;color:var(--d)}nav svg{color:var(--h);position:relative}nav .on{background:none;color:var(--i)}nav .on::before{content:"";position:absolute;inset:.22rem .4rem;border-radius:1rem;background:color-mix(in srgb,var(--h) 32%,transparent);box-shadow:inset 0 0 0 1.5px color-mix(in srgb,var(--h) 60%,transparent)}nav button{white-space:nowrap}nav .on>*{position:relative}
.h-power{--h:var(--h-power)}.h-climate{--h:var(--h-climate)}.h-climate.cools{--h:var(--h-network)}.h-network{--h:var(--h-network)}.h-pis{--h:var(--h-pis)}.h-cameras{--h:var(--h-cameras)}.h-weather{--h:var(--h-weather)}.h-settings,.h-home,.h-notes{--h:var(--h0)}
#view{--link:var(--h)}
.card,.box,.sank .col button,.sank .col>div,.batt,.node{background:linear-gradient(155deg,color-mix(in srgb,var(--h) 30%,var(--t)),color-mix(in srgb,var(--h) 7%,var(--t)) 70%);box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--h) 28%,transparent)}
.box,.node{background:linear-gradient(155deg,color-mix(in srgb,var(--h) 17%,var(--t)),color-mix(in srgb,var(--h) 4%,var(--t)) 60%);box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--h) 18%,transparent)}
.card.cam{background:var(--t);box-shadow:none}
.card .name{display:flex;align-items:center;gap:.45rem;color:var(--i);opacity:.95;white-space:nowrap}.card .name .ic{width:1.5rem;height:1.5rem;padding:.24rem;border-radius:.5rem;background:var(--h);color:#fff;flex:none;stroke-width:2.2}
.card>.trend{position:absolute;left:0;right:0;bottom:0;width:100%;height:52%;--c:var(--h)}.card>.trend .l{stroke-width:2.5;opacity:.85}.card>.trend .a{opacity:.28}.card.lead>.trend{height:38%}.card:not(.lead)>.trend{left:46%;right:auto;top:2.7rem;bottom:auto;width:calc(54% - .9rem);height:30%}.tall .card:not(.lead)>.trend{top:3rem}.card.still>.trend{opacity:.55}
.trend{display:block;width:100%;height:100%;overflow:visible;stroke:none}.trend path{vector-effect:non-scaling-stroke}.trend .l,.plot .l{fill:none;stroke:var(--c,var(--link));stroke-width:2;stroke-linejoin:round;stroke-linecap:round}.trend .a,.plot .a{fill:var(--c,var(--link));opacity:.18;stroke:none}
.spk{display:block;height:1.5rem;margin-top:.2rem;--c:var(--k,var(--h))}.met .spk{height:auto;flex:1;min-height:1.4rem;max-height:4.5rem;margin:.35rem 0 0}
.ring{position:relative;aspect-ratio:1;display:grid;place-items:center;text-align:center;margin-inline:auto}.ring svg{position:absolute;inset:0;width:100%;height:100%;fill:none;stroke-width:9;stroke-linecap:round}.ring .tr{stroke:color-mix(in srgb,var(--k) 22%,transparent)}.ring>div{position:relative}.ring b{display:block;letter-spacing:-.04em;line-height:1}
.card .big{text-shadow:0 1px 10px #0003}
.lead .ring{height:min(54%,13.5rem);margin-block:auto}.lead .ring b{font-size:3.3rem}.lead .ring span{font-size:.95rem;font-weight:600}.tall .lead .ring{position:absolute;right:1rem;top:0;bottom:0;width:39%;height:auto;margin:auto 0}.tall .lead .ring b{font-size:2.4rem}.tall .lead .ring span{display:none}.tall .lead.pow .foot{width:50%}.tall .lead.pow .left2{display:block}.left2{display:none;font-size:1.25rem;font-weight:700;margin-top:.5rem}
.hasalert .lead .ring{height:min(46%,7rem)}.hasalert .lead .ring b{font-size:1.8rem}.hasalert .lead .ring span{display:none}.tall .hasalert .lead .ring{width:auto;height:4.6rem}.tall .hasalert .left2{margin-top:.1rem}.tall .hasalert .lead.pow .foot{display:block;width:60%}
.dot::before{content:"";display:inline-block;width:.6rem;height:.6rem;border-radius:50%;background:var(--k);margin-right:.45rem}
.rings{display:grid;grid-auto-flow:column;grid-auto-columns:minmax(0,1fr);gap:.5rem;margin:auto 0;text-align:center}.rings .ring{width:min(100%,4.3rem)}.rings .ring b{font-size:1.15rem}.rings .dot::before{width:.5rem;height:.5rem;margin-right:.3rem}.rings span{font-size:.84rem;font-weight:600;white-space:nowrap}.rings p{margin-top:.3rem}
.lead .rings{grid-auto-flow:row;grid-auto-rows:minmax(0,1fr);gap:.8rem;flex:1;margin:.6rem 0 0}.lead .rings>div{display:flex;align-items:center;gap:1rem;text-align:left}.lead .rings .ring{width:auto;height:min(100%,6rem);margin:0}.lead .rings span{font-size:1.2rem}.tall .lead .rings{grid-auto-flow:column}.tall .lead .rings>div{flex-direction:column;justify-content:center;gap:.3rem}.tall .lead .rings .ring{position:relative;inset:auto;height:auto;width:min(100%,6.2rem);}.tall .lead .rings .ring b{font-size:1.5rem}
.step button,.pm{background:color-mix(in srgb,var(--h) 42%,var(--t));color:var(--i)}.btn{background:color-mix(in srgb,var(--h) 26%,var(--f))}
.seg{background:color-mix(in srgb,var(--i) 9%,transparent)}.seg .on,.btn.full,#charts .seg .btn[aria-pressed=true],#charts .btn[aria-pressed=true]{background:var(--act);color:#fff}.sw.on::before{background:#2fb552}.sw::after,.sw.on::after{background:#fff}
.bar{background:color-mix(in srgb,var(--i) 13%,transparent)}.bar.ok,.bar:not(.warn,.bad){color:#2fd573}.bar i{background:linear-gradient(90deg,color-mix(in srgb,currentColor 55%,transparent),currentColor)}
.head h1{display:flex;align-items:center;gap:.6rem}.head h1 .ic{width:2.1rem;height:2.1rem;padding:.38rem;border-radius:.65rem;background:var(--h);color:#fff;stroke-width:2.1}.short .head h1 .ic{display:none}
[data-a^="chart:"]{cursor:pointer}.more::after{content:"›";margin-left:.35em;opacity:.6}
.sank .col>div{position:relative;overflow:hidden;--h:var(--k)}.sank .spk{height:1.7rem}.tall .sank .spk{height:1.3rem}.sank .batt{background:none;box-shadow:none;overflow:visible}.sank .batt .ring{width:100%}.sank .batt .ring b{font-size:2rem}.tall .sank .batt .ring b{font-size:1.45rem}.sank .batt .ring svg{stroke-width:10}
.dash{fill:none;stroke:#fff;stroke-width:3;stroke-linecap:round;stroke-dasharray:.1 16;vector-effect:non-scaling-stroke;opacity:.85}.moves .dash{animation:run 1.1s linear infinite}@keyframes run{to{stroke-dashoffset:-16.1}}
.arc{position:relative;width:100%;max-width:25rem;margin:0 auto}.arc svg{width:100%;height:auto;overflow:visible}.arc .in{position:absolute;inset:auto 0 0;text-align:center}.arc .in b{font-size:4.6rem;line-height:.9;letter-spacing:-.06em}.dial .ctl{display:flex;align-items:center;justify-content:space-between;gap:.5rem;text-align:center;font-weight:600}.dial .ctl .pm{width:4.2rem;height:3.3rem}.wide .dial{gap:.3rem}
.trio{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:.5rem}.trio>*{border-radius:.7rem;padding:.35rem .6rem;background:color-mix(in srgb,var(--k) 20%,transparent)}.trio b{font-size:1.15rem}
.moves .card.glow::before,.card.glow::before{content:"";position:absolute;inset:0;background:radial-gradient(90% 70% at 100% 100%,color-mix(in srgb,var(--h) 60%,transparent),transparent 75%);opacity:.75}.moves .card.glow::before{animation:breathe 4s ease-in-out infinite}@keyframes breathe{50%{opacity:.25}}
.link::after{background:linear-gradient(90deg,var(--h-network),var(--ok))}.moves .link:not(.cut)::after{background:linear-gradient(90deg,transparent 30%,#fffc 50%,transparent 70%) 0/50% 100%,linear-gradient(90deg,var(--h-network),var(--ok));animation:pass 1.6s linear infinite}@keyframes pass{from{background-position:-100% 0,0 0}to{background-position:200% 0,0 0}}
.moves .ring .ar{transition:stroke-dasharray .6s}
@media(prefers-reduced-motion:reduce){*{animation:none!important;transition:none!important}}
.wxi{width:1.6rem;height:1.6rem;display:inline-block;vertical-align:-.4rem;margin-right:.35rem;stroke-width:2;stroke-linecap:round;fill:none}.hero .wxi{width:6.5rem;height:6.5rem;margin:0}.hero{display:flex;align-items:center;justify-content:space-between}
.day{display:grid;grid-template-columns:5.6rem 1.9rem minmax(0,1fr);gap:.6rem;align-items:center}.day .lohi{display:grid;grid-template-columns:2.2rem minmax(0,1fr) 2.2rem;gap:.5rem;align-items:center;font-weight:600}.day .tr{height:.5rem;border-radius:1rem;background:color-mix(in srgb,var(--i) 13%,transparent);position:relative}.day .tr i{position:absolute;inset:0 auto 0 0;border-radius:1rem;background:linear-gradient(90deg,#4aa8ff,#39d0b4 45%,#ffc53d 75%,#ff8a3d);background-size:var(--w) 100%;background-position:var(--x) 0}
.sets{display:grid;grid-template-columns:repeat(auto-fill,minmax(7.4rem,1fr));gap:.4rem}.sets button{display:flex;align-items:center;gap:.5rem;min-height:2.75rem;padding:0 .6rem;border-radius:.7rem;font-weight:600;font-size:.9rem;white-space:nowrap}.sets i{width:1.6rem;height:1.6rem;border-radius:50%;flex:none;box-shadow:inset 0 0 0 2px #fff5}.sets .on{background:var(--act);color:#fff}
.chartpage{height:100%}.wide:not(.short) #view[data-page=chart].scrolls{overflow-y:auto;scrollbar-width:none}
.wide:not(.fits,.short) #charts{zoom:1.25}.sets{grid-template-columns:repeat(auto-fill,minmax(8.6rem,1fr))}
.card .big{text-shadow:none}.card.lead>.trend{top:42%;height:28%;bottom:auto}.tall .card.lead>.trend,.short .card.lead>.trend,.hasalert .card.lead>.trend{display:none}.tall .card:not(.lead) .rings .ring b{font-size:.95rem}.tall .card:not(.lead)>.trend{left:56%;width:calc(44% - .9rem)}
.card .name>span,.rings p{overflow:hidden;text-overflow:ellipsis}.card .name{max-width:100%}.tall .lead.pow .name{max-width:55%}.rings>div{min-width:0}.rings p{white-space:nowrap;max-width:100%}.low .card .name .ic{width:1.25rem;height:1.25rem}.low .card:not(.lead)>.trend{top:2.1rem;height:24%}.short .card .name .ic{width:1.2rem;height:1.2rem}.short .card:not(.lead)>.trend{top:1.9rem}
.low .card:not(.lead) .rings span{font-size:.76rem;letter-spacing:-.01em}

/* Charts, from the regular version */
#charts{--tile:var(--t);--soft:var(--d);--ink:var(--i);--line:color-mix(in srgb,var(--i) 13%,transparent);--fill:color-mix(in srgb,var(--i) 10%,transparent);--off:color-mix(in srgb,var(--i) 28%,transparent);--tap:44px;--on:#fff;font-size:16px}
#charts .tile{background:linear-gradient(155deg,color-mix(in srgb,var(--link) 20%,var(--t)),color-mix(in srgb,var(--link) 5%,var(--t)) 65%);border-radius:16px;display:flex;flex-direction:column;box-shadow:inset 0 0 0 1px color-mix(in srgb,var(--link) 22%,transparent)}#charts .stat{color:var(--d);font-weight:500}#charts .btn{border-radius:11px}#charts .seg .btn{background:none}#charts .where .up{background:none}#charts .seg{background:var(--fill)}#charts .btn:disabled{opacity:.4}
#charts{display:flow-root}.where{display:flex;flex-wrap:wrap;align-items:center;gap:6px 14px;margin:12px 0 10px}.where>div:first-child{display:flex;align-items:center;gap:4px;flex:1 1 auto}.where h2{font-size:22px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.where .up{background:none;color:var(--link,var(--ink));padding-left:2px;white-space:nowrap;flex:none}.where .seg{display:flex}.where .seg .btn{min-height:40px;padding:4px 14px;white-space:nowrap}.where .btn[aria-pressed=true]{background:var(--act);color:var(--on)}.where .stat,.where>.btn{white-space:nowrap}
.fits .where{margin:4px 0 6px;flex-wrap:nowrap}.fits .where h2{font-size:20px}
.strip{display:flex;border-radius:6px;overflow:hidden;background:var(--fill)}.strip i{display:block;height:100%;flex:none;box-shadow:inset 1px 0 0 var(--tile)}
.sums{display:grid;grid-template-columns:repeat(4,1fr);gap:10px;margin:0 0 10px}.sums .tile{min-height:0;padding:10px 14px;gap:1px}.sums .tile b{font-size:24px;letter-spacing:-.02em;white-space:nowrap}.sums .tile span{font-size:15px}.sums.five{grid-template-columns:1.25fr repeat(4,1fr)}.plot .wh{fill:var(--link)}.plot .wh.off{opacity:.4}@media(max-width:600px){.sums,.sums.five{grid-template-columns:1fr 1fr;gap:8px}.sums.five>:first-child{grid-column:span 2}}
.fits .sums{gap:8px;margin-bottom:8px}.fits .sums .tile{flex-direction:row;flex-wrap:wrap;justify-content:flex-start;align-items:baseline;padding:6px 12px;gap:0 8px;min-height:0}.fits .sums .tile b{font-size:20px}.fits .sums .tile .stat{font-size:13px}.fits .sums.five .tile{padding:6px 10px;gap:0 6px}.fits .sums.five .tile b{font-size:18px}
.sheet{gap:8px;padding:12px 14px;justify-content:flex-start;min-height:0;margin-bottom:12px}.read{display:flex;flex-wrap:wrap;align-items:center;gap:4px 16px;min-height:44px;font-size:16px}.read>.btn{margin-left:auto}.read b{white-space:nowrap}.key{display:inline-flex;align-items:center;gap:7px;white-space:nowrap}.key::before{content:"";width:16px;height:3px;border-radius:2px;background:var(--c,var(--link))}.key.block::before{width:12px;height:12px;border-radius:3px}
.plot{position:relative;height:clamp(230px,44vh,430px);touch-action:pan-y;cursor:crosshair;outline-offset:4px}.plot svg{position:absolute;inset:0;width:100%;height:100%;overflow:visible;stroke:none}.plot text{font-size:13px;fill:var(--soft);font-variant-numeric:tabular-nums;letter-spacing:0}.plot .g{stroke:var(--line);stroke-width:1}.plot .lim{stroke:var(--soft);stroke-width:1.5;stroke-dasharray:6 4}.plot .x{stroke:var(--ink);stroke-width:1;opacity:.6}.plot .d{fill:var(--c,var(--link));stroke:var(--tile);stroke-width:2}.plot .a{opacity:.2}
.bars{height:30px}.sheet h3{margin:0;font-size:17px;font-weight:600}
.hours{position:relative;height:300px;cursor:pointer;touch-action:pan-y}.ramp{display:inline-block;width:110px;height:10px;border-radius:5px}
table.days-by{width:100%;border-collapse:collapse;font-size:16px;font-variant-numeric:tabular-nums}.days-by th{font-weight:500;color:var(--soft);text-align:right;padding:4px 6px}.days-by td{white-space:nowrap;text-align:right;padding:9px 6px;border-top:1px solid var(--line)}.days-by :is(th,td):first-child{text-align:left}.days-by tbody tr{cursor:pointer}.days-by button{all:unset;cursor:pointer}.days-by button:focus-visible{outline:3px solid var(--ink)}.span{position:relative;display:block;height:8px;border-radius:4px;background:var(--fill);min-width:60px}.span i{position:absolute;top:0;bottom:0;border-radius:4px;background:var(--link)}
.fits #charts.one{display:flex;flex-direction:column;height:100%}.fits .one .sheet{flex:1;min-height:0;margin:0;padding:6px 12px 8px;gap:4px}.fits .one :is(.plot,.hours){flex:1;height:auto;min-height:0}.fits .one .bars{height:18px;flex:none}.fits .read{min-height:var(--tap);flex-wrap:nowrap;overflow:hidden;white-space:nowrap;font-size:15px}.fits .one .grow{flex:1;overflow:hidden}@media(max-height:400px){.fits .one .sums,.fits .one .bars.strip{display:none}.fits .where h2{font-size:17px}.fits .where .seg .btn{font-size:14px;min-height:38px;padding:2px 8px}.fits .where>.btn{font-size:14px;padding:2px 10px}.fits .where .seg{width:auto}.fits .where{flex-wrap:nowrap;gap:6px}.fits .one .sheet{padding:2px 10px 6px}}
@media(max-width:600px){.fits .where{flex-wrap:wrap}.where .seg{width:100%}.where .seg .btn{flex:1;padding:4px 6px}.days-by .wide{display:none}html:not(.fits) .stepsx.heat{grid-template-columns:42px 1fr 42px;gap:2px}html:not(.fits) .stepsx.heat .btn{padding:0}html:not(.fits) .stepsx.heat .big{font-size:24px}.sheet .days-by{font-size:15px}.ramp{width:64px}.read{gap:4px 10px}}
.where .seg .btn{font-size:15px}.plot .line2{fill:none}#charts h2{font-weight:700;letter-spacing:-.02em}
.pr>span:first-child{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.lead .pr{grid-template-columns:minmax(0,1.15fr) minmax(0,1fr) auto}.lead .rows{gap:.9rem;padding-top:.5rem}.short .lead .rows{gap:.35rem}
.ctrls{display:flex;flex-direction:column;gap:.7rem;justify-content:space-evenly}.ctrls .row{min-height:0!important}.wide .list>.ctrls{flex:1}.ctrls .row>span:first-child{flex:none}
.ctrls .seg{display:grid;grid-auto-flow:column;grid-auto-columns:auto;gap:.25rem;flex:1;max-width:82%}.ctrls .seg button{padding:0 .5rem;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.ctrls .seg.more5{grid-auto-flow:row;grid-template-columns:repeat(3,minmax(0,1fr))}.tall .ctrls .seg{flex:none;width:100%;max-width:none}.tall .ctrls .row{gap:.3rem}
.wide .ctrls .seg{min-width:0}.wide .two:has(.ctrls){grid-template-columns:1fr 1.3fr}.wide .ctrls .stack{flex-direction:column;align-items:stretch;gap:.2rem}.wide .ctrls .stack .seg{max-width:none;flex:none}.ctrls .more5 button{font-size:.95rem;padding:0 .25rem}.ctrls .hold span{flex:1!important}
.tell{display:flex;flex-direction:column;gap:.9rem;justify-content:space-between}.tell>div:not(.acts){display:grid;grid-template-columns:1fr 1fr;gap:1rem}.tell div p{margin-top:.2rem;color:var(--d)}.tall .tell>div:not(.acts){grid-template-columns:1fr}.wide .tell{flex:0 1 auto}
.speeds .fast{justify-content:center}.speeds .fast b{font-size:2.3rem;white-space:nowrap}.tall .speeds .fast b{font-size:2.1rem}.ran{display:grid;grid-template-columns:1.4fr 1fr 1fr .6fr;gap:.6rem;align-items:center;min-height:2.1rem;white-space:nowrap}.ran :last-child{text-align:right}.tall .ran{grid-template-columns:1fr auto;padding:.4rem 0;gap:.1rem .6rem;min-height:0}.tall .ran+.ran{border-top:1px solid color-mix(in srgb,var(--i) 13%,transparent)}
</style></head><body><div id="paper"></div><canvas id="sky" hidden></canvas><canvas id="front" hidden></canvas><div id="app"><nav id="nav" aria-label="Pages"></nav><main><header id="top"></header><div id="view"></div></main></div><div id="toast" role="status" hidden></div>
<script>
const $=i=>document.getElementById(i),root=document.documentElement,keep=(k,v)=>{try{if(v===undefined)return localStorage["beta-"+k];localStorage["beta-"+k]=v}catch{}};
const esc=t=>String(t??"").replace(/[&<>"']/g,c=>"&#"+c.charCodeAt(0)+";");
let S=null,offline=false,T=null;const st={page:"home",trail:[],lead:keep("lead")||"power",theme:keep("theme")||"sky",move:keep("move")=="on",later:"",sure:"",want:null,pics:{},live:null,sound:keep("sound")=="on"};
const I={weather:"M7 18h10a4 4 0 0 0 .6-7.9A6 6 0 0 0 6 11.5 3.4 3.4 0 0 0 7 18z",home:"M4 11 12 4l8 7v9H4z",power:"M13 3 5 14h6l-1 7 8-11h-6z",climate:"M12 3a2 2 0 0 1 2 2v9a4 4 0 1 1-4 0V5a2 2 0 0 1 2-2z",network:"M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM3 12h18M12 3c-5 6-5 12 0 18M12 3c5 6 5 12 0 18",pis:"M7 7h10v10H7zM10 3v4M14 3v4M10 17v4M14 17v4M3 10h4M3 14h4M17 10h4M17 14h4",cameras:"M3 7h12v10H3zM15 11l6-3v8l-6-3",settings:"M4 7h9M17 7h3M4 17h3M11 17h9M15 5v4M9 15v4"},ic=k=>`<svg class="ic" viewBox="0 0 24 24" aria-hidden="true"><path d="${I[k]}"/></svg>`;
// What the regular version calls its tabs, and the page each one is on here.
const FROM={power:"power",thermostat:"climate",network:"network",starlink:"network",pis:"pis",cameras:"cameras"},TAB={power:"power",climate:"thermostat",network:"network",pis:"pis",cameras:"cameras"},WORDS={home:"Home",power:"Power",climate:"Climate",network:"Network",pis:"Pis",cameras:"Cameras",settings:"Settings"};
const shows=t=>t=="pis"||S.settings[t]!==false,order=()=>[...new Set(S.tabs.filter(shows).map(t=>FROM[t]).filter(Boolean))],nameOf=k=>S?.names?.[TAB[k]]||WORDS[k];
// On the Pi's own screen there are no tabs, so the regular version opens in place of this one.
const kiosk=location.hostname=="localhost",newTab=kiosk?"":`target="_blank" rel="noopener"`,old=(hash="")=>`http${kiosk?"":"s"}://${location.hostname}:${S?.beta?.port||8081}/${hash}`,regular=(hash,words="Open The Regular Version")=>`<a class="btn" href="${old(hash)}" ${newTab}>${words}</a>`;
// Colors. Sky follows the sun where you are, when the weather is set up.
const hex=c=>[1,3,5].map(i=>parseInt(c.slice(i,i+2),16)),mix=(a,b,f)=>"#"+hex(a).map((v,i)=>Math.round(v+(hex(b)[i]-v)*f).toString(16).padStart(2,"0")).join("");
const hour=t=>{const m=/^(\d\d?):(\d\d)/.exec(t||"");return m?+m[1]+m[2]/60:null};
function sky(h){const d=S?.weather?.reading,up=Math.min(hour(d?.sunrise)??7.2,10),down=Math.max(hour(d?.sunset)??17.5,14),n="#17182f",all=[[0,n],[up-1.2,n],[up,"#704255"],[up+1.7,"#1b5c86"],[down-1.8,"#17587f"],[down-.1,"#8a4534"],[down+1.3,"#3f2a52"],[Math.min(23.9,down+3.2),n],[24.1,n]],i=all.findIndex(s=>s[0]>h),[a,x]=all[i-1],[b,y]=all[i];return mix(x,y,(h-a)/(b-a))}
const LOOKS={"red": {"bg": "#14060a", "tile": "#2b131b", "ink": "#fff3f5", "soft": "#dcaeb9", "act": "#d1254e", "p1": "#a3153c", "p2": "#5b1450", "p3": "#7a2412", "link": "#ff8fa6"}, "blue": {"bg": "#050c18", "tile": "#11213a", "ink": "#f0f6ff", "soft": "#a6bcda", "act": "#2067d8", "p1": "#1a55b8", "p2": "#2b2f93", "p3": "#0b6a8c", "link": "#7db4ff"}, "green": {"bg": "#05100a", "tile": "#11271b", "ink": "#effaf3", "soft": "#a3c8b2", "act": "#167a49", "p1": "#12693f", "p2": "#0e5a5e", "p3": "#4a6a14", "link": "#74dba2"}, "purple": {"bg": "#0d0718", "tile": "#22163a", "ink": "#f7f2ff", "soft": "#c0aedd", "act": "#7a45d8", "p1": "#5a2bb0", "p2": "#92227f", "p3": "#233a9c", "link": "#bf9bff"}, "orange": {"bg": "#130a03", "tile": "#2d1b0d", "ink": "#fff6ee", "soft": "#dab99c", "act": "#b5500c", "p1": "#a34a0a", "p2": "#8a2130", "p3": "#7a6208", "link": "#ffb070"}, "gray": {"bg": "#0c0d0f", "tile": "#1f2226", "ink": "#f4f6f8", "soft": "#afb6be", "act": "#566473", "p1": "#46525f", "p2": "#2c3440", "p3": "#3d4247", "link": "#b9c9da"}, "midnight": {"bg": "#000", "tile": "#1c1c1e", "ink": "#fff", "soft": "#a5a5ad", "act": "#0a6fe0", "p1": "transparent", "p2": "transparent", "p3": "transparent"}, "daylight": {"bg": "#f2f2f7", "tile": "#fff", "ink": "#16161a", "soft": "#5f5f68", "act": "#0a66d6", "p1": "transparent", "p2": "transparent", "p3": "transparent"}, "matrix": {"bg": "#000500", "tile": "#04160a", "ink": "#dcffe6", "soft": "#8cc79d", "act": "#0c7a37", "p1": "#04351a", "p2": "#022a12", "p3": "#064a22", "link": "#5df08e"}, "space": {"bg": "#04061a", "tile": "#131838", "ink": "#f2f4ff", "soft": "#b0b8e0", "act": "#5b4be0", "p1": "#2a1c78", "p2": "#6a1f6e", "p3": "#0c3f73", "link": "#a9a0ff"}, "aurora": {"bg": "#030b14", "tile": "#0e222b", "ink": "#effcf7", "soft": "#a6cbc4", "act": "#6c42cc", "p1": "#0b4a4f", "p2": "#33246e", "p3": "#083a35", "link": "#7ee8c4"}, "ocean": {"bg": "#02131c", "tile": "#0a2936", "ink": "#ecfbff", "soft": "#9fcad8", "act": "#0a7489", "p1": "#0b6a84", "p2": "#0a4a7a", "p3": "#04303c", "link": "#6fd9ee"}, "campfire": {"bg": "#0f0703", "tile": "#29170d", "ink": "#fff4e8", "soft": "#d8b496", "act": "#b3420b", "p1": "#3d1b3a", "p2": "#4a1a22", "p3": "#b0440c", "link": "#ffb27a"}},NAMED=[["midnight","Midnight"],["daylight","Daylight"],["red","Red"],["blue","Blue"],["green","Green"],["purple","Purple"],["orange","Orange"],["gray","Gray"],["matrix","Matrix"],["space","Starry Night"],["aurora","Northern Lights"],["ocean","Ocean"],["campfire","Campfire"]];
const HUES={power:"#22b85f",climate:"#ff8a1f",network:"#2f8fff",pis:"#ff4f7b",cameras:"#9a7bff",weather:"#1fb6e8",0:"#8e93a3"};
// Sky is the beta's own: it follows the sun where you are, when the weather is set up.
const SKY=[["#0a0c26","#2c2466"],["#2a2158","#d9694f"],["#0b3f78","#2793cf"],["#0c477f","#3a9ad0"],["#2b1d5a","#e0603f"],["#17123f","#5a2f78"]];
function heaven(h){const d=S?.weather?.reading,up=Math.min(hour(d?.sunrise)??7.2,10),down=Math.max(hour(d?.sunset)??17.5,14),all=[[0,0],[up-1.2,0],[up,1],[up+1.7,2],[down-1.8,3],[down-.1,4],[down+1.3,5],[Math.min(23.9,down+3.2),0],[24.1,0]],i=all.findIndex(s=>s[0]>h),[a,x]=all[i-1],[b,y]=all[i],f=(h-a)/(b-a);return[0,1].map(n=>mix(SKY[x][n],SKY[y][n],f))}
const nowHour=()=>{const n=new Date;return hour(S?.time)??n.getHours()+n.getMinutes()/60},swatch=k=>{if(k=="sky"){const[a,b]=heaven(nowHour());return`linear-gradient(${a},${b})`}const t=LOOKS[k];return k=="midnight"?"#000":k=="daylight"?"#f2f2f7":`linear-gradient(135deg,${t.link},${t.p1} 50%,${t.bg})`};
const SKIES={
 matrix(c,w,h,rich){const size=18,rows=Math.ceil(h/size),signs="0123456789ABCDEFGHJKLNPRSTUVXYZ:=*+<>",drops=Array.from({length:Math.ceil(w/size)},()=>({row:-Math.floor(Math.random()*rows*1.5),tail:6+Math.floor(Math.random()*12),slow:1+Math.floor(Math.random()*3)}));let turn=0;
  c.font=`bold ${size-3}px monospace`;c.textAlign="center";
  const put=(x,y,color)=>{c.clearRect(x*size,y*size,size,size);if(color){c.save();c.translate((x+.5)*size,(y+.8)*size);c.scale(-1,1);c.fillStyle=color;c.fillText(signs[Math.floor(Math.random()*signs.length)],0,0);c.restore()}};
  const step=()=>{turn++;drops.forEach((d,x)=>{if(turn%d.slow)return;if(d.row>=0)put(x,d.row,rich?"#3fae66":"#1d7a3a");put(x,d.row-1,rich?"#1d7a3a":"#0f4a22");if(rich){put(x,d.row-3,"#125229");put(x,d.row-Math.ceil(d.tail*.6),"#0a3318")}put(x,d.row-d.tail,"");if(++d.row-d.tail>rows){d.row=-Math.floor(Math.random()*rows/2);d.tail=6+Math.floor(Math.random()*12)}})};
  for(let i=0;i<120;i++)step();return[step,rich?110:150]},
 space(c,w,h,rich){const any=Math.random,glow=(x,y,size,color)=>{const g=c.createRadialGradient(x,y,0,x,y,size);g.addColorStop(0,color);g.addColorStop(1,"transparent");c.fillStyle=g;c.fillRect(0,0,w,h)};
  glow(w*.2,h*.85,w*.45,"#3b1d6e88");for(let i=0;i<9;i++){const t=.08+i*.105;glow(t*w,h*(1-t)+(any()-.5)*h*.12,w*(.09+any()*.1),["#7a4fc033","#3f6fd02e","#c0609a24"][i%3])}glow(w*.55,h*.55,w*.35,"#5a2a7a55");glow(w*.85,h*.2,w*.4,"#12406e88");
  const star=(x,y,size,light)=>{c.fillStyle=`rgba(${any()<.25?"255,225,190":"215,228,255"},${light})`;c.beginPath();c.arc(x,y,size,0,7);c.fill()};
  // The galaxy is a band of faint stars from the lower left to the upper right.
  for(let i=0;i<w*h/500;i++){const t=any(),off=(any()+any()+any()-1.5)*h*.35;star(t*w,h*(1-t)+off,.6,.15+any()*.35)}for(let i=0;i<w*h/3500;i++)star(any()*w,any()*h,.5+any()*.8,.4+any()*.5);
  const bright=Array.from({length:14},()=>{const x=Math.round(any()*w),y=Math.round(any()*h);return{x,y,under:c.getImageData((x-5)*c.dots,(y-5)*c.dots,10*c.dots,10*c.dots)}}),shine=(b,light)=>{c.putImageData(b.under,(b.x-5)*c.dots,(b.y-5)*c.dots);star(b.x,b.y,1.7,light)};
  for(const b of bright)shine(b,.9);let turn=0;const twinkle=()=>{const b=bright[turn++%bright.length];shine(b,.35+any()*.65)};if(!rich)return[twinkle,400];
  // With extra detail, a shooting star now and then. What was under it goes back right after.
  const still=document.createElement("canvas");still.width=c.canvas.width;still.height=c.canvas.height;still.getContext("2d").drawImage(c.canvas,0,0);let n=0,fly=null;
  const back=()=>{if(!fly?.box)return;const[x,y,a,b]=fly.box.map(v=>Math.round(v*c.dots));c.save();c.setTransform(1,0,0,1,0,0);c.clearRect(x,y,a,b);c.drawImage(still,x,y,a,b,x,y,a,b);c.restore()};
  return[()=>{n++;if(n%6==0&&!fly)twinkle();if(!fly&&n%110==30)fly={x:w*(.15+any()*.6),y:h*any()*.35,life:0};if(!fly)return;back();if(++fly.life>14){fly=null;return}const x=fly.x+fly.life*w*.022,y=fly.y+fly.life*w*.011,l=w*.09,g=c.createLinearGradient(x-l,y-l/2,x,y);g.addColorStop(0,"#dfe6ff00");g.addColorStop(1,`rgba(235,240,255,${Math.sin(fly.life/14*3.1)*.9})`);c.strokeStyle=g;c.lineWidth=1.8;c.beginPath();c.moveTo(x-l,y-l/2);c.lineTo(x,y);c.stroke();fly.box=[Math.max(0,x-l-4),Math.max(0,y-l/2-4),l+8,l/2+8]},70]},
 // Two curtains of light, drawn small and stretched, over stars that stay put.
 aurora(c,w,h,rich){const any=Math.random,sheet=(a,b)=>{const s=document.createElement("canvas");s.width=a;s.height=b;return s},stars=sheet(w,h),s=stars.getContext("2d");for(let i=0;i<w*h/2600;i++){s.fillStyle=`rgba(220,235,255,${.25+any()*.6})`;const d=any()<.15?2:1;s.fillRect(any()*w,any()*h,d,d)}
  const fine=rich?4:8,n=Math.ceil(w/fine),m=Math.ceil(h/fine),low=sheet(n,m),l=low.getContext("2d"),ray=colors=>{const r=sheet(1,64),x=r.getContext("2d"),g=x.createLinearGradient(0,0,0,64);colors.forEach((k,i)=>g.addColorStop(i/(colors.length-1),k));x.fillStyle=g;x.fillRect(0,0,1,64);return r};
  const green=ray(["#2c7a8a00","#23705c55","#2a8a5c88","#2a8a5c00"]),violet=ray(["#6a35a800","#6a35a877","#33509a50","#33509a00"]),rose=ray(["#a03a7a00","#a03a7a55","#6a35a833","#6a35a800"]);let t=any()*50;
  const curtain=(r,y,tall,k,speed)=>{for(let x=0;x<n;x++){const a=x/n*k;l.globalAlpha=.45+.3*Math.sin(a*2.7+t*speed)+.2*Math.sin(a*9-t*speed*1.7);l.drawImage(r,0,0,1,64,x,m*(y+.09*Math.sin(a+t*speed*.6)+.04*Math.sin(a*2.3-t*speed)),1,m*tall)}};
  const step=()=>{t+=rich?.045:.12;l.clearRect(0,0,n,m);if(rich)curtain(rose,-.06,.6,3.2,.35);curtain(violet,.02,.7,5,.5);curtain(green,.14,.62,7,.7);c.clearRect(0,0,w,h);c.drawImage(stars,0,0);c.drawImage(low,0,0,w,h)};step();return[step,rich?150:400]},
 ocean(c,w,h,rich){const any=Math.random,size=Math.min(w,h),school=rich?Array.from({length:11},(_,i)=>({x:-any()*w*.4-i*9,y:h*(.3+any()*.3),s:size*(.016+any()*.012),at:any()*7})):[],fresh=y=>({x:any()*w,y,r:2+any()*any()*9,at:any()*7}),all=Array.from({length:Math.min(40,Math.round(w/28))},()=>fresh(any()*h));
  const swim=()=>{for(const f of school)if(f.px!=null)c.clearRect(f.px-f.s*2.6,f.py-f.s*1.4,f.s*4.8,f.s*2.8);for(const f of school){f.x+=w*.0035+f.s*.03;f.at+=.35;if(f.x>w*1.1){f.x=-w*(.1+any()*.35);f.y=h*(.3+any()*.3)}f.px=f.x;f.py=f.y+Math.sin(f.at*.25)*h*.012;const s=f.s,tail=Math.sin(f.at)*s*.35;c.fillStyle="#7fd0e077";c.beginPath();c.ellipse(f.px,f.py,s*1.5,s*.62,0,0,7);c.fill();c.beginPath();c.moveTo(f.px-s*1.2,f.py);c.lineTo(f.px-s*2.3,f.py-s*.65+tail);c.lineTo(f.px-s*2.3,f.py+s*.65+tail);c.fill()}};
  const step=()=>{for(const b of all)c.clearRect(b.px-b.r-2,b.py-b.r-2,b.r*2+4,b.r*2+4);all.forEach((b,i)=>{b.y-=.7+b.r*.22;b.at+=.12;if(b.y<-12)all[i]=b=fresh(h+12);b.px=b.x+Math.sin(b.at)*4;b.py=b.y;c.strokeStyle="#a8e6f266";c.lineWidth=1.2;c.beginPath();c.arc(b.px,b.py,b.r,0,7);c.stroke();c.fillStyle="#d8f8ff77";c.beginPath();c.arc(b.px-b.r*.35,b.py-b.r*.35,b.r*.22,0,7);c.fill()});swim()};step();return[step,rich?80:120]},
 campfire(c,w,h,rich){const any=Math.random,fresh=()=>({x:w*(.5+(any()+any()-1)*.45),y:h+4,r:.8+any()*1.6,up:2+any()*3.5,at:any()*7,life:.5+any()*.5}),all=Array.from({length:Math.min(44,Math.round(w/22))},()=>({...fresh(),y:any()*h}));
  const S0=Math.min(w,h)*.17,fx=w/2,fy=h*.955,over=fy-S0*2.35;let beat=0,still=false;
  // The flames are tongues in three colors, from the outside in. They only move with extra detail.
  const flames=()=>{beat+=.45;c.clearRect(fx-S0*1.3,fy-S0*2.3,S0*2.6,S0*2.5);for(const[k,color]of[[1,"#e2560f99"],[.72,"#ff9226b0"],[.42,"#ffd977c0"]])for(let i=-2;i<=2;i++){const x=fx+i*S0*.27*k,tall=S0*k*(1.7-Math.abs(i)*.42)*(1+.16*Math.sin(beat*1.3+i*2.1)),wide=S0*.3*k,lean=Math.sin(beat*.8+i)*S0*.1;c.fillStyle=color;c.beginPath();c.moveTo(x-wide,fy);c.quadraticCurveTo(x-wide*1.15,fy-tall*.5,x+lean,fy-tall);c.quadraticCurveTo(x+wide*1.15,fy-tall*.45,x+wide,fy);c.fill()}};
  const step=()=>{for(const e of all)if(rich||e.py<over)c.clearRect(e.px-4,e.py-4,8,8);if(rich||!still)flames();all.forEach((e,i)=>{e.y-=e.up;e.at+=.2;let left=e.life-(1-e.y/h);if(left<=0){all[i]=e=fresh();left=e.life}e.px=e.x+=Math.sin(e.at)*1.1;e.py=e.y;if(!rich&&e.py>=over)return;c.fillStyle=`rgba(255,${any()<.3?205:130+Math.round(any()*40)},60,${Math.min(.9,left*1.6)*(.6+any()*.4)})`;c.beginPath();c.arc(e.px,e.py,e.r,0,7);c.fill()})};for(let i=0;i<60;i++)step();still=!rich;return[step,rich?90:120]}};
// What stands still in front of the sky: hills, trees, a planet, the bottom of the sea. It is drawn once.
const ridge=(c,w,h,y,tall,color,at)=>{c.fillStyle=color;c.beginPath();c.moveTo(0,h);for(let x=0;x<=w+6;x+=6){const a=x/w*6+at;c.lineTo(x,h*(y-tall*(.5*Math.sin(a)+.3*Math.sin(a*2.3+1)+.12*Math.sin(a*6.1)+.05*Math.sin(a*15))))}c.lineTo(w,h);c.fill()};
const pine=(c,x,y,s,color)=>{c.fillStyle=color;c.fillRect(x-s*.04,y-s*.15,s*.08,s*.2);for(let i=0;i<4;i++){const top=y-s+i*s*.2,half=s*(.13+i*.065);c.beginPath();c.moveTo(x,top);c.lineTo(x+half,top+s*.32);c.lineTo(x-half,top+s*.32);c.fill()}};
const FRONT={
 aurora(c,w,h){const any=Math.random;ridge(c,w,h,.86,.09,"#0a2733",.6);ridge(c,w,h,.93,.05,"#061a22",2.4);for(let x=-10;x<w+20;x+=h*.035+any()*h*.03)pine(c,x,h*1.01,h*(.07+any()*.09),"#030f14")},
 space(c,w,h){const s=Math.min(w,h)*.15,x=w*.86,y=h*.76,g=c.createRadialGradient(x-s*.45,y-s*.5,s*.1,x,y,s*1.05);g.addColorStop(0,"#e9b98f");g.addColorStop(.45,"#a5628a");g.addColorStop(1,"#1d1444");
  const ring=(from,to)=>{c.save();c.translate(x,y);c.rotate(-.35);for(const[r,color,wide]of[[1.55,"#d9c2ef88",.1],[1.8,"#a99be066",.13],[2.02,"#8f86d044",.05]]){c.strokeStyle=color;c.lineWidth=s*wide;c.beginPath();c.ellipse(0,0,s*r,s*r*.27,0,from,to);c.stroke()}c.restore()};
  ring(Math.PI,Math.PI*2);c.fillStyle=g;c.beginPath();c.arc(x,y,s,0,7);c.fill();c.save();c.clip();c.translate(x,y);c.rotate(-.35);for(const[at,color,tall]of[[-.5,"#ffe0c022",.13],[-.15,"#5a2a6a33",.18],[.28,"#ffd9c01c",.1],[.55,"#2a175044",.2]]){c.fillStyle=color;c.fillRect(-s*1.2,s*at,s*2.4,s*tall)}c.restore();ring(0,Math.PI)},
 ocean(c,w,h){const any=Math.random;for(let i=0;i<6;i++){const x=w*(.04+i*.17+any()*.06),wide=w*(.03+any()*.05),lean=w*.12,g=c.createLinearGradient(0,0,0,h*.75);g.addColorStop(0,"#bff4ff2e");g.addColorStop(1,"#bff4ff00");c.fillStyle=g;c.beginPath();c.moveTo(x,0);c.lineTo(x+wide,0);c.lineTo(x+wide*2.2+lean,h*.75);c.lineTo(x+lean,h*.75);c.fill()}
  ridge(c,w,h,.95,.035,"#052733",1.2);c.lineCap="round";for(let i=0;i<Math.round(w/55);i++){const x=any()*w,tall=h*(.07+any()*.15),sway=h*.02*(any()<.5?-1:1);c.strokeStyle=["#0d4a4a","#0b3d4a","#12564a"][i%3];c.lineWidth=2.5+any()*3;c.beginPath();c.moveTo(x,h);c.bezierCurveTo(x+sway,h-tall*.35,x-sway,h-tall*.65,x+sway,h-tall);c.stroke()}ridge(c,w,h,.985,.02,"#031a24",3)},
 campfire(c,w,h){const any=Math.random;for(let i=0;i<w*h/6000;i++){c.fillStyle=`rgba(255,238,215,${.2+any()*.5})`;c.fillRect(any()*w,any()*h*.55,1.4,1.4)}ridge(c,w,h,.8,.06,"#1d101666",1.7);for(let i=0;i<w/26;i++){const x=any()*w,edge=Math.abs(x/w-.5)*2;if(edge<.3)continue;pine(c,x,h*1.01,h*(.12+edge*.3+any()*.08),any()<.5?"#120a0a":"#0c0606")}
  const s=Math.min(w,h)*.17;c.lineCap="round";c.lineWidth=s*.17;for(const[a,color]of[[.32,"#3a1f10"],[-.32,"#4d2a15"]]){c.strokeStyle=color;c.beginPath();c.moveTo(w/2-s*.75,h*.965-a*s*.4);c.lineTo(w/2+s*.75,h*.965+a*s*.4);c.stroke()}}};

let painted="",skyTimer=0,skyStep=null,skyFor="";
function paint(){const lite=st.theme=="daylight",sky=st.theme=="sky",up=sky?heaven(nowHour()):null,t=LOOKS[st.theme]||{bg:up[0],ink:"#fff",soft:mix("#ffffff",up[0],.2),act:"#2f7fe8",link:"#8fd0ff"},tile=sky?mix(up[0],"#000000",.35):t.tile,scene=SKIES[st.theme];
 const v={g:t.bg,i:t.ink,t:lite?"#fff":`color-mix(in srgb,${tile} ${sky?70:scene?80:84}%,transparent)`,f:lite?"#e3e5ec":`color-mix(in srgb,${t.ink} 14%,transparent)`,d:t.soft,w:lite?"#855600":"#ffd166",b:lite?"#c2162b":"#ff8a80",ab:lite?"#ff8a75":"#ff8f7a",ok:lite?"#1b7437":"#6fdc97",c1:t.link||t.act,act:t.act,
  paper:sky?`linear-gradient(${up[0]} 10%,${up[1]} 125%)`:lite?"radial-gradient(70% 70% at 0 0,#cfe2ff,transparent 70%),radial-gradient(70% 70% at 100% 20%,#ffe0ea,transparent 70%),radial-gradient(90% 60% at 60% 110%,#d6f5e6,transparent 70%)":st.theme=="midnight"?"radial-gradient(70% 80% at 0 0,#0a3a7a88,transparent 70%),radial-gradient(60% 70% at 100% 10%,#5a1f7a66,transparent 70%),radial-gradient(90% 60% at 60% 112%,#0b5d5a77,transparent 70%)":st.theme=="ocean"?"linear-gradient(#0c5a74,#063448 38%,#02131c 88%)":st.theme=="campfire"?"radial-gradient(ellipse 60% 48% at 50% 104%,#b0480f,#5a220a 45%,transparent 78%),linear-gradient(#0d0a1c,#1c0d12 60%,#160a04)":st.theme=="aurora"?"linear-gradient(#03101f,#062630 70%,#041a1e)":`radial-gradient(65% 75% at 8% 0%,${t.p1}cc,transparent 72%),radial-gradient(60% 70% at 98% 15%,${t.p2}cc,transparent 72%),radial-gradient(80% 70% at 65% 108%,${t.p3}cc,transparent 72%)`};
 for(const k in HUES)v["h"+(k=="0"?"0":"-"+k)]=lite?mix(HUES[k],"#000000",.12):HUES[k];
 (lite?["#257de0","#f47230","#00b894","#f2a600","#ee7fac","#008a17","#6a4ce2","#ec4647"]:["#338ced","#e76624","#00a888","#d28e05","#e24d8b","#0aac23","#9887ef","#eb6263"]).forEach((c,i)=>v["s"+(i+1)]=c);
 const key=JSON.stringify(v);if(key!=painted){painted=key;for(const k in v)root.style.setProperty("--"+k,v[k]);root.style.colorScheme=lite?"light":"dark";document.querySelector("meta[name=theme-color]").content=t.bg}
 scenes(scene)}
// The scenes of the regular version. They are drawn once, and only move when you turn that on.
function scenes(make){const key=[st.theme,innerWidth,innerHeight,st.move&&!document.hidden].join();if(key==skyFor)return;const same=skyFor.split(",").slice(0,3).join()==key.split(",").slice(0,3).join();skyFor=key;clearInterval(skyTimer);$("sky").hidden=!make;$("front").hidden=!FRONT[st.theme];if(!make)return;
 if(!same){const size=canvas=>{const c=canvas.getContext("2d"),dots=Math.min(devicePixelRatio||1,2);canvas.width=innerWidth*dots;canvas.height=innerHeight*dots;canvas.style.width=innerWidth+"px";canvas.style.height=innerHeight+"px";c.dots=dots;c.scale(dots,dots);return c};skyStep=make(size($("sky")),innerWidth,innerHeight,false);FRONT[st.theme]?.(size($("front")),innerWidth,innerHeight)}
 if(st.move&&!document.hidden)skyTimer=setInterval(...skyStep)}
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
const tapTo=k=>Charts.known(k)?`data-a="chart:${k}" role="button" tabindex="0"`:"",spark=k=>{const t=Charts.trend([k]);return t?`<i class="spk">${t}</i>`:""},behind=k=>Charts.trend([k]),piHue=p=>{const i=S.pis.indexOf(p);return i<0||i>7?"var(--d)":`var(--s${i+1})`};
const COLOR={solar:"#f5b301",wall:"#3d9bff",ac:"#ff6f52",usb:"#a98bff",dc:"#1fc7b6"};
// A ring: how full, its color, and what stands inside.
const ring=(v,k,inside)=>`<div class="ring" style="--k:${k}"><svg viewBox="0 0 100 100" aria-hidden="true"><circle class="tr" cx="50" cy="50" r="44"/>${v?`<circle class="ar" cx="50" cy="50" r="44" pathLength="100" stroke="${k}" stroke-dasharray="${Math.min(100,v).toFixed(1)} 100" transform="rotate(-90 50 50)"/>`:""}</svg><div>${inside}</div></div>`,full_=v=>v==null?"var(--d)":v<=10?"var(--b)":v<=20?"#f5b301":"#2fd573",LV={ok:"#2fd573",warn:"#f5b301",bad:"var(--b)","":"var(--h)"};
const wx=(sky,big)=>{const s=String(sky||""),wet=/rain|drizzle|shower/.test(s),snow=/snow|sleet|ice/.test(s),storm=/thunder/.test(s),clear=/clear|sunny/.test(s),part=/partly|mainly|few/.test(s),h=S?nowHour():12,w=S?.weather?.reading,night=!big&&(h<(hour(w?.sunrise)??7)||h>(hour(w?.sunset)??18)),sun=night?'<path d="M15 4a6 6 0 1 0 5 9 5 5 0 0 1-5-9z" fill="#c9cdf2" stroke="none"/>':'<circle cx="12" cy="12" r="4.2" fill="#ffc21a" stroke="none"/><path stroke="#ffc21a" d="M12 3v1.6M12 19.4V21M3 12h1.6M19.4 12H21M5.6 5.6l1.1 1.1M17.3 17.3l1.1 1.1M5.6 18.4l1.1-1.1M17.3 6.7l1.1-1.1"/>',cloud='<path d="M7.5 17h9a3.6 3.6 0 0 0 .5-7.1A5.3 5.3 0 0 0 6.9 11 3.1 3.1 0 0 0 7.5 17z" fill="#c4d4e8" stroke="none"/>';return`<svg class="wxi" viewBox="0 0 24 24" aria-hidden="true">${clear?sun:part?`<g transform="translate(5.5 -2.5) scale(.8)">${sun}</g>${cloud}`:cloud+(storm?'<path d="M12 15l-2 4h3l-1.5 3.5" stroke="#ffc21a"/>':wet?'<path d="M8.5 19.5l-.7 2M12.3 19.5l-.7 2M16 19.5l-.7 2" stroke="#4aa8ff"/>':snow?'<path d="M8.5 20.5h.01M12 21.5h.01M15.5 20.5h.01" stroke="#bfe6ff" stroke-width="2.6"/>':"")}</svg>`};
const CARD={
 power(b){const e=S.ecoflow,r=e?.reading;if(!r)return none(!e?"EcoFlow is not set up yet":esc(e.problem||"Waiting for the first reading"));const row=(k,n,v)=>`<div class="flow"><span class="dot" style="--k:${k}">${n}</span><b>${v}</b></div>`;
  return b?`${badge("power")}<span class="left2">${left(r)}</span>${ring(r.battery,full_(r.battery),`<b>${pct(r.battery)}</b><span>${left(r)}</span>`)}<div class="foot">${row(COLOR.solar,"Solar",watts(r.solar))}${r.wall?row(COLOR.wall,"Wall",watts(r.wall)):""}${row(COLOR.ac,"Using",watts(r.out))}</div>`:`${behind("power.battery")}${badge("power")}<span class="big">${pct(r.battery)}</span><div class="foot">${left(r)}</div>`},
 climate(b){const t=S.thermostat,r=t?.reading;if(!r)return none(t?.signed?"Waiting for the thermostat":"No thermostat is signed in");return`${b?behind("heat.inside"):""}${badge("climate")}<div class="cl"><span class="big">${deg(r.inside)}</span><span class="do">${doing(r).replace(/ (?=\d)/,b?" ":"<br>")}</span></div><div class="foot">${single(r)&&r.connected?`<div class="step">${pm("target",-1)}${pm("target",1)}</div>`:""}</div>`},
 network(b){const i=S.internet,d=shows("starlink")?S.starlink?.reading:null;return`${behind(d?"dish.down":"net.ms")}${badge("network")}<span class="big ${i?.up===false?"bad":i?.up?"ok":""}">${i?.up==null?"--":i.up?"Up":"Down"}</span><div class="foot">${flow("Response",i?.ms?i.ms+" ms":"--")}${shows("starlink")?flow("Starlink",d?d.online?rate(d.down):"Offline":"--",d&&!d.online?"bad":""):""}</div>`},
 pis(b){const all=pis(),lev=s=>s?level(s.chip,steps(s.model)):"";if(all.length<4)return`${badge("pis")}<div class="rings">${all.map(p=>{const s=p.state?.system;return`<div>${ring(s?.chip==null?0:Math.max(4,(s.chip-20)/65*100),s?LV[lev(s)]:"var(--b)",`<b class="${s||waiting(p)?"":"bad"}">${s?deg(s.chip):waiting(p)?"...":"Off"}</b>`)}<p><span>${esc(p.name)}</span></p></div>`}).join("")}</div>`;
  const n=b?6:3,some=all.length>n?[...all].sort((x,y)=>!!x.state-!!y.state).slice(0,n-1):all;return`${badge("pis")}<div class="rows">${some.map(p=>{const s=p.state?.system,c=lev(s);return`<div class="pr"><span>${esc(p.name)}</span>${bar(s?.chip==null?null:s.chip-15,c,70)}<b class="${s?c=="ok"?"":c:waiting(p)?"":"bad"}">${s?deg(s.chip):waiting(p)?"...":"Off"}</b></div>`}).join("")}${some.length<all.length?`<span class="small">and ${all.length-some.length} more</span>`:""}</div>`},
 cameras(){const a=S.arlo;return none(!a?.signed?"Arlo is not signed in":"Every camera is hidden")}};
const first=()=>[...(S.arlo?.signed?S.arlo.cameras:[])].sort((a,b)=>(b.newest||0)-(a.newest||0))[0];
const hue=k=>"h-"+k+(k=="climate"&&S.thermostat?.reading?.doing=="cooling"?" cools":""),badge=k=>`<span class="name">${ic(k)}<span>${esc(nameOf(k))}</span></span>`;
const card=(k,b)=>{if(k=="cameras"&&first())return camera(first(),"cameras",b?"lead":"");const html=CARD[k](b),busy=k=="climate"&&/heating|cooling|extra/.test(S.thermostat?.reading?.doing||"");return`<div class="card ${hue(k)} ${b?"lead":""} ${b&&k=="power"?"pow":""} ${busy?"glow":""}" role="button" tabindex="0" data-a="go:${k}" aria-label="Open ${esc(nameOf(k))}">${html.startsWith("<p")?badge(k):""}${html}</div>`};
const pageOf=()=>({pi:"pis",notes:"home",colors:"settings",speed:"settings",nettest:"network"}[st.page.split("/")[0]]??st.page.split("/")[0]);
const head=(t,x="",b=st.trail.length)=>`<div class="head">${b?'<button class="back" data-a="back" aria-label="Back">‹</button>':""}<h1>${I[pageOf()]&&!b?ic(pageOf()):""}${esc(t)}</h1>${x}</div>`,seg=(a,list,on,label)=>`<div class="seg" role="group" aria-label="${label}">${list.map(([v,n])=>`<button class="${v==on?"on":""}" aria-pressed="${v==on}" data-a="${a}:${esc(v)}">${esc(n)}</button>`).join("")}</div>`,empty=(t,p,x="")=>`<div class="empty"><h2>${t}</h2><p>${p}</p>${x}</div>`;
// A step that can't be taken back at once needs a second tap within five seconds.
const sure=(path,pi,words,again,cls="")=>{const k=path+":"+pi,on=st.sure==k;return`<button class="btn ${on?"hot":cls}" data-a="sure:${k}">${on?again:words}</button>`};
const newer=(v,top)=>v&&top&&v.split(".").map(Number).reduce((r,n,i)=>r||Math.sign((+top.split(".")[i]||0)-n),0)>0;
const METERS=[["chip","Chip"],["load","Busy"],["memory","Memory"],["disk","Storage"]],meters=(s,id)=>METERS.map(([k,n])=>{const v=s?.[k],c=k=="chip"?level(v,steps(s?.model)):level(v,[75,90]);return`<div class="m" ${id==null?"":tapTo("pi."+id+"."+k)}><span>${n}<b class="${c}">${k=="chip"?deg(v):pct(v)}</b></span>${bar(v==null?null:k=="chip"?v-15:v,c||"",k=="chip"?70:100)}</div>`}).join("");
const versions=(p,s)=>{const own=s.id==S.system.id,a=p.id?s.version:null,c=own?S.system.version:s.center?.version,top=S.newest||{},old=newer(a,top["control-panel"])||newer(c,top["command-center"]);return[a?"Control Panel "+a:"",c?"Command Center "+c:""].filter(Boolean).join(", ")+(old?'. <b class="warn">Update ready</b>':top["control-panel"]?", newest":"")};
let ribbons=0;const ribbon=(list,y2,flip)=>{const side=flip?"o":"i";return`<svg viewBox="0 0 100 100" preserveAspectRatio="none" aria-hidden="true">${list.map(([y,w,c],i)=>{const on=w>=1,h=on?Math.max(5,Math.min(46,w/1000*46)):.8,a=flip?y2(i):y,b=flip?y:y2(i),id="rb"+side+i;return`<defs><linearGradient id="${id}"><stop offset="0" stop-color="${flip?"#2fd573":c}"/><stop offset="1" stop-color="${flip?c:"#2fd573"}"/></linearGradient></defs><path d="M0 ${a-h/2}C50 ${a-h/2} 50 ${b-h/2} 100 ${b-h/2}V${b+h/2}C50 ${b+h/2} 50 ${a+h/2} 0 ${a+h/2}Z" fill="${on?`url(#${id})`:c}" opacity="${on?.95:.4}"/>${on?`<path class="dash" d="M0 ${a}C50 ${a} 50 ${b} 100 ${b}"/>`:""}`}).join("")}</svg>`};
// The thermostat's arc: where it is set, and how warm it is inside.
function arc(r){const c=unit()=="C",lo=c?10:50,hi=c?32:90,f=v=>Math.max(0,Math.min(1,(v-lo)/(hi-lo))),xy=(t,R)=>{const a=Math.PI*(1-t);return(100+R*Math.cos(a)).toFixed(1)+" "+(96-R*Math.sin(a)).toFixed(1)},set=heatOf("target"),now=r.inside==null?null:far(r.inside),t=set==null?0:f(set);
 return`<div class="arc"><svg viewBox="0 0 200 102" aria-hidden="true"><defs><linearGradient id="warm"><stop offset="0" stop-color="#3d9bff"/><stop offset=".35" stop-color="#2fd0b0"/><stop offset=".6" stop-color="#ffc53d"/><stop offset="1" stop-color="#ff5a36"/></linearGradient></defs><path d="M${xy(0,88)}A88 88 0 0 1 ${xy(1,88)}" stroke="url(#warm)" stroke-width="13" opacity=".28" fill="none" stroke-linecap="round"/>${set==null?"":`<path d="M${xy(0,88)}A88 88 0 0 1 ${xy(t,88)}" stroke="url(#warm)" stroke-width="13" fill="none" stroke-linecap="round"/><circle cx="${xy(t,88).split(" ")[0]}" cy="${xy(t,88).split(" ")[1]}" r="8.5" fill="#fff"/>`}${now==null?"":`<path d="M${xy(f(now),76)}L${xy(f(now),68)}" stroke="var(--i)" stroke-width="3" stroke-linecap="round"/>`}</svg><div class="in"><b>${goal("target")}</b></div></div><div class="ctl">${pm("target",-1)}<span>${doing(r).replace(/ to .*| and.*/,"")=="Set"?"Resting":doing(r).replace(/ to .*|, set.*/,"")}<br><span class="small">Now ${deg(r.inside)}</span></span>${pm("target",1)}</div>`}
const PAGE={
 home(){const on=order(),lead=on.includes(st.lead)?st.lead:on[0],rest=on.filter(k=>k!=lead),all=troubles(),hot=all.filter(t=>t.n>2),bad=hot.find(t=>!st.later.split("|").includes(t.words)),notes=all.length,tell=all[0];
  return`<div id="tiles" class="n${rest.length}"><div class="leadcol ${bad?"hasalert":""}">${bad?`<div class="alert" role="alert"><b>${esc(bad.words)}</b><p>${esc(bad.more||"")}</p><div><button data-a="go:${bad.page}">Open</button><button data-a="later:${esc(bad.words)}">Later</button></div></div>`:""}${lead?card(lead,1):""}</div>${rest.map(k=>card(k)).join("")}</div>${notes?`<button id="cap" data-a="go:notes"><span><b class="${hot.length?"bad":""}">${notes==1?"1 thing":notes+" things"} to look at</b> <span class="dim">· ${esc(tell.words)}</span></span><b class="go">See All ›</b></button>`:`<div id="cap"><span><b class="ok">✓ All good</b> <span class="dim">· ${pis().length==1?"1 Pi":"All "+pis().length+" Pis"} online</span></span></div>`}`},
 notes(){const all=troubles();return head("To Look At")+(all.length?`<div class="box notes">${all.slice(0,12).map(t=>`<button class="note" data-a="go:${t.page}"><span><b class="${t.n>2?"bad":""}">${esc(t.words)}</b>${t.more?`<br><span class="small">${esc(t.more)}</span>`:""}</span><span>›</span></button>`).join("")}</div>`:empty("All Good","Nothing needs you right now."))},
 power(){const e=S.ecoflow,r=e?.reading,n=(k,w)=>`<div style="--k:${COLOR[k]}" ${tapTo("power."+k)}><span class="dot">${w}</span><b>${watts(r[k])}</b>${spark("power."+k)}</div>`;if(!r)return head(nameOf("power"))+(e?empty("No Reading Right Now",esc(e.problem||"Waiting for the first reading.")+(e.at?" The last one came at "+clock(e.at)+".":"")):empty("EcoFlow Is Not Set Up","You add its keys once, in the regular version. This page then shows it too.",regular("#power")));
  const day=k=>Charts.dayWh(k),made=day("solar"),used=day("out");return head(nameOf("power"),`<span class="more" ${tapTo("power.in")}>In <b>${watts(r.in)}</b></span><span class="more" ${tapTo("power.out")}>Out <b>${watts(r.out)}</b></span>`)+`<div class="sank"><div class="col">${n("solar","Solar")}${n("wall","Wall")}</div>${ribbon([[25,r.solar,COLOR.solar],[75,r.wall,COLOR.wall]],i=>i?58:44)}<div class="batt" ${tapTo("power.battery")}>${ring(r.battery,full_(r.battery),`<b>${pct(r.battery)}</b>`)}<span class="small" style="color:inherit;margin-top:.5rem">${left(r)}</span></div>${ribbon([[16,r.ac,COLOR.ac],[50,r.usb,COLOR.usb],[84,r.dc,COLOR.dc]],i=>[41,52,61][i],1)}<div class="col">${n("ac","AC Outlets")}${n("usb","USB Ports")}${n("dc","12V Socket")}</div></div><p class="small">${made?`<b>${made.split(" in ")[0]}</b> from solar and <b>${(used||"").split(" in ")[0]}</b> used in 24 hours. `:""}Tap anything for its chart. Read at ${clock(e.at)}.</p>`},
 climate(){const t=S.thermostat,r=t?.reading,w=S.weather?.reading;if(!r)return head(nameOf("climate"))+(t?.signed?empty("No Reading Right Now",esc(t.problem||"Waiting for the thermostat.")):empty("No Thermostat Is Signed In","You sign in to ecobee once, on the screen of the Pi that runs Command Center. This page then shows it too.",regular("#thermostat")));
  const row=(what,l)=>`<div class="set">${pm(what,-1)}<span style="text-align:center"><span class="small">${l}</span><br><b>${goal(what)}</b></span>${pm(what,1)}</div>`,hold=r.hold=="vacation"?"Vacation"+(r.until?" until "+clock(r.until):""):r.hold?r.until=="never"?"Held until you resume":r.until?"Held until "+clock(r.until):"Held":"On your schedule";
  return head(nameOf("climate"),`<span class="dim">${esc(t.name)}</span>`)+`<div class="two"><div class="box dial">${single(r)&&r.connected&&r.mode!="off"?"":`<span>${doing(r)}</span>`}${!r.connected?`<p>The thermostat is not connected to ecobee right now.</p>`:r.mode=="off"?`<div class="set"><b>Off</b></div>`:r.mode=="auto"?`<div class="pair">${row("heat","Heat to")}${row("cool","Cool to")}</div>`:arc(r)}<div class="trio"><div style="--k:var(--h-climate)" ${tapTo("heat.inside")}><span class="small">Inside</span><br><b>${deg(r.inside,1)}</b></div><div style="--k:var(--h-network)" ${tapTo("heat.humidity")}><span class="small">Humidity</span><br><b>${pct(r.humidity)}</b></div><div style="--k:var(--h-weather)" ${tapTo("weather.temp")}><span class="small">Outside</span><br><b>${deg(w?.temp)}</b></div></div></div><div class="list"><div class="box ctrls"><div class="row"><span>Mode</span>${seg("heat:mode",r.modes.map(m=>[m,m=="aux"?"Extra":cap(m)]),r.mode,"Mode")}</div>${r.comforts.length?`<div class="row ${r.comforts.length<5&&r.comforts.map(c=>c.name).join("").length>18?"stack":""}"><span>Comfort</span>${seg("heat:comfort",r.comforts.map(c=>[c.ref,c.name]),r.comfort,"Comfort").replace('"seg"',r.comforts.length>4?'"seg more5"':'"seg"')}</div>`:""}<div class="row"><span>Fan</span>${seg("heat:fan",[["auto","Auto"],["on","On"]],r.fan,"Fan")}</div><div class="row hold"><span>${esc(hold)}</span>${r.hold?`<button class="btn" data-a="heat:resume:">Resume Schedule</button>`:""}</div></div>${r.alert?`<div class="box row"><span><b>${esc(r.alert.text)}</b><br><span class="small">Message from your ecobee</span></span><button class="btn" data-a="dismiss:${esc(r.alert.ref)}">Dismiss</button></div>`:""}</div></div>`},
 network(){const i=S.internet||{},own=S.system.network||{},d=S.starlink,r=d?.reading,a=i.up===false&&i.router!="up",b=i.up===false&&i.router=="up",cards=[];
  if(shows("starlink"))cards.push(`<div class="box met" ${tapTo("dish.down")}><span>Starlink</span><b class="${r&&!r.online?"bad":""}">${r?r.online?rate(r.down):"Offline":"--"}</b><span class="small">${r?r.online?"Receiving. Sending "+rate(r.up)+(r.ms?", "+r.ms+" ms":""):esc(cap(r.why||"No connection")):d?.problem?"The dish can't be reached":"Looking for the dish"}</span>${spark("dish.down")}</div>`);
  for(const p of pis()){const n=p.state?.system.network;cards.push(`<button class="box met" style="--k:${piHue(p)}" data-a="${Charts.known("pi."+p.id+".down")?"chart:pi."+p.id+".down":"go:pi/"+p.id}"><span class="dot">${esc(p.name)}</span><b class="${p.state||waiting(p)?"":"bad"}">${!p.state?waiting(p)?"Waiting":"Offline":!n?"--":n.kind=="wifi"?signal(n.signal):n.kind=="cable"?"Cable":"None"}</b><span class="small">${!p.state?esc(p.error||"Not answering"):!n?"Update its Control Panel":(n.signal!=null?"Wi-Fi, "+n.signal+" dBm. ":"")+"Receiving "+rate(n.down)}</span>${spark("pi."+p.id+".down")}</button>`)}
  const c=cards.length,at=clock(i.drop).replace(/^Today/,"today"),drop=i.drop?(i.over?"Last drop: "+(i.minutes==null?"":lasts(i.minutes)+", ")+at:"Down since "+at)+".":"No drops seen"+(i.since?" since "+clock(i.since):"")+".";
  return head(nameOf("network"),`<button class="btn" data-a="go:nettest">Speed Test${S.beta?.speed?.list[0]?` <span style="opacity:.75">${rate(S.beta.speed.list[0].down)}</span>`:""}</button>`)+`<div class="chain"><div class="node"><b>${esc(S.system.host||"This Pi")}</b><span class="small">This Pi</span></div><div class="link ${a?"cut":""}">${own.kind=="wifi"?signal(own.signal)+" Wi-Fi":own.kind=="cable"?"Cable":"No link"}</div><div class="node ${a?"off":""}"><b>Router</b><span class="small">${i.up==null?"Checking":a?"Not answering":"Answering"}</span></div><div class="link ${a||b?"cut":""}" ${tapTo("net.ms")}>${i.ms?i.ms+" ms":"--"}</div><div class="node ${i.up===false?"off":""}"><b>Internet</b><span class="small">${i.up==null?"Checking":i.up?"Up":"Down"}</span></div></div><p class="small">${i.up===false?(WHY[i.router]||"")+" ":""}${drop}</p><div class="g4 grow ${c<4?"c"+c:""}">${cards.join("")}</div>`},
 pis(){const all=pis(),a=S.all||{rows:[]},bad=a.rows.filter(r=>r.state=="failed"),say=a.busy?a.rows.filter(r=>r.state=="running").map(r=>r.name+": "+r.text)[0]||"Updating":a.say||(bad.length?bad.map(r=>r.name+": "+r.text).join(". "):a.at?(a.rows.some(r=>r.text=="Updated")?"All updated at ":"All up to date, checked at ")+clock(a.at):"");
  return head(nameOf("pis"),`<span class="say2 ${!a.busy&&(a.say||bad.length)?"bad":"dim"}" role="status">${esc(say)}</span>${a.busy||!S.pis.length?"":sure("update-all","","Update All Pis","Tap Again To Update All","full")}`)+`<div class="g3 ${all.length==1?"one1":all.length==2?"two2":all.length>3?"lots":""}">${all.map(p=>{const s=p.state?.system;return`<div class="box pi" style="--k:${piHue(p)}" data-a="go:pi/${p.id}" role="button" tabindex="0" aria-label="Open ${esc(p.name)}"><div><h2 class="dot">${esc(p.name)}</h2><span class="small ${s||waiting(p)?"":"bad"}">${s?esc(model(s.model)):esc(p.error||"Not answering")}</span></div>${meters(s)}<span class="small ver">${s?versions(p,s)+" ›":"Open ›"}</span></div>`}).join("")}</div>`},
 pi(id){const p=pis().find(p=>p.id==id),s=p?.state?.system;if(!p)return head("Pi")+empty("That Pi Is Not On The List","It may have been removed in the regular version.");if(!s)return head(p.name)+empty(waiting(p)?"One Moment":"No Answer From "+esc(p.name),esc(p.error||"Not answering."),regular("#pis"));
  const u=s.update,own=s.id==S.system.id,center=own?S.system.app:s.center,app=p.id?s.app:null,busy=u?.state=="running"||app?.state=="running"||center?.state=="running",lines=[[u?.text,u?.state=="failed"],[u?.restart&&"Reboot to finish",1],[app?.text,app?.state=="failed"],[center?.text,center?.state=="failed"]].filter(x=>x[0]),n=s.network||{};
  const device=d=>{const v=d.value,say=v==null?"--":d.kind=="temperature"?deg(v,1):d.kind=="motion"?v?"Moving":"Quiet":d.kind=="contact"?v?"Open":"Closed":d.kind=="switch"?v?"On":"Off":v?v+"%":"Off";return`<div class="dev"><span>${esc(d.name)}</span>${d.kind=="switch"?`<button class="sw ${v?"on":""}" role="switch" aria-checked="${!!v}" aria-label="${esc(d.name)}" data-a="set:${p.id}:${d.id}:${v?0:100}"></button>`:d.kind=="speed"?`<div class="step" style="align-items:center"><button data-a="set:${p.id}:${d.id}:${Math.max(0,(v||0)-25)}" aria-label="${esc(d.name)} slower">−</button><b>${say}</b><button data-a="set:${p.id}:${d.id}:${Math.min(100,(v||0)+25)}" aria-label="${esc(d.name)} faster">+</button></div>`:`<b class="${d.kind=="contact"&&v?"warn":""}">${say}</b>`}</div>`};
  return head(p.name,`<span class="dim">${esc(model(s.model))}</span>`)+`<div class="two"><div class="box list">${meters(s,p.id)}<span class="small">On for ${lasts(s.up/60)}. ${n.address?esc(n.address)+", "+(n.kind=="wifi"?signal(n.signal)+" Wi-Fi":"cable"):""}</span></div><div class="list">${p.state.devices.length?`<div class="box">${p.state.devices.map(device).join("")}</div>`:""}<div class="box"><p class="small">${versions(p,s)}</p>${lines.map(([t,bad])=>`<p class="${bad?"bad":"small"}">${esc(clock(t))}</p>`).join("")}${busy?"":`<div class="acts" style="margin-top:.6rem">${u?sure("update",p.id,"Update System","Tap Again To Update"):""}${app?sure("update-app",p.id,"Update Control Panel","Tap Again To Update",newer(s.version,S.newest?.["control-panel"])?"full":""):""}${center?sure(own?"update-app":"update-center",own?0:p.id,"Update Command Center","Tap Again To Update",newer(own?S.system.version:s.center.version,S.newest?.["command-center"])?"full":""):""}${s.reboot?sure("reboot",p.id,"Reboot","Tap Again To Reboot"):""}</div>`}</div></div></div>`},
 cameras(id){const a=S.arlo,c=id&&a?.cameras.find(c=>c.id==id);if(!a?.signed)return head(nameOf("cameras"))+empty("Arlo Is Not Signed In",esc(a?.busy||"You sign in once, on the screen of the Pi that runs Command Center. This page then shows your cameras too."),regular("#cameras"));
  if(c){const v=st.live?.id==id?st.live:null,can=a.live&&!c.off&&c.online!==false;return head(c.name,`<span id="told" role="status"></span><button class="btn" id="loud" data-a="loud" hidden></button>${!can?"":`<button class="btn" id="again" data-a="live:${c.id}" hidden>Go Live</button><button class="btn" id="pic" data-a="picture:${c.id}" hidden>New Picture</button>`}`,1)+`<div class="cams one"><div class="card cam" id="film">${shot(c)}</div></div>`}
  const n=a.cameras.length;return head(nameOf("cameras"),a.problem?`<span class="bad">${esc(a.problem)}</span>`:a.live?"":`<span class="dim">Connecting to Arlo</span>`)+(n?`<div class="cams ${n==1?"c1":n==2?"c2":n>3?"many":""}">${a.cameras.map(c=>camera(c,"cameras/"+c.id)).join("")}</div>`:empty("Every Camera Is Hidden","You can show them again in the settings of the regular version.",regular("#settings")))},
 weather(){const w=S.weather,r=w?.place&&w.reading;if(!r)return head("Weather")+(w?.place?empty("No Weather Right Now",esc(w.problem||"Waiting for the first report.")):empty("No Place Is Set","Add a ZIP code in the settings of the regular version.",regular("#settings")));
  const days=r.days.slice(0,5),lo=Math.min(...days.map(d=>d.low)),hi=Math.max(...days.map(d=>d.high)),wide=hi-lo||1;return head("Weather",`<span class="dim">${esc(w.place)}</span>`)+`<div class="two"><div class="box dial"><div class="hero" ${tapTo("weather.temp")}><span><span style="font-size:1.25rem">${esc(cap(r.sky))}</span><br><b style="font-size:5.4rem;line-height:1;letter-spacing:-.06em">${deg(r.temp)}</b></span>${wx(r.sky)}</div>${spark("weather.temp")}<div class="trio"><div style="--k:#ff8a3d" ${tapTo("weather.feels")}><span class="small">Feels like</span><br><b>${deg(r.feels)}</b></div><div style="--k:#1fc7b6" ${tapTo("weather.wind")}><span class="small">Wind</span><br><b>${speed(r.wind)}</b></div><div style="--k:#3d9bff" ${tapTo("weather.humidity")}><span class="small">Humidity</span><br><b>${pct(r.humidity)}</b></div></div><div class="flow dim"><span>Sunrise ${clock(r.sunrise)}</span><span>Sunset ${clock(r.sunset)}</span></div></div><div class="box list">${days.map(d=>{const a=(d.low-lo)/wide,b=(d.high-d.low)/wide;return`<div class="day"><span>${esc(d.day)}${d.rain>=10?`<br><span class="small">${d.rain}% rain</span>`:""}</span>${wx(d.sky,1)}<div class="lohi"><span class="dim">${deg(d.low)}</span><span class="tr"><i style="left:${(a*100).toFixed(1)}%;width:${Math.max(6,b*100).toFixed(1)}%;--w:${(100/Math.max(.06,b)).toFixed(0)}%;--x:${b<1?(a/(1-b)*100).toFixed(0):0}%"></i></span><span>${deg(d.high)}</span></div></div>`}).join("")}</div></div>`},
 nettest(){const t=S.beta.speed||{list:[]},own=S.system.network||{},from=esc(S.system.host||"this Pi"),last=t.list[0],when=s=>{const d=new Date(s*1000),two=n=>String(n).padStart(2,"0");return d.toLocaleDateString("en-US",{month:"short",day:"numeric"})+", "+clock(two(d.getHours())+":"+two(d.getMinutes()))};
  if(!t.agreed)return head("Speed Test")+`<div class="box tell"><p>${from} sends test data to Cloudflare, a large internet company, and gets some back. That shows how fast your connection is.</p><div><div><b>What Cloudflare sees</b><p>Your home's internet address, your provider and a rough location. It says it shortens the address and doesn't share it with its partners. ${from} sends no names, readings or sign-ins.</p></div><div><b>Good to know</b><p>One test takes about 20 seconds and up to 260 MB, which counts if your plan has a limit. It only runs when someone taps the button. Results stay on ${from}.</p></div></div><div class="acts"><button class="btn full" data-a="nettest:1">I Understand, Run Test</button><button class="btn" data-a="back">Not Now</button></div></div>`;
  const big=(n,v,k,on)=>`<div class="box met fast" style="--h:${k}"><span class="dot" style="--k:${k}">${n}</span><b>${v}</b><span class="small">${on?"Measuring now":"&nbsp;"}</span></div>`,go=t.stage,val=(k,f)=>go?k==go&&t.bps?f(t.bps):k==go?"...":"--":last?f(last[k]):"--";
  return head("Speed Test",go?`<span class="dim" role="status">${{ms:"Checking the response time",down:"Downloading",up:"Uploading"}[go]}</span>`:`<button class="btn full" data-a="nettest">Run Test</button>`)+(t.error&&!go?`<p class="bad" role="alert">${esc(t.error)}</p>`:"")+`<div class="g3 speeds">${big("Download",val("down",rate),"#2f8fff",go=="down")}${big("Upload",val("up",rate),"#a98bff",go=="up")}${big("Response",go?go=="ms"?"...":"--":last?last.ms+" ms":"--","#1fc7b6",go=="ms")}</div><div class="box">${t.list.length?t.list.slice(0,3).map(r=>`<div class="ran"><span>${when(r.at)}</span><b>${rate(r.down)} down</b><b>${rate(r.up)} up</b><span class="dim">${r.ms} ms</span></div>`).join(""):"<p>No results yet.</p>"}</div><p class="small">Measured from ${from}${own.kind=="wifi"?" over its Wi-Fi, so your internet itself may be faster":own.kind=="cable"?" over its cable":""}. Up to 260 MB a test, with Cloudflare.</p>`},
 speed(){const r=st.speed,row=(n,v,w,c)=>`<div class="row"><span>${n}</span><span><b>${v}</b> <span class="${c}">${w}</span></span></div>`,ms=(n,v)=>row(n,(v/1000).toFixed(2)+" s",...(v<200?["Quick","ok"]:v<500?["Fine","ok"]:v<1000?["Slow","warn"]:["Too slow","bad"]));if(!r)return head("Screen Check")+empty("Checking","It opens each page a few times. This takes up to a minute.");
  return head("Screen Check",`<button class="btn full" data-a="speed">Check Again</button>`)+`<div class="two"><div class="box list">${r.pages.map(([n,v])=>ms(n,v)).join("")}</div><div class="list" style="justify-content:start"><div class="box">${row("Moving Effects",r.moving+" a second",...(r.moving>=24?["Smooth","ok"]:r.moving>=12?["Uneven","warn"]:["Too slow","bad"]))}<p class="small">How often the picture changes with Moving Effects on, in the ${esc((NAMED.find(x=>x[0]==st.theme)||["","Sky"])[1])} look. Your setting stays as it was.</p></div><div class="box"><p class="small">The times are how long each page takes to open on this screen, ${innerWidth} by ${innerHeight}.</p></div></div></div>`},
 colors(){return head("Colors")+`<div class="list" style="justify-content:start"><div class="box"><div class="sets" role="group" aria-label="Colors">${[["sky","Sky"],...NAMED].map(([k,n])=>`<button class="${k==st.theme?"on":""}" aria-pressed="${k==st.theme}" data-a="theme:${k}"><i style="background:${swatch(k)}"></i>${n}</button>`).join("")}</div></div><div class="box"><div class="row"><span>Moving Effects<br><span class="small">Best on a Pi 5, an iPad or an iPhone</span></span><button class="sw ${st.move?"on":""}" role="switch" aria-checked="${st.move}" aria-label="Moving effects" data-a="move"></button></div></div></div>`},
 chart(){return'<div class="chartpage"><div id="charts"></div></div>'},
 settings(){const b=S.beta,a=b.app;return head("Settings")+`<div class="list" style="justify-content:start"><div class="box"><div class="row">Large Card ${seg("lead",order().map(k=>[k,nameOf(k)]),order().includes(st.lead)?st.lead:order()[0],"Large card")}</div><div class="row"><span><b>Colors</b><br><span class="small">${esc((NAMED.find(x=>x[0]==st.theme)||["","Sky"])[1])}${st.move?", moving":""}. Kept on this device</span></span><button class="btn full" data-a="go:colors">Change Colors</button></div></div><div class="box"><div class="row"><span><b>Everything else</b><br><span class="small">Names, order, units, sign-ins and history are in the regular version, and count here too.</span></span>${kiosk?regular("","Back To Regular Version"):regular("#settings","Open Settings")}</div></div><div class="box"><div class="row"><span><b>Command Center Beta ${esc(b.version)}</b><br><span class="small ${a?.state=="failed"?"bad":""}">${esc(clock(a?.text||"To remove it, use the pi-library menu."))}</span></span><div class="acts"><button class="btn" data-a="speed">Screen Check</button>${a&&a.state!="running"?sure("update-beta","","Update Beta","Tap Again To Update"):""}</div></div></div></div>`}};
function top_(){if(!S)return;const w=S.weather?.reading,small=innerWidth<600,d=S.date||"",short=d.replace(/^(\w{3})\w*, (\w{3})\w*/,"$1, $2");put("top",`<button data-a="go:settings" aria-label="Settings"><span class="host">${esc(S.system.host||"")}</span><span class="time">${clock(S.time)}</span></button><a class="date" style="display:flex;align-items:center;text-decoration:none" href="${old("#calendar")}" ${newTab} aria-label="Calendar, in the regular version">${esc(small?short:d)}</a><button class="wx" data-a="go:weather">${w?wx(w.sky)+deg(w.temp)+" "+esc(small?title(w.sky).split(" ").pop():title(w.sky)):"Weather"}</button><button class="gear" data-a="nav:settings" aria-label="Settings">${ic("settings")}</button>`)}
// Puts new words on the page only where something changed, and never under a finger.
const shown={};let held=false,stale=false;
function put(id,html){if(shown[id]===html)return false;shown[id]=html;$(id).innerHTML=html;return true}
function draw(){if(held){stale=true;return}stale=false;const w=innerWidth,h=innerHeight,tall=w<700&&h>w||h>w*1.1,short=!tall&&h<430;for(const[k,on]of Object.entries({tall,short,low:tall&&h<720,wide:!tall}))root.classList.toggle(k,on);root.style.fontSize=16*(tall?Math.max(1,Math.min(1.5,w/540)):short?.95:Math.max(1,Math.min(1.7,Math.min(w/800,h/480))))+"px";
 paint();const[k,x]=st.page.split("/"),group=k=="chart"?Charts.home():"",on=S&&!S.away?order():[],main=group||({pi:"pis",colors:"settings",speed:"settings",nettest:"network",weather:"",notes:"home"}[k]??k);
 put("nav",["home",...on,"settings"].map(n=>`<button class="h-${n} ${n==main?"on":""} ${n=="settings"?"set":""}" data-a="nav:${n}" aria-label="${esc(nameOf(n))}" ${n==main?'aria-current="page"':""}>${ic(n)}<span>${WORDS[n]}</span></button>`).join(""));
 if(!S){put("view",offline?empty("Not Answering","The beta on this Pi can't be reached. It tries again by itself."):"");return}
 if(S.away){put("nav","");put("top",`<span class="time">Command Center Beta</span>`);$("view").className="scrolls";put("view",empty("The Regular Version Is Not Answering",esc(S.away)+" This page comes back by itself.",kiosk?"":regular()));return}
 top_();$("view").className=(["home","cameras"].includes(k)?"":"scrolls ")+hue(group||pageOf());$("view").dataset.page=k;root.classList.toggle("moves",st.move);root.classList.toggle("fits",!tall&&h<=620);if(k=="chart"&&!T)return;
 if(k=="cameras"&&x&&S.arlo?.signed&&S.arlo.cameras.some(c=>c.id==x)){if(st.live?.id!=x)goLive(x)}else if(st.live)stopLive();
 // A playing video stops when its page is drawn again, so then only the words around it change.
 const html=(offline?`<div class="alert" role="alert"><b>Not Answering</b><p>These are the last readings. It tries again by itself.</p></div>`:"")+PAGE[k](x);if(st.live?.shown&&$("film")){shown.view=""}else if(put("view",html)){if(st.live)$("film")?.append(st.live.video);if(k=="chart")Charts.load()}filming()}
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
const ACT={go,nav(p){st.trail=[];open(p)},back(){open(st.trail.pop()||"home")},later(w){st.later+="|"+w;draw()},lead(k){keep("lead",st.lead=k);draw()},theme(k){keep("theme",st.theme=k);draw()},move(){st.move=!st.move;keep("move",st.move?"on":"off");shown.view="";draw()},nettest(a){call("speed-test",a?{agreed:true}:{})},async speed(){if(st.checking)return;st.checking=true;const was=st.move,wait=n=>new Promise(f=>setTimeout(f,n)),frame=()=>new Promise(f=>requestAnimationFrame(()=>requestAnimationFrame(f))),trail=st.page=="speed"?st.trail:[...st.trail,st.page];st.speed=null;
  try{open("speed");await wait(600);st.move=false;const pages=[],key=["power.solar","pi.1.chip","pi.0.chip"].find(Charts.known);for(const k of["home",...order(),...(key?["chart"]:[])]){const all=[];for(let i=0;i<3;i++){const t=performance.now();open(k=="chart"?"chart/"+Charts.groupOf(key)+"/"+key:k);if(k=="chart")for(let n=0;n<600&&!document.querySelector("#charts .plot path");n++)await wait(5);await frame();all.push(performance.now()-t);await wait(200);open("speed");await wait(200)}pages.push([k=="chart"?"A Chart":WORDS[k],all.sort((a,b)=>a-b)[1]])}
   st.move=true;open(shows("power")?"power":"home");await wait(500);let n=0;const from=performance.now();while(performance.now()-from<3000){await new Promise(requestAnimationFrame);n++}st.speed={pages,moving:Math.round(n/((performance.now()-from)/1000))}}
  finally{st.move=was;st.checking=false;st.trail=trail;open("speed")}},chart(k){go("chart/"+Charts.groupOf(k)+"/"+k)},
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
document.addEventListener("visibilitychange",()=>{paint();if(document.hidden)stopLive();else{call("state");past_()}});
const Charts=(()=>{const el=(tag,props={},...kids)=>{const e=document.createElement(tag);Object.assign(e,props);if(props.style)e.style.cssText=props.style;e.append(...kids);return e},hours=clock,myUnit=unit,here=()=>S.system.host||"This Pi",chipSteps=m=>steps(m),fit=()=>{},loose=document.createElement("div"),box_=()=>$("charts")||loose,fits=()=>root.classList.contains("fits"),place=()=>st.page.replace(/^chart/,"charts");
const known=k=>!!T?.series[k],spot=()=>{const[v,g,k,z]=place().split("/");return v=="charts"&&k?{g,k,zoom:z?.split("-").map(Number)}:null},home=()=>{const g=spot()?.g||"";return g.startsWith("pi.")?"pis":{net:"network",dish:"network",heat:"climate",weather:"weather",cam:"cameras",power:"power"}[g]},backName=()=>({home:"Home"})[st.trail.at(-1)?.split("/")[0]]||WORDS[home()]||"Weather";
const openChart=path=>{cursor=null;if(path.split("/").length<4)face="chart";if(spot()?.zoom&&path.split("/").length>2)open("chart/"+path);else go("chart/"+path)},nameOf=(t)=>({network:"Network",starlink:"Starlink",thermostat:"Climate",power:"Power",weather:"Weather",cameras:"Cameras"})[t];
// A soft fill under a single line, in the color of what it shows.
const under=(l,x,y,step,floor)=>{const runs=[];let last=-1e18;for(const p of l){if(p[2]==null)continue;if(p[0]-last>step*1.6)runs.push([]);runs.at(-1).push(p);last=p[0]}return`<defs><linearGradient id="under" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="var(--link)" stop-opacity=".5"/><stop offset="1" stop-color="var(--link)" stop-opacity="0"/></linearGradient></defs>`+runs.map(r=>`<path fill="url(#under)" d="M${x(r[0][0]).toFixed(1)} ${floor}L${r.map(p=>x(p[0]).toFixed(1)+" "+y(p[2]).toFixed(1)).join("L")}L${x(r.at(-1)[0]).toFixed(1)} ${floor}z"/>`).join("")};
let seenChart=null,range=86400,face="chart",compare=false,cursor=null;
const DAY=86400,two=n=>String(n).padStart(2,"0"),clockAt=t=>{const d=new Date(t*1000);return hours(two(d.getHours())+":"+two(d.getMinutes())).replace(/:00(?= )/,"")},dayAt=(t,o={month:"short",day:"numeric"})=>new Date(t*1000).toLocaleDateString("en-US",o),midnight=(t,n=0)=>{const d=new Date(t*1000);d.setHours(0,0,0,0);d.setDate(d.getDate()+n);return d/1000};
const GROUPS={net:["network","network"],power:["power","power"],dish:["starlink","starlink"],heat:["thermostat","thermostat"],weather:["weather","weather"],cam:["cameras","cameras"]},groupOf=k=>k.startsWith("pi.")?k.split(".").slice(0,2).join("."):k.split(".")[0];
const groupName=g=>g.startsWith("pi.")?S.pis.find(p=>"pi."+p.id==g)?.name||here():nameOf(GROUPS[g][0],true),homeOf=g=>g.startsWith("pi.")?"pis":GROUPS[g][0];
const WITH={"heat.inside":["heat.target","heat.heat","heat.cool"],"weather.temp":["weather.feels"],"power.in":["power.out"],"power.out":["power.in"],"weather.wind":["weather.gusts"]};
// Units: how a stored value (always metric) is changed for show, and how it is written.
const myKind=k=>({temp:{to:v=>myUnit()=="F"?v*9/5+32:v,say:v=>Math.round(v*10)/10+"\u00b0",end:myUnit(),least:4},pct:{say:v=>(v<10?Math.round(v*10)/10:Math.round(v))+"%",zero:true,top:100},bps:{say:rate,zero:true,least:1000},watts:{say:v=>Math.round(v).toLocaleString("en-US")+" W",zero:true,least:20},ms:{say:v=>Math.round(v)+" ms",zero:true,least:20},dbm:{say:v=>Math.round(v)+" dBm",least:10},wind:{to:v=>myUnit()=="F"?v*.621371:v,say:v=>Math.round(v)+(myUnit()=="F"?" mph":" km/h"),zero:true,least:10},minutes:{say:lasts,zero:true,least:60}}[k]||{say:String});
const shown1=(k,v)=>{const m=myKind(k);return v==null?"--":m.say(m.to?m.to(v):v)+(m.end||"")};
// The colors of what is not a number. The words always stand next to them.
const stateColor=v=>/^(Online|Up|Connected|All running|Normal)$/.test(v)?"#2fa84f":/^(Offline|Down|Stopped|Not |Switched off|Blocked)/.test(v)?"#dc3c3d":/^(Off|Closed|Quiet|Idle)/.test(v)?"var(--off)":/^(Heat|Discharging|In use|Restart)/.test(v)?"var(--s2)":/^(Cool)/.test(v)?"var(--s1)":/^Charging/.test(v)?"var(--s3)":"var(--link)";
const svg=(cls,inside,box="0 0 100 100")=>`<svg class="${cls}" viewBox="${box}" preserveAspectRatio="none" aria-hidden="true">${inside}</svg>`;
// Lines stop where nothing was recorded, and start again after it. A single point becomes a dot.
function line(points,x,y,step,band){const runs=[];let last=-1e18;for(const p of points){if(p[2]==null)continue;if(p[0]-last>step*1.6)runs.push([]);runs.at(-1).push(p);last=p[0]}const at=(p,i)=>x(p[0]).toFixed(1)+" "+y(p[i]).toFixed(1);
 return(band?runs.map(r=>`<path class="a" d="M${band=="floor"?x(r[0][0]).toFixed(1)+" 100L":""}${r.map(p=>at(p,band=="floor"?2:3)).join("L")}${band=="floor"?"L"+x(r.at(-1)[0]).toFixed(1)+" 100":"L"+r.slice().reverse().map(p=>at(p,1)).join("L")}z"/>`).join(""):"")+runs.map(r=>`<path class="l" d="M${r.map(p=>at(p,2)).join("L")}${r.length<2?"h.01":""}"/>`).join("")}
function reach(kind,lists){const m=myKind(kind);let lo=Infinity,hi=-Infinity;for(const l of lists)for(const p of l)if(p[2]!=null){lo=Math.min(lo,p[1]);hi=Math.max(hi,p[3])}if(lo>hi)return null;if(m.zero)lo=Math.min(0,lo);const wide=Math.max(hi-lo,m.least||0,m.zero&&!m.top?0:m.top?1:0),spare=wide-(hi-lo);return m.top&&hi>20?[0,100]:m.zero?[0,hi+spare]:[lo-spare/2,hi+spare/2]}
const points24=k=>(T?.series[k]?.v||[]).map((v,i)=>[T.from+i*T.step,v,v,v]);
// A small line without numbers, for the last 24 hours.
function trend(keys,fill="floor"){keys=keys.filter(k=>points24(k).some(p=>p[2]!=null));const lists=keys.map(points24);if(!lists.length)return"";let lo=Infinity,hi=-Infinity;for(const l of lists)for(const p of l)if(p[2]!=null){lo=Math.min(lo,p[2]);hi=Math.max(hi,p[2])}const least=myKind(T.series[keys[0]].kind).least||(hi>20?10:1),spare=Math.max(0,least-(hi-lo))/2,wide=hi-lo+2*spare;
 return svg("trend",lists.map((l,i)=>(lists.length<2?"<g>":`<g class="own" style="--c:${keys[i].startsWith("pi.")?piColor(groupOf(keys[i])):`var(--s${i+1})`}">`)+line(l,t=>(t-T.from)/DAY*100,v=>94-(v-lo+spare)/wide*88,T.step,lists.length<2&&fill)+"</g>").join(""))}
async function past(path=""){const r=await fetch("/history"+path);if(!r.ok)throw 0;return r.json()}
const span=s=>{if(s.zoom)return s.zoom;const now=Math.floor(Date.now()/1000);return[now-range,now]};
let listAt=0;  // where the list of changes starts
async function loadChart(){const s=spot();if(!s||!T||!S)return;const[a,b]=span(s),kind=T.series[s.k]?.kind,keys=[s.k,...(kind=="state"?[]:mates(s.k)),...(s.g.startsWith("pi.")&&known(s.g+".online")&&!s.k.endsWith(".online")?[s.g+".online"]:[])],id=[place(),range,compare].join();
 if(seenChart?.id!=id){listAt=0;if(seenChart)box_().style.opacity=.5}
 try{const d=await past(`/${a}/${b}/720/${keys.join(",")}`);if(id!=[place(),range,compare].join())return;seenChart={id,a,b,...d};drawChart()}catch{if(!seenChart||seenChart.id!=id){seenChart=null;box_().replaceChildren(whereBar(s),el("p",{className:"hot",style:"margin:8px 4px",textContent:"The history could not be read. It tries again in a minute."}))}}box_().style.opacity="";fit()}
const piColor=g=>{const i=S.pis.findIndex(p=>"pi."+p.id==g);return i<0||i>7?"var(--soft)":`var(--s${i+1})`};
const mates=k=>{const p=/^pi\.\w+\.(\D\w*)$/.exec(k);return p?(compare?S.pis.map(x=>`pi.${x.id}.${p[1]}`).filter(x=>x!=k&&known(x)):[]).slice(0,7):(WITH[k]||[]).filter(known)};
const toggle=(words,on,f,label)=>{const b=el("button",{className:"btn",textContent:words,onclick:f});b.setAttribute("aria-pressed",on);if(label)b.setAttribute("aria-label",label);return b};
function whereBar(s,...more){const up=el("button",{className:"btn up",textContent:"\u2039 "+(s.zoom?"Back":s.g.startsWith("pi.")?groupName(s.g):backName(s.g)),onclick(){ACT.back()}}),name=T?.series[s.k]?.name||"",short=fits()||innerWidth<700;
 let pick;if(s.zoom){const[a,b]=s.zoom,day=b-a>40000,move=n=>openChart(`${s.g}/${s.k}/${day?midnight(a,n)+"-"+midnight(a,n+1):a+n*(b-a)+"-"+(b+n*(b-a))}`),first=T.now-30*DAY,old=el("button",{className:"btn",textContent:"\u2039 Earlier",disabled:a<=first,onclick:()=>move(-1)}),later=el("button",{className:"btn",textContent:"Later \u203a",disabled:b>=T.now,onclick:()=>move(1)});pick=el("div",{className:"seg"},old,later)}
 else pick=el("div",{className:"seg"},...[[DAY,"24 Hours"],[7*DAY,"7 Days"],[30*DAY,"30 Days"]].map(([n,t])=>toggle(t,range==n,()=>{range=n;cursor=null;if(n==DAY)face="chart";loadChart()},"Show the last "+t)));
 return el("div",{className:"where"},el("div",{},up,el("h2",{textContent:name})),...more,pick)}
function strip(events,a,b,tall){const box=el("div",{className:"strip "+(tall||"")}),end=Math.min(b,seenChart.now);let used=a;const put=(from,to,color)=>{if(to>from)box.append(el("i",{style:`width:${((to-from)/(b-a)*100).toFixed(3)}%;background:${color}${color=="#dc3c3d"?";min-width:3px":""}`}))};
 pieces(events,a,end).forEach(([f,t,v])=>{put(used,f,"none");put(f,t,v==null?"none":stateColor(v));used=t});return box}
const pieces=(events,a,end)=>events.map(([t,v],i)=>[Math.max(a,t),Math.min(end,events[i+1]?.[0]??end),v]).filter(([f,t])=>t>f);
// Energy: the average watts of each step, times how long it lasted. Time that was not recorded adds nothing.
const wh=v=>v>=1e4?(v/1000).toFixed(v>=1e5?0:1)+" kWh":(v&&v<10?Math.round(v*10)/10:Math.round(v)).toLocaleString("en-US")+" Wh";
const lasted=p=>Math.max(0,Math.min(p[0]+seenChart.step,seenChart.b,seenChart.now)-Math.max(p[0],seenChart.a)),energy=l=>l.reduce((n,p)=>n+p[2]*lasted(p)/3600,0);
function dayWh(k){const v=T?.series["power."+k]?.v,on=v?.filter(x=>x!=null).length;return on?wh(v.reduce((n,x,i)=>n+(x||0)*Math.max(0,Math.min(T.step,T.now-T.from-i*T.step))/3600,0))+(on<v.length-3?" so far":" in 24 hours"):""}
let asWh=false;  // power charts: bars of Wh instead of a line of watts
function drawChart(){const s=spot(),box=box_();if(!s||!seenChart||!T)return;box.className="one";
 if(!T.series[s.k]||!seenChart.series[s.k]){box.replaceChildren(whereBar(s),el("div",{className:"tile sheet"},el("p",{className:"stat",textContent:"There is no history of this reading any more."})));return}
 (T.series[s.k].kind=="state"?oneState:oneNumber)(s,box);if(!fits())0}
const sayWhen=t=>seenChart.b-seenChart.a>8*DAY?dayAt(t):dayAt(t,{weekday:"short"})+" "+clockAt(t);
function ticks(lo,hi,n,kind){const raw=(hi-lo)/n,steps=kind=="minutes"?[15,30,60,120,240,480,720,1440,2880,5760]:null;let step;if(steps)step=steps.find(x=>x>=raw)||raw;else{const p=10**Math.floor(Math.log10(raw));step=[1,2,2.5,5,10].find(x=>x*p>=raw*.999)*p}const out=[];for(let v=Math.floor(lo/step+1e-6)*step;v<hi+step*.999;v+=step)out.push(Math.abs(v)<step/1e6?0:v);return out}
function times(a,b,wide){const week=b-a>2*DAY&&b-a<9*DAY&&wide/7>34,n=wide/(b-a>2*DAY?58:66),step=week?DAY:[900,1800,3600,7200,10800,14400,21600,43200,DAY,2*DAY,5*DAY,7*DAY,10*DAY].find(x=>(b-a)/x<=n)||10*DAY,out=[];if(step<DAY){for(let t=midnight(a);t<=b;t+=step)if(t>=a)out.push([t,clockAt(t)])}else for(let i=0,t;(t=midnight(a,i))<=b;i+=step/DAY)if(t>=a)out.push([t,week?dayAt(t,{weekday:"short"}):dayAt(t)]);return out}
function limitsOf(k){const last=k.split(".").at(-1);if(last=="chip"){const p=S.pis.find(p=>k.startsWith("pi."+p.id+".")),st=chipSteps(p?p.state?.system.model:S.system.model);return st?[[st[1],"Slows down"]]:[]}return last=="disk"||last=="memory"?[[90,"Very high"]]:last=="battery"?[[20,"Low"]]:[]}
function oneNumber(s,box){const m=T.series[s.k],K=myKind(m.kind),to=K.to||(v=>v),more=Object.keys(seenChart.series).filter(k=>k!=s.k&&seenChart.series[k].points),main=seenChart.series[s.k].points,long=seenChart.b-seenChart.a>2*DAY,all=[s.k,...more];
 const order=/^pi\./.test(s.k)?S.pis.map(p=>"pi."+p.id):null,color=k=>!more.length?"var(--link)":order?piColor(groupOf(k)):`var(--s${1+[...all].sort().indexOf(k)})`,label=k=>order?groupName(groupOf(k)):T.series[k].name;
 let lo=[0,Infinity],hi=[0,-Infinity],sum=0;for(const p of main){sum+=p[2];if(p[1]<lo[1])lo=[p[0],p[1]];if(p[3]>hi[1])hi=[p[0],p[3]]}
 const cell=(name,v,when)=>el("div",{className:"tile"},el("span",{textContent:name}),el("b",{textContent:shown1(m.kind,v)}),el("span",{className:"stat",textContent:when||"\u00a0"}));
 const power=m.kind=="watts",total=power&&energy(main),there=power&&main.reduce((n,p)=>n+lasted(p),0),whole=Math.min(seenChart.b,seenChart.now)-seenChart.a,frame=s.zoom?"":"In "+(range==DAY?"24 hours":range/DAY+" days"),amount=n=>n>=2*DAY?Math.round(n/DAY*10)/10+" days":Math.round(n/360)/10+" hours";
 const canCompare=order&&S.pis.filter(p=>known(`pi.${p.id}.${s.k.split(".")[2]}`)).length>1,tools=[...(power?[el("div",{className:"seg"},...[["Watts",false],["Wh",true]].map(([t,on])=>toggle(t,asWh==on,()=>{asWh=on;cursor=null;face="chart";drawChart();fit()},on?"Show energy in watt hours":"Show power in watts")))]:[]),...(canCompare&&!(fits()&&s.zoom)?[toggle(fits()?"Compare":"Compare Pis",compare,()=>{compare=!compare;cursor=null;loadChart()})]:[]),...(fits()&&long&&main.length?[toggle("By Hour",face=="hours",()=>{face=face=="hours"?"chart":"hours";drawChart();fit()})]:[])];
 const sub=s.zoom?el("span",{className:"stat",textContent:s.zoom[1]-s.zoom[0]>40000?dayAt(seenChart.a,{weekday:"long",month:"long",day:"numeric"}):dayAt(seenChart.a)+", "+clockAt(seenChart.a)+" to "+clockAt(seenChart.b)}):null;
 const out=[whereBar(s,...(sub?[sub]:[]),...tools)];
 if(!main.length){box.replaceChildren(...out,el("div",{className:"tile sheet"},el("p",{className:"stat",textContent:"Nothing was recorded in this time."})));return}
 out.push(el("div",{className:"sums"+(power?" five":"")},...(power?[cell("Energy",null,there<whole*.95?"Recorded "+amount(there)+" of "+amount(whole):frame)]:[]),s.zoom?cell("Average",sum/main.length):cell("Now",m.last),s.zoom?cell("Change",null):cell("Average",sum/main.length),cell("Low",lo[1],sayWhen(lo[0])),cell("High",hi[1],sayWhen(hi[0]))));
 if(power)out.at(-1).children[0].children[1].textContent=wh(total);
 if(s.zoom){const d=to(main.at(-1)[2])-to(main[0][2]),c=out.at(-1).children[power?2:1];c.children[1].textContent=(d>0?"+":d<0?"\u2212":"")+K.say(Math.abs(d));c.children[2].textContent="Start to end"}
 const read=el("div",{className:"read"}),plot=el("div",{className:"plot",tabIndex:0}),chart=el("div",{className:"tile sheet"},read,plot);plot.setAttribute("role","img");plot.setAttribute("aria-label",`${m.name}: average ${shown1(m.kind,sum/main.length)}, low ${shown1(m.kind,lo[1])}, high ${shown1(m.kind,hi[1])}. Use the arrow keys to read it`);
 const on=s.g+".online",state=seenChart.series[on]?.events;if(state?.some(e=>e[1]!="Online"&&e[1]!=null))chart.append(el("div",{className:"bars strip",title:"Online"}));
 if(fits()&&face=="hours"&&long)out.push(byHour(s,main,m));else out.push(chart);
 if(!fits()&&long)out.push(byHour(s,main,m),byDay(s,main,m));box.replaceChildren(...out);if(!chart.isConnected)return;
 if(power&&asWh)return energyBars(s,plot,read,main,total);
 // The big chart is drawn at its real size, so its text stays sharp.
 plot.redo=()=>{const W=plot.clientWidth,H=plot.clientHeight;if(!W||!H)return;const conv=l=>l.map(p=>[p[0],...p.slice(1).map(to)]),lists=all.map(k=>conv(seenChart.series[k].points)),r0=reach(m.kind,all.map(k=>seenChart.series[k].points)),limits=limitsOf(s.k).filter(([v])=>v<=r0[1]+8&&v>=r0[0]-8);
  let[r1,r2]=[to(r0[0]),to(r0[1])];for(const[v]of limits){r1=Math.min(r1,to(v));r2=Math.max(r2,to(v))}const ys=K.top&&r2>=100?[0,25,50,75,100]:ticks(r1,r2,Math.max(2,Math.min(5,Math.floor(H/55))),m.kind);if(K.zero&&ys[0]<0)ys.shift();const y1=ys[0],y2=ys.at(-1),L=8+Math.max(...ys.map(v=>K.say(v).length))*7.6,B=22,x=t=>L+(t-seenChart.a)/(seenChart.b-seenChart.a)*(W-L-6),y=v=>8+(1-(v-y1)/(y2-y1))*(H-B-8);
  let g=ys.map(v=>`<path class="g" d="M${L} ${y(v).toFixed(1)}H${W}"/><text x="${L-8}" y="${(y(v)+4.5).toFixed(1)}" text-anchor="end">${K.say(v)}</text>`).join("");for(const[t,w]of times(seenChart.a,seenChart.b,W-L)){const at=x(t);if(at<L+14||at>W-18)continue;g+=`<text x="${at.toFixed(1)}" y="${H-4}" text-anchor="middle">${w}</text>`}
  for(const[v,w]of limits)g+=`<path class="lim" d="M${L} ${y(to(v)).toFixed(1)}H${W}"/><text x="${W-4}" y="${(y(to(v))-6).toFixed(1)}" text-anchor="end">${w}, ${K.say(to(v))}</text>`;
  if(!more.length)g+=under(lists[0],x,y,seenChart.step,H-B);lists.forEach((l,i)=>{g+=`<g style="--c:${color(all[i])}">${line(l,x,y,seenChart.step,!more.length&&"band")}</g>`});
  plot.innerHTML=`<svg viewBox="0 0 ${W} ${H}">${g}<g class="mark"></g></svg>`;
  const strip0=chart.querySelector(".bars");if(strip0){const b=strip(state,seenChart.a,seenChart.b,"bars");b.style.marginLeft=L+"px";b.style.marginRight="6px";strip0.replaceWith(b)}
  const near=t=>{let best=null;for(const p of main)if(!best||Math.abs(p[0]-t)<Math.abs(best[0]-t))best=p;return best};
  const mark=()=>{const g=plot.querySelector(".mark"),p=cursor!=null&&near(cursor);if(!p){g.innerHTML="";const keys=[...(power&&fits()&&innerHeight<=400?[el("b",{textContent:wh(total)})]:[]),...(more.length?all.map(k=>el("span",{className:"key",style:"--c:"+color(k),textContent:label(k)})):[el("span",{className:"key",textContent:"Average"}),...(seenChart.step>=300?[el("span",{className:"key block",style:"--c:color-mix(in srgb,var(--link) 35%,transparent)",textContent:"Low to high"})]:[])])];read.replaceChildren(...keys,...(innerWidth>500?[el("span",{className:"stat",textContent:"Touch the chart to read it"})]:[]));return}
   g.innerHTML=`<path class="x" d="M${x(p[0]).toFixed(1)} 8V${H-B}"/>`+all.map((k,i)=>{const q=lists[i].find(q=>q[0]==p[0]);return q?`<circle class="d" style="--c:${color(k)}" r="5" cx="${x(q[0]).toFixed(1)}" cy="${y(q[2]).toFixed(1)}"/>`:""}).join("");
   const say=[el("span",{className:"stat",textContent:long&&seenChart.step>=3600||long?dayAt(p[0],{weekday:"short",month:"short",day:"numeric"})+", "+clockAt(p[0]):clockAt(p[0])})];
   if(more.length)for(const k of all){const q=seenChart.series[k].points.find(q=>q[0]==p[0]);if(q)say.push(el("span",{className:"key",style:"--c:"+color(k)},el("b",{textContent:shown1(m.kind,q[2])}),el("span",{className:"stat",textContent:label(k)})))}
   else say.push(el("b",{textContent:shown1(m.kind,p[2])}),...(p[1]!=p[3]?[el("span",{className:"stat",textContent:shown1(m.kind,p[1])+" to "+shown1(m.kind,p[3])})]:[]));
   const w=seenChart.b-seenChart.a;if(w>4*3600){const day=w>2*DAY,b=el("button",{className:"btn",textContent:"Zoom In",onclick(){const t=p[0],from=day?midnight(t):Math.floor((t-5400)/1800)*1800;openChart(`${s.g}/${s.k}/${from}-${day?midnight(t,1):from+10800}`)}});b.setAttribute("aria-label","Zoom in to "+(day?dayAt(p[0]):clockAt(p[0])));say.push(b)}read.replaceChildren(...say)};
  const point=e=>{const r=plot.getBoundingClientRect();cursor=seenChart.a+((e.clientX-r.left)*W/r.width-L)/(W-L-6)*(seenChart.b-seenChart.a);mark()};plot.onpointerdown=point;plot.onpointermove=e=>{if(e.pointerType=="mouse"||e.pressure||e.buttons)point(e)};
  plot.onkeydown=e=>{const by={ArrowLeft:-1,ArrowRight:1}[e.key];if(e.key=="Enter")return read.querySelector("button")?.click();if(!by)return;e.preventDefault();const i=cursor==null?(by<0?main.length:-1):main.indexOf(near(cursor));cursor=main[Math.max(0,Math.min(main.length-1,i+by))][0];mark()};mark()};
 plot.redo()}
// One bar of Wh for each day, hour or quarter of an hour.
function energyBars(s,plot,read,main,total){const{a,b,now}=seenChart,long=b-a>2*DAY,size=long?DAY:b-a>4*3600?3600:900,by=new Map,each=long?"day":size==3600?"hour":"15 minutes";for(const p of main){const t=long?midnight(p[0]):Math.floor(p[0]/size)*size;by.set(t,(by.get(t)||0)+p[2]*lasted(p)/3600)}
 const bars=[...by].map(([t,v])=>[t,long?midnight(t,1):t+size,v]).sort((x,y)=>x[0]-y[0]);let on=null;plot.setAttribute("aria-label",`${T.series[s.k].name}: ${wh(total)} in all, one bar for each ${each}. Use the arrow keys to read it`);
 plot.redo=()=>{const W=plot.clientWidth,H=plot.clientHeight;if(!W||!H)return;const ys=ticks(0,Math.max(10,...bars.map(q=>q[2])),Math.max(2,Math.min(5,Math.floor(H/55)))),top=ys.at(-1),L=8+Math.max(...ys.map(v=>wh(v).length))*7.6,B=22,x=t=>L+(Math.max(a,Math.min(b,t))-a)/(b-a)*(W-L-6),y=v=>8+(1-v/top)*(H-B-8);
  let g=ys.map(v=>`<path class="g" d="M${L} ${y(v).toFixed(1)}H${W}"/><text x="${L-8}" y="${(y(v)+4.5).toFixed(1)}" text-anchor="end">${wh(v)}</text>`).join("");for(const[t,w]of times(a,b,W-L)){const at=x(t)+(long?(x(t+DAY)-x(t))/2:0);if(at<L+14||at>W-18)continue;g+=`<text x="${at.toFixed(1)}" y="${H-4}" text-anchor="middle">${w}</text>`}
  bars.forEach(([f,t,v],i)=>{const l=x(f)+1,w=Math.max(1.5,x(t)-x(f)-2),h=y(0)-y(v),r=Math.min(4,w/2,h);if(h>0)g+=`<path class="wh" data-i="${i}" d="M${l.toFixed(1)} ${y(0).toFixed(1)}v${(r-h).toFixed(1)}q0 ${-r.toFixed(1)} ${r.toFixed(1)} ${-r.toFixed(1)}h${(w-2*r).toFixed(1)}q${r.toFixed(1)} 0 ${r.toFixed(1)} ${r.toFixed(1)}v${(h-r).toFixed(1)}z"/>`});
  plot.innerHTML=`<svg viewBox="0 0 ${W} ${H}">${g}</svg>`;
  const mark=()=>{for(const e of plot.querySelectorAll(".wh"))e.classList.toggle("off",on!=null&&e.dataset.i!=on);const q=bars[on];if(!q){read.replaceChildren(...(fits()&&innerHeight<=400?[el("b",{textContent:wh(total)})]:[]),el("span",{className:"key block",style:"--c:var(--link)",textContent:"Energy each "+each}),...(innerWidth>500?[el("span",{className:"stat",textContent:"Touch a bar to read it"})]:[]));return}
   const say=[el("span",{className:"stat",textContent:long?dayAt(q[0],{weekday:"short",month:"short",day:"numeric"}):clockAt(Math.max(a,q[0]))+" to "+clockAt(Math.min(q[1],b,now))}),el("b",{textContent:wh(q[2])})];if(size>900){const btn=el("button",{className:"btn",textContent:"Zoom In",onclick:()=>openChart(`${s.g}/${s.k}/${long?q[0]+"-"+q[1]:q[0]-3600+"-"+(q[0]+7200)}`)});btn.setAttribute("aria-label","Zoom in to "+(long?dayAt(q[0]):clockAt(q[0])));say.push(btn)}read.replaceChildren(...say)};
  const point=e=>{const r=plot.getBoundingClientRect(),t=a+((e.clientX-r.left)*W/r.width-L)/(W-L-6)*(b-a);let best=null;bars.forEach((q,i)=>{const far=Math.max(q[0]-t,t-q[1],0);if(!best||far<best[0])best=[far,i]});on=best[1];mark()};plot.onpointerdown=point;plot.onpointermove=e=>{if(e.pointerType=="mouse"||e.pressure||e.buttons)point(e)};
  plot.onkeydown=e=>{const n={ArrowLeft:-1,ArrowRight:1}[e.key];if(e.key=="Enter")return read.querySelector("button")?.click();if(!n)return;e.preventDefault();on=on==null?(n<0?bars.length-1:0):Math.max(0,Math.min(bars.length-1,on+n));mark()};mark()};
 plot.redo()}
// Every hour of every day as a color, so a daily pattern stands out. A tap opens that day.
function byHour(s,main,m){const days=[],K=myKind(m.kind),to=K.to||(v=>v);for(let i=0,t;(t=midnight(seenChart.a,i))<seenChart.b;i++)days.push(t);const cells=days.map(()=>Array.from({length:24},()=>[0,0]));for(const p of main){const d=days.findLastIndex(t=>t<=p[0]),c=cells[d]?.[new Date(p[0]*1000).getHours()];if(c){c[0]+=p[2];c[1]++}}
 const values=cells.flat().filter(c=>c[1]).map(c=>c[0]/c[1]),lo=Math.min(...values),hi=Math.max(...values),paint=v=>`color-mix(in oklab,var(--link) ${Math.round(8+(hi>lo?(v-lo)/(hi-lo):.5)*92)}%,var(--tile))`;
 const heat=el("div",{className:"hours"}),read=el("div",{className:"read"},el("h3",{textContent:"By hour of the day"}),el("span",{className:"stat",textContent:shown1(m.kind,lo)}),el("span",{className:"ramp",style:`background:linear-gradient(90deg,${paint(lo)},${paint(hi)})`}),el("span",{className:"stat",textContent:shown1(m.kind,hi)}));
 const L=52,B=20,n=days.length,every=n>10?Math.ceil(n/(innerWidth<600?5:10)):1;let g="";cells.forEach((d,i)=>d.forEach((c,h)=>{if(c[1])g+=`<i style="left:calc(${L}px + (100% - ${L}px)*${i/n});top:calc((100% - ${B}px)*${h/24});width:calc((100% - ${L}px)/${n} - 1.5px);height:calc((100% - ${B}px)/24 - 1px);background:${paint(c[0]/c[1])};position:absolute;border-radius:2px"></i>`}));
 heat.innerHTML=g+[0,6,12,18].map(h=>`<span class="stat" style="position:absolute;left:0;font-size:13px;line-height:1;top:calc((100% - ${B}px)*${h/24})">${clockAt(midnight(seenChart.a)+h*3600)}</span>`).join("")+days.map((t,i)=>i%every?"":`<span class="stat" style="position:absolute;bottom:0;font-size:13px;line-height:1;white-space:nowrap;left:calc(${L}px + (100% - ${L}px)*${i/n})">${n>10?dayAt(t):dayAt(t,{weekday:"short"})}</span>`).join("");
 heat.setAttribute("role","img");heat.setAttribute("aria-label",`${m.name} for each hour of each day, from ${shown1(m.kind,lo)} to ${shown1(m.kind,hi)}`);
 const tell=e=>{const r=heat.getBoundingClientRect(),f=heat.clientWidth/r.width,i=Math.floor(((e.clientX-r.left)*f-L)/(heat.clientWidth-L)*n),h=Math.floor((e.clientY-r.top)*f/(heat.clientHeight-B)*24),c=cells[i]?.[h];if(!c?.[1])return;const b=el("button",{className:"btn",textContent:"Open This Day",onclick:()=>openChart(`${s.g}/${s.k}/${days[i]}-${midnight(days[i],1)}`)});read.replaceChildren(el("h3",{textContent:dayAt(days[i],{weekday:"short",month:"short",day:"numeric"})+", "+clockAt(days[i]+h*3600)}),el("b",{textContent:shown1(m.kind,c[0]/c[1])}),b)};
 heat.onpointerdown=tell;heat.onpointermove=e=>{if(e.pointerType=="mouse")tell(e)};return el("div",{className:"tile sheet"},read,heat)}
function byDay(s,main,m){const power=m.kind=="watts",days=new Map;for(const p of main){const t=midnight(p[0]),d=days.get(t)||[Infinity,0,-Infinity,0,0];d[4]+=power?p[2]*lasted(p)/3600:0;d[0]=Math.min(d[0],p[1]);d[1]+=p[2];d[2]=Math.max(d[2],p[3]);d[3]++;days.set(t,d)}const all=[...days].sort((a,b)=>b[0]-a[0]),lo=Math.min(...all.map(d=>d[1][0])),wide=Math.max(...all.map(d=>d[1][2]))-lo||1,most=Math.max(...all.map(d=>d[1][4]))||1;
 return el("div",{className:"tile sheet"},el("h3",{textContent:"Day by day"}),el("table",{className:"days-by"},el("thead",{},el("tr",{},...["Day",power?"Energy":"Low","Average","High",""].map((t,i)=>el("th",{textContent:t,className:i==4?"wide":""})))),el("tbody",{},...all.map(([t,d])=>{const open=()=>openChart(`${s.g}/${s.k}/${t}-${midnight(t,1)}`),i=el("i",{style:power?`left:0;width:${d[4]/most*100}%`:`left:${(d[0]-lo)/wide*100}%;width:${Math.max(2,(d[2]-d[0])/wide*100)}%`});return el("tr",{onclick:open},el("td",{},el("button",{textContent:dayAt(t,{weekday:"short",month:"short",day:"numeric"})})),...[power?wh(d[4]):shown1(m.kind,d[0]),shown1(m.kind,d[1]/d[3]),shown1(m.kind,d[2])].map(textContent=>el("td",{textContent})),el("td",{className:"wide",style:"width:34%"},el("span",{className:"span"},i)))}))))}
// What is not a number: a bar of time, how long it was in each state, and a list of the changes.
function oneState(s,box){const m=T.series[s.k],ev=seenChart.series[s.k].events,end=Math.min(seenChart.b,seenChart.now),all=pieces(ev,seenChart.a,end).filter(p=>p[2]!=null),total=all.reduce((n,[f,t])=>n+t-f,0),by=new Map;for(const[f,t,v]of all)by.set(v,(by.get(v)||0)+t-f);const said=n=>n<60?"Under a minute":lasts(n/60),share=n=>{const p=n/total*100;return p>99.9&&p<100?"99.9%":p<.1?"Under 0.1%":Math.round(p*10)/10+"%"};
 const names=[...by].sort((a,b)=>b[1]-a[1]),bar=strip(ev,seenChart.a,seenChart.b);bar.style.height=fits()?"44px":"64px";const axis=el("div",{style:"position:relative;height:18px"});for(const[t,w]of times(seenChart.a,seenChart.b,Math.min(innerWidth,1200)-60)){const at=(t-seenChart.a)/(seenChart.b-seenChart.a)*100;if(at>3&&at<96)axis.append(el("span",{className:"stat",style:`position:absolute;left:${at}%;transform:translateX(-50%);white-space:nowrap;font-size:13px`,textContent:w}))}
 const rows=pieces(ev,seenChart.a,end).filter(p=>p[2]!=null).reverse(),fits=fits()?Math.max(2,Math.floor((innerHeight-290)/41)):60,room=rows.length>fits&&fits()?Math.max(1,fits-1):fits;listAt=Math.min(listAt,Math.max(0,Math.ceil(rows.length/room)-1)*room);
 const turnTo=(words,n,off)=>el("button",{className:"btn small",textContent:words,disabled:off,onclick(){listAt=n;drawChart();fit()}});
 const zoomTo=(f)=>openChart(`${s.g}/${s.k}/${midnight(f)}-${midnight(f,1)}`),long=seenChart.b-seenChart.a>2*DAY,sub=s.zoom?[el("span",{className:"stat",textContent:dayAt(seenChart.a,{weekday:"long",month:"long",day:"numeric"})})]:[];
 box.replaceChildren(whereBar(s,...sub),el("div",{className:"sums"},...names.slice(0,fits()?3:4).map(([v,n])=>el("div",{className:"tile"},el("span",{className:"key block",style:"--c:"+stateColor(v),textContent:v}),el("b",{textContent:share(n)}),el("span",{className:"stat",textContent:said(n)})))),el("div",{className:"tile sheet"},bar,axis,el("div",{className:"grow"},el("table",{className:"days-by"},el("tbody",{},...rows.slice(listAt,listAt+room).map(([f,t,v])=>el("tr",long?{onclick:()=>zoomTo(f)}:{},el("td",{},el("span",{className:"key block",style:"--c:"+stateColor(v),textContent:v})),el("td",{textContent:f<=seenChart.a?"Since before":dayAt(f,innerWidth<600?undefined:{weekday:"short",month:"short",day:"numeric"})+", "+clockAt(f)}),el("td",{textContent:t>=seenChart.now-3?"Now, "+said(t-f):said(t-f)}))))),...(rows.length>room?[el("div",{style:"display:flex;align-items:center;gap:10px;margin:8px 6px 0"},turnTo("\u2039 Newer",listAt-room,!listAt),el("span",{className:"stat",style:"flex:1;text-align:center",textContent:`${listAt+1} to ${Math.min(rows.length,listAt+room)} of ${rows.length}`}),turnTo("Older \u203a",listAt+room,listAt+room>=rows.length))]:[]))))}

addEventListener("resize",()=>document.querySelector("#charts .plot")?.redo?.());
const load=()=>{const k=spot()?.k||"",c=COLOR[k.replace("power.","")]||(/^pi\./.test(k)&&piColor(groupOf(k)));if($("charts")){c?$("charts").style.setProperty("--link",c):0}seenChart=null;return loadChart()};
setInterval(()=>{if(!document.hidden&&$("charts")&&spot()&&!spot().zoom&&T)loadChart()},60000);
return{trend,known,load,groupOf,home,dayWh:k=>dayWh(k)}})();
// The last 24 hours of everything, for the small lines. Until there is some, it asks again after a while.
let pastAgain=0;async function past_(){clearTimeout(pastAgain);if(!document.hidden)try{const r=await fetch("/history");if(!r.ok)throw 0;const t=await r.json();if(t.series&&Object.keys(t.series).length){const first=!T;T=t;if(first||!st.page.startsWith("chart"))draw()}}catch{}if(!T)pastAgain=setTimeout(past_,20000)}

draw();past_();setInterval(past_,300000);(async()=>{while(true){if(!document.hidden)await call("state");await new Promise(f=>setTimeout(f,2500))}})();
</script></body></html>
"""

def main():
    load(SPEED_SAVE, speeds)
    serve(PAGE, state, {**{name: pass_on(name) for name in PASSED}, "update-beta": start_app_update, "speed-test": start_speed_test})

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

On a Pi with a touch screen, open Settings in the regular version there and tap
Try The Beta. A restart always brings the regular version back.

To remove the beta, choose it in the pi-library menu. The regular version stays as it is.
DONE
# End of command-center-beta
