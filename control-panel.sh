#!/usr/bin/env bash
# Control panel: a web page for switches, fan speeds, sensors and automatic rules.
# Run it on the Pi:  bash control-panel.sh
# Remove it:         bash control-panel.sh --uninstall
set -euo pipefail
id=control-panel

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
# Checks that something is a usable GPIO number, then prints it.
gpio() {
  case "$1" in [2-9]|1[0-9]|2[0-7]) echo "$1" ;; *) fail "\"$1\" is not a usable pin. Give a GPIO number from 2 to 27." ;; esac
}
number() {
  [[ "$1" =~ ^-?[0-9]{1,4}(\.[0-9]+)?$ ]] || fail "\"$1\" is not a number."
  echo "$1"
}
high_or_low() {
  case "$1" in high|low) echo "$1" ;; *) fail "the relay setting must be high or low." ;; esac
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

# Phone alerts go through ntfy.sh, a free service. The topic is a long random name,
# because anyone who knows it can read the alerts. Running this again keeps it.
alert_topic() {
  local old
  old=$(sed -n 's/^TOPIC=//p' "/etc/pi-library/$id.env" 2>/dev/null || true)
  echo "${old:-pi-$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')}"
}
alert_help() {
  cat <<HELP
To get the alerts on an iPhone or iPad:
  1. Install the free app "ntfy" from the App Store.
  2. Tap +, and subscribe to this topic:  $1
Keep that name private. Anyone who has it can read your alerts.
HELP
}

# DS18B20 sensors use the Pi's 1-Wire feature on GPIO 4. It starts at the next restart.
# Returns 1, with the reason on screen, when it cannot be turned on.
enable_onewire() {
  local boot
  if compgen -G '/sys/bus/w1/devices/w1_bus_master*' >/dev/null; then return 0; fi
  if command -v raspi-config >/dev/null; then
    raspi-config nonint do_onewire 0 || return 1
  else
    # Ubuntu has no raspi-config, but reads the same settings file when it starts.
    for boot in /boot/firmware/config.txt /boot/config.txt ""; do
      if [ -f "$boot" ]; then break; fi
    done
    if [ -z "$boot" ]; then
      echo "1-Wire was not turned on, because this system has no Raspberry Pi config.txt."
      return 1
    fi
    if ! grep -q '^dtoverlay=w1-gpio' "$boot"; then
      cp "$boot" "$boot.before-pi-library" || return 1
      printf '\n[all]\n# 1-Wire sensors, added by the Pi project library\ndtoverlay=w1-gpio\n' >> "$boot" || return 1
    fi
  fi
  restart_needed=yes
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
  say "Removing it, with its devices and rules"
  remove_service
  remove_updater
  say "Removed. The pins are free for something else."
  exit 0
fi

say "Installing the control panel"
need_pi_os
add_packages python3-gpiozero python3-lgpio curl openssl avahi-daemon
restart_needed=no
enable_onewire || echo "Carrying on without DS18B20 temperature sensors. Everything else works."
password=$(sed -n 's/^PASSWORD=//p' "/etc/pi-library/$id.env" 2>/dev/null || true)
password="${password:-$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')}"
(umask 077; printf 'PASSWORD=%s\nPORT=8080\n' "$password" > "/etc/pi-library/$id.env")
chmod 600 "/etc/pi-library/$id.env"

install_updater
install_service "Control panel" pins pi-library <<'PYTHON'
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
VERSION = "1.11"  # goes up with every release of this project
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
APP = "control-panel"
import collections
def use_header_pins():
    """Point gpiozero at the chip behind the 40-pin header.

    gpiozero 2.0.1 always expects chip 4 on a Pi 5, but newer kernels, such as Ubuntu's,
    number it 0. The header's chip is the one whose label starts with "pinctrl-".
    """
    import glob, lgpio
    from gpiozero import Device
    from gpiozero.pins.lgpio import LGPIOFactory, LGPIOPin
    from gpiozero.pins.local import LocalPiFactory
    refused = None
    for number in sorted({int(path[len("/dev/gpiochip"):]) for path in glob.glob("/dev/gpiochip[0-9]*")}):
        try: handle = lgpio.gpiochip_open(number)
        except lgpio.error as error: refused = error; continue
        if lgpio.gpio_get_chip_info(handle)[3].startswith("pinctrl-"):
            class HeaderFactory(LGPIOFactory):
                def __init__(self):
                    LocalPiFactory.__init__(self)
                    self._handle, self._chip, self.pin_class = handle, number, LGPIOPin
            Device.pin_factory = HeaderFactory()
            return
        lgpio.gpiochip_close(handle)
    sys.exit(f"The Pi's pins could not be opened ({refused or 'no pin chip was found'}).")

if os.environ.get("GPIOZERO_PIN_FACTORY") == "lgpio": use_header_pins()
from gpiozero import DigitalInputDevice, DigitalOutputDevice, PWMOutputDevice

SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "panel.json")
W1 = os.environ.get("W1_DIR", "/sys/bus/w1/devices")
OUTPUTS, INPUTS = ("switch", "speed"), ("contact", "motion")
KINDS = OUTPUTS + INPUTS + ("temperature",)

lock = threading.RLock()
config = {"devices": [], "rules": [], "unit": "F", "next": 1}
live = {}       # device id -> {"io": gpiozero device, "value": ..., "error": ...}
met = {}        # rule id -> whether its condition was true at the last check
off_at = {}     # device id -> time when a rule's "for N minutes" ends
history = collections.defaultdict(lambda: collections.deque(maxlen=288))  # 24 hours, every 5 minutes

def device(i):
    for d in config["devices"]:
        if d["id"] == i: return d
    raise Bad("That device no longer exists.")

def open_device(d):
    entry = live[d["id"]] = {"io": None, "value": None, "error": None}
    try:
        high = d.get("relay") != "low"
        if d["kind"] == "switch": entry["io"] = DigitalOutputDevice(d["pin"], active_high=high)
        elif d["kind"] == "speed": entry["io"] = PWMOutputDevice(d["pin"])
        elif d["kind"] == "contact": entry["io"] = DigitalInputDevice(d["pin"], pull_up=True, bounce_time=0.05)
        elif d["kind"] == "motion": entry["io"] = DigitalInputDevice(d["pin"])
    except Exception as error:  # gpiozero and lgpio raise many different types
        entry["error"] = f"GPIO {d['pin']} could not be opened. Another project may be using it. ({error})"
    refresh(d)

def read_temperature(source):
    path = CPU if source == "cpu" else os.path.join(W1, source, "temperature")
    try:
        with open(path) as f: value = int(f.read()) / 1000
    except (OSError, ValueError): return None
    return None if value == 85 and source != "cpu" else value

def refresh(d):
    entry = live[d["id"]]
    if d["kind"] == "temperature": value = read_temperature(d["source"])
    elif entry["io"] is None: value = None
    else: value = round(entry["io"].value * 100)
    # A contact switch reads active while it is closed; people care about "open".
    if d["kind"] == "contact" and value is not None: value = 0 if value else 100
    with lock: entry["value"] = value

def set_output(i, value):
    d = device(i)
    if d["kind"] not in OUTPUTS: raise Bad("Only switches and speeds can be set.")
    io = live[i]["io"]
    if io is None: raise Bad(live[i]["error"])
    io.value = (1 if value else 0) if d["kind"] == "switch" else value / 100
    refresh(d)

def is_met(rule, now):
    """True or False, or None when a sensor has no reading."""
    when = rule["when"]
    if when["type"] == "time": return time.strftime("%H:%M", now) == when["at"]
    value = live[when["device"]]["value"]
    if value is None: return None
    if when["type"] == "state": return bool(value) == when["on"]
    # Stay true until half a degree past the limit, so a wobbling reading does not repeat the rule.
    slack = 0.5 if met.get(rule["id"]) else 0
    return value > when["limit"] - slack if when["type"] == "above" else value < when["limit"] + slack

def check_rules():
    now = time.localtime()
    for rule in config["rules"]:
        result = is_met(rule, now)
        if result is None: continue
        if result and not met.get(rule["id"], False):
            then = rule["then"]
            try: set_output(then["device"], then["value"])
            except Bad as error: print("rule skipped:", error, flush=True)
            else:
                off_at.pop(then["device"], None)
                if then["minutes"] and then["value"]: off_at[then["device"]] = time.monotonic() + then["minutes"] * 60
        met[rule["id"]] = result
        # While a motion or door rule stays true, its countdown starts over.
        then = rule["then"]
        if result and rule["when"]["type"] == "state" and then["device"] in off_at:
            off_at[then["device"]] = time.monotonic() + then["minutes"] * 60
    for i in [i for i, end in off_at.items() if time.monotonic() >= end]:
        del off_at[i]
        try: set_output(i, 0)
        except Bad as error: print("timer skipped:", error, flush=True)

def loop():
    last_temps = last_history = -1e9
    while True:
        clock = time.monotonic()
        temps = clock - last_temps >= 10
        for d in list(config["devices"]):
            if d["id"] in live and (temps or d["kind"] != "temperature"): refresh(d)  # sensors are slow: read outside the lock
        if temps: last_temps = clock
        with lock:
            try: check_rules()
            except Exception as error: print("rules:", repr(error), flush=True)
            if clock - last_history >= 300:
                last_history = clock
                for d in config["devices"]:
                    if d["kind"] == "temperature" and live[d["id"]]["value"] is not None:
                        history[d["id"]].append(round(live[d["id"]]["value"], 1))
        time.sleep(0.25)

# ---- requests from the page ----

def add_device(q):
    if q.get("kind") not in KINDS: raise Bad("Choose what kind of device it is.")
    d = {"id": config["next"], "name": text(q.get("name"), "device"), "kind": q["kind"]}
    if d["kind"] == "temperature":
        if q.get("source") not in sources(): raise Bad("That sensor was not found.")
        d["source"] = q["source"]
    else:
        d["pin"] = int(num(q.get("pin"), 2, 27, "The GPIO number"))
        if any(o.get("pin") == d["pin"] for o in config["devices"]): raise Bad(f"GPIO {d['pin']} is already used here.")
        d["relay"] = "low" if q.get("relay") == "low" else "high"
    open_device(d)
    if live[d["id"]]["error"]: raise Bad(live.pop(d["id"])["error"])
    config["next"] += 1
    config["devices"].append(d)

def remove_device(q):
    d = device(q.get("id"))
    entry = live.pop(d["id"])
    if entry["io"]: entry["io"].close()
    off_at.pop(d["id"], None); history.pop(d["id"], None)
    config["devices"].remove(d)
    config["rules"] = [r for r in config["rules"] if d["id"] not in (r["when"].get("device"), r["then"]["device"])]

def add_rule(q):
    kind, then = q.get("type"), q.get("then") or {}
    if kind == "time":
        try: when = {"type": "time", "at": time.strftime("%H:%M", time.strptime(str(q.get("at")), "%H:%M"))}
        except ValueError: raise Bad("Choose a time.")
    elif kind in ("above", "below"):
        if device(q.get("device"))["kind"] != "temperature": raise Bad("Choose a temperature sensor.")
        limit = num(q.get("limit"), -100, 300, "The temperature")
        when = {"type": kind, "device": q["device"], "limit": (limit - 32) * 5 / 9 if config["unit"] == "F" else limit}
    elif kind == "state":
        if device(q.get("device"))["kind"] not in INPUTS: raise Bad("Choose a door or motion sensor.")
        when = {"type": "state", "device": q["device"], "on": bool(q.get("on"))}
    else: raise Bad("Choose when the rule runs.")
    if device(then.get("device"))["kind"] not in OUTPUTS: raise Bad("Choose a switch or speed to control.")
    config["rules"].append({"id": config["next"], "when": when, "then": {
        "device": then["device"], "value": num(then.get("value"), 0, 100, "The setting"),
        "minutes": num(then.get("minutes") or 0, 0, 1440, "The minutes")}})
    config["next"] += 1

def remove_rule(q):
    config["rules"] = [r for r in config["rules"] if r["id"] != q.get("id")]
    met.pop(q.get("id"), None)

def set_value(q):
    value = num(q.get("value"), 0, 100, "The setting")
    set_output(q.get("id"), value)
    off_at.pop(q.get("id"), None)

def set_unit(q): config["unit"] = "C" if q.get("unit") == "C" else "F"

def locked(action, keep=True):
    """Run a page action safely alongside the rules, and save what it changed."""
    def run(q):
        with lock:
            action(q)
            if keep: save(SAVE, config)
    return run

ACTIONS = {"add-device": locked(add_device), "remove-device": locked(remove_device), "add-rule": locked(add_rule),
           "remove-rule": locked(remove_rule), "set": locked(set_value, keep=False), "unit": locked(set_unit), "update": start_update, "reboot": start_reboot, "update-app": start_app_update, "update-center": start_center_update}

def sources():
    return ["cpu"] + sorted(os.path.basename(p) for p in glob.glob(os.path.join(W1, "28-*")))

def state():
    info = system()
    with lock: return {"system": info, "unit": config["unit"], "rules": config["rules"], "sources": sources(), "time": time.strftime("%H:%M"),
            "devices": [{**d, "value": live[d["id"]]["value"], "error": live[d["id"]]["error"],
                         "history": list(history[d["id"]]) if d["kind"] == "temperature" else []} for d in config["devices"]]}

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="apple-mobile-web-app-capable" content="yes"><title>Pi control panel</title><style>
:root{color-scheme:light dark;--bg:light-dark(#fff,#1c0a12);--ink:light-dark(#26060f,#ffeaf0);--soft:light-dark(#6b4450,#d3a9b6);--tint:light-dark(#fdeff3,#2f141f);--red:light-dark(#b8143f,#ff7d9d);--on:light-dark(#fff,#2a0611);--off:light-dark(#d9bcc5,#5d3443)}
*{box-sizing:border-box;min-width:0}body{margin:0;background:var(--bg);color:var(--ink);font:17px/1.45 system-ui,sans-serif}
header{background:#a80f38;color:#fff;padding:18px max(4vw,16px);display:flex;justify-content:space-between;align-items:center;gap:12px}
h1{font-size:26px;margin:0}h2{font-size:22px;margin:28px 0 12px}h3{font-size:18px;margin:0;overflow-wrap:anywhere}
main{padding:0 max(4vw,16px) 40px;max-width:1100px;margin:auto}
#devices{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,230px),1fr));gap:12px}
.tile{background:var(--tint);border-radius:10px;padding:16px;display:grid;gap:10px;align-content:start}
.row{display:flex;justify-content:space-between;align-items:center;gap:10px}.big{font-size:34px;font-weight:700;line-height:1}.soft{color:var(--soft);font-size:15px}
button,select,input{font:inherit;min-height:44px;border-radius:8px;border:1px solid var(--soft);background:var(--bg);color:var(--ink);padding:8px 12px;width:100%}
button{cursor:pointer;background:var(--red);border-color:var(--red);color:var(--on);font-weight:600}button.quiet{flex:none;background:none;color:var(--red);width:auto}
.toggle{width:76px;height:44px;border-radius:22px;border:0;background:var(--off);position:relative;padding:0;flex:none}.toggle::after{content:"";position:absolute;left:5px;top:5px;width:34px;height:34px;border-radius:50%;background:#fff}.toggle[aria-checked=true]{background:var(--red)}.toggle[aria-checked=true]::after{left:37px}
input[type=range]{padding:0;accent-color:var(--red);border:0;background:none}svg{width:100%;height:44px;display:block}
form{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,190px),1fr));gap:12px;align-items:end}label{display:grid;gap:4px;font-size:15px}
.rule{padding:10px 0;border-bottom:1px solid var(--off)}#msg{color:var(--red);font-weight:600;min-height:1.5em;margin:8px 0}[hidden]{display:none!important}
:focus-visible{outline:3px solid var(--red);outline-offset:2px}details{margin-top:12px}summary{cursor:pointer;color:var(--red);font-weight:600;padding:10px 0}
</style></head><body><header><h1>Pi control panel</h1><button id="unit" style="width:auto;background:#fff;color:#7d0a29;border:0"></button></header><main>
<p id="msg" role="status"></p><div id="devices"></div>
<details id="addD"><summary>Add A Device</summary><form id="fd"><label>Name<input name="name" maxlength="40" placeholder="Desk fan" required></label>
<label>What it is<select name="kind"><option value="switch">Switch (relay, light, on or off fan)</option><option value="speed">Speed or brightness (motor driver, LED)</option><option value="temperature">Temperature sensor</option><option value="motion">Motion sensor</option><option value="contact">Door switch or button</option></select></label>
<label data-for="pin">GPIO number<select name="pin"></select></label><label data-for="relay">Turns on when the pin is<select name="relay"><option value="high">High (most devices)</option><option value="low">Low (many relay boards)</option></select></label>
<label data-for="source">Sensor<select name="source"></select></label><button>Add Device</button></form></details>
<section id="rulesBox"><h2>Automatic rules</h2><div id="rules"></div>
<details id="addR"><summary>Add A Rule</summary><form id="fr"><label>When<select name="type"><option value="time">It is a certain time</option><option value="above">A temperature goes above</option><option value="below">A temperature goes below</option><option value="state">A sensor changes</option></select></label>
<label data-r="time">Time<input name="at" type="time" value="19:00"></label><label data-r="above below">Sensor<select name="temp"></select></label><label data-r="above below">Limit<input name="limit" type="number" step="0.5" value="80"></label>
<label data-r="state">Sensor<select name="sensor"></select></label><label data-r="state">Changes to<select name="on"><option value="1">Open, or movement</option><option value="">Closed, or no movement</option></select></label>
<label>Then set<select name="target"></select></label><label>To<select name="value"><option value="100">On, or full speed</option><option value="75">75%</option><option value="50">50%</option><option value="25">25%</option><option value="0">Off</option></select></label>
<label>Off again after (minutes)<input name="minutes" type="number" min="0" max="1440" value="0" placeholder="0 = stay"></label><button>Add Rule</button></form></details></section><p class="soft" id="version"></p></main><script>
"use strict";
const $=i=>document.getElementById(i),fd=$("fd"),fr=$("fr");let S,busy=false;
const el=(tag,props={},...kids)=>{const e=document.createElement(tag);Object.assign(e,props);e.append(...kids);return e};
const temp=c=>c==null?"No reading":(S.unit=="F"?c*9/5+32:c).toFixed(1)+"\u00b0"+S.unit;
const name=i=>(S.devices.find(d=>d.id==i)||{}).name||"?";
async function call(path,body){busy=true;try{const r=await fetch(location.origin+"/"+path,body?{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify(body)}:{}),j=await r.json();
 if(!r.ok)throw Error(j.error);S=j;$("msg").textContent="";draw();return true}catch(e){$("msg").textContent=e instanceof TypeError?"The Pi is not answering.":e.message;return false}finally{busy=false}}
function line(h){if(h.length<2)return"";const lo=Math.min(...h),hi=Math.max(...h),r=Math.max(hi-lo,1),ns="http://www.w3.org/2000/svg",s=document.createElementNS(ns,"svg"),p=document.createElementNS(ns,"polyline");
 s.setAttribute("viewBox","0 0 200 44");s.setAttribute("preserveAspectRatio","none");s.setAttribute("aria-hidden","true");p.setAttribute("points",h.map((v,i)=>i/(h.length-1)*200+","+(40-(v-lo)/r*36)).join(" "));p.setAttribute("fill","none");p.setAttribute("stroke","var(--red)");p.setAttribute("stroke-width","2");p.setAttribute("vector-effect","non-scaling-stroke");s.append(p);return s}
function tile(d){const t=el("div",{className:"tile"}),v=d.value,rm=el("button",{className:"quiet",textContent:"Remove"});let armed=false;
 rm.onclick=()=>{if(armed)return call("remove-device",{id:d.id});armed=true;rm.textContent="Tap Again To Remove";hold=Date.now()+4000};
 if(d.kind=="switch"){const b=el("button",{className:"toggle",onclick:()=>call("set",{id:d.id,value:v?0:100})});b.setAttribute("role","switch");b.setAttribute("aria-checked",!!v);b.setAttribute("aria-label",d.name);t.append(el("div",{className:"row"},el("h3",{textContent:d.name}),b))}
 else if(d.kind=="speed"){const n=el("span",{className:"big",textContent:v+"%"}),r=el("input",{type:"range",min:0,max:100,step:5,value:v,oninput(){n.textContent=this.value+"%";hold=Date.now()+4000},onchange(){hold=0;call("set",{id:d.id,value:+this.value})}});r.setAttribute("aria-label",d.name);t.append(el("div",{className:"row"},el("h3",{textContent:d.name}),n),r)}
 else{const words={temperature:temp(v),motion:v==null?"No reading":v?"Movement":"Quiet",contact:v==null?"No reading":v?"Open":"Closed"};t.append(el("h3",{textContent:d.name}),el("span",{className:"big",textContent:words[d.kind]}));if(d.kind=="temperature")t.append(line(d.history))}
 t.append(el("div",{className:"row"},el("span",{className:"soft",textContent:d.error||(d.pin?"GPIO "+d.pin:d.source=="cpu"?"The Pi's own chip":d.source)}),rm));return t}
function say(r){const w=r.when,t=r.then,set=t.value==0?"turn off "+name(t.device):t.value==100?"turn on "+name(t.device):"set "+name(t.device)+" to "+t.value+"%";
 const d=S.devices.find(d=>d.id==w.device)||{},when=w.type=="time"?"At "+w.at:w.type=="state"?"When "+d.name+(d.kind=="motion"?(w.on?" sees movement":" goes quiet"):(w.on?" opens":" closes")):"When "+d.name+" goes "+w.type+" "+temp(w.limit);
 return when+", "+set+(t.minutes&&t.value?" for "+t.minutes+" minutes":"")+"."}
const fill=(s,list)=>{const k=JSON.stringify(list);if(s.dataset.k==k)return;const old=s.value;s.dataset.k=k;s.replaceChildren(...list.map(([v,t])=>el("option",{value:v,textContent:t})));if(list.some(([v])=>v==old))s.value=old};
let hold=0;
function draw(){if(S.version!=(window.V??=S.version))return location.reload();$("version").textContent="Control panel version "+S.system.version;$("unit").textContent="Show \u00b0"+(S.unit=="F"?"C":"F");
 if(Date.now()>hold){const f=document.activeElement?.getAttribute?.("aria-label");$("devices").replaceChildren(...S.devices.map(tile));if(f)[...$("devices").querySelectorAll("[aria-label]")].find(e=>e.getAttribute("aria-label")==f)?.focus()}
 if(!S.devices.length){$("devices").replaceChildren(el("p",{textContent:"Nothing here yet. Add your first device below. The Pi's own chip temperature needs no wiring, so it is a good first try."}));if(!S.seen){$("addD").open=true}}
 $("rules").replaceChildren(...(S.rules.length?S.rules.map(r=>el("div",{className:"row rule"},el("span",{textContent:say(r)}),el("button",{className:"quiet",textContent:"Remove",onclick:()=>call("remove-rule",{id:r.id})}))):[el("p",{className:"soft",textContent:"No rules yet. For example: when Garage goes above 85\u00b0F, turn on Desk fan."})]));
 const used=S.devices.map(d=>d.pin),pick=k=>S.devices.filter(d=>k.includes(d.kind)).map(d=>[d.id,d.name]);
 fill(fd.pin,Array.from({length:26},(_,i)=>i+2).filter(p=>!used.includes(p)).map(p=>[p,"GPIO "+p+(p==4?" (temperature sensors)":p<4?" (also used by add-on boards)":"")]));
 fill(fd.source,S.sources.map(s=>[s,s=="cpu"?"The Pi's own chip":s]));fill(fr.temp,pick(["temperature"]));fill(fr.sensor,pick(["motion","contact"]));fill(fr.target,pick(["switch","speed"]))}
function shape(){const k=fd.kind.value;for(const l of fd.querySelectorAll("[data-for]"))l.hidden={pin:k=="temperature",relay:k!="switch",source:k!="temperature"}[l.dataset.for];for(const l of fr.querySelectorAll("[data-r]"))l.hidden=!l.dataset.r.split(" ").includes(fr.type.value)}
fd.kind.onchange=fr.type.onchange=shape;fd.pin.value="17";shape();
$("unit").onclick=()=>call("unit",{unit:S.unit=="F"?"C":"F"});
fd.onsubmit=async e=>{e.preventDefault();if(await call("add-device",Object.fromEntries(new FormData(fd)))){fd.name.value="";$("addD").open=false}};
fr.onsubmit=async e=>{e.preventDefault();const t=fr.type.value;if(await call("add-rule",{type:t,at:fr.at.value,device:+(t=="state"?fr.sensor:fr.temp).value,limit:fr.limit.value,on:!!fr.on.value,then:{device:+fr.target.value,value:fr.value.value,minutes:fr.minutes.value}}))$("addR").open=false};
call("state");setInterval(()=>{if(!busy&&!document.hidden)call("state")},2000);
</script></body></html>
"""

def main():
    load(SAVE, config)
    for d in config["devices"]: open_device(d)
    threading.Thread(target=loop, daemon=True).start()
    serve(PAGE, state, ACTIONS)

if __name__ == "__main__": main()
PYTHON
remember_version

cat <<DONE

The control panel is running. Open it in Safari on your iPhone or iPad:

  Address     https://$(hostname).local:8080
  Or          https://$(hostname -I | awk '{print $1}'):8080
  Name        pi
  Password    $password

The first time on each device, the browser warns about the certificate, because this Pi
made its own. In Safari, tap Show Details, then visit this website. It should not ask
again on that device. If it does for no reason you know of, do not sign in.
DONE
if [ "$restart_needed" = yes ]; then printf '\nTo use DS18B20 temperature sensors, restart the Pi once:  sudo reboot\n'; fi
# End of control-panel
