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

# Only root may change the screen's light, so a fixed script does it. It takes one number.
install_brightness() {
  root_script screen-brightness.sh <<'BRIGHTNESS'
#!/usr/bin/env bash
# Sets how bright this Pi's own screen is. It reads one number from 10 to 100, ignores
# anything else, and answers "ok" or the reason it will not. It never goes below 10, so the
# screen can always be read.
set -uo pipefail
level=
IFS= read -r -t 2 -n 4 level || true
[[ "$level" =~ ^(100|[1-9][0-9])$ ]] || { echo "Brightness goes from 10 to 100."; exit 0; }
found=no
for light in "${BACKLIGHTS:-/sys/class/backlight}"/*; do
  [ -e "$light/brightness" ] || continue
  most=$(cat "$light/max_brightness")
  value=$(( (most * level + 50) / 100 ))
  if [ "$value" -lt 1 ]; then value=1; fi
  echo "$value" > "$light/brightness" || { echo "This screen did not accept the new brightness."; exit 0; }
  found=yes
done
if [ "$found" = yes ]; then echo ok; else echo "This screen's light can't be changed from here."; fi
BRIGHTNESS
  cat > /etc/systemd/system/pilibrary-brightness.socket <<'UNIT'
[Unit]
Description=Screen brightness, set from the Pi project library

[Socket]
ListenStream=/run/pi-library-brightness.sock
SocketGroup=pi-library
SocketMode=0660
Accept=yes
MaxConnections=4

[Install]
WantedBy=sockets.target
UNIT
  cat > /etc/systemd/system/pilibrary-brightness@.service <<'UNIT'
[Unit]
Description=Screen brightness, set from the Pi project library
CollectMode=inactive-or-failed

[Service]
ExecStart=/bin/bash /opt/pi-library/screen-brightness.sh
StandardInput=socket
StandardOutput=socket
StandardError=journal
CapabilityBoundingSet=
NoNewPrivileges=yes
PrivateNetwork=yes
ProtectHome=yes
ProtectSystem=strict
UNIT
  systemctl daemon-reload
  systemctl enable pilibrary-brightness.socket
  systemctl restart pilibrary-brightness.socket
}
remove_brightness() {
  remove_socket brightness
  rm -f /opt/pi-library/screen-brightness.sh
}

# Only root may read any serial port, so a fixed script reads the GPS receiver. It takes no input.
install_gps() {
  root_script gps-location.py <<'GPS'
#!/usr/bin/env python3
"""Reads the position from a USB GPS receiver, and answers with "latitude longitude" or the
reason there is none. It takes no input. It only opens receivers that call themselves GPS,
because opening any other serial port could restart a board or key a radio."""
import glob, os, re, select, sys, termios, time

DEVICES, SYS = os.environ.get("GPS_DEVICES", "/dev"), os.environ.get("GPS_SYS", "/sys/class/tty")
UBLOX = "1546"

def usb_words(name):
    """The maker's number, and the names, of the USB device behind a serial port."""
    folder = os.path.realpath(f"{SYS}/{name}/device")
    for _ in range(4):
        if os.path.exists(folder + "/idVendor"):
            def read(part):
                try:
                    with open(f"{folder}/{part}", errors="replace") as f: return f.read().strip()
                except OSError: return ""
            return read("idVendor"), read("manufacturer") + " " + read("product")
        folder = os.path.dirname(folder)
    return "", ""

def receivers():
    ports = sorted(os.path.basename(p) for kind in ("ttyACM*", "ttyUSB*") for p in glob.glob(f"{DEVICES}/{kind}"))
    found = [p for p in ports for maker, words in [usb_words(p)] if maker == UBLOX or re.search(r"\b(GPS|GNSS|GLONASS)\b", words, re.I)]
    return found, len(ports) > len(found)

def position(line):
    """(latitude, longitude) from one line of the receiver, "none" for no fix yet, or None for any other line."""
    whole = re.fullmatch(r"\$(G[A-Z](RMC|GGA),[^*]*)\*([0-9A-Fa-f]{2})", line.strip())
    if not whole: return None
    check = 0
    for letter in whole[1]: check ^= ord(letter)
    if check != int(whole[3], 16): return None
    part = whole[1].split(",")
    at, fixed = (3, part[2] == "A") if whole[2] == "RMC" else (2, part[6] not in ("", "0"))
    if not fixed: return "none"
    def degrees(value, side):
        whole_part, minutes = divmod(float(value), 100)
        return (whole_part + minutes / 60) * (-1 if side in "SW" else 1)
    try: latitude, longitude = degrees(part[at], part[at + 1]), degrees(part[at + 2], part[at + 3])
    except (ValueError, IndexError): return None
    return (latitude, longitude) if abs(latitude) <= 90 and abs(longitude) <= 180 else None

def listen(name, seconds=4):
    port = os.open(f"{DEVICES}/{name}", os.O_RDONLY | os.O_NOCTTY | os.O_NONBLOCK)
    try:
        try:
            mode = termios.tcgetattr(port)
            mode[0] = mode[1] = mode[3] = 0
            mode[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
            mode[4] = mode[5] = termios.B9600
            termios.tcsetattr(port, termios.TCSANOW, mode)
        except termios.error: pass
        end, text, talks = time.monotonic() + seconds, b"", False
        while time.monotonic() < end:
            if not select.select([port], [], [], .5)[0]: continue
            try: text += os.read(port, 4096)
            except BlockingIOError: continue
            *lines, text = text[-8192:].split(b"\n")
            for line in lines:
                got = position(line.decode("ascii", "replace"))
                if got == "none": talks = True
                elif got: return got
        return "none" if talks else None
    finally: os.close(port)

def main():
    found, others = receivers()
    if not found: return "no-receiver" if not others else "not-gps"
    answers = []
    for name in found:
        try: got = listen(name)
        except OSError: got = None
        if isinstance(got, tuple): return f"{got[0]:.2f} {got[1]:.2f}"  # about a kilometer, which is plenty for weather
        answers.append(got)
    return "no-fix" if "none" in answers else "silent"

if __name__ == "__main__":
    print(main()); sys.stdout.flush()
GPS
  cat > /etc/systemd/system/pilibrary-gps.socket <<'UNIT'
[Unit]
Description=GPS position, for the Pi project library

[Socket]
ListenStream=/run/pi-library-gps.sock
SocketGroup=pi-library
SocketMode=0660
Accept=yes
MaxConnections=1

[Install]
WantedBy=sockets.target
UNIT
  cat > /etc/systemd/system/pilibrary-gps@.service <<'UNIT'
[Unit]
Description=GPS position, for the Pi project library
CollectMode=inactive-or-failed

[Service]
ExecStart=/usr/bin/python3 /opt/pi-library/gps-location.py
StandardInput=null
StandardOutput=socket
StandardError=journal
CapabilityBoundingSet=
NoNewPrivileges=yes
PrivateNetwork=yes
ProtectHome=yes
ProtectSystem=strict
TimeoutStartSec=30
UNIT
  systemctl daemon-reload
  systemctl enable pilibrary-gps.socket
  systemctl restart pilibrary-gps.socket
}
remove_gps() {
  remove_socket gps
  rm -f /opt/pi-library/gps-location.py
}

# Only root may change the Wi-Fi, so a fixed script does it. It can list, join and forget networks.
install_wifi() {
  root_script wifi-helper.py <<'WIFI'
"""Lists, joins and forgets Wi-Fi networks on this Pi through NetworkManager. It reads one
line of JSON, checks every part of it, and answers with one line. The password never appears
in a command, where other programs could see it, or in the log."""
import json, os, re, subprocess, sys, uuid

FOLDER = os.environ.get("CONNECTIONS", "/etc/NetworkManager/system-connections")

class Stop(Exception): pass

def nmcli(*words, wait=20):
    try: return subprocess.run(["nmcli", "-e", "no", *words], capture_output=True, text=True, errors="replace", stdin=subprocess.DEVNULL, timeout=wait, env={"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "LC_ALL": "C.UTF-8"})
    except FileNotFoundError: raise Stop("This Pi does not use NetworkManager, so its Wi-Fi can't be changed from here")
    except subprocess.TimeoutExpired: raise Stop("The Wi-Fi took too long to answer")

def ready():
    done = nmcli("-t", "-f", "TYPE,STATE", "device")
    if done.returncode: raise Stop("This Pi does not use NetworkManager, so its Wi-Fi can't be changed from here")
    states = [line.split(":", 1)[1] for line in done.stdout.splitlines() if line.startswith("wifi:")]
    if not states: raise Stop("No Wi-Fi was found on this Pi")
    if all(state == "unmanaged" for state in states): raise Stop("This Pi's Wi-Fi is managed by something else, so it can't be changed from here")
    if nmcli("radio", "wifi").stdout.strip() == "disabled" or all(state == "unavailable" for state in states): raise Stop("Wi-Fi is switched off on this Pi")

def saved():
    """Each saved network: its id, its name, and whether it is in use."""
    active = {line.split(":")[0] for line in nmcli("-t", "-f", "UUID,TYPE", "connection", "show", "--active").stdout.splitlines()}
    found = []
    for line in nmcli("-t", "-f", "UUID,TYPE", "connection", "show").stdout.splitlines():
        name, kind = line.split(":", 1)
        if kind != "802-11-wireless": continue
        about = nmcli("-g", "802-11-wireless.mode,802-11-wireless.ssid", "connection", "show", name).stdout.split("\n")
        if len(about) > 1 and about[0] in ("", "infrastructure") and about[1]: found.append({"id": name, "ssid": about[1], "on": name in active})
    return found

def kind_of(security):
    if not security or security == "--": return "open"
    if "802.1X" in security or "WPA" not in security: return "other"  # needs more than a password, or is too old to be safe
    return "wpa3" if "WPA3" in security and not re.search(r"WPA[12]", security) else "wpa"

def look(rescan):
    done = nmcli("-t", "-f", "SIGNAL,SECURITY,SSID", "device", "wifi", "list", "--rescan", rescan, wait=40)
    if done.returncode: raise Stop("The Wi-Fi could not be searched")
    near = {}
    for line in done.stdout.splitlines():
        parts = line.split(":", 2)
        if len(parts) < 3 or not parts[2].strip() or not parts[0].isdigit(): continue
        if int(parts[0]) > near.get(parts[2], {"signal": -1})["signal"]: near[parts[2]] = {"signal": int(parts[0]), "kind": kind_of(parts[1])}
    return near

def networks():
    ready()
    near, known = look("yes"), {}
    for one in saved(): known[one["ssid"]] = known.get(one["ssid"], False) or one["on"]
    every = [{"ssid": name, "signal": near.get(name, {}).get("signal"), "kind": near.get(name, {}).get("kind"), "saved": name in known, "on": known.get(name, False)} for name in {**near, **known}]
    every.sort(key=lambda n: (not n["on"], n["signal"] is None, not n["saved"], -(n["signal"] or 0), n["ssid"]))
    return {"networks": every[:40]}

def name_from(q):
    name = q.get("ssid")
    if type(name) is not str or not 1 <= len(name.encode()) <= 32 or not name.isprintable(): raise Stop("That network name can't be used")
    return name

def write(name, password, kind, hidden):
    """A NetworkManager file that only root can read. It is not used by itself until it has worked once."""
    new = str(uuid.uuid4())
    lines = ["[connection]", f"id=pi-library-{new[:8]}", f"uuid={new}", "type=wifi", "autoconnect=false", "", "[wifi]", "mode=infrastructure", "ssid=" + "".join(f"{b};" for b in name.encode())]
    if hidden: lines.append("hidden=true")
    if password: lines += ["", "[wifi-security]", "key-mgmt=" + ("sae" if kind == "wpa3" else "wpa-psk"), "psk=" + password.replace("\\", "\\\\").replace(" ", "\\s")]
    lines += ["", "[ipv4]", "method=auto", "", "[ipv6]", "method=auto", ""]
    path = f"{FOLDER}/pi-library-{new}.nmconnection"
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w") as f: f.write("\n".join(lines))
    return new, path

def drop(new, path):
    nmcli("connection", "delete", "uuid", new)
    try: os.unlink(path)
    except FileNotFoundError: pass

def start(which): return nmcli("-w", "45", "connection", "up", "uuid", which, wait=60)

def why(done):
    said = done.stderr + done.stdout
    if "ecrets were required" in said or "802.1X supplicant" in said: return "The password did not work"
    if "could not be found" in said: return "That network is out of reach"
    return "That network did not let this Pi in"

def join(q):
    name, password, hidden = name_from(q), q.get("password"), q.get("hidden") is True
    if password is not None and (type(password) is not str or not re.fullmatch(r"[ -~]{8,63}|[0-9A-Fa-f]{64}", password)): raise Stop("A Wi-Fi password has 8 to 63 letters, numbers or signs")
    ready()
    known = saved()
    before = next((one["id"] for one in known if one["on"]), None)
    mine = [one["id"] for one in known if one["ssid"] == name]
    new = path = None
    try:
        if mine and password is None: done = start(mine[0])
        else:
            kind = "wpa" if hidden else look("no").get(name, {}).get("kind", "wpa")
            if kind == "other": raise Stop("That network needs more than a password, so it can't be added here")
            if kind != "open" and password is None: raise Stop("That network needs a password")
            new, path = write(name, None if kind == "open" else password, kind, hidden)
            if nmcli("connection", "load", path).returncode: raise Stop("The network could not be saved")
            done = start(new)
        if done.returncode: raise Stop(why(done))
        if new:
            nmcli("connection", "modify", "uuid", new, "connection.autoconnect", "yes")
            for old in mine: nmcli("connection", "delete", "uuid", old)
    except (Stop, OSError) as error:
        if new: drop(new, path)
        back = ""
        if before:
            on = {one["id"] for one in saved() if one["on"]}
            back = ". Still on the network from before" if before in on or not start(before).returncode else ". The network from before did not come back either"
        raise Stop((str(error) if isinstance(error, Stop) else "The network could not be saved") + back)
    return {"joined": name}

def forget(q):
    name = name_from(q)
    ready()
    mine = [one for one in saved() if one["ssid"] == name]
    if any(one["on"] for one in mine): raise Stop("Connect to another network before you forget this one")
    for one in mine:
        if nmcli("connection", "delete", "uuid", one["id"]).returncode: raise Stop("That network could not be forgotten")
    return {"forgot": name}

def main():
    try:
        q = json.loads(sys.stdin.buffer.readline(2000))
        act = {"list": lambda q: networks(), "join": join, "forget": forget}[q["do"]]
    except (ValueError, KeyError, TypeError): answer = {"error": "That request was not understood"}
    else:
        try: answer = act(q)
        except Stop as error: answer = {"error": str(error)}
    print(json.dumps(answer), flush=True)

if __name__ == "__main__": main()
WIFI
  cat > /etc/systemd/system/pilibrary-wifi.socket <<'UNIT'
[Unit]
Description=Wi-Fi networks, set from the Pi project library

[Socket]
ListenStream=/run/pi-library-wifi.sock
SocketGroup=pi-library
SocketMode=0660
Accept=yes
MaxConnections=2

[Install]
WantedBy=sockets.target
UNIT
  cat > /etc/systemd/system/pilibrary-wifi@.service <<'UNIT'
[Unit]
Description=Wi-Fi networks, set from the Pi project library
CollectMode=inactive-or-failed

[Service]
ExecStart=/usr/bin/python3 /opt/pi-library/wifi-helper.py
StandardInput=socket
StandardOutput=socket
StandardError=journal
CapabilityBoundingSet=
NoNewPrivileges=yes
RestrictAddressFamilies=AF_UNIX AF_NETLINK
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=-/etc/NetworkManager/system-connections
RuntimeMaxSec=240
UNIT
  systemctl daemon-reload
  systemctl enable pilibrary-wifi.socket
  systemctl restart pilibrary-wifi.socket
}
remove_wifi() {
  remove_socket wifi
  rm -f /opt/pi-library/wifi-helper.py
}

# Starting without the desktop. It is off until you turn it on, and only a fixed script can change it.
install_boot() {
  root_script center-boot.sh <<'BOOT'
#!/usr/bin/env bash
# Chooses what this Pi shows when it starts: the desktop, or Command center without it. It reads
# one word, ignores anything else, and answers "ok" or the reason it will not. It never touches SSH.
set -uo pipefail
conf="${LIGHTDM_CONF:-/etc/lightdm/lightdm.conf}" etc="${LIBRARY_ETC:-/etc/pi-library}"
accounts="${ACCOUNTS:-/var/lib/AccountsService/users}" sessions="${SESSIONS:-/usr/share/wayland-sessions}"
mine=pi-command-center
owner=$(cat "$etc/command-center.owner" 2>/dev/null || true)
[ -n "$owner" ] || { echo "Install Command center again on this Pi first."; exit 0; }

# The last line that counts for a setting, as LightDM reads it. One with # in front does not count.
value() { sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*//p" "$conf" 2>/dev/null | tail -n 1; }
choose() {  # session name
  cp -p "$conf" "$conf.pi-library" &&  # a copy first, so that a full disk can't leave half a file
    sed -i "s/^[[:space:]]*autologin-session[[:space:]]*=.*/autologin-session=$1/" "$conf.pi-library" &&
    [ "$(sed -n 's/^autologin-session=//p' "$conf.pi-library" | tail -n 1)" = "$1" ] &&
    sync "$conf.pi-library" && mv "$conf.pi-library" "$conf" && return 0
  rm -f "$conf.pi-library"
  echo "The start-up setting could not be saved. Is the storage full?"
  return 1
}

word=
IFS= read -r -t 2 -n 16 word || true
case "$word" in
  on)
    if [ "$(value autologin-session)" = "$mine" ]; then echo ok; exit 0; fi
    if [ ! -e "$sessions/$mine.desktop" ]; then echo "Install Command center again on this Pi first."; exit 0; fi
    if [ "$(value autologin-user)" != "$owner" ]; then
      echo "This Pi does not sign in to its desktop by itself. Turn on Desktop Autologin in raspi-config first."; exit 0
    fi
    now=$(value autologin-session)
    if [ -z "$now" ] || [ ! -e "$sessions/$now.desktop" ]; then
      echo "This Pi's desktop is not the kind this works with. It needs the normal Raspberry Pi desktop, with Wayland."; exit 0
    fi
    if ! { echo "$now" > "$etc/command-center.session.new" && mv "$etc/command-center.session.new" "$etc/command-center.session"; }; then
      echo "The start-up setting could not be saved. Is the storage full?"; exit 0
    fi
    choose "$mine" || exit 0
    echo ok ;;
  off)
    before=$(cat "$etc/command-center.session" 2>/dev/null || true)
    if [ -z "$before" ] || [ ! -e "$sessions/$before.desktop" ]; then
      before=rpd-labwc; [ -e "$sessions/$before.desktop" ] || before=LXDE-pi-labwc
    fi
    if [ "$(value autologin-session)" = "$mine" ]; then choose "$before" || exit 0; fi
    # The sign-in screen remembers the last session too.
    if grep -qsx "XSession=$mine" "$accounts/$owner"; then sed -i "s/^XSession=$mine\$/XSession=$before/" "$accounts/$owner"; fi
    echo ok ;;
  desktop)
    # Ends only this account's own Command center window. Without the desktop under it, its session then opens the desktop.
    pkill -TERM -u "$owner" -f '^[^ ]*labwc -m -s /opt/pi-library/center-screen.sh$' ||
      pkill -TERM -u "$owner" -f 'user-data-dir=[^ ]*/pi-command-center( |$)' ||
      { echo "Command Center is not open on this Pi's screen."; exit 0; }
    echo ok ;;
  *) echo "That is not one of the choices." ;;
esac
BOOT
  root_script center-session.sh <<'SESSION'
#!/usr/bin/env bash
# What this Pi runs instead of the desktop when "Skip the desktop" is on: the same window manager,
# with the same screen, touch and keyboard settings, but with Command center and nothing else.
# When that ends, or can't start, the normal desktop opens.
logger -t pi-start "Start-up: signed in"
run="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/pi-command-center"
home="${XDG_CONFIG_HOME:-$HOME/.config}"
desktop=$(cat /etc/pi-library/command-center.session 2>/dev/null)
start=$(sed -n 's/^Exec=//p' "/usr/share/wayland-sessions/$desktop.desktop" 2>/dev/null | head -n 1)
[ -n "$start" ] || start=/usr/bin/labwc-pi

# The desktop's settings come along by links, but not its list of programs to start.
rm -rf "$run"
mkdir -p "$run/own/labwc" "$run/all/labwc"
for file in rc.xml environment environment.d; do
  if [ -e "$home/labwc/$file" ]; then ln -s "$home/labwc/$file" "$run/own/labwc/$file"; fi
  if [ -e "/etc/xdg/labwc/$file" ]; then ln -s "/etc/xdg/labwc/$file" "$run/all/labwc/$file"; fi
done
export PI_CENTER_HOME="${XDG_CONFIG_HOME:-}" PI_CENTER_DIRS="${XDG_CONFIG_DIRS:-}"
# shellcheck disable=SC2086  # the desktop's own command, with its words apart
env XDG_CONFIG_HOME="$run/own" XDG_CONFIG_DIRS="$run/all" $start -s /opt/pi-library/center-screen.sh
unset PI_CENTER_HOME PI_CENTER_DIRS

# The desktop opens Command center on top by itself, but not this time.
export PI_CENTER_DESKTOP=yes
# shellcheck disable=SC2086
exec $start
SESSION
  root_script center-screen.sh <<'SCREEN'
#!/usr/bin/env bash
# Runs inside the session without a desktop. When it is done, it ends that session, and the desktop opens.
if [ -n "$PI_CENTER_HOME" ]; then export XDG_CONFIG_HOME="$PI_CENTER_HOME"; else unset XDG_CONFIG_HOME; fi
if [ -n "$PI_CENTER_DIRS" ]; then export XDG_CONFIG_DIRS="$PI_CENTER_DIRS"; else unset XDG_CONFIG_DIRS; fi
unset PI_CENTER_HOME PI_CENTER_DIRS
logger -t pi-start "Start-up: the screen is ready"
if command -v kanshi >/dev/null; then kanshi & fi  # turns and sizes the screen the way you set it
# Screen blanking, if you turned it on in the Pi's own settings.
grep -hs '^swayidle ' "${XDG_CONFIG_HOME:-$HOME/.config}/labwc/autostart" | sh &
fast=0
while [ "$fast" -lt 3 ]; do
  began=$SECONDS
  /usr/local/bin/pi-command-center --straight
  case $? in 0|3) break ;; esac  # closed by you, or it never answered
  # A crash: open it again, but not for ever.
  if [ $((SECONDS - began)) -lt 60 ]; then fast=$((fast + 1)); else fast=0; fi
  sleep 1
done
kill -TERM "$LABWC_PID"
SCREEN
  chmod 755 /opt/pi-library/center-session.sh /opt/pi-library/center-screen.sh
  cat > /usr/local/bin/pi-boot <<'PROGRAM'
#!/usr/bin/env bash
# Chooses what this Pi shows when it starts, from any terminal, also over SSH:
#   pi-boot center    straight into Command center, without the desktop
#   pi-boot desktop   the desktop first, as usual
#   pi-boot times     how many seconds each step of the last start took
#   pi-boot           says which one it is
now() { if grep -qs '^[[:space:]]*autologin-session[[:space:]]*=[[:space:]]*pi-command-center[[:space:]]*$' /etc/lightdm/lightdm.conf; then echo "Next start: straight into Command center"; else echo "Next start: the desktop first"; fi; }
case "${1:-}" in
  center) word=on ;;
  desktop) word=off ;;
  times)
    echo "Seconds since Linux began to load:"
    # The first time each step happened. Later ones are from updates and from opening it again.
    journalctl -b -q --no-pager -o short-monotonic SYSLOG_IDENTIFIER=pi-start + _SYSTEMD_UNIT=pi-command-center.service |
      sed -n 's/^\[ *\([0-9]*\)\.[0-9]*\].*Start-up: \(.*\)$/\1 \2/p' | awk '{s = $1; $1 = ""} !seen[$0]++ {printf "%5d %s\n", s, $0}'
    main=$(systemctl show -P MainPID pi-command-center.service)
    if [ "${main:-0}" -gt 0 ]; then
      echo "Processor time Command center has used so far, in all and for its busiest jobs:"
      ps -o time=,comm= -p "$main"
      ps -L -o time=,comm= -p "$main" | sort -r | head -n 6
    fi
    exit ;;
  "") now; exit ;;
  *) sed -n '2,6s/^# \{0,1\}//p' "$0"; exit 1 ;;
esac
answer=$(echo "$word" | sudo bash /opt/pi-library/center-boot.sh)
if [ "$answer" != ok ]; then echo "${answer:-That did not work.}" >&2; exit 1; fi
now
echo "It counts from the next restart:  sudo reboot"
PROGRAM
  chmod 755 /usr/local/bin/pi-boot
  cat > /usr/share/wayland-sessions/pi-command-center.desktop <<'ENTRY'
[Desktop Entry]
Type=Application
Name=Command center without the desktop
Exec=/opt/pi-library/center-session.sh
ENTRY
  cat > /usr/share/applications/pi-command-center.desktop <<'ENTRY'
[Desktop Entry]
Type=Application
Name=Command Center
Comment=The dashboard for all your Pis
Exec=/usr/local/bin/pi-command-center --now
Icon=computer
Terminal=false
Categories=Utility;
ENTRY
  chmod 644 /usr/share/wayland-sessions/pi-command-center.desktop /usr/share/applications/pi-command-center.desktop
  cat > /etc/systemd/system/pilibrary-boot.socket <<'UNIT'
[Unit]
Description=What this Pi shows when it starts, set from the Pi project library

[Socket]
ListenStream=/run/pi-library-boot.sock
SocketGroup=pi-library
SocketMode=0660
Accept=yes
MaxConnections=1

[Install]
WantedBy=sockets.target
UNIT
  cat > /etc/systemd/system/pilibrary-boot@.service <<'UNIT'
[Unit]
Description=What this Pi shows when it starts, set from the Pi project library
CollectMode=inactive-or-failed

[Service]
ExecStart=/bin/bash /opt/pi-library/center-boot.sh
StandardInput=socket
StandardOutput=socket
StandardError=journal
CapabilityBoundingSet=CAP_KILL CAP_DAC_OVERRIDE CAP_FOWNER CAP_CHOWN
NoNewPrivileges=yes
PrivateNetwork=yes
ProtectHome=yes
ProtectSystem=strict
ReadWritePaths=/etc/lightdm /etc/pi-library -/var/lib/AccountsService
UNIT
  # The browser is large, and a memory card is slow. Reading it while the rest still starts saves waiting later.
  root_script warm-browser.sh <<'WARM'
#!/usr/bin/env bash
# Reads the browser's files once, so that they are in memory when the screen needs them. It changes nothing.
grep -qs '^[[:space:]]*autologin-session[[:space:]]*=[[:space:]]*pi-command-center[[:space:]]*$' "${LIGHTDM_CONF:-/etc/lightdm/lightdm.conf}" || exit 0
for folder in /usr/lib/chromium /usr/lib/chromium-browser; do
  if [ -d "$folder" ]; then find "$folder" -maxdepth 1 -type f -size +64k ! -name '*crashpad*' -exec cat {} + > /dev/null; fi
done
echo "Start-up: the browser is in memory"
WARM
  cat > /etc/systemd/system/pilibrary-warm.service <<'UNIT'
[Unit]
Description=Browser files read early, for the Pi project library

[Service]
ExecStart=/bin/bash /opt/pi-library/warm-browser.sh
SyslogIdentifier=pi-start
DynamicUser=yes
Nice=10
IOSchedulingClass=idle
CapabilityBoundingSet=
PrivateNetwork=yes
ProtectHome=yes

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  systemctl enable pilibrary-warm.service
  systemctl enable pilibrary-boot.socket
  systemctl restart pilibrary-boot.socket
}
# The normal desktop start comes back before anything it needs is removed.
remove_boot() {
  if [ -e /opt/pi-library/center-boot.sh ]; then
    if [ "$(echo off | bash /opt/pi-library/center-boot.sh)" != ok ]; then
      fail "the normal desktop start could not be put back, so nothing was removed. Is the storage full?"
    fi
  fi
  remove_socket boot
  systemctl disable --now pilibrary-warm.service 2>/dev/null || true
  rm -f /etc/systemd/system/pilibrary-warm.service /opt/pi-library/warm-browser.sh
  rm -f /opt/pi-library/center-boot.sh /opt/pi-library/center-session.sh /opt/pi-library/center-screen.sh /usr/local/bin/pi-boot \
    /usr/share/wayland-sessions/pi-command-center.desktop /usr/share/applications/pi-command-center.desktop /etc/pi-library/command-center.session
}

[ "$(id -u)" -eq 0 ] || exec sudo bash "$0" "$@"
owner="${SUDO_USER:-root}"
[ "$owner" != root ] || fail "run this from your normal account, not as root."
home=$(getent passwd "$owner" | cut -d: -f6)
autostart="$home/.config/labwc/autostart"
opener=/usr/local/bin/pi-command-center
keys=/usr/local/bin/pi-ecoflow
ecobee=/usr/local/bin/pi-ecobee
arlo=/usr/local/bin/pi-arlo
calendar=/usr/local/bin/pi-calendar
as_owner() { sudo -u "$owner" -H "$@"; }

if [ "${1:-}" = --uninstall ]; then
  say "Removing it, with its list of Pis"
  remove_boot
  remove_service
  remove_brightness
  remove_gps
  remove_wifi
  remove_updater
  rm -f "$opener" "$keys" "$ecobee" "$arlo" "$calendar" /opt/pi-library/dash.min.js
  as_owner rm -rf "$home/.config/pi-library"
  if [ -e "$autostart" ]; then sed -i '/pi-command-center/d' "$autostart"; fi
  as_owner rm -rf "$home/.config/pi-command-center"
  as_owner rm -f "$(as_owner xdg-user-dir DESKTOP 2>/dev/null || echo "$home/Desktop")/pi-command-center.desktop"
  say "Removed. The normal desktop is back after the next restart. The control panels on your other Pis are unchanged."
  exit 0
fi

say "Installing the command center"
need_pi_os
add_packages python3 python3-dateutil tzdata curl openssl avahi-daemon
password=$(sed -n 's/^PASSWORD=//p' "/etc/pi-library/$id.env" 2>/dev/null || true)
password="${password:-$(od -An -N5 -tx1 /dev/urandom | tr -d ' \n')}"
token=$(sed -n 's/^SCREEN_TOKEN=//p' "/etc/pi-library/$id.env" 2>/dev/null || true)
token="${token:-$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')}"
(umask 077; printf 'PASSWORD=%s\nPORT=8081\nSCREEN_TOKEN=%s\n' "$password" "$token" > "/etc/pi-library/$id.env")
chmod 600 "/etc/pi-library/$id.env"
echo "$owner" > "/etc/pi-library/$id.owner"  # updates from the screen need it

install_updater
install_brightness
install_gps
install_wifi
# The player for live video of Arlo cameras. Everything else works without it.
player=/opt/pi-library/dash.min.js
player_sum=b33e35275a6013ba0b702f9f5301f7197c3a1b3b83f48c797540d32a0979c89a
if ! echo "$player_sum  $player" | sha256sum -c --status 2>/dev/null; then
  install -d -m 755 /opt/pi-library
  if curl -fsSL --max-time 120 "${PI_LIBRARY_URL:-https://raw.githubusercontent.com/danijuan4/pi-project-library/main}/dash.min.js" -o "$player.new" && echo "$player_sum  $player.new" | sha256sum -c --status; then
    chmod 644 "$player.new"; mv "$player.new" "$player"
  else
    rm -f "$player.new"
    say "The player for live camera video could not be downloaded. Everything else works, and the next update tries again."
  fi
fi
install_service "Command center" no-pins pi-library <<'PYTHON'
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
VERSION = "2.3"  # goes up with every release of this project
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
APP = "command-center"
import email.utils, http.client, http.cookiejar, math, secrets, struct, urllib.error, urllib.parse, urllib.request, uuid

SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "center.json")
lock = threading.RLock()
config = {"pis": [], "next": 1, "updates": {}, "brightness": 100, "settings": {}, "place": {}}  # updates: Pi id -> how its last update went
rebooting = {}  # Pi id -> when it was asked
updating = {}  # Pi id -> when its control panel was last seen updating itself
running = set()  # Pi ids with an update going on
seen = {}  # Pi id -> {"state": its panel's last answer, "error": ...}

open_pis = {}  # address -> when it was last found to have no encryption yet
known_keys = {}  # certificate -> its public key, both as fingerprints
no_check = ssl.create_default_context(); no_check.check_hostname = False; no_check.verify_mode = ssl.CERT_NONE  # its key is checked instead

def key_of(certificate):
    """The fingerprint of the public key inside a certificate."""
    name = hashlib.sha256(certificate).hexdigest()
    if name not in known_keys:
        done = subprocess.run(["openssl", "x509", "-inform", "DER", "-pubkey", "-noout"], input=certificate, capture_output=True, timeout=20)
        if done.returncode or not done.stdout: raise Bad("That Pi's certificate could not be read.")
        known_keys[name] = hashlib.sha256(done.stdout).hexdigest()
    return known_keys[name]

def connect(pi):
    """An encrypted connection to another Pi. Its key is remembered the first time, and has to be the same from then on."""
    host, port = pi["address"].rsplit(":", 1)
    plain = http.client.HTTPConnection(host, int(port), timeout=5)
    if not pi.get("key") and time.monotonic() - open_pis.get(pi["address"], -1e9) < 60: return plain, None
    line = http.client.HTTPSConnection(host, int(port), timeout=5, context=no_check)
    try: line.connect()
    except (ssl.SSLError, ConnectionResetError, TimeoutError):  # an old panel may also just wait
        # Only a control panel from before encryption, and never one that has used it.
        if pi.get("key") and not isinstance(sys.exc_info()[1], ssl.SSLError): raise  # it may just be off
        if pi.get("key"): raise Bad("This Pi stopped using encryption, so its password was not sent. Remove it and add it again if you reinstalled it.")
        open_pis[pi["address"]] = time.monotonic()
        return plain, None
    key = key_of(line.sock.getpeercert(True))
    if pi.get("key", key) != key:
        line.close()
        raise Bad("This does not look like the same Pi as before, so its password was not sent. If you reinstalled it, remove it and add it again.")
    return line, key

def ask(pi, path, body=None):
    """Talk to the control panel on another Pi."""
    login = base64.b64encode(("pi:" + pi["password"]).encode()).decode()
    try:
        line, key = connect(pi)
        try:
            line.request("GET" if body is None else "POST", "/" + path, None if body is None else json.dumps(body), {"Authorization": "Basic " + login, "X-Panel": "1"})
            answer = line.getresponse(); code, raw = answer.status, answer.read(1000000)
        finally: line.close()
        if key is None and code == 403: open_pis.pop(pi["address"], None)  # updated since, so use encryption next time
        if code == 404: raise Bad("Install Control panel again on that Pi to use this.")
        if code == 401: raise Bad("The password is not right.")
        if code == 429: raise Bad("Too many wrong passwords. Try again in five minutes.")
        value = json.loads(raw) if code in (200, 400) else None
    except (OSError, ValueError, http.client.HTTPException, subprocess.SubprocessError): raise Bad("Not answering. Is it on, with the control panel installed?")
    if code == 400 and isinstance(value, dict) and "error" in value: raise Bad(str(value["error"]))
    if code != 200: raise Bad(f"Unexpected answer ({code}).")
    if not isinstance(value, dict) or "devices" not in value or not isinstance(value.get("system"), dict): raise Bad("That is not a control panel, or it needs updating.")
    if key and not pi.get("key"): pi["key"] = key; pi["new_key"] = True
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
    except Exception as error:  # an answer nobody expected, which must not stop the asking
        result = {"state": None, "error": "Its answer could not be read."}
        if (seen.get(pi["id"]) or {}).get("error") != result["error"]: print("odd answer:", type(error).__name__, flush=True)  # once, not every time
    with lock:
        if pi in config["pis"]:
            seen[pi["id"]] = result
            if result["state"] and (result["state"]["system"].get("app") or {}).get("state") == "running": updating[pi["id"]] = time.monotonic()
            elif result["state"]: updating.pop(pi["id"], None)
            changed = pi.pop("new_key", False)
            if result["state"] and use_machine_name(pi, result["state"]["system"]) or changed:
                try: save(SAVE, config)
                except OSError as error: print("could not save:", error, flush=True)
            if result["state"]: remember(pi["id"], result["state"]["system"])

def watch(pi):
    """Each Pi has its own watcher, so one that is off does not slow down the rest."""
    while True:
        with lock:
            if pi not in config["pis"]: return
        try: look(pi)
        except Exception as error:  # its watcher goes on
            print("odd answer:", type(error).__name__, flush=True)
            time.sleep(60)
        with lock: error = seen.get(pi["id"], {}).get("error") or ""
        time.sleep(60 if error.startswith(("The password", "Too many")) else 2)  # guessing again would only lock this Pi out

def address_from(q):
    address = str(q.get("address") or "").strip().lower().removeprefix("http://").removeprefix("https://").rstrip("/")
    if not re.fullmatch(r"[a-z0-9.-]+(:\d{1,5})?", address): raise Bad("Give the Pi's address, such as garage.local or 192.168.1.20.")
    return address if ":" in address else address + ":8080"

def edit_pi(q):
    """Changes a Pi's name, address or password. A new address has to be the same Pi, so its saved password can't go to another one."""
    address, password = address_from(q), str(q.get("password") or "").strip()
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("id")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    new = {**pi, "name": text(q.get("name"), pi["name"]), "address": address, "password": password or pi["password"]}
    if any(p["address"] == address and p["id"] != pi["id"] for p in config["pis"]): raise Bad("Another Pi here already has that address.")
    answer = None
    if password or address != pi["address"]:
        if not password and not pi.get("key"): raise Bad("Type its password too, because the address changed.")
        answer = ask(new, "state")
        use_machine_name(new, answer["system"])
    new.pop("new_key", None)
    with lock:
        if pi not in config["pis"]: raise Bad("That Pi is no longer here.")
        pi.update(new)
        if answer: seen[pi["id"]] = {"state": answer, "error": None}
        save(SAVE, config)

def add_pi(q):
    address = address_from(q)
    pi = {"name": text(q.get("name"), "Pi"), "address": address, "password": str(q.get("password") or "").strip()}
    answer = ask(pi, "state")
    use_machine_name(pi, answer["system"])
    pi.pop("new_key", None)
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

def move_pi(q):
    """Moves a Pi one place up (-1) or down (1) in the list, which is the order on every tab."""
    by = q.get("by")
    if by not in (-1, 1): raise Bad("A Pi moves up or down one place at a time.")
    with lock:
        pis = config["pis"]
        at = next((i for i, p in enumerate(pis) if p["id"] == q.get("id")), None)
        if at is None: raise Bad("That Pi is no longer here.")
        if not 0 <= at + by < len(pis): return  # already first or last
        pis[at], pis[at + by] = pis[at + by], pis[at]
        save(SAVE, config)

# What the Settings page can choose. The first choice is what you get until you change it.
SETTINGS = {"power": (True, False), "network": (True, False), "starlink": (False, True), "thermostat": (False, True), "cameras": (False, True), "unit": (None, "F", "C"), "clock": (24, 12), "idle": (0, 5, 15, 30), "standby": (0, 1, 5, 15), "scene": ("plain", "still", "moving"),
            "theme": ("red", "midnight", "daylight", "blue", "green", "purple", "orange", "gray", "matrix", "space", "aurora", "ocean", "campfire"), "motion": (True, False), "glass": (False, True), "detail": (False, True), "gps": (False, True), "live": ("full", "all"), "layout": ("tabs", "widgets"), "trends": (True, False), "minutes": (False, True), "record": (True, False)}

def setting(name): return config["settings"].get(name, SETTINGS[name][0])

def set_setting(q):
    name, value = q.get("name"), q.get("value")
    if name not in SETTINGS or not any(type(value) is type(choice) and value == choice for choice in SETTINGS[name]): raise Bad("That is not one of the choices.")
    with lock:
        config["settings"][name] = value
        save(SAVE, config)
    if name == "thermostat": heat_wake.set()
    if name == "cameras": arlo_hang_up(); arlo_wake.set()
    if name == "gps":
        gps_seen.update(where=None, at=-1e9, tried=-1e9, problem=None)
        weather_wake.set()

TABS = ("pis", "power", "network", "starlink", "thermostat", "cameras")

def tab_order():
    """The tabs from left to right. One that is new in this version goes last."""
    saved = [t for t in config.get("tabs", []) if t in TABS]
    return saved + [t for t in TABS if t not in saved]

def move_tab(q):
    """Moves a tab some places left (below 0) or right."""
    by = q.get("by")
    if type(by) is not int or not 0 < abs(by) < len(TABS): raise Bad("A tab can't move that far.")
    with lock:
        tabs = tab_order()
        if q.get("tab") not in tabs: raise Bad("That tab is not here.")
        at = tabs.index(q["tab"])
        if not 0 <= at + by < len(tabs): return  # already first or last
        tabs.insert(at + by, tabs.pop(at))
        config["tabs"] = tabs
        save(SAVE, config)

def name_tab(q):
    """Gives a tab, and its widget, another name. An empty one brings back its own."""
    name = q.get("name")
    if q.get("tab") not in TABS: raise Bad("That tab is not here.")
    if type(name) is not str: raise Bad("Type a name.")
    name = " ".join(name.split())
    if len(name) > 20 or not name.isprintable(): raise Bad("A name can have up to 20 letters.")
    with lock:
        names = {t: n for t, n in config.get("names", {}).items() if t != q["tab"]}
        if name: names[q["tab"]] = name
        config["names"] = names
        save(SAVE, config)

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

def update_center(q):
    """Updates Command center on another Pi that has it, through that Pi's Control panel."""
    with lock: pi = next((p for p in config["pis"] if p["id"] == q.get("pi")), None)
    if not pi: raise Bad("That Pi is no longer here.")
    answer = ask(pi, "update-center", {})
    with lock: seen[pi["id"]] = {"state": answer, "error": None}

def still_rebooting(pi_id, now):
    """From the tap until the Pi answers again. Gives up if it never went off, or stays off."""
    if pi_id not in rebooting: return False
    waited = time.monotonic() - rebooting[pi_id]
    back = now["state"] and (now["state"]["system"]["up"] < waited or waited > 45)
    if back or waited > 300: del rebooting[pi_id]; return False
    return True

# An EcoFlow power station, read through EcoFlow's developer service. This only ever reads.
ECOFLOW_HOSTS = ["https://api.ecoflow.com", "https://api-a.ecoflow.com", "https://api-e.ecoflow.com"]  # global, US, Europe
ECOFLOW_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "ecoflow.json")
ECOFLOW_EVERY = 60  # seconds
ecoflow_lock = threading.RLock()
ecoflow = {}  # the keys, the host that accepts them, and which power station; never sent to the page
ecoflow_seen = {"reading": None, "at": 0, "online": True, "error": None}

class EcoFlowError(Exception):
    def __init__(self, code, words): super().__init__(words); self.code = code

def ecoflow_get(login, path, params={}):
    """A signed request: HMAC-SHA256 over the sorted parameters, then the key, a random number and the time."""
    query = "&".join(f"{k}={params[k]}" for k in sorted(params))
    head = {"accessKey": login["access"], "nonce": str(secrets.randbelow(900000) + 100000), "timestamp": str(int(time.time() * 1000))}
    signed = "&".join(([query] if query else []) + [f"{k}={v}" for k, v in head.items()])
    head["sign"] = hmac.new(login["secret"].encode(), signed.encode(), hashlib.sha256).hexdigest()
    try:
        with urllib.request.urlopen(urllib.request.Request(f"{login['host']}/iot-open/sign/{path}" + ("?" + query if query else ""), headers=head), timeout=10) as answer:
            value = json.loads(answer.read(2000000))
    except urllib.error.HTTPError as error: raise EcoFlowError("http", f"EcoFlow's service answered with error {error.code}.")
    except (OSError, ValueError): raise EcoFlowError("offline", "EcoFlow's service can't be reached. Check the internet connection.")
    code = str(value.get("code")) if isinstance(value, dict) else "?"
    if code == "0": return value.get("data")
    if code == "1006": raise EcoFlowError(code, "EcoFlow is not sharing this power station's data with its developer service (error 1006).")
    if code in ("8513", "8521"): raise EcoFlowError(code, f"EcoFlow did not accept the keys (error {code}). Check that both were copied in full.")
    raise EcoFlowError(code, f"EcoFlow answered with error {code}: {str(value.get('message') if isinstance(value, dict) else '')[:100]}")

def ecoflow_devices(login):
    data = ecoflow_get(login, "device/list")
    return [d for d in data if isinstance(d, dict) and d.get("sn")] if isinstance(data, list) else []

def ecoflow_name(device): return str(device.get("deviceName") or device.get("productName") or "EcoFlow")[:40]

def is_max_plus(device):
    names = f"{device.get('productName')} {device.get('deviceName')}".lower().replace(" ", "")
    return "delta3maxplus" in names or str(device["sn"]).upper().startswith("D3M")

def set_ecoflow(q):
    login = {"access": str(q.get("access") or "").strip(), "secret": str(q.get("secret") or "").strip()}
    if not all(re.fullmatch(r"[!-~]{8,200}", v) for v in login.values()): raise Bad("Give both EcoFlow keys, copied in full.")
    refused, others = None, []
    for host in ECOFLOW_HOSTS:  # a key only works in the region it was made for
        login["host"] = host
        try: devices = ecoflow_devices(login)
        except EcoFlowError as error:
            if refused is None or error.code in ("8513", "8521"): refused = error
            continue
        station = next((d for d in devices if is_max_plus(d)), None)
        if station: break
        others += [ecoflow_name(d) for d in devices]; refused = refused if others else EcoFlowError("empty", "The keys work, but EcoFlow lists no devices for them. Use the same account as in the EcoFlow app.")
    else:
        raise Bad("There is no Delta 3 Max Plus on this EcoFlow account. It has: " + ", ".join(others[:5]) if others else str(refused))
    login.update(sn=str(station["sn"]), name=ecoflow_name(station))
    with ecoflow_lock:
        save(ECOFLOW_SAVE, login); os.chmod(ECOFLOW_SAVE, 0o600)
        ecoflow.clear(); ecoflow.update(login)
        ecoflow_seen.update(reading=None, at=0, online=True, error=None)
    look_at_ecoflow()

def remove_ecoflow(_):
    with ecoflow_lock:
        ecoflow.clear()
        if os.path.exists(ECOFLOW_SAVE): os.remove(ECOFLOW_SAVE)

def ecoflow_reading(data):
    """Field names and state numbers as EcoFlow gives them for the Delta 3 Max Plus."""
    def get(key, low, high):
        v = data.get(key)
        return v if isinstance(v, (int, float)) and not isinstance(v, bool) and low <= v <= high else None
    watts = lambda key: None if get(key, -20000, 20000) is None else round(abs(data[key]))
    way = {0: "idle", 1: "discharging", 2: "charging"}.get(data.get("cmsChgDsgState"))
    left = get({"charging": "cmsChgRemTime", "discharging": "cmsDsgRemTime"}.get(way, ""), 1, 60000)
    solar = [w for w in (watts("powGetPv"), watts("powGetPv2")) if w is not None]
    level = get("cmsBattSoc", 0, 100)
    out, dc = watts("powOutSumW"), watts("powGet12v")
    ports = [w for w in map(watts, ("powGetTypec1", "powGetTypec2", "powGetTypec3", "powGetQcusb1", "powGetQcusb2")) if w is not None]
    usb = sum(ports) if ports else None
    # The AC outlets have no field of their own: they are what is left of the total. Without the other two that would be a guess.
    ac = max(0, out - dc - usb) if None not in (out, dc, usb) else None
    return {"battery": None if level is None else round(level), "way": way, "minutes": left, "in": watts("powInSumW"), "out": out, "ac": ac, "usb": usb, "dc": dc,
            "wall": watts("powGetAcIn"), "solar": sum(solar) if solar else None}

def look_at_ecoflow():
    with ecoflow_lock: login = dict(ecoflow)
    if not login: return
    try:
        # EcoFlow keeps repeating the last reading of a power station that is off, so check that first.
        device = next((d for d in ecoflow_devices(login) if str(d["sn"]) == login["sn"]), None)
        if not device: raise EcoFlowError("gone", "This power station is no longer on the EcoFlow account.")
        data = ecoflow_get(login, "device/quota/all", {"sn": login["sn"]})
        if not isinstance(data, dict) or "cmsBattSoc" not in data: raise EcoFlowError("empty", "EcoFlow has no readings for this power station yet.")
        found = {"reading": ecoflow_reading(data), "at": time.time(), "online": str(device.get("online", 1)) == "1", "error": None}
    except EcoFlowError as error: found = {"error": str(error)}
    with ecoflow_lock:
        if ecoflow.get("sn") == login["sn"]: ecoflow_seen.update(found)

def watch_ecoflow():
    while True:
        try:
            if setting("power"): look_at_ecoflow()  # not while its tab is hidden
        except Exception as error: print("ecoflow:", type(error).__name__, flush=True)
        time.sleep(ECOFLOW_EVERY)

def ecoflow_state():
    with ecoflow_lock:
        if not ecoflow: return None
        seen = dict(ecoflow_seen)
        fresh = time.time() - seen["at"] < 300  # an old reading would only mislead
        return {"name": ecoflow["name"], "reading": seen["reading"] if fresh and seen["online"] else None,
                "at": time.strftime("%H:%M", time.localtime(seen["at"])) if seen["at"] else None,
                "problem": seen["error"] or (None if seen["online"] else "Off, or not connected to the internet.")}

# Whether the internet is reachable from here. It opens a connection to two well-known
# addresses and closes it again, so nothing about this home is sent.
INTERNET = [("1.1.1.1", 443), ("8.8.8.8", 443)]
INTERNET_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "internet.json")
INTERNET_EVERY = 10  # seconds
internet = {"since": None, "drop": None, "back": None}  # when watching began, and the last time it dropped and came back
internet_now = {"up": None, "ms": None, "router": None}

def knock_on(address, timeout=3):
    """Milliseconds until it answers, or None. A refusal is an answer too."""
    began = time.monotonic()
    try: socket.create_connection(address, timeout).close()
    except ConnectionRefusedError: pass
    except OSError: return None
    return max(1, round((time.monotonic() - began) * 1000))

def check_internet():
    # Two rounds before calling it down, because Wi-Fi loses a moment now and then.
    for wait in (0, 2):
        time.sleep(wait)
        ms = next((ms for ms in map(knock_on, INTERNET) if ms), None)
        if ms: break
    router = None
    if not ms:
        gate = default_route()[1]
        router = "none" if not gate else "up" if any(knock_on((gate, port), 2) for port in (53, 80, 443)) else "down"
    now = int(time.time())
    before = dict(internet)
    if not internet["since"]: internet["since"] = now
    if not ms and (not internet["drop"] or internet["back"]): internet.update(drop=now, back=None)
    if ms and internet["drop"] and not internet["back"]: internet["back"] = now
    internet_now.update(up=bool(ms), ms=ms, router=router)
    if internet != before: save(INTERNET_SAVE, internet)

def watch_internet():
    while True:
        try: check_internet()
        except Exception as error: print("internet:", error, flush=True)
        time.sleep(INTERNET_EVERY)

def internet_state():
    def when(t):
        if not t: return None
        d = time.localtime(t)
        return ("Today" if d[:3] == time.localtime()[:3] else time.strftime("%b ", d) + str(d.tm_mday)) + time.strftime(" %H:%M", d)
    drop, back = internet["drop"], internet["back"]
    return {**internet_now, "since": when(internet["since"]), "drop": when(drop), "minutes": None if not drop else round(((back or time.time()) - drop) / 60, 1), "over": bool(back)}

# How bright this Pi's own screen is. Ribbon screens have a light that Linux can dim. For
# any other screen the page darkens its own picture instead.
BACKLIGHTS, BRIGHTNESS_SOCKET = "/sys/class/backlight", RUN + "/pi-library-brightness.sock"
brightness_turn = threading.Lock()  # one change at a time, so the last one wins
asleep = {"from": None}  # how bright the screen was before it dimmed itself, or None while it is awake

def backlight():
    """How bright the screen's light is, in percent. None if it can't be changed from here."""
    if not os.path.exists(BRIGHTNESS_SOCKET): return None
    for light in sorted(glob.glob(BACKLIGHTS + "/*")):
        try:
            with open(light + "/brightness") as now, open(light + "/max_brightness") as most: return max(1, min(100, round(100 * int(now.read()) / int(most.read()))))
        except (OSError, ValueError, ZeroDivisionError): pass
    return None

def screen_state():
    light, before = backlight(), asleep["from"]
    return {"level": before or light or config["brightness"], "light": light is not None, "asleep": before is not None}

def send_brightness(level):
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(4); s.connect(BRIGHTNESS_SOCKET); s.sendall(f"{level}\n".encode()); answer = s.recv(500).decode(errors="replace").strip()
    except OSError as error: raise Bad(f"The brightness could not be changed ({error.strerror or error}).")
    if answer != "ok": raise Bad(answer or "The brightness could not be changed.")

def set_brightness(q):
    level = q.get("level")
    if type(level) is not int or not 10 <= level <= 100: raise Bad("Brightness goes from 10 to 100.")
    with brightness_turn:
        if backlight() is not None: send_brightness(level)
        asleep["from"] = None
        with lock:
            config["brightness"] = level
            if q.get("done"): save(SAVE, config)  # not at every step of the slider, to spare the SD card

def set_sleep(q):
    """Dims the screen when nobody has touched it for a while, and brings it back."""
    if type(q.get("on")) is not bool: raise Bad("The screen is either asleep or awake.")
    with brightness_turn:
        light, before = backlight(), asleep["from"]
        if q["on"] == (before is not None): return
        if light is not None: send_brightness(10 if q["on"] else before)
        asleep["from"] = (light or config["brightness"]) if q["on"] else None

def restore_brightness():
    """Not every screen remembers its brightness when the Pi restarts."""
    for _ in range(10):
        if backlight() is not None: break
        time.sleep(3)  # the screen may show up after this program
    else: return
    try:
        if config["brightness"] != 100 or backlight() <= 10: send_brightness(config["brightness"])
    except Bad as error: print("brightness:", error, flush=True)

# Reads a Starlink dish over its own network. SpaceX does not document this. The field numbers
# are from the dish's own description of its messages, and stayed the same in all 93 software
# versions from October 2024 to November 2026.
STARLINK_DISH = "http://192.168.100.1:9200"
STARLINK_EVERY = 5  # seconds
# The one request this program can send: "get status". The dish also takes commands, but none are here.
STARLINK_ASK = b"\0\0\0\0\3" + b"\xe2\x3e\x00"
STARLINK_DOWN = {1: "The dish is starting up", 2: "The dish is stowed", 3: "The dish is too hot and has shut down", 4: "Searching for satellites", 5: "No satellites in view", 6: "Something blocks the dish's view",
                 7: "No signal from the satellite", 8: "The satellite link is up, but nothing answers", 9: "The dish is moving into position", 10: "Testing the cable", 11: "The dish is asleep", 13: "Searching the sky", 14: "The dish is not allowed to transmit"}
STARLINK_REFUSED = {2: "No active Starlink account", 3: "Too far from the service address", 4: "Not allowed at sea on this plan", 6: "Starlink does not work in this country", 7: "The plan's data is used up", 8: "Service is off in this area", 10: "Roaming is not allowed here on this plan",
                    11: "The dish does not know where it is", 12: "The Starlink account is disabled", 13: "The dish's software is too old", 14: "Moving too fast for this plan", 16: "Starlink does not work in this area", 17: "Outside the plan's home region"}
STARLINK_ALERTS = {1: "The dish's motors are stuck", 2: "The dish is too hot and has shut down", 3: "The dish is hot and has slowed down", 5: "The dish is not standing upright", 6: "Slow network cable", 18: "Slow network cable", 10: "The power supply is hot and has slowed down",
                   12: "Moving, but the plan does not allow it", 15: "Moving too fast for this plan", 17: "The signal is weaker than expected", 20: "Water in the dish", 21: "Water in the router", 23: "The network cable is not connected"}
STARLINK_NOTES = {8: "A software update is waiting for a restart", 9: "Heating to melt snow", 11: "Saving power"}
starlink_seen = {"reading": None, "at": 0, "error": None}  # "at" counts from when the Pi started

class StarlinkError(Exception): pass

def message(data):
    """The fields of one protobuf message: number -> value. Numbers stay as they are, the rest is bytes."""
    fields, at = {}, 0
    def number():
        nonlocal at
        value = shift = 0
        while True:
            byte = data[at]; at += 1
            value |= (byte & 127) << shift; shift += 7
            if byte < 128: return value
            if shift > 63: raise ValueError("number too long")
    while at < len(data):
        key = number()
        kind = key & 7
        if kind == 0: value = number()
        elif kind in (1, 2, 5):
            size = {1: 8, 5: 4}.get(kind) or (number() if kind == 2 else 0)
            value = data[at:at + size]; at += size
            if len(value) != size: raise ValueError("cut short")
        else: raise ValueError("unknown kind of field")
        fields[key >> 3] = value
    return fields

def ask_starlink():
    """The dish speaks HTTP/2, which curl can and Python's own library can't."""
    try:
        got = subprocess.run(["curl", "-sS", "--http2-prior-knowledge", "--noproxy", "*", "--connect-timeout", "3", "--max-time", "5", "-H", "Content-Type: application/grpc", "-H", "TE: trailers",
                              "--data-binary", "@-", STARLINK_DISH + "/SpaceX.API.Device.Device/Handle"], input=STARLINK_ASK, capture_output=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired): got = None
    if not got or got.returncode in (5, 6, 7, 28): raise StarlinkError("away")
    body = got.stdout
    if got.returncode or len(body) < 5 or body[0] or len(body) != 5 + int.from_bytes(body[1:5], "big"): raise StarlinkError("odd")
    return body[5:]

def starlink_reading(data):
    """Fields that are zero or off are left out by the dish."""
    status = message(message(data)[2004])
    part = lambda n: message(status.get(n, b""))
    def real(fields, n):
        value = struct.unpack("<f", fields.get(n, bytes(4)))[0]
        return value if math.isfinite(value) and value >= 0 else None
    share = lambda v: None if v is None else round(100 * min(v, 1), 1)
    alerts, sky, info = part(1005), part(1004), part(1)
    refused = STARLINK_REFUSED.get(status.get(1024))
    down = STARLINK_DOWN.get(part(1014).get(1), "No connection to Starlink") if 1014 in status else None
    latency = real(status, 1009)
    return {"online": not (down or refused), "why": refused or down, "down": real(status, 1007), "up": real(status, 1008), "ms": round(latency) if latency else None, "lost": share(real(status, 1003)),
            "blocked": share(real(sky, 1)), "blocked_now": bool(sky.get(5)), "uptime": part(2).get(1, 0), "software": re.sub(r"[^\w.-]", "", info.get(3, b"").decode(errors="replace"))[:40],
            "alerts": list(dict.fromkeys(words for n, words in STARLINK_ALERTS.items() if alerts.get(n))), "notes": [words for n, words in STARLINK_NOTES.items() if alerts.get(n)]}

def look_at_starlink():
    try: starlink_seen.update(reading=starlink_reading(ask_starlink()), at=time.monotonic(), error=None)
    except StarlinkError as error: starlink_seen["error"] = str(error)
    except (ValueError, KeyError, IndexError, TypeError, AttributeError, struct.error): starlink_seen["error"] = "odd"

def watch_starlink():
    while True:
        if setting("starlink"): look_at_starlink()
        else: starlink_seen.update(reading=None, at=0, error=None)
        time.sleep(STARLINK_EVERY if setting("starlink") else 1)

def starlink_state():
    """None while the tab is switched off."""
    if not setting("starlink"): return None
    seen = dict(starlink_seen)
    fresh = seen["reading"] and time.monotonic() - seen["at"] < 20  # one missed answer is nothing to show
    return {"reading": seen["reading"] if fresh else None, "problem": None if fresh else seen["error"]}

# Weather from Open-Meteo, which is free for personal use and needs no account. It gets a
# position rounded to about a kilometer, and nothing at all until a ZIP code or a GPS
# receiver has given one.
WEATHER_FROM, PLACES_FROM = "https://api.open-meteo.com/v1/forecast", "https://geocoding-api.open-meteo.com/v1/search"
GPS_SOCKET = RUN + "/pi-library-gps.sock"
WEATHER_EVERY, GPS_EVERY, GPS_LASTS = 900, 600, 6 * 3600  # seconds
SKY = {0: "clear", 1: "mostly clear", 2: "partly cloudy", 3: "cloudy", 45: "fog", 48: "freezing fog", 51: "light drizzle", 53: "drizzle", 55: "heavy drizzle", 56: "freezing drizzle", 57: "freezing drizzle", 61: "light rain", 63: "rain", 65: "heavy rain",
       66: "freezing rain", 67: "freezing rain", 71: "light snow", 73: "snow", 75: "heavy snow", 77: "snow grains", 80: "light showers", 81: "showers", 82: "heavy showers", 85: "snow showers", 86: "heavy snow showers", 95: "thunderstorm", 96: "thunderstorm, hail", 97: "heavy thunderstorm", 99: "thunderstorm, hail"}
GPS_WORDS = {"no-receiver": "No receiver found", "not-gps": "What is plugged in does not say it is a GPS receiver", "no-fix": "No satellites yet. It needs a view of the sky", "silent": "The receiver is not sending anything"}
weather_seen = {"reading": None, "at": 0, "where": None, "error": None}
gps_seen = {"where": None, "at": -1e9, "tried": -1e9, "problem": None}
weather_wake = threading.Event()

def fetch(address, **q):
    with urllib.request.urlopen(address + "?" + urllib.parse.urlencode(q, safe=","), timeout=10) as answer: return json.loads(answer.read(1000000))

def find_zip(code):
    try: found = fetch(PLACES_FROM, name=code, count=20, countryCode="US").get("results") or []
    except (OSError, ValueError, AttributeError): raise Bad("The ZIP code could not be looked up. Check the internet connection.")
    try:
        place = next((p for p in found if code in (p.get("postcodes") or [])), None)
        if place: return {"zip": code, "name": ", ".join(str(place[k])[:40] for k in ("name", "admin1") if place.get(k)), "where": [round(float(place["latitude"]), 2), round(float(place["longitude"]), 2)]}
    except (KeyError, TypeError, ValueError, AttributeError): pass
    raise Bad("That ZIP code was not found. Try one nearby.")

def set_zip(q):
    code = q.get("zip")
    if type(code) is not str or not re.fullmatch(r"(\d{5})?", code, re.A): raise Bad("A ZIP code has five digits.")
    place = find_zip(code) if code else {}
    with lock:
        config["place"] = place
        save(SAVE, config)
    weather_wake.set()

def look_at_gps():
    gps_seen["tried"] = time.monotonic()
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(25); s.connect(GPS_SOCKET); answer = s.recv(200).decode(errors="replace").strip()
    except OSError: answer = "silent"
    spot = re.fullmatch(r"(-?\d+\.\d+) (-?\d+\.\d+)", answer)
    if spot: gps_seen.update(where=[float(spot[1]), float(spot[2])], at=time.monotonic(), problem=None)
    else: gps_seen["problem"] = GPS_WORDS.get(answer, "The receiver could not be read")

def weather_place():
    """(position, name, whether it is from GPS), or None. A GPS position lasts a while, for when the receiver loses the sky."""
    if setting("gps") and gps_seen["where"] and time.monotonic() - gps_seen["at"] < GPS_LASTS: return gps_seen["where"], "GPS position", True
    place = config["place"]
    return (place["where"], place["name"], False) if place else None

def weather_reading(data):
    def number(block, key, at=None):
        v = block.get(key)
        if at is not None: v = v[at] if isinstance(v, list) and at < len(v) else None
        return v if isinstance(v, (int, float)) and not isinstance(v, bool) and math.isfinite(v) else None
    now, days = data["current"], data["daily"]
    if number(now, "temperature_2m") is None: raise ValueError("no temperature")
    clock = lambda key: str(days[key][0])[-5:] if re.fullmatch(r"[\d-]+T\d\d:\d\d", str((days.get(key) or [""])[0])) else None
    return {"temp": number(now, "temperature_2m"), "feels": number(now, "apparent_temperature"), "humidity": number(now, "relative_humidity_2m"), "wind": number(now, "wind_speed_10m"), "gusts": number(now, "wind_gusts_10m"), "sky": SKY.get(number(now, "weather_code"), ""),
            "sunrise": clock("sunrise"), "sunset": clock("sunset"),
            "days": [{"day": "Today" if i == 0 else time.strftime("%A", time.strptime(day, "%Y-%m-%d")), "sky": SKY.get(number(days, "weather_code", i), ""), "high": number(days, "temperature_2m_max", i), "low": number(days, "temperature_2m_min", i),
                      "rain": number(days, "precipitation_probability_max", i)} for i, day in enumerate(days["time"][:5])]}

def look_at_weather():
    place = weather_place()
    if not place: return
    where = place[0]
    try:
        data = fetch(WEATHER_FROM, latitude=where[0], longitude=where[1], current="temperature_2m,apparent_temperature,relative_humidity_2m,weather_code,wind_speed_10m,wind_gusts_10m",
                     daily="weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset", timezone="auto", forecast_days=5)
        weather_seen.update(reading=weather_reading(data), at=time.time(), where=where, error=None)
    except (OSError, http.client.HTTPException): weather_seen["error"] = "The weather service can't be reached. Check the internet connection"
    except (ValueError, KeyError, IndexError, TypeError, AttributeError): weather_seen["error"] = "The weather service answered in a way this version doesn't understand"

def watch_weather():
    while True:
        weather_wake.clear()
        try:
            if setting("gps") and time.monotonic() - gps_seen["tried"] > (60 if gps_seen["problem"] else GPS_EVERY): look_at_gps()
            place = weather_place()
            if place and (place[0] != weather_seen["where"] or weather_seen["error"] or not 0 <= time.time() - weather_seen["at"] < WEATHER_EVERY): look_at_weather()
        except Exception as error: print("weather:", type(error).__name__, flush=True)
        weather_wake.wait(60)

def weather_state():
    place, seen = weather_place(), dict(weather_seen)
    fresh = place and seen["reading"] and seen["where"] == place[0] and time.time() - seen["at"] < 3 * 3600
    gps = None if not setting("gps") else {"problem": gps_seen["problem"], "found": bool(place and place[2]), "looking": gps_seen["tried"] < 0}
    return {"zip": config["place"].get("zip"), "zip_name": config["place"].get("name"), "gps": gps, "place": place[1] if place else None, "reading": seen["reading"] if fresh else None,
            "at": time.strftime("%H:%M", time.localtime(seen["at"])) if fresh else None, "problem": seen["error"] if place else None}

# The Wi-Fi of the Pi this screen is on. A small root helper does the work, because joining
# a network can take a minute and needs rights this program does not have.
WIFI_SOCKET = RUN + "/pi-library-wifi.sock"
wifi = {"networks": None, "busy": None, "note": None, "failed": False}  # nothing here is saved, and no password is kept
wifi_turn = threading.Lock()

def ask_wifi(q):
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(230); s.connect(WIFI_SOCKET); s.sendall(json.dumps(q).encode() + b"\n")
            with s.makefile("rb") as f: answer = json.loads(f.readline(100000))
    except (OSError, ValueError): raise Bad("The Wi-Fi helper did not answer. Install Command center again if this stays")
    if not isinstance(answer, dict): raise Bad("The Wi-Fi helper did not answer")
    if "error" in answer: raise Bad(str(answer["error"]))
    return answer

def wifi_job(q, name):
    note, failed = None, False
    try:
        if q["do"] != "list":
            ask_wifi(q)
            note = {"join": "Connected to ", "forget": "Forgot "}[q["do"]] + name
    except Bad as error: note, failed = str(error), True
    try:
        found = ask_wifi({"do": "list"})["networks"]
        with lock: wifi["networks"] = found
    except (Bad, KeyError) as error:
        if not failed: note, failed = str(error), True
    with lock: wifi.update(busy=None, note=note, failed=failed)
    wifi_turn.release()

def start_wifi(q, busy, name=""):
    if not os.path.exists(WIFI_SOCKET): raise Bad("Wi-Fi can't be changed on this Pi.")
    if not wifi_turn.acquire(blocking=False): raise Bad("The Wi-Fi is busy. Try again in a moment.")
    with lock: wifi.update(busy=busy, note=None, failed=False)
    threading.Thread(target=wifi_job, args=(q, name), daemon=True).start()

def wifi_name(q):
    name = q.get("ssid")
    if type(name) is not str or not 1 <= len(name.encode()) <= 32 or not name.isprintable(): raise Bad("A network name has 1 to 32 characters.")
    return name

def scan_wifi(q):
    if not wifi["busy"]: start_wifi({"do": "list"}, "Searching for networks")

def join_wifi(q):
    name, password = wifi_name(q), q.get("password")
    if password is not None and (type(password) is not str or not re.fullmatch(r"[ -~]{8,63}|[0-9A-Fa-f]{64}", password)): raise Bad("A Wi-Fi password has 8 to 63 letters, numbers or signs.")
    start_wifi({"do": "join", "ssid": name, "password": password, "hidden": q.get("hidden") is True}, "Connecting to " + name, name)

def forget_wifi(q):
    name = wifi_name(q)
    start_wifi({"do": "forget", "ssid": name}, "Forgetting " + name, name)

def wifi_state(): return dict(wifi) if os.path.exists(WIFI_SOCKET) else None

# An ecobee thermostat, controlled through ecobee's own service with the owner's account. ecobee
# gives out no developer keys any more, so this signs in the way its website does. The password
# is used once and never saved. What is saved is a sign-in token, readable only by this service.
HEAT_AUTH, HEAT_API, HEAT_HOME = "https://auth.ecobee.com", "https://api.ecobee.com/1/thermostat", "https://www.ecobee.com/home/authCallback"
HEAT_APP = "183eORFPlXyz9BbDZwqexHPBQoVjgadh"  # the website's public name for itself
THERMOSTAT_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "thermostat.json")
THERMOSTAT_EVERY, HEAT_LASTS, HEAT_LAG, CODE_LASTS = 180, 660, 90, 600  # seconds
thermostat = {}  # {"token": what gets new access, "id": the chosen thermostat, "name"}; the token never goes to the page
heat_access = {"key": None, "until": 0}  # the short pass made from the token, only in memory
heat_login = {}  # a sign-in that waits for its code
heat_turn = threading.RLock()  # one conversation with ecobee at a time
heat_wake = threading.Event()
heat_seen = {"all": [], "at": -1e9, "problem": None, "busy": None, "note": None, "soon": []}
heat_wish = {}  # what was just asked for, shown until ecobee's own answer catches up
HEAT_MODES = {"off": "off", "heat": "heat", "cool": "cool", "auto": "auto", "auxHeatOnly": "aux"}
HEAT_SELECT = {"includeRuntime": True, "includeProgram": True, "includeEquipmentStatus": True, "includeEvents": True, "includeSettings": True, "includeAlerts": True}
HEAT_WORDS = {
    "away": "ecobee's service can't be reached. Check the internet connection", "odd": "ecobee gave an answer this version doesn't understand. Its service may have changed", "refused": "ecobee did not accept that",
    "password": "ecobee did not accept that email and password", "code": "That code did not work. Try the newest one", "late": "That took too long. Sign in again", "signed-out": "ecobee signed this Pi out. Sign in again",
    "terms": "ecobee wants you to accept something first. Sign in once at ecobee.com, then try again here", "kind": "This account uses a kind of verification that can't be done here. An app or text message code works",
    "blocked": "ecobee is refusing sign-ins right now. Wait a while, then try again", "none": "This ecobee account has no thermostat"}

class HeatError(Exception):
    def __init__(self, kind): super().__init__(kind); self.kind = kind

class NoFollow(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a): return None  # so nothing secret is ever sent on to another address

def heat_ask(opener, address, data=None, headers={}):
    """(status, address to go to next or None, the answer)"""
    try:
        with opener.open(urllib.request.Request(address, data, headers), timeout=30) as r: return r.status, None, r.read(3000000)
    except urllib.error.HTTPError as e:
        with e:
            to = e.headers.get("Location") if e.code in (301, 302, 303, 307, 308) else None
            return e.code, urllib.parse.urljoin(address, to) if to else None, e.read(200000)
    except (OSError, http.client.HTTPException, ValueError): raise HeatError("away")

heat_plain = urllib.request.build_opener(NoFollow)
heat_form = lambda **q: urllib.parse.urlencode(q).encode()
heat_part = lambda address, name: (urllib.parse.parse_qs(urllib.parse.urlsplit(address).query).get(name) or [""])[0]
heat_path = lambda address: urllib.parse.urlsplit(address).path

def heat_walk(opener, address, data=None):
    """Follows ecobee's sign-in pages, and stops before any address that is not one of them."""
    for _ in range(12):
        status, to, _answer = heat_ask(opener, address, data)
        if status in (403, 429): raise HeatError("blocked")
        if status >= 500: raise HeatError("away")
        if not to: return status, address
        if not to.startswith(HEAT_AUTH + "/"): return status, to
        address, data = to, None
    raise HeatError("odd")

def heat_landed(login, address):
    """What to do with the page that a sign-in ended on."""
    path = heat_path(address)
    if address.split("?")[0] == HEAT_HOME:
        code = heat_part(address, "code")
        if not code: raise HeatError("odd")
        heat_token(grant_type="authorization_code", code=code, code_verifier=login["verifier"], redirect_uri=HEAT_HOME)
        look_at_thermostat(True); heat_wake.set()
    elif path in ("/u/mfa-otp-challenge", "/u/mfa-sms-challenge"):
        with lock: heat_login.clear(); heat_login.update(login, address=address, by="text" if "sms" in path else "app", until=time.monotonic() + CODE_LASTS)
    else: raise HeatError("kind" if path.startswith("/u/mfa-") else "password" if path.startswith("/u/login/password") else "terms" if path.startswith("/u/custom-prompt") else "odd")

def heat_token(**q):
    """Trades a code or the saved token for new access. ecobee may replace the token each time, so it is saved first."""
    status, _, answer = heat_ask(heat_plain, HEAT_AUTH + "/oauth/token", heat_form(client_id=HEAT_APP, **q))
    try: got = json.loads(answer)
    except ValueError: got = {}
    if not isinstance(got, dict): got = {}
    if status in (400, 401, 403) and got.get("error") == "invalid_grant": raise HeatError("signed-out")
    if status != 200: raise HeatError("away" if status >= 500 or status == 429 else "odd")
    token = got.get("refresh_token") or thermostat.get("token")
    if not isinstance(got.get("access_token"), str) or not isinstance(token, str): raise HeatError("odd")
    with lock:
        if token != thermostat.get("token"): thermostat["token"] = token; save(THERMOSTAT_SAVE, thermostat)
    lasts = got.get("expires_in")
    heat_access.update(key=got["access_token"], until=time.monotonic() + (lasts if type(lasts) in (int, float) else 3600) - 120)

def heat_call(body=None):
    """One request to ecobee. An expired pass is renewed once."""
    if not thermostat.get("token"): raise HeatError("signed-out")
    for again in (False, True):
        if again or not heat_access["key"] or time.monotonic() > heat_access["until"]: heat_token(grant_type="refresh_token", refresh_token=thermostat["token"])
        select = urllib.parse.urlencode({"json": json.dumps({"selection": {"selectionType": "registered", "selectionMatch": "", **HEAT_SELECT}})})
        status, _, answer = heat_ask(heat_plain, HEAT_API + ("" if body else "?" + select), json.dumps(body).encode() if body else None, {"Content-Type": "application/json;charset=UTF-8", "Authorization": "Bearer " + heat_access["key"]})
        try: got = json.loads(answer)
        except ValueError: got = {}
        if not isinstance(got, dict): got = {}
        code = (got.get("status") or {}).get("code") if isinstance(got.get("status"), dict) else None
        if status == 200 and code in (0, None): return got
        if status == 401 or code in (1, 14, 16):
            if not again: continue
            raise HeatError("signed-out")
        raise HeatError("refused" if code else "away" if status >= 500 or status == 429 else "odd")

def until_words(event, now):
    """When a hold ends, in the thermostat's own time. Far away means a hold without an end."""
    try: ends = time.mktime(time.strptime(event["endDate"] + " " + event["endTime"], "%Y-%m-%d %H:%M:%S")); at = time.mktime(time.strptime(now, "%Y-%m-%d %H:%M:%S"))
    except (KeyError, TypeError, ValueError, OverflowError): return None
    if ends - at > 3e7: return "never"
    return None if ends <= at else ("" if event["endDate"] == now[:10] else time.strftime("%A " if ends - at < 6 * 86400 else "%B %d ", time.localtime(ends))) + event["endTime"][:5]

def heat_message(a):
    """A name for one message from ecobee. A later reminder has another date, so it gets another name."""
    return hashlib.sha256(json.dumps([str(a.get(k) or "") for k in ("acknowledgeRef", "date", "time")] + ([] if a.get("acknowledgeRef") else [str(a["text"])])).encode()).hexdigest()[:16]

def heat_reading(t):
    """One thermostat from ecobee's answer. Temperatures there are tenths of a °F."""
    now, own, plan = t["runtime"], t["settings"], t.get("program") or {}
    number = lambda block, key: block[key] / 10 if type(block.get(key)) in (int, float) and block[key] > -4000 else None
    climates = [c for c in plan.get("climates") or [] if c.get("climateRef") and c.get("name")]
    event = next((e for e in t.get("events") or [] if e.get("running")), None)
    kind = event and event.get("type")
    comfort = (event.get("holdClimateRef") or None) if event else plan.get("currentClimateRef")
    if kind in ("autoAway", "autoHome"): comfort = "away" if kind == "autoAway" else "home"
    running = str(t.get("equipmentStatus") or "")
    doing = "extra" if "auxHeat" in running and own.get("hasHeatPump") else "heating" if "heatPump" in running or "auxHeat" in running else "cooling" if "compCool" in running else "fan" if "fan" in running.split(",") else "idle"
    heats, cools, mode = bool(own.get("heatStages") or own.get("hasHeatPump")), bool(own.get("coolStages")), HEAT_MODES.get(own.get("hvacMode"))
    modes = [m for m, on in (("heat", heats), ("cool", cools), ("auto", heats and cools and own.get("autoHeatCoolFeatureEnabled") is not False), ("aux", mode == "aux"), ("off", True)) if on or m == mode]
    alerts = [a for a in t.get("alerts") or [] if a.get("text") and a.get("acknowledgement", "unacknowledged") == "unacknowledged"]
    limit = lambda key, other: number(own, key) or other
    return {"id": str(t["identifier"]), "name": str(t.get("name") or "ecobee")[:40], "connected": now.get("connected") is not False, "mode": mode, "modes": modes, "inside": number(now, "actualTemperature"),
            "humidity": now["actualHumidity"] if type(now.get("actualHumidity")) is int and 0 <= now["actualHumidity"] <= 100 else None, "heat": number(now, "desiredHeat"), "cool": number(now, "desiredCool"),
            "doing": doing, "comfort": comfort, "comforts": [{"ref": str(c["climateRef"])[:40], "name": str(c["name"])[:20], "heat": number(c, "heatTemp"), "cool": number(c, "coolTemp")} for c in climates[:5]],
            "hold": None if not event else "vacation" if kind == "vacation" else "hold", "until": until_words(event, t.get("thermostatTime")) if event else None, "fan": now["desiredFanMode"] if now.get("desiredFanMode") in ("on", "auto") else None,
            "alerts": [{"ref": heat_message(a), "text": str(a["text"])[:140]} for a in alerts], "gap": number(own, "heatCoolMinDelta") or 0, "limits": {"heat": (limit("heatRangeLow", 45), limit("heatRangeHigh", 79)), "cool": (limit("coolRangeLow", 65), limit("coolRangeHigh", 92))},
            "keep": {"useEndTime2hour": {"holdType": "holdHours", "holdHours": 2}, "useEndTime4hour": {"holdType": "holdHours", "holdHours": 4}, "indefinite": {"holdType": "indefinite"}}.get(own.get("holdAction"), {"holdType": "nextTransition"})}

def look_at_thermostat(new=False):
    """Reads every thermostat on the account."""
    with heat_turn:
        try: found = [heat_reading(t) for t in heat_call().get("thermostatList") or []]
        except (KeyError, TypeError, ValueError, AttributeError): raise HeatError("odd")
        if not found: raise HeatError("none")
        with lock:
            heat_seen.update(all=found, at=time.monotonic(), problem=None)
            if new or not any(t["id"] == thermostat.get("id") for t in found): thermostat["id"] = found[0]["id"]; save(THERMOSTAT_SAVE, thermostat)

def heat_now():
    """The chosen thermostat, with what was just asked for on top."""
    t = next((dict(t) for t in heat_seen["all"] if t["id"] == thermostat.get("id")), None)
    if not t or time.monotonic() - heat_seen["at"] > HEAT_LASTS: return None
    if heat_wish and (time.monotonic() > heat_wish["until"] or all(t.get(k) == v for k, v in heat_wish["asked"].items() if k != "until")): heat_wish.clear()
    return {**t, **heat_wish.get("asked", {})}

def forget_thermostat(note=None):
    with lock:
        thermostat.clear(); heat_login.clear(); heat_wish.clear(); heat_access.update(key=None, until=0); heat_seen.update(all=[], at=-1e9, problem=None, note=note, soon=[])
        try: os.unlink(THERMOSTAT_SAVE)
        except FileNotFoundError: pass

def watch_thermostat():
    while True:
        heat_wake.clear()
        on = setting("thermostat") and thermostat.get("token")
        if on:
            try: look_at_thermostat()
            except HeatError as error:
                if error.kind == "signed-out": forget_thermostat(HEAT_WORDS["signed-out"])
                else: heat_seen["problem"] = HEAT_WORDS[error.kind]
            except Exception: heat_seen["problem"] = HEAT_WORDS["odd"]
        with lock: wait = heat_seen["soon"].pop(0) if heat_seen["soon"] else THERMOSTAT_EVERY
        if heat_wake.wait(wait if on else 3600): time.sleep(.2)

def thermostat_job(busy, job):
    """Signing in takes a while, so it runs on its own and the page shows how it went."""
    with lock:
        if heat_seen["busy"]: raise Bad("Still busy. Try again in a moment.")
        heat_seen.update(busy=busy, note=None)
    def run():
        note = None
        try:
            with heat_turn: job()
        except HeatError as error:
            note = HEAT_WORDS[error.kind]
            if not heat_seen["all"] and thermostat: forget_thermostat()
        except Exception: note = HEAT_WORDS["odd"]  # nothing about a sign-in goes to the log
        with lock: heat_seen.update(busy=None, note=note)
    threading.Thread(target=run, daemon=True).start()

def login_thermostat(q):
    email, password = q.get("email"), q.get("password")
    if type(email) is not str or not re.fullmatch(r"[^\s@]+@[^\s@]+", email) or len(email) > 200: raise Bad("That is not an email address.")
    if type(password) is not str or not 0 < len(password) <= 200: raise Bad("Type your ecobee password.")
    if thermostat: raise Bad("An ecobee account is already signed in.")
    def job():
        with lock: heat_login.clear()
        verifier = secrets.token_urlsafe(64); opener = urllib.request.build_opener(NoFollow, urllib.request.HTTPCookieProcessor())
        login = {"opener": opener, "verifier": verifier}
        proof = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        _, at = heat_walk(opener, HEAT_AUTH + "/authorize?" + urllib.parse.urlencode({"response_type": "code", "client_id": HEAT_APP, "redirect_uri": HEAT_HOME, "audience": "https://prod.ecobee.com/api/v1",
            "scope": "openid offline_access smartWrite piiWrite piiRead smartRead deleteGrants", "code_challenge": proof, "code_challenge_method": "S256"}))
        if not heat_path(at).startswith("/u/login/identifier"): raise HeatError("odd")
        _, at = heat_walk(opener, at, heat_form(state=heat_part(at, "state"), username=email))
        if not heat_path(at).startswith("/u/login/password"): raise HeatError("password" if heat_path(at).startswith("/u/login/identifier") else "odd")
        _, at = heat_walk(opener, at, heat_form(state=heat_part(at, "state"), username=email, password=password))
        heat_landed(login, at)
    thermostat_job("Signing in", job)

def code_thermostat(q):
    code = q.get("code")
    if type(code) is not str or not re.fullmatch(r"\d{6}", code, re.A): raise Bad("The code has six digits.")
    with lock: login = dict(heat_login)
    if not login or time.monotonic() > login["until"]:
        heat_login.clear(); raise Bad(HEAT_WORDS["late"] + ".")
    def job():
        status, at = heat_walk(login["opener"], login["address"], heat_form(state=heat_part(login["address"], "state"), code=code))
        if status == 400 or heat_path(at) == heat_path(login["address"]): raise HeatError("code")
        with lock: heat_login.clear()
        heat_landed(login, at)
    thermostat_job("Checking the code", job)

def logout_thermostat(q):
    """Forgets the sign-in here, and asks ecobee to cancel it too."""
    with heat_turn:
        token = thermostat.get("token"); forget_thermostat()
        if token:
            try: heat_ask(heat_plain, HEAT_AUTH + "/oauth/revoke", heat_form(client_id=HEAT_APP, token=token))
            except HeatError: pass

def pick_thermostat(q):
    with lock:
        if not any(t["id"] == q.get("id") for t in heat_seen["all"]): raise Bad("That thermostat is no longer here.")
        thermostat["id"] = q["id"]; heat_wish.clear(); save(THERMOSTAT_SAVE, thermostat)

def dismiss_message(q):
    """Hides one message on this Command center. ecobee isn't told, so its app and the thermostat still have it."""
    ref = q.get("ref")
    with lock:
        if not any(a["ref"] == ref for t in heat_seen["all"] for a in t["alerts"]): return  # it is gone already
        thermostat["dismissed"] = ([r for r in thermostat.get("dismissed", []) if r != ref] + [ref])[-50:]
        save(THERMOSTAT_SAVE, thermostat)

def set_thermostat(q):
    """One change: the mode, a temperature in °C, a comfort setting, the fan, or back to the schedule."""
    what, value = q.get("what"), q.get("value")
    if not thermostat.get("token"): raise Bad("No ecobee account is signed in.")
    with heat_turn:
        try:
            if time.monotonic() - heat_seen["at"] > 60: look_at_thermostat()
            now = heat_now(); body = {"selection": {"selectionType": "thermostats", "selectionMatch": now["id"]}}
            def fit(name, f): low, high = now["limits"][name]; return round(min(max(f, low), high), 1)
            tenths = lambda f: int(round(f * 10))
            hold = lambda **k: {"functions": [{"type": "setHold", "params": {**now["keep"], **k}}]}
            held = {"hold": "hold", "until": None}
            warm = round(value * 9 / 5 + 32, 1) if type(value) in (int, float) and math.isfinite(value) else None
            if not now["connected"]: raise Bad("The thermostat is not connected to ecobee right now.")
            if what == "mode" and value in now["modes"]:
                body["thermostat"] = {"settings": {"hvacMode": next(k for k, v in HEAT_MODES.items() if v == value)}}; asked = {"mode": value}
            elif what == "comfort" and any(c["ref"] == value for c in now["comforts"]):
                c = next(c for c in now["comforts"] if c["ref"] == value); body.update(hold(holdClimateRef=value)); asked = {"comfort": value, **held, **{k: c[k] for k in ("heat", "cool") if c[k] is not None}}
            elif what == "resume": body["functions"] = [{"type": "resumeProgram", "params": {"resumeAll": now["hold"] != "vacation"}}]; asked = {"hold": None, "until": None}
            elif what == "fan" and value in ("on", "auto") and None not in (now["heat"], now["cool"]):  # ecobee ignores a fan change that comes without the temperatures
                body.update(hold(fan=value, heatHoldTemp=tenths(now["heat"]), coolHoldTemp=tenths(now["cool"]))); asked = {"fan": value, **held}
            elif what == "target" and warm is not None and now["mode"] in ("heat", "cool", "aux"):
                f = fit("cool" if now["mode"] == "cool" else "heat", warm)
                body.update(hold(heatHoldTemp=tenths(f), coolHoldTemp=tenths(f))); asked = {"heat": f, "cool": f, "comfort": None, **held}
            elif what in ("heat", "cool") and warm is not None and now["mode"] == "auto":
                # Auto needs room between the two, so moving one into the other pushes it along.
                heat, cool, gap = now["heat"], now["cool"], now["gap"]
                if what == "heat": heat = fit("heat", warm); cool = fit("cool", max(cool, heat + gap)); heat = round(min(heat, cool - gap), 1)
                else: cool = fit("cool", warm); heat = fit("heat", min(heat, cool - gap)); cool = round(max(cool, heat + gap), 1)
                body.update(hold(heatHoldTemp=tenths(heat), coolHoldTemp=tenths(cool))); asked = {"heat": heat, "cool": cool, "comfort": None, **held}
            else: raise Bad("The thermostat can't do that right now.")
            heat_call(body)
        except HeatError as error:
            if error.kind == "signed-out": forget_thermostat(HEAT_WORDS["signed-out"])
            raise Bad(HEAT_WORDS[error.kind] + ".")
        except (KeyError, TypeError): raise Bad("The thermostat could not be read. Try again in a moment.")
        with lock:
            heat_wish.update(asked={**({} if what == "resume" else heat_wish.get("asked", {})), **asked}, until=time.monotonic() + HEAT_LAG); heat_seen["soon"] = [15, 45, 40]
        # Read again in a moment, not now: ecobee takes a while to show a change.
        threading.Timer(10, heat_wake.set).start()

def thermostat_state():
    """None while the tab is switched off."""
    if not setting("thermostat"): return None
    with lock:
        now, celsius = heat_now(), lambda f: None if f is None else round((f - 32) * 5 / 9, 2)
        if heat_login and time.monotonic() > heat_login["until"]: heat_login.clear()
        reading = now and {**{k: now[k] for k in ("connected", "mode", "modes", "humidity", "doing", "comfort", "hold", "until", "fan")}, "alert": next((a for a in now["alerts"] if a["ref"] not in thermostat.get("dismissed", [])), None), "comforts": [{k: c[k] for k in ("ref", "name")} for c in now["comforts"]], **{k: celsius(now[k]) for k in ("inside", "heat", "cool")},
                           "target": celsius(now["cool"] if now["mode"] == "cool" else now["heat"]) if now["mode"] in ("heat", "cool", "aux") else None}
        return {"signed": bool(thermostat.get("token")) and not heat_seen["busy"], "code": heat_login.get("by"), "name": now["name"] if now else "ecobee", "reading": reading, "problem": None if now else heat_seen["problem"], "busy": heat_seen["busy"], "note": heat_seen["note"],
                "others": [{"id": t["id"], "name": t["name"], "on": t["id"] == thermostat.get("id")} for t in heat_seen["all"]] if len(heat_seen["all"]) > 1 else []}

# Arlo cameras, through Arlo's own service with an account that can see them. Arlo has no official
# way in for home projects, so this signs in the way its website does. A sign-in lasts a few hours
# and only the password renews it, so the password is kept in a file that only this service can read.
ARLO_SIGN, ARLO_API = "https://ocapi-app.arlo.com", "https://myapi.arlo.com"
ARLO_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "arlo.json")
ARLO_QUIET, ARLO_LIST, ARLO_HUB, ARLO_SLOW = 300, 1800, 1500, 60  # seconds: a silent line, the list of cameras, a word to the base station, a picture
ARLO_LATE, ARLO_AGAIN = 600, 60  # seconds: how long a code is asked for, and before another one
ARLO_LEFT, ARLO_START = 20, 25  # seconds: until live video ends after the last viewer, and for a camera to wake up
ARLO_PLAYER, ARLO_NEAR = "/opt/pi-library/dash.min.js", None
ARLO_WAYS = {"EMAIL": "email", "SMS": "text", "PUSH": "app"}
ARLO_BROWSER = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/146.0.0.0 Safari/537.36"
arlo = {}  # {"email", "password", "device": a made-up name for this Pi, "trust": cookies by which Arlo knows it}; none of it goes to the page
arlo_login = {}  # a sign-in that waits for its code, only in memory
arlo_pass = {"token": None, "user": None, "until": 0}  # the short sign-in, only in memory
arlo_turn = threading.RLock()  # one sign-in at a time
arlo_wake = threading.Event()
arlo_seen = {"cameras": [], "listed": -1e9, "live": False, "problem": None, "busy": None, "note": None, "stream": None, "asks": False}
arlo_info = {}  # camera -> what its base station last said, and the picture that was asked for
arlo_pictures = {}  # camera -> {"data", "at"}, only in memory
arlo_streams = {}  # camera -> its live video, with the address and pass that stay on this Pi
arlo_opener = {"now": None}
ARLO_WORDS = {
    "away": "Arlo's service can't be reached. Check the internet connection", "odd": "Arlo gave an answer this version doesn't understand. Its service may have changed", "refused": "Arlo did not accept that",
    "password": "Arlo did not accept that email and password", "blocked": "Arlo is refusing sign-ins right now. It is tried again later", "mfa": "Arlo wants a new verification code",
    "code": "Arlo did not accept that code. Try again", "late": "That code is too old. Get a new one", "waiting": "Arlo has not seen your approval yet. Approve it in the Arlo app first", "denied": "The sign-in was declined in the Arlo app", "no-way": "Arlo wants a code, but this account has no email address or phone to send it to", "no-code": "Arlo wants a code, but did not send one. Wait a while, then try again",
    "signed-out": "Arlo ended the sign-in. Signing in again", "elsewhere": "This Arlo account was signed in somewhere else. Use a second account here. It is tried again later", "none": "This Arlo account has no cameras. Share them with it in the Arlo app",
    "standby": "Arlo takes no pictures while its mode is Standby", "gone": "Arlo can't find that camera right now", "slow": "No picture came. The camera may be busy or out of reach"}
arlo_on = lambda: bool(setting("cameras") and arlo.get("password"))

def arlo_json(status, answer):
    try: got = json.loads(answer)
    except ValueError: got = None
    if isinstance(got, dict): return got
    raise HeatError("blocked" if status in (403, 429) else "away" if status >= 500 else "odd")  # a page from its gatekeeper

def arlo_jar(saved):
    """Cookies for one sign-in, with the ones by which Arlo knows this Pi again."""
    jar = http.cookiejar.CookieJar()
    for c in saved or []: jar.set_cookie(http.cookiejar.Cookie(0, c["name"], c["value"], None, False, c["domain"], c["wide"], c["wide"], c["path"], True, c["secure"], c["ends"], False, None, None, {}))
    return jar

def arlo_trust(login):
    """What Arlo gave this Pi so that it doesn't ask for a code each time."""
    return [{"name": c.name, "value": c.value, "domain": c.domain, "wide": c.domain_specified, "path": c.path, "secure": c.secure, "ends": c.expires} for c in login["jar"] if c.name.startswith("browser_trust_")]

def arlo_sign(login, path, body=None):
    """(it worked, the error number, what Arlo said) from one step of signing in"""
    status, _, answer = heat_ask(login["opener"], ARLO_SIGN + path, None if body is None else json.dumps(body).encode(), {
        "Content-Type": "application/json; charset=UTF-8", "Accept": "application/json, text/plain, */*", "Source": "arloCamWeb", "Auth-Version": "2", "X-User-Device-Id": login["device"], "X-User-Device-Type": "BROWSER",
        "X-User-Device-Automation-Name": "QlJPV1NFUg==", "X-Service-Version": "v3", "Origin": "https://my.arlo.com", "Referer": "https://my.arlo.com/", "User-Agent": ARLO_BROWSER,
        **({"Authorization": base64.b64encode(login["token"].encode()).decode()} if login["token"] else {})})
    got = arlo_json(status, answer); meta, data = got.get("meta"), got.get("data")
    if not isinstance(meta, dict): raise HeatError("odd")
    said = str(meta.get("message")).lower()
    if status == 429 or "too many" in said: raise HeatError("blocked")
    if "disabled" in said: return False, 9306, {}
    return meta.get("code") == 200, 9238 if "maximum permitted" in said else meta.get("error") or meta.get("code"), data if isinstance(data, dict) else {}

def arlo_accept(login, data):
    """Takes over the sign-in that Arlo just gave."""
    inner = data["accessToken"] if isinstance(data.get("accessToken"), dict) else data
    token, ends = inner.get("token"), inner.get("expiresIn") or data.get("expiresIn")
    if not token: raise HeatError("odd")
    login["token"] = str(token); arlo_opener["now"] = login["opener"]
    arlo_pass.update(token=login["token"], user=login["user"], until=ends - 600 if type(ends) in (int, float) and ends > time.time() + 900 else time.time() + 3600)

def arlo_enter(email, password, device, trust=None):
    """Signs in. Without a code this only works while Arlo knows this Pi, or asks nobody for codes."""
    jar = arlo_jar(trust); login = {"email": email, "password": password, "device": device, "jar": jar, "token": None, "opener": urllib.request.build_opener(NoFollow, urllib.request.HTTPCookieProcessor(jar))}
    fine, error, data = arlo_sign(login, "/api/auth", {"email": email, "password": base64.b64encode(password.encode()).decode(), "language": "en", "EnvSource": "prod"})
    if error in (401, 9015): raise HeatError("password")
    if not fine or not data.get("token") or not data.get("userId"): raise HeatError("odd")
    login.update(token=str(data["token"]), user=str(data["userId"]))
    # Arlo switched its codes off for everyone in October 2026 and says so here, but some accounts are asked again since.
    if not data.get("authCompleted") and str(data.get("MFA_State") or "").upper() not in ("DISABLED", "NONE"):
        fine, error, known = arlo_sign(login, "/api/getFactorId", {"factorType": "BROWSER", "factorData": "", "userId": login["user"]})
        if fine and known.get("factorId"):
            fine, error, data = arlo_sign(login, "/api/startAuth", {"factorId": known["factorId"], "factorType": "BROWSER", "userId": login["user"]})
            if not fine or not data.get("authCompleted"): raise ArloAsks(login)
        elif error != 9306: raise ArloAsks(login)
    arlo_accept(login, data)
    return login

class ArloAsks(HeatError):
    """Arlo wants a code first. It has not sent one yet."""
    def __init__(self, login): super().__init__("mfa"); self.login = login

def arlo_send_code(login):
    """Has Arlo send a code, by email or text message if the account has either, and otherwise ask in its app."""
    ways = [w for w in arlo_sign(login, "/api/getFactors?data=" + str(int(time.time())))[2].get("items") or [] if isinstance(w, dict) and w.get("factorId") and str(w.get("factorType")).upper() in ARLO_WAYS]
    if not ways: raise HeatError("no-way")
    way = min(ways, key=lambda w: (str(w["factorType"]).upper() == "PUSH", str(w.get("factorRole")).upper() != "PRIMARY")); kind = ARLO_WAYS[str(way["factorType"]).upper()]
    fine, _, data = arlo_sign(login, "/api/startAuth", {"factorId": way["factorId"], "factorType": "" if kind == "app" else "BROWSER", "userId": login["user"]})
    if not fine or not data.get("factorAuthCode"): raise HeatError("no-code")
    with lock: arlo_login.clear(); arlo_login.update(login, kind=kind, factor=data["factorAuthCode"], sent=time.monotonic())

def arlo_headers(cloud=""):
    return {"Content-Type": "application/json; charset=utf-8", "Accept": "application/json", "Authorization": arlo_pass["token"] or "", "Auth-Version": "2", "xCloudId": cloud,
            "Origin": "https://my.arlo.com", "Referer": "https://my.arlo.com/", "User-Agent": ARLO_BROWSER}

def arlo_call(path, body=None, cloud=""):
    status, _, answer = heat_ask(arlo_opener["now"], ARLO_API + path, None if body is None else json.dumps(body).encode(), arlo_headers(cloud))
    got = arlo_json(status, answer)
    if got.get("success"): return got.get("data")
    code = str((got.get("data") or {}).get("error")) if isinstance(got.get("data"), dict) else ""
    if status == 401 or code == "2015": arlo_pass["until"] = 0; raise HeatError("signed-out")
    raise HeatError({"4006": "standby", "2217": "gone"}.get(code) or ("blocked" if status in (403, 429) else "away" if status >= 500 else "refused"))

def arlo_send(hub, cloud, action, resource, properties=None, path=None, reply=True):
    """A message to a base station, which passes it on to its cameras."""
    me = arlo_pass["user"] + "_web"
    return arlo_call(path or "/hmsweb/users/devices/notify/" + urllib.parse.quote(hub, safe=""), {"from": me, "to": hub, "action": action, "resource": resource.replace("{me}", me), "publishResponse": reply,
        "transId": "web!" + secrets.token_hex(8), **({"properties": properties} if properties is not None else {})}, cloud)

def arlo_list():
    """The cameras on the account, and the newest picture Arlo already has of each."""
    found, urls = [], {}
    for d in arlo_call("/hmsweb/v2/users/devices") or []:
        kind, model = str(d.get("deviceType") or "camera").lower(), str(d.get("modelId") or "").upper()
        if kind not in ("camera", "doorbell", "arloq", "arloqs") or model.startswith("VMB") or any(c["device"] == d["deviceId"] for c in found): continue
        device = str(d["deviceId"])
        found.append({"id": hashlib.sha256(device.encode()).hexdigest()[:12], "device": device, "cloud": str(d.get("xCloudId") or ""), "hub": str(d.get("parentId") or device), "name": str(d.get("deviceName") or "Camera")[:40], "kind": "doorbells" if kind == "doorbell" else "cameras"})
        if isinstance(d.get("properties"), dict): arlo_note(device, d["properties"])
        if d.get("presignedLastImageUrl"): urls[device] = (d["presignedLastImageUrl"], None)
    if not found: raise HeatError("none")
    with lock: arlo_seen.update(cameras=found, listed=time.monotonic())
    try:  # recordings of the last week, for accounts that keep them
        day = lambda ago: time.strftime("%Y%m%d", time.localtime(time.time() - ago * 86400))
        for v in sorted(arlo_call("/hmsweb/users/library", {"dateFrom": day(7), "dateTo": day(0)}) or [], key=lambda v: v["utcCreatedDate"]):
            if v.get("presignedThumbnailUrl"): urls[v["deviceId"]] = (v["presignedThumbnailUrl"], v["utcCreatedDate"] / 1000)
    except HeatError as error:
        if error.kind == "signed-out": raise
    except (KeyError, TypeError, AttributeError): pass
    for c in found:
        if c["device"] in urls and c["device"] not in arlo_pictures: arlo_fetch(c["device"], *urls[c["device"]])

def arlo_note(device, p):
    """Keeps what an update says. Each one carries only what changed."""
    with lock:
        info = arlo_info.setdefault(device, {})
        if type(p.get("batteryLevel")) is int and 0 <= p["batteryLevel"] <= 100: info["battery"] = p["batteryLevel"]
        if type(p.get("chargingState")) is str: info["charging"] = p["chargingState"].lower() == "on"
        if type(p.get("connectionState")) is str: info["online"] = p["connectionState"].lower() != "unavailable"
        if type(p.get("privacyActive")) is bool: info["off"] = p["privacyActive"]

def arlo_fetch(device, address, at=0):
    """Gets one picture. The address itself lets anyone in, so it is never logged or passed on."""
    def run():
        data, when = b"", at
        try:
            if not str(address).startswith(ARLO_PICTURES): raise ValueError
            with heat_plain.open(urllib.request.Request(address, headers={"User-Agent": ARLO_BROWSER}), timeout=30) as r:
                data = r.read(15000001)
                if when is None:
                    try: when = email.utils.parsedate_to_datetime(r.headers.get("Last-Modified") or "").timestamp()
                    except (TypeError, ValueError): pass
        except (OSError, http.client.HTTPException, ValueError): data = b""
        with lock:
            info = arlo_info.setdefault(device, {})
            good = data[:2] == b"\xff\xd8" and len(data) <= 15000000
            if at == 0 and info.pop("asked", None) and not good: info["note"] = "slow"
            when = time.time() if when == 0 else when
            if good and arlo_pass["token"] and any(c["device"] == device for c in arlo_seen["cameras"]) and (when or 0) >= (arlo_pictures.get(device, {}).get("at") or 0): arlo_pictures[device] = {"data": data, "at": when, "key": secrets.token_hex(4)}
    threading.Thread(target=run, daemon=True).start()
ARLO_PICTURES = "https://"

def arlo_event(e):
    """One message from Arlo: a new picture, or something about a camera."""
    if e.get("action") == "logout": arlo_pass["until"] = 0; raise HeatError("elsewhere")
    what, p = str(e.get("resource") or ""), e.get("properties") or e.get("states")
    if what == "devices":
        for device, said in (e.get("devices") if isinstance(e.get("devices"), dict) else {}).items():
            if isinstance(said, dict): arlo_note(device, said.get("properties") if isinstance(said.get("properties"), dict) else said)
    elif what.startswith(("cameras/", "doorbells/")):
        device = what.split("/")[1]; p = p if isinstance(p, dict) else {}
        arlo_note(device, p)
        address = p.get("presignedFullFrameSnapshotUrl") or p.get("presignedLastImageUrl")
        if address: arlo_fetch(device, address)
        elif isinstance(e.get("error"), dict):
            with lock:
                info = arlo_info.setdefault(device, {})
                if info.pop("asked", None): info["note"] = "standby" if str(e["error"].get("code")) == "4006" else "refused"
    elif e.get("deviceId") and e.get("presignedLastImageUrl"): arlo_fetch(str(e["deviceId"]), e["presignedLastImageUrl"])

def arlo_ask_hubs():
    """A base station says nothing until it is asked, and forgets who asked after a while."""
    for hub, cloud in {c["hub"]: c["cloud"] for c in arlo_seen["cameras"] if c["hub"] != c["device"]}.items():
        try:
            arlo_send(hub, cloud, "set", "subscriptions/{me}", {"devices": [hub]}, reply=False)
            arlo_send(hub, cloud, "get", "devices")
        except HeatError as error:
            if error.kind == "signed-out": raise

def arlo_listen():
    """Follows Arlo's messages until the line goes quiet or the sign-in needs renewing. False if Arlo cut it off."""
    asked, words = None, []
    request = urllib.request.Request(ARLO_API + "/hmsweb/client/subscribe", headers={"Authorization": arlo_pass["token"], "Auth-Version": "2", "SchemaVersion": "1", "Accept": "text/event-stream", "Cache-Control": "no-cache",
        "Origin": "https://my.arlo.com", "Referer": "https://my.arlo.com/", "User-Agent": "(iPhone15,2 18_1_1) iOS Arlo 5.4.3"})
    try:
        with arlo_opener["now"].open(request, timeout=ARLO_QUIET) as r:
            with lock: arlo_seen["stream"] = r
            while arlo_on() and time.time() < arlo_pass["until"]:
                line = r.readline(2000000)
                if not line: return not arlo_on()
                line = line.rstrip(b"\r\n")
                if line.startswith(b"data:"): words.append(line[5:].strip())
                if line or not words: continue
                try: e = json.loads(b"\n".join(words))
                except ValueError: e = None
                words = []
                if not isinstance(e, dict): continue
                if asked is None: arlo_seen.update(live=True, problem=None)
                if asked is None or time.monotonic() - asked > ARLO_HUB: asked = time.monotonic(); arlo_ask_hubs()
                if e.get("status") != "connected": arlo_event(e)
        return True
    except urllib.error.HTTPError as error:
        error.close()
        if error.code == 401: arlo_pass["until"] = 0
        raise HeatError("signed-out" if error.code == 401 else "blocked" if error.code in (403, 429) else "away")
    except TimeoutError: return True  # nothing happened for a while, which is normal
    except (OSError, http.client.HTTPException, ValueError):
        if asked is None and arlo_on(): raise HeatError("away")
        return not arlo_on()
    finally:
        with lock: arlo_seen.update(stream=None, live=False)

def arlo_hang_up():
    """Ends the line to Arlo at once, instead of when it next says something."""
    with lock: stream = arlo_seen["stream"]
    try:
        with socket.socket(fileno=os.dup(stream.fileno())) as s: s.shutdown(socket.SHUT_RDWR)
    except (OSError, ValueError, AttributeError): pass

def arlo_forget(note=None):
    with lock:
        arlo.clear(); arlo_login.clear(); arlo_info.clear(); arlo_pictures.clear(); arlo_streams.clear(); arlo_pass.update(token=None, user=None, until=0); arlo_seen.update(cameras=[], listed=-1e9, problem=None, note=note, asks=False)
        try: os.unlink(ARLO_SAVE)
        except FileNotFoundError: pass
    arlo_hang_up()

def watch_arlo():
    fails = 0
    while True:
        arlo_wake.clear(); kind = None
        if not arlo_on() or arlo_seen["asks"]: arlo_wake.wait(3600); time.sleep(.2); continue
        began = time.monotonic()
        try:
            with arlo_turn:
                if not arlo_on() or arlo_seen["asks"]: continue
                if time.time() >= arlo_pass["until"]:
                    login = arlo_enter(arlo["email"], arlo["password"], arlo["device"], arlo.get("trust")); trust = arlo_trust(login)
                    with lock:
                        if trust and trust != arlo.get("trust"): arlo["trust"] = trust; save(ARLO_SAVE, arlo)
                    arlo_call("/hmsweb/users/session/v3")
                if time.monotonic() - arlo_seen["listed"] > ARLO_LIST: arlo_list()
            fails = 0 if arlo_listen() or time.monotonic() - began > 20 else fails + 1
        except Exception as error:  # nothing about it goes to the log, because it may hold an address or the password
            kind = error.kind if isinstance(error, HeatError) else "odd"
            if kind == "password": arlo_forget("Arlo no longer accepts the saved password, so it was deleted here. Sign in again")
            elif arlo_on(): arlo_seen.update(problem=ARLO_WORDS[kind], asks=kind == "mfa")  # a code is only sent when somebody is there to type it
            fails = 1 if time.monotonic() - began > 900 else fails + 1
        if fails and arlo_on() and arlo_wake.wait(300 if kind == "none" else (5, 60, 300, 900, 3600)[min(fails, 5) - 1]): fails = 0  # guessing often would only get this Pi blocked

def arlo_job(busy, work):
    """Signing in takes a while, so it runs on its own and the page shows how it goes."""
    with lock:
        if arlo_seen["busy"]: raise Bad("Still busy. Try again in a moment.")
        arlo_seen.update(busy=busy, note=None)
    def run():
        note = None
        try:
            with arlo_turn:
                try: login = work()
                except ArloAsks as asks: arlo_send_code(asks.login); login = None
                if login:
                    # Saved first, so that a code is not wasted when what comes next fails.
                    with lock: arlo_login.clear(); arlo.update(email=login["email"], password=login["password"], device=login["device"], trust=arlo_trust(login)); save(ARLO_SAVE, arlo); arlo_seen.update(asks=False, problem=None)
                    try: arlo_call("/hmsweb/users/session/v3"); arlo_list()
                    except HeatError as error: arlo_seen["problem"] = ARLO_WORDS[error.kind]
        except Exception as error:
            kind = error.kind if isinstance(error, HeatError) else "odd"; note = ARLO_WORDS[kind].replace(". It is tried again later", ". Wait a while, then try again")
            if kind not in ("code", "waiting", "away"): arlo_login.clear()
            if kind == "password" or not arlo and not arlo_login: arlo_forget()
        with lock: arlo_seen.update(busy=None, note=note)
        arlo_wake.set()
    threading.Thread(target=run, daemon=True).start()

def login_arlo(q):
    email, password = q.get("email"), q.get("password")
    if type(email) is not str or not re.fullmatch(r"[^\s@]+@[^\s@]+", email) or len(email) > 200: raise Bad("That is not an email address.")
    if type(password) is not str or not 0 < len(password) <= 200: raise Bad("Type your Arlo password.")
    if arlo: raise Bad("An Arlo account is already signed in.")
    def work(): arlo_login.clear(); return arlo_enter(email, password, str(uuid.uuid4()))
    arlo_job("Signing in", work)

def resend_arlo(q):
    """Signs in again with what is known here, so that Arlo sends a new code. Only ever on a tap."""
    with lock: login = dict(arlo_login or arlo)
    if not login: raise Bad("Sign in to Arlo first.")
    if not arlo_login and not arlo_seen["asks"]: raise Bad("Arlo is not asking for a code.")
    if time.monotonic() - login.get("sent", -1e9) < ARLO_AGAIN: raise Bad("Arlo sent one a moment ago. Wait a minute, then try again.")
    arlo_job("Asking Arlo for a code", lambda: arlo_enter(login["email"], login["password"], login["device"], login.get("trust")))

def code_arlo(q):
    with lock: login = dict(arlo_login)
    if not login or time.monotonic() - login["sent"] > ARLO_LATE: arlo_login.clear(); raise Bad(ARLO_WORDS["late"] + ".")
    code = q.get("code")
    if login["kind"] != "app" and (type(code) is not str or not re.fullmatch(r"\d{6}", code, re.A)): raise Bad("The code has six digits.")
    def work():
        fine, error, data = arlo_sign(login, "/api/finishAuth", {"factorAuthCode": login["factor"], "isBrowserTrusted": True, **({} if login["kind"] == "app" else {"otp": code})})
        if not fine or not data.get("authCompleted"): raise HeatError({9238: "late", 9239: "denied"}.get(error) or ("waiting" if login["kind"] == "app" else "code"))
        arlo_accept(login, data)
        if data.get("browserAuthCode"):
            try: arlo_sign(login, "/api/startPairingFactor", {"factorType": "BROWSER", "factorData": "", "factorAuthCode": data["browserAuthCode"]})
            except HeatError: pass  # signed in all the same, but Arlo asks for a code again next time
        return login
    arlo_job("Checking with Arlo", work)

def logout_arlo(q):
    """Deletes the password, the sign-in and every picture here, and ends the sign-in at Arlo."""
    if arlo_seen["busy"]: raise Bad("Still busy. Try again in a moment.")
    headers, opener = arlo_headers(), arlo_opener["now"]
    signed = arlo_pass["token"]; arlo_forget()
    if signed:
        try: opener.open(urllib.request.Request(ARLO_API + "/hmsweb/logout", b"{}", headers, method="PUT"), timeout=10).close()
        except (OSError, http.client.HTTPException): pass

def arlo_order():
    """Every camera in the order chosen in Settings. A new one goes last."""
    order = config.get("cameras", {}).get("order", [])
    return sorted(arlo_seen["cameras"], key=lambda c: order.index(c["id"]) if c["id"] in order else len(order))

arlo_hidden = lambda c: c["id"] in config.get("cameras", {}).get("hidden", [])

def move_camera(q):
    """Moves a camera one place earlier (-1) or later (1)."""
    by = q.get("by")
    if type(by) is not int or by not in (-1, 1): raise Bad("A camera moves one place at a time.")
    with lock:
        order = [c["id"] for c in arlo_order()]
        if q.get("id") not in order: raise Bad("That camera is no longer here.")
        at = order.index(q["id"])
        if not 0 <= at + by < len(order): return  # already first or last
        order[at], order[at + by] = order[at + by], order[at]
        config.setdefault("cameras", {})["order"] = order; save(SAVE, config)

def show_camera(q):
    """Shows or hides one camera here. Nothing changes at Arlo."""
    if type(q.get("on")) is not bool: raise Bad("That is not one of the choices.")
    with lock:
        if not any(c["id"] == q.get("id") for c in arlo_seen["cameras"]): raise Bad("That camera is no longer here.")
        kept = config.setdefault("cameras", {}); kept["hidden"] = [i for i in kept.get("hidden", []) if i != q["id"]] + ([] if q["on"] else [q["id"]]); save(SAVE, config)

def take_picture(q):
    """Asks one camera for a new picture. It wakes the camera, so this only happens on a tap."""
    with lock:
        camera = next((c for c in arlo_seen["cameras"] if c["id"] == q.get("id")), None)
        if not camera or not arlo_on() or arlo_hidden(camera): raise Bad("That camera is no longer here.")
        if not arlo_seen["live"]: raise Bad("Not connected to Arlo yet. Try again in a moment.")
        info = arlo_info.setdefault(camera["device"], {})
        if time.monotonic() - info.get("asked", -1e9) < ARLO_SLOW: return
        info["asked"] = time.monotonic(); info.pop("note", None)
    try: arlo_send(camera["hub"], camera["cloud"], "set", camera["kind"] + "/" + camera["device"], {"activityState": "fullFrameSnapshot"}, "/hmsweb/users/devices/fullFrameSnapshot")
    except HeatError as error:
        with lock: info.pop("asked", None); info["note"] = error.kind
        if error.kind == "signed-out": arlo_hang_up()

def live_camera(q):
    """Starts live video from one camera, or joins it. It drains the battery, so it ends soon after the last viewer leaves."""
    with lock:
        camera = next((c for c in arlo_seen["cameras"] if c["id"] == q.get("id")), None)
        if not camera or not arlo_on() or arlo_hidden(camera): raise Bad("That camera is no longer here.")
        if not os.path.exists(ARLO_PLAYER): raise Bad("The video player is missing on this Pi. Update Command center again to get it.")
        if not arlo_seen["live"]: raise Bad("Not connected to Arlo yet. Try again in a moment.")
        turn = arlo_streams.setdefault(camera["device"], {"url": None, "seen": 0, "turn": threading.Lock()})
    with turn["turn"]:
        if turn["url"] and time.monotonic() - turn["seen"] < ARLO_LEFT: turn["seen"] = time.monotonic(); return
        try: data = arlo_send(camera["hub"], camera["cloud"], "set", camera["kind"] + "/" + camera["device"], {"activityState": "startUserStream", "cameraId": camera["device"]}, "/hmsweb/users/devices/startStream")
        except HeatError as error:
            if error.kind == "signed-out": arlo_hang_up()
            raise Bad(ARLO_WORDS[error.kind] + ".")
        address = str(data.get("url") if isinstance(data, dict) else "").replace(":80/", "/")
        if address.startswith("http://") and not ARLO_NEAR: address = "https://" + address[7:]
        if not re.match(ARLO_NEAR or r"https://[a-z0-9-]+(\.[a-z0-9-]+)+(:\d+)?/", address): raise Bad("Arlo sent live video in a form that this version can't show (" + (re.match(r"[a-z]{1,8}(?=:)", address) or ["none"])[0] + ").")
        turn.update(url=address, seen=time.monotonic(), key=(urllib.parse.parse_qs(urllib.parse.urlsplit(address).query).get("egressToken") or [""])[0], ready=False)
    def end():
        while time.monotonic() - turn["seen"] < ARLO_LEFT: time.sleep(1)
        turn["url"] = None
        if not arlo_on(): return
        try: arlo_send(camera["hub"], camera["cloud"], "set", camera["kind"] + "/" + camera["device"], {"activityState": "idle"})
        except HeatError: pass  # Arlo also ends it by itself when nobody watches
    threading.Thread(target=end, daemon=True).start()

def live_part(name, rest, span=None):
    """(status, kind, what Arlo sent, its range) for one piece of live video. The page only ever talks to this Pi."""
    with lock:
        camera = next((c for c in arlo_seen["cameras"] if c["id"] == name), None)
        turn = arlo_streams.get(camera["device"]) if camera and arlo_on() and not arlo_hidden(camera) else None
    if not turn or not turn["url"]: return 404, "text/plain", b"Not live", None
    turn["seen"] = time.monotonic(); start = turn["url"]; home = "/".join(start.split("/")[:3])
    address = start if rest == "start.mpd" else home + rest[1:] if rest.startswith("@/") else urllib.parse.urljoin(start, rest)
    if not address.startswith(home + "/"): return 404, "text/plain", b"Not found", None
    headers = {"Accept": "*/*", "Accept-Encoding": "identity", "Origin": "https://my.arlo.com", "Referer": "https://my.arlo.com/", "User-Agent": ARLO_BROWSER, **({"Egress-Token": turn["key"]} if turn["key"] else {}), **({"Range": span} if span else {})}
    ends = time.monotonic() + (0 if turn["ready"] or rest != "start.mpd" else ARLO_START)
    while True:
        try:
            with heat_plain.open(urllib.request.Request(address, headers=headers), timeout=20) as r: status, data, part = r.status, r.read(20000000), r.headers.get("Content-Range")
            if rest != "start.mpd": return status, "application/octet-stream", data, part
            if b"<MPD" in data[:3000]: break
        except urllib.error.HTTPError as error:
            status, to = error.code, error.headers.get("Location"); error.close()
            if rest == "start.mpd" and to and 300 < status < 309:  # another of Arlo's servers has it
                to = urllib.parse.urljoin(address, to)
                if to.split(":")[0] == address.split(":")[0] and turn.get("moved", 0) < 5: turn.update(url=to, moved=turn.get("moved", 0) + 1); address = to; home = "/".join(to.split("/")[:3]); continue
        except (OSError, http.client.HTTPException, ValueError): status = 502
        if time.monotonic() > ends or not turn["url"]: return 502, "text/plain", str(status).encode(), None
        turn["seen"] = time.monotonic(); time.sleep(1)  # the camera is still waking up
    turn["ready"] = True
    # Whole addresses point back here, and the page keeps its own time.
    text = data.decode("utf-8", "replace").replace(home + "/", "/live/" + name + "/@/"); text = re.sub(r"<UTCTiming\b[^>]*?/>|<UTCTiming\b.*?</UTCTiming>", "", text, flags=re.S)
    return 200, "application/dash+xml", text.encode(), None

def camera_picture(name):
    """The newest picture of a camera, for the page."""
    with lock:
        camera = next((c for c in arlo_seen["cameras"] if c["id"] == name), None)
        return arlo_pictures.get(camera["device"], {}).get("data") if camera and arlo_on() and not arlo_hidden(camera) else None

def arlo_state():
    """None while the tab is switched off."""
    if not setting("cameras"): return None
    def shown(c):
        info, picture = arlo_info.get(c["device"], {}), arlo_pictures.get(c["device"])
        if time.monotonic() - info.get("asked", 1e18) > ARLO_SLOW: info.pop("asked"); info["note"] = "slow"
        at = picture and picture["at"] and time.localtime(picture["at"])
        return {"id": c["id"], "name": c["name"], "battery": info.get("battery"), "charging": bool(info.get("charging")), "online": info.get("online"), "off": bool(info.get("off")), "taking": "asked" in info,
                "note": ARLO_WORDS[info["note"]] if info.get("note") else None, "picture": picture and picture["key"], "newest": picture["at"] if picture else None,
                "at": at and ("" if at[:3] == time.localtime()[:3] else time.strftime("%B ", at) + str(at.tm_mday) + ", ") + time.strftime("%H:%M", at)}
    with lock:
        if arlo_login and not arlo_seen["busy"] and time.monotonic() - arlo_login["sent"] > ARLO_LATE: arlo_login.clear(); arlo_seen["note"] = ARLO_WORDS["late"]
        return {"signed": bool(arlo) and not arlo_seen["busy"], "code": arlo_login.get("kind") if not arlo_seen["busy"] else None, "asks": arlo_seen["asks"], "busy": arlo_seen["busy"], "note": arlo_seen["note"], "problem": arlo_seen["problem"], "live": arlo_seen["live"], "cameras": [shown(c) for c in arlo_order() if not arlo_hidden(c)], "all": [{"id": c["id"], "name": c["name"], "on": not arlo_hidden(c)} for c in arlo_order()]}

class Pictures(Handler):
    """The page's usual server, with the camera pictures and live video behind the same sign-in."""
    def do_GET(self):
        if self.path == "/dash.min.js":
            if not self.allowed(): return
            try:
                with open(ARLO_PLAYER, "rb") as f: return self.reply(200, "text/javascript", f.read(), {"Cache-Control": "private, max-age=86400"})
            except OSError: return self.reply(404, "text/plain", b"Not found")
        live = re.fullmatch(r"/live/([0-9a-f]{12})/([!-~]+)", self.path)
        if live:
            if not self.allowed(): return
            status, kind, data, part = live_part(live[1], live[2], self.headers.get("Range"))
            try: return self.reply(status, kind, data, {"Content-Range": part} if part else {})
            except OSError: return  # the viewer left
        name = re.fullmatch(r"/camera/([0-9a-f]{12})", self.path)
        if not name: return super().do_GET()
        if not self.allowed(): return
        data = camera_picture(name[1])
        if data: self.reply(200, "image/jpeg", data)
        else: self.reply(404, "text/plain", b"Not found")
Handler = Pictures  # serve() uses this one
PAGE_RULES = PAGE_RULES.replace("script-src", "script-src 'self'").replace("img-src", "media-src blob:; img-src")  # the video player and what it plays

# Every reading on the pages, kept for 30 days in one small database on this Pi.
#   minutes: every minute for 7 days, only with "Extra detail"
#   fives:   every 5 minutes for 30 days
#   hours:   every hour for 30 days, made from the fives, so a month opens quickly
# Each row is the low, average and high of its time. What is not a number is an event: when it changed, and to what.
# To spare the SD card, new rows wait in memory and are written together every 15 minutes, so a power cut loses 15 minutes at most.
import ctypes, sqlite3
HISTORY_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "history.db")
HISTORY_DAYS = 30
TIERS = {60: ("minutes", 7), 300: ("fives", HISTORY_DAYS), 3600: ("hours", HISTORY_DAYS)}
HISTORY_LOOK, HISTORY_COUNT, HISTORY_WRITE = 2, 10, 900  # seconds between looks at states, at numbers, and between writes
HISTORY_MOST, HISTORY_EACH = 600, 80  # different readings in all, and from one Pi, so an odd one can't take every place
HISTORY_CHANGES, HISTORY_KEPT = 100, 20000  # changes of one reading: between two writes, and in all
HISTORY_SIZE, HISTORY_ROOM = 300e6, 300e6  # the log never gets larger than this, and leaves this much of the card free
CLOCK_SET = "/run/systemd/timesync/synchronized"
history_lock = threading.RLock()  # "lock" is never taken while holding this one
history_seats = threading.BoundedSemaphore(2)  # charts being read at once
history = {"db": None, "ids": {}, "open": {}, "events": [], "state": {}, "changes": {}, "groups": {}, "new": set(), "next": 1, "wrote": -1e9, "small": None, "sure": False, "problem": ""}
away = {}  # Pi id -> since when it does not answer
last_up = {}  # Pi id -> how long it had been on at the last look
ORDER = ("online internet battery chip load memory disk signal in out wall solar ac usb dc left way ms down up lost blocked inside target heat cool humidity doing mode comfort fan "
         "temp feels wind gusts projects").split()

class Timex(ctypes.Structure):  # the start of struct timex, with room for the rest
    _fields_ = [("modes", ctypes.c_uint), ("offset", ctypes.c_long), ("freq", ctypes.c_long), ("maxerror", ctypes.c_long), ("rest", ctypes.c_char * 400)]

def time_is_synced():
    """True when the system says its clock follows the internet. Setting the clock by hand ends that.
    timedatectl can't be asked, because it refuses a service without a fixed user. This is the check it makes itself."""
    try:
        now = Timex()  # with nothing filled in, it only reads
        return ctypes.CDLL(None).adjtimex(ctypes.byref(now)) >= 0 and now.maxerror < 16000000
    except (OSError, AttributeError): return False

def clock_is_set():
    """A Pi without a battery for its clock wakes up in the past, until the internet tells it the time."""
    return os.path.exists(CLOCK_SET) or time.monotonic() > 600 or time_is_synced()

def plain(text, most=80):
    """What another Pi sends can hold characters that no file accepts."""
    return str(text)[:most].encode("utf-8", "replace").decode().replace("\0", "")

said = {}
def history_say(text):
    """The same words at most once an hour."""
    if len(said) > 200: said.clear()
    if time.monotonic() - said.get(text, -1e9) > 3600: said[text] = time.monotonic(); print("history:", text, flush=True)

def history_now(own=None):
    """What the pages show now, as (key, name, kind, value). The kind "state" is for words."""
    rows, now = [], time.time()
    def add(key, name, kind, value): rows.append((key, name, kind, value))
    def machine_rows(at, s, devices):
        add(at + "chip", "Chip temperature", "temp", s.get("chip")); add(at + "load", "Busy", "pct", s.get("load"))
        add(at + "memory", "Memory", "pct", s.get("memory")); add(at + "disk", "Storage", "pct", s.get("disk"))
        net = s.get("network") if isinstance(s.get("network"), dict) else {}
        if net.get("kind") == "wifi": add(at + "signal", "Wi-Fi signal", "dbm", net.get("signal"))
        add(at + "down", "Receiving", "bps", net.get("down")); add(at + "up", "Sending", "bps", net.get("up"))
        projects = [p for p in s.get("projects") or [] if isinstance(p, dict)]
        if projects: add(at + "projects", "Projects", "state", "Stopped: " + ", ".join(str(p.get("name")) for p in projects if not p.get("running")) if any(not p.get("running") for p in projects) else "All running")
        for d in devices[:60]:
            if not isinstance(d, dict) or type(d.get("id")) is not int or not 0 <= d["id"] < 10**9: continue
            key, value, kind = f"{at}d{d['id']}", d.get("value"), str(d.get("kind"))
            words = {"switch": ("Off", "On"), "contact": ("Closed", "Open"), "motion": ("Quiet", "Moving")}.get(kind)
            if words: add(key, d.get("name"), "state", None if value is None else words[bool(value)])
            elif kind in ("temperature", "speed"): add(key, d.get("name"), "temp" if kind == "temperature" else "pct", value)
    def pi_rows(i, look):
        s = (look.get("state") or {}).get("system")
        if s:
            away.pop(i, None)
            up = s.get("up") if type(s.get("up")) in (int, float) else 0
            restarted = up < last_up.get(i, 0); last_up[i] = up
            add(f"pi.{i}.online", "Online", "state", "Restarted" if restarted else "Online")
            machine_rows(f"pi.{i}.", s, look["state"].get("devices") or [])
        elif look.get("error"):  # one missed answer is nothing to write down
            add(f"pi.{i}.online", "Online", "state", "Offline" if now - away.setdefault(i, now) > 20 else ...)
    def internet_rows():
        i = internet_now
        if i["up"] is not None: add("net.internet", "Internet", "state", "Up" if i["up"] else "Down"); add("net.ms", "Response time", "ms", i["ms"])
    def ecoflow_rows():
        e = ecoflow_state() if setting("power") else None
        if e:
            r = e["reading"] or {}
            for key, name, kind, what in (("battery", "Battery", "pct", "battery"), ("in", "Power in", "watts", "in"), ("out", "Power out", "watts", "out"), ("ac", "AC outlets", "watts", "ac"), ("usb", "USB ports", "watts", "usb"), ("dc", "12V socket", "watts", "dc"), ("wall", "From the wall", "watts", "wall"), ("solar", "From solar", "watts", "solar"), ("left", "Time left", "minutes", "minutes")):
                add("power." + key, name, kind, r.get(what))
            add("power.way", "Battery use", "state", {"charging": "Charging", "discharging": "In use", "idle": "Idle"}.get(r.get("way")))
    def dish_rows():
        d = starlink_state()
        if d:
            r = d["reading"] or {}
            add("dish.online", "Starlink", "state", None if not r else "Online" if r["online"] else "Offline")
            for key, name, kind in (("down", "Receiving", "bps"), ("up", "Sending", "bps"), ("ms", "Response time", "ms"), ("lost", "Lost signals", "pct"), ("blocked", "Blocked view", "pct")): add("dish." + key, name, kind, r.get(key))
    def heating_rows():
        h = thermostat_state()
        if h and h["signed"]:
            r, at = h["reading"] or {}, heat_key()
            on = r.get("connected")
            if at:
                for key, name, kind in (("inside", "Inside", "temp"), ("target", "Set to", "temp"), ("humidity", "Humidity", "pct")): add(at + key, name, kind, r.get(key) if on else None)
                if r.get("mode") == "auto": add(at + "heat", "Heat to", "temp", r["heat"]); add(at + "cool", "Cool to", "temp", r["cool"])
                add(at + "doing", "Heating", "state", {"heating": "Heating", "cooling": "Cooling", "fan": "Fan running", "extra": "Heating, extra", "idle": "Idle"}.get(r.get("doing")) if on else "Not connected" if r else None)
                add(at + "mode", "Mode", "state", str(r["mode"]).capitalize() if on else None)
                add(at + "comfort", "Comfort", "state", next((c["name"] for c in r.get("comforts", []) if c["ref"] == r.get("comfort")), None) if on else None)
                add(at + "fan", "Fan", "state", str(r["fan"]).capitalize() if on and r.get("fan") else None)
    def weather_rows():
        w = weather_state()
        if w["reading"]:
            for key, name, kind in (("temp", "Outside", "temp"), ("feels", "Feels like", "temp"), ("wind", "Wind", "wind"), ("gusts", "Gusts", "wind"), ("humidity", "Humidity", "pct")): add("weather." + key, name, kind, w["reading"].get(key))
    def cameras_rows():
        a = arlo_state()
        for c in (a or {}).get("cameras", []) if a and a["signed"] else []:
            add(f"cam.{c['id']}.battery", c["name"] + " battery", "pct", c["battery"])
            add(f"cam.{c['id']}.state", c["name"], "state", "Switched off" if c["off"] else None if c["online"] is None else "Connected" if c["online"] else "Not connected")
    with lock: pis = [(p["id"], dict(seen.get(p["id"], {}))) for p in config["pis"]]
    if own: pis.append((0, own))
    # Each source on its own, so one that sends something odd does not stop the others.
    for what, *about in [(machine_rows, "pi.0.", x, []) if i == 0 else (pi_rows, i, x) for i, x in pis] + [(internet_rows,), (ecoflow_rows,), (dish_rows,), (heating_rows,), (weather_rows,), (cameras_rows,)]:
        try: what(*about)
        except (TypeError, ValueError, KeyError, AttributeError, IndexError, OverflowError) as error: history_say(f"{what.__name__} {about[0] if about else ''}: {type(error).__name__}")
    return rows

def heat_key():
    """Each thermostat has its own history. The page only ever asks for "heat", which is the chosen one."""
    chosen = re.sub(r"\W", "", str(thermostat.get("id") or ""))[:40]
    return f"heat-{chosen}." if chosen else None

def stored(key): return (heat_key() or "heat.") + key[5:] if key.startswith("heat.") else key

def history_broken(error): return isinstance(error, sqlite3.DatabaseError) and ("malformed" in str(error) or "not a database" in str(error))

def history_set_aside(db):
    """A damaged file is kept for a week, in case someone wants to look, and a new one is started."""
    if history["db"] is not db: return  # someone else found the same damage first
    history_shut()
    os.replace(HISTORY_SAVE, HISTORY_SAVE + ".damaged"); os.utime(HISTORY_SAVE + ".damaged")
    if os.path.exists(HISTORY_SAVE + "-journal"): os.remove(HISTORY_SAVE + "-journal")
    print("history: the file was damaged and has been set aside", flush=True)

def history_shut():
    db, history["db"] = history["db"], None
    if db:
        try: db.close()
        except sqlite3.Error: pass

def history_open():
    with history_lock:
        try: history_start()
        except sqlite3.DatabaseError as error:
            if not history_broken(error): history_shut(); raise  # a full or read-only card; the file itself is fine
            history_set_aside(history["db"]); history_start()

def history_start():
    db = history["db"] = sqlite3.connect(HISTORY_SAVE, isolation_level=None, check_same_thread=False, timeout=5)
    db.execute("ATTACH ':memory:' AS new"); db.execute("PRAGMA temp_store = MEMORY")
    for name, _ in TIERS.values():
        for place in ("main", "new"): db.execute(f"CREATE TABLE IF NOT EXISTS {place}.{name} (t INTEGER, s INTEGER, lo REAL, avg REAL, hi REAL, PRIMARY KEY (t, s)) WITHOUT ROWID")
    db.execute("CREATE TABLE IF NOT EXISTS main.events (s INTEGER, t INTEGER, value TEXT, PRIMARY KEY (s, t)) WITHOUT ROWID")
    db.execute("CREATE TABLE IF NOT EXISTS main.series (id INTEGER PRIMARY KEY, key TEXT UNIQUE, name TEXT, kind TEXT, seen INTEGER)")
    ids = {key: (i, name, kind) for i, key, name, kind in db.execute("SELECT id, key, name, kind FROM series")}
    history.update(ids=ids, open={}, events=[], state={}, small=None, changes={}, groups={}, new=set(), next=max((v[0] for v in ids.values()), default=0) + 1)
    for key in ids: history["groups"][group_of(key)] = history["groups"].get(group_of(key), 0) + 1
    # After a power cut, nothing is known from the last thing written until now. Anything later than now came from a wrong clock.
    now = int(time.time())
    last = db.execute("SELECT max(t) FROM fives WHERE t <= ?", (now,)).fetchone()[0] or 0
    for s, t, value in db.execute("SELECT s, max(t), value FROM events WHERE t <= ? GROUP BY s", (now,)).fetchall():
        if value is not None: db.execute("INSERT OR IGNORE INTO events VALUES (?, ?, NULL)", (s, max(t + 1, last + 300)))

def group_of(key): return ".".join(key.split(".")[:2]) if key.startswith("pi.") else key.split(".")[0]

def reading_id(key, name, kind):
    """The number of a reading. New ones and new names wait for the next write, like everything else."""
    name = plain(name or key, 60)
    known = history["ids"].get(key)
    if known and known[1:] == (name, kind): return known[0]
    if not known:
        group = group_of(key)
        if len(history["ids"]) >= HISTORY_MOST or history["groups"].get(group, 0) >= HISTORY_EACH or not re.fullmatch(r"[\w.-]{1,80}", key, re.A): return None
        history["groups"][group] = history["groups"].get(group, 0) + 1
        i, history["next"] = history["next"], history["next"] + 1
    else: i = known[0]
    history["ids"][key] = (i, name, kind); history["new"].add(key)
    return i

def history_add(rows, now, numbers=True):
    """Counts one look at everything. States are written down only when they change."""
    with history_lock:
        for step in TIERS:
            if step == 3600 or step == 60 and not setting("minutes"): history["open"].pop(step, None) if step == 60 else None; continue
            box = history["open"].get(step)
            if not box or box["t"] != now // step * step:
                if box: put_open(step, box)
                history["open"][step] = {"t": now // step * step, "rows": {}}
        for key, name, kind, value in rows:
            if kind == "state":
                if value is ...: continue  # not sure yet, so it stays as it was
                i = reading_id(key, name, kind)
                value = None if value is None else plain(value)
                if i is None or history["state"].get(i) == value: continue
                n = history["changes"][i] = history["changes"].get(i, 0) + 1
                if n > HISTORY_CHANGES: continue  # it changes all the time, so the rest waits for the next write
                history["state"][i] = value
                history["events"].append((i, now, value))
            elif numbers and type(value) in (int, float) and abs(value) < 1e13:  # also leaves out what is no number
                i = reading_id(key, name, kind)
                if i is None: continue
                for box in history["open"].values():
                    r = box["rows"].get(i)
                    if r: r[0] = min(r[0], value); r[1] += value; r[2] += 1; r[3] = max(r[3], value)
                    else: box["rows"][i] = [value, value, 1, value]
        # What is no longer there, such as a removed device or a tab that was switched off, is not known from now on.
        there = {history["ids"][r[0]][0] for r in rows if r[2] == "state" and r[0] in history["ids"]}
        for i, value in history["state"].items():
            if value is not None and i not in there: history["state"][i] = None; history["events"].append((i, now, None))

def put_open(step, box):
    short = lambda v: float(f"{v:.6g}")
    history["db"].executemany(f"INSERT OR REPLACE INTO new.{TIERS[step][0]} VALUES (?, ?, ?, ?, ?)",
        [(box["t"], i, *((None, short(total / n), None) if lo == hi else (short(lo), short(total / n), short(hi)))) for i, (lo, total, n, hi) in box["rows"].items()])

def history_write(everything=False):
    """Moves what waits in memory to the card in one go, and drops what is too old."""
    with history_lock:
        db, now = history["db"], int(time.time())
        if everything:
            for step, box in history["open"].items(): put_open(step, box)
            history["open"].clear()
        try:
            if shutil.disk_usage(os.path.dirname(os.path.abspath(HISTORY_SAVE))).free < HISTORY_ROOM: raise OSError("the storage is almost full")
            gone = history_save(db, now)
        except Exception as error:
            if db.in_transaction: db.execute("ROLLBACK")
            history["wrote"] = time.monotonic()
            if history_broken(error): history_set_aside(db); history_start(); return
            history["problem"] = "Nothing is being added now, because the storage on this Pi is almost full." if isinstance(error, OSError) or "full" in str(error) else "The history could not be written. It tries again every 15 minutes."
            history_say(f"not written: {error}")
            for name, _ in TIERS.values(): db.execute(f"DELETE FROM new.{name} WHERE t < ? OR t > ?", (now - 86400, now + 3600))  # a full card must not fill the memory too
            history["events"] = history["events"][-5000:]
        else:
            history["problem"] = ""
            for step, (name, _) in TIERS.items():
                box = history["open"].get(step)
                db.execute(f"DELETE FROM new.{name} WHERE t <> ?", (box["t"] if box else -1,))
            history["events"], history["new"] = [], set()
            if gone:
                history["ids"] = {k: v for k, v in history["ids"].items() if v[0] not in gone}
                history["groups"] = {}
                for key in history["ids"]: history["groups"][group_of(key)] = history["groups"].get(group_of(key), 0) + 1
        history["changes"] = {}
        history["wrote"] = time.monotonic()
        old = HISTORY_SAVE + ".damaged"
        if os.path.exists(old) and now - os.path.getmtime(old) > 7 * 86400: os.remove(old)

def history_save(db, now):
    db.execute("BEGIN IMMEDIATE")
    for key in history["new"]: i, name, kind = history["ids"][key]; db.execute("INSERT INTO series VALUES (?, ?, ?, ?, ?) ON CONFLICT (id) DO UPDATE SET name = excluded.name, kind = excluded.kind", (i, key, name, kind, now))
    for step, (name, days) in TIERS.items():
        box = history["open"].get(step)
        if step != 3600: db.execute(f"INSERT OR IGNORE INTO main.{name} SELECT * FROM new.{name} WHERE t <> ?", (box["t"] if box else -1,))
    newest = db.execute("SELECT max(t) FROM main.hours WHERE t <= ?", (now,)).fetchone()[0] or 0
    db.execute("INSERT OR REPLACE INTO main.hours SELECT t / 3600 * 3600 AS h, s, min(coalesce(lo, avg)), avg(avg), max(coalesce(hi, avg)) FROM main.fives WHERE t >= ? AND t <= ? GROUP BY h, s", (newest, now))
    db.executemany("INSERT OR REPLACE INTO main.events VALUES (?, ?, ?)", history["events"])
    for i in {e[0] for e in history["events"]}: db.execute("DELETE FROM main.events WHERE s = :s AND t < (SELECT t FROM main.events WHERE s = :s ORDER BY t DESC LIMIT 1 OFFSET :kept)", {"s": i, "kept": HISTORY_KEPT})
    if history["sure"]:  # written while the clock was ahead
        for name in ("minutes", "fives", "hours", "events"): db.execute(f"DELETE FROM main.{name} WHERE t > ?", (now + 3600,))
    # A wrong clock must not empty the log, so old rows only go while the system says its clock is right. The size limit works without that.
    gone = []
    if history["sure"]:
        for name, days in TIERS.values(): db.execute(f"DELETE FROM main.{name} WHERE t < ?", (now - days * 86400 - 3600,))
        # The last change before the 30 days stays, because it says how things were when they began.
        db.execute("DELETE FROM main.events WHERE t < :old AND t < (SELECT max(t) FROM main.events AS e WHERE e.s = events.s AND e.t <= :old)", {"old": now - HISTORY_DAYS * 86400})
        gone = [i for i, in db.execute("SELECT id FROM series WHERE seen < ?", (now - HISTORY_DAYS * 86400,))]
    here = {r[0] for r in db.execute("SELECT DISTINCT s FROM main.fives WHERE t >= ? AND t <= ?", (now - 1200, now))} | {i for i, v in history["state"].items() if v is not None}
    gone = [i for i in gone if i not in here]
    db.executemany("UPDATE series SET seen = ? WHERE id = ?", [(now, i) for i in here])
    for i in gone: db.execute("DELETE FROM main.events WHERE s = ?", (i,)); db.execute("DELETE FROM series WHERE id = ?", (i,))
    # Too large: the oldest day goes, and first that of every minute.
    pages, free, size = (db.execute(f"PRAGMA main.{what}").fetchone()[0] for what in ("page_count", "freelist_count", "page_size"))
    if (pages - free) * size > HISTORY_SIZE:
        for name in ("minutes", "fives"):
            first = db.execute(f"SELECT min(t) FROM main.{name}").fetchone()[0]
            if first is not None and first < now - 86400:
                db.execute(f"DELETE FROM main.{name} WHERE t < ?", (first + 86400,))
                if name == "fives":
                    db.execute("DELETE FROM main.hours WHERE t < ?", (first + 86400,)); db.execute("DELETE FROM main.events WHERE t < :old AND t < (SELECT max(t) FROM main.events AS e WHERE e.s = events.s AND e.t <= :old)", {"old": first + 86400})
                break
    db.execute("COMMIT")
    return gone

def erase_history(q):
    """Removes the whole log from the card. It starts again at once, unless it is switched off."""
    with history_lock:
        try:
            history_shut()
            for end in ("", "-journal", ".damaged"):
                if os.path.exists(HISTORY_SAVE + end): os.remove(HISTORY_SAVE + end)
            history["problem"] = ""
            history_start()
        except (OSError, sqlite3.Error): raise Bad("The history could not be erased. Is the storage full?")

def watch_history():
    while not clock_is_set(): time.sleep(5)
    counted, start, held, checked, own, db = -1e9, time.time() - time.monotonic(), None, -1e9, None, None
    began = time.monotonic()
    while True:
        try:
            db = history["db"]
            if not db: history_open(); history["wrote"] = time.monotonic(); db = history["db"]
            # The clock jumped, or is behind what is already written. Wait until the internet confirms it, or it runs for an hour.
            moved = time.time() - time.monotonic() - start
            with history_lock: newest = history["db"].execute("SELECT max(t) FROM main.fives").fetchone()[0] or 0
            if time.monotonic() - checked > 600 or abs(moved) > 120 or held: history["sure"], checked = time_is_synced(), time.monotonic()
            if abs(moved) > 120 or newest > time.time() + 600 and not history["sure"] and held is None:
                start += moved
                held = time.monotonic()
            if held is not None and (history["sure"] or time.monotonic() - held > 3600): held = False
            if held: time.sleep(10); continue
            if not setting("record"):
                with history_lock:
                    if history["state"] or history["open"]: history_forget(); history_write(True)
                if time.monotonic() - history["wrote"] >= HISTORY_WRITE: history_write()  # what is there still gets old
                time.sleep(HISTORY_LOOK); continue
            due = time.monotonic() - counted >= HISTORY_COUNT
            if due: counted = time.monotonic()
            with lock: looks = [seen.get(p["id"]) for p in config["pis"]]
            # Its own readings, unless it is in the list and already counted there. Right after a start, that is not known yet.
            early = None in looks and time.monotonic() - began < 30
            if due: own = None if early or machine() and machine() in [((x.get("state") or {}).get("system") or {}).get("id") for x in looks if x] else system()
            history_add(history_now(own), int(time.time()), due)
            waited = time.monotonic() - history["wrote"]
            # An update first saves a copy of this program's files, and they must not change under it.
            if waited >= HISTORY_WRITE and ((app_status() or {}).get("state") != "running" or waited > 2 * HISTORY_WRITE): history_write()
        except Exception as error:
            history_say(f"{type(error).__name__} {error}")
            with history_lock:
                if db and history_broken(error): history_set_aside(db)
            time.sleep(30)
        time.sleep(HISTORY_LOOK)

def history_forget():
    """From now on nothing is known."""
    now = int(time.time())
    history["events"] += [(i, now, None) for i, value in history["state"].items() if value is not None]
    history["state"] = {}

def history_close():
    """A normal stop writes everything down first."""
    if not history_lock.acquire(timeout=10): return
    try:
        if not history["db"]: return
        history_forget(); history_write(True); history_shut()
    except Exception as error: print("history:", type(error).__name__, error, flush=True)
    finally: history_lock.release()

def history_rows(keys, a, b, step):
    """The low, average and high for each step of time, from the smallest table that has them."""
    db, ids = history["db"], {history["ids"][stored(k)][0]: k for k in keys if stored(k) in history["ids"]}
    for size, box in history["open"].items(): put_open(size, box)
    if step >= 3600:
        until = db.execute("SELECT max(t) FROM main.hours WHERE t <= ?", (int(time.time()),)).fetchone()[0] or 0  # the last one may not be complete
        parts = [("main.hours", a, min(b, until)), ("main.fives", max(a, until), b), ("new.fives", a, b)]
    else: parts = [(f"{place}.{TIERS[60 if step < 300 else 300][0]}", a, b) for place in ("main", "new")]
    marks = ",".join(map(str, ids))  # numbers from the database itself
    query = " UNION ALL ".join(f"SELECT t, s, lo, avg, hi FROM {table} WHERE t >= {int(x)} AND t < {int(y)} AND s IN ({marks})" for table, x, y in parts)
    out = {k: [] for k in ids.values()}
    short = lambda v: float(f"{v:.5g}")
    for t, s, lo, avg, hi in db.execute(f"SELECT t / {step} * {step} AS x, s, min(coalesce(lo, avg)), avg(avg), max(coalesce(hi, avg)) FROM ({query}) GROUP BY x, s ORDER BY x") if ids else ():
        out[ids[s]].append([t, short(lo), short(avg), short(hi)])
    return out

def history_events(key, a, b):
    i = history["ids"][stored(key)][0]
    rows = history["db"].execute("SELECT t, value FROM events WHERE s = ? AND t < ? AND t >= coalesce((SELECT max(t) FROM events WHERE s = ? AND t <= ?), 0) ORDER BY t", (i, b, i, a)).fetchall()
    rows += [(t, v) for s, t, v in history["events"] if s == i and t < b]
    old = [r for r in rows if r[0] <= a]
    rows = old[-1:] + [r for r in rows if r[0] > a]
    out = []
    for at, (t, value) in enumerate(rows):
        # Installing an update restarts this program. That moment is no gap.
        if value is None and out and at + 1 < len(rows) and rows[at + 1][0] - t < 180 and rows[at + 1][1] == out[-1][1]: continue
        if out and out[-1][1] == value: continue
        out.append([t, value])
    if len(out) > 2000:  # a busy motion sensor: leave out what is too short to see
        least = (b - a) / 1000
        out = [e for at, e in enumerate(out) if at + 1 == len(out) or out[at + 1][0] - e[0] >= least]
        out = [e for at, e in enumerate(out) if not at or out[at - 1][1] != e[1]]
    return out

def history_known():
    """The readings that belong to what is on the pages, in the order they are shown."""
    with lock: groups = {f"pi.{p['id']}" for p in config["pis"]} | {"pi.0"}
    heat = (heat_key() or " ")[:-1]
    with history_lock: known = list(history["ids"].items())
    out = []
    for key, (i, name, kind) in known:
        group, _, last = key.rpartition(".")
        if key.startswith("heat-"):
            if group != heat: continue
            key = "heat." + last
        if group.startswith("pi.") and group not in groups: continue
        tab = {"power": "power", "dish": "starlink", "heat": "thermostat", "cam": "cameras"}.get(re.split(r"[.-]", key)[0])
        if tab and not setting(tab): continue
        rank = ORDER.index(last) if last in ORDER else 100 + int(last[1:]) if re.fullmatch(r"d\d{1,9}", last) else 99
        out.append((group, rank, key, i, name, kind))
    return sorted(out)

def history_small():
    """The last 24 hours of everything, for the small charts."""
    known = history_known()
    now = int(time.time())
    with history_lock:
        if not history["db"]: return {"series": None}
        if history["small"] and 0 <= now - history["small"]["now"] < 60 and history["small"]["keys"] == [k[2:] for k in known]: return {k: v for k, v in history["small"].items() if k != "keys"}
        step = 1800
        start = (now - 86400) // step * step + step
        numbers = history_rows([k[2] for k in known if k[5] != "state"], start, now + 1, step)
        latest = history_rows([k[2] for k in known if k[5] != "state"], now - 900, now + 1, 300)
        series = {}
        for _, _, key, i, name, kind in known:
            one = series[key] = {"name": name, "kind": kind}
            if kind == "state": one["last"] = history["state"].get(i); continue
            slots = [None] * 48
            for t, _, avg, _ in numbers.get(key, []):
                if 0 <= (t - start) // step < 48: slots[(t - start) // step] = avg
            one.update(v=slots, last=latest[key][-1][2] if latest.get(key) else None)
        since = history["db"].execute("SELECT min(t) FROM fives").fetchone()[0]
        history["small"] = {"now": now, "from": start, "step": step, "series": series, "since": since, "problem": history["problem"], "keys": [k[2:] for k in known]}
        return {k: v for k, v in history["small"].items() if k != "keys"}

def history_part(a, b, most, keys):
    allowed = {k[2]: k[5] for k in history_known()}
    keys = [k for k in dict.fromkeys(keys) if k in allowed]
    now = int(time.time())
    with history_lock:
        db = history["db"]
        if not db: return {"series": None}
        for size, box in history["open"].items(): put_open(size, box)
        def times(name, size): return {t for place in ("main", "new") for t, in db.execute(f"SELECT DISTINCT t / {size} * {size} FROM {place}.{name} WHERE t >= ? AND t < ?", (a, b))}
        def has_minutes():  # for all of this time, or the chart would have holes
            minutes = times("minutes", 300)
            return bool(minutes) and not times("fives", 300) - minutes
        step = next((s for s in (60, 300, 900, 1800, 3600, 7200, 14400, 21600) if (b - a) / s <= most and (s > 60 or has_minutes())), 21600)
        numbers = history_rows([k for k in keys if allowed[k] != "state"], a, b, step)
        return {"now": now, "step": step, "series": {k: {"events": history_events(k, a, b)} if allowed[k] == "state" else {"points": numbers.get(k, [])} for k in keys}}

class Charts(Handler):
    """The page's usual server, with the history behind the same sign-in."""
    def do_GET(self):
        if self.path != "/history" and not self.path.startswith("/history/"): return super().do_GET()
        if not self.allowed(): return
        part = re.fullmatch(r"/history/(\d{9,10})/(\d{9,10})/(\d{2,3})/([\w.,-]{1,4000})", self.path, re.A)
        if part and not (600 <= int(part[2]) - int(part[1]) <= 32 * 86400 and 10 <= int(part[3]) <= 800): part = None
        if not part and self.path != "/history": return self.reply(404, "text/plain", b"Not found")
        if not history_seats.acquire(timeout=5): return self.json(503, {"error": "Busy. Try again in a moment."})
        db = history["db"]
        try: answer = 200, history_part(int(part[1]), int(part[2]), int(part[3]), part[4].split(",")[:100]) if part else history_small()
        except Exception as error:
            history_say(f"not read: {error}")
            with history_lock:
                if db and history["db"] is db and history_broken(error): history_set_aside(db); history_start()
            answer = 500, {"error": "The history could not be read."}
        finally: history_seats.release()
        self.json(*answer)
Handler = Charts  # serve() uses this one

# Your own calendars, only to look at. Google: the private address of one calendar. iCloud: an
# app-specific password. Both are readable only by this service, and never sent to the page.
import datetime
from xml.etree import ElementTree

CALENDARS_SAVE = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "calendars.json")
CAL_EVERY, CAL_SOON, CAL_REFUSED = 1800, 300, 6 * 3600  # seconds: normally, after no answer, after a refusal
CAL_APPLE = "https://caldav.icloud.com/"
CAL_GOOGLE = r"https://calendar\.google\.com/calendar/ical/[^/\s?#\"<>\\]{1,300}/(?:private-[A-Za-z0-9_-]{8,120}|public)/basic\.ics"
CAL_BACK, CAL_AHEAD, CAL_MOST = 62, 400, 30_000_000  # days, days, bytes
CAL_WORDS = {
    "away": "{} can't be reached. Check the internet connection", "odd": "{} gave an answer this version doesn't understand", "big": "This calendar is too large for Command Center",
    "google": "Google no longer accepts this address. If you reset it, tap Remove and add the new one", "icloud": "iCloud no longer accepts the app-specific password. Tap Remove and add a new one",
    "google-new": "Google did not accept that address. Copy the secret address in iCal format again", "icloud-new": "iCloud did not accept that email and app-specific password", "none": "This iCloud account has no calendars"}
CAL_NAMES = {"google": "Google", "icloud": "iCloud"}
CAL_READER = r'''# Reads calendars in the iCalendar format and lists what happens between two days. It runs as a
# program of its own, with limits, because anyone who can invite you decides part of what is in them.
import datetime as dt, json, re, resource, sys, zoneinfo
from dateutil.rrule import rrulestr
resource.setrlimit(resource.RLIMIT_AS, (600 << 20, 600 << 20)); resource.setrlimit(resource.RLIMIT_CPU, (80, 80))
MOST = 3000
first, last = (dt.datetime.fromisoformat(x) for x in sys.argv[1:3])
WINDOWS = {"Eastern": "America/New_York", "Central": "America/Chicago", "Mountain": "America/Denver", "Pacific": "America/Los_Angeles", "Alaskan": "America/Anchorage", "Hawaiian": "Pacific/Honolulu", "US Mountain": "America/Phoenix"}
DAY = dt.timedelta(1)

def lines():
    whole = None
    for raw in sys.stdin.buffer:
        line = raw.rstrip(b"\r\n")
        if line[:1] in (b" ", b"\t"):
            if whole is not None and len(whole) < 100000: whole += line[1:]
            continue
        if whole: yield whole.decode("utf-8", "replace")
        whole = line
    if whole: yield whole.decode("utf-8", "replace")

def split(line):
    found = re.match(r'([A-Za-z0-9-]+)((?:;[^=;:]+=(?:"[^"]*"|[^";:]*)(?:,(?:"[^"]*"|[^";:,]*))*)*):(.*)', line, re.S)
    if not found: return "", {}, ""
    return found[1].upper(), {k.upper(): v.strip('"') for k, v in re.findall(r';([^=;:]+)=("[^"]*"|[^;]*)', found[2])}, found[3]

words = lambda t, most: re.sub(r"\s+", " ", re.sub(r"\\(.)", lambda m: " " if m[1] in "nN" else m[1], t)).strip()[:most]

def zone(name):
    if not name: return None
    try: return zoneinfo.ZoneInfo(name)
    except (ValueError, OSError, zoneinfo.ZoneInfoNotFoundError): pass
    try: return zoneinfo.ZoneInfo(WINDOWS.get(name.replace(" Standard Time", ""), "/".join(name.split("/")[-2:])))
    except (ValueError, OSError, zoneinfo.ZoneInfoNotFoundError): return None  # then it is taken as this Pi's own time

def when(params, value):
    """(the time as written, its zone, whether it is a whole day)"""
    value = value.strip()
    if params.get("VALUE") == "DATE" or len(value) == 8: return dt.datetime.strptime(value[:8], "%Y%m%d"), None, True
    return dt.datetime.strptime(value[:15], "%Y%m%dT%H%M%S"), dt.timezone.utc if value.endswith("Z") else zone(params.get("TZID")), False

def here(at, tz):
    return at if tz is None else at.replace(tzinfo=tz).astimezone().replace(tzinfo=None)

def length(value):
    found = re.fullmatch(r"\+?P(?:(\d{1,4})W)?(?:(\d{1,5})D)?(?:T(?:(\d{1,5})H)?(?:(\d{1,6})M)?(?:(\d{1,7})S)?)?", value.strip())
    return dt.timedelta(0) if not found else dt.timedelta(weeks=int(found[1] or 0), days=int(found[2] or 0), hours=int(found[3] or 0), minutes=int(found[4] or 0), seconds=int(found[5] or 0))

def repeats(rule, start, tz, back):
    """Every start of a repeating event that matters here, as written in its own zone."""
    parts = dict(p.upper().split("=", 1) for p in rule.strip().split(";") if "=" in p)
    often, step = parts.get("FREQ"), max(1, int(parts.get("INTERVAL", 1)))
    if often not in ("DAILY", "WEEKLY", "MONTHLY", "YEARLY") or any(k in parts for k in ("BYHOUR", "BYMINUTE", "BYSECOND")): return [start]
    low, high = first - back - 2 * DAY, last + 2 * DAY
    end = high
    if "UNTIL" in parts:
        until, zulu, day = when({}, parts.pop("UNTIL"))
        if day: until += DAY - dt.timedelta(seconds=1)
        elif zulu and tz: until = until.replace(tzinfo=zulu).astimezone(tz).replace(tzinfo=None)
        elif zulu: until = here(until, zulu)
        end = min(high, until)
    begin = start
    if "COUNT" not in parts:
        parts["UNTIL"] = end.strftime("%Y%m%dT%H%M%S")
        hop = {"DAILY": step, "WEEKLY": 7 * step}.get(often)
        if hop and low > start: begin = start + ((low - start).days // hop) * hop * DAY  # an old one need not be counted from its first day
    if end < begin: return []
    found = rrulestr(";".join(f"{k}={v}" for k, v in parts.items()), dtstart=begin)
    out = [start] if start >= low else []
    for at in found:
        if at > end: break
        if at >= low and at != start: out.append(at)
        if len(out) > MOST: break
    return out

name, events, now, depth = "", [], None, 0
for line in lines():
    key, params, value = split(line)
    if key == "BEGIN":
        if now is not None: depth += 1
        elif value.strip().upper() == "VEVENT": now, depth = {"off": [], "more": []}, 0
    elif key == "END":
        if now is None: continue
        if depth: depth -= 1
        else: events.append(now); now = None
    elif now is None:
        if key == "X-WR-CALNAME" and not name: name = words(value, 60)
    elif not depth:
        try:
            if key == "SUMMARY": now["title"] = words(value, 120)
            elif key == "LOCATION": now["place"] = words(value, 80)
            elif key in ("UID", "RRULE", "STATUS"): now[key] = value.strip()
            elif key == "DURATION": now["long"] = length(value)
            elif key in ("DTSTART", "DTEND", "RECURRENCE-ID"): now[key] = when(params, value)
            elif key == "EXDATE": now["off"] += [here(*when(params, v)[:2]) for v in value.split(",")]
            elif key == "RDATE": now["more"] += [when(params, v.split("/")[0]) for v in value.split(",")]
        except ValueError: pass

moved = {}
for e in events:
    if "RECURRENCE-ID" in e: moved.setdefault(e.get("UID"), set()).add(here(*e["RECURRENCE-ID"][:2]))
out = []
for e in events:
    if "DTSTART" not in e or e.get("STATUS", "").upper() == "CANCELLED": continue
    try:
        start, tz, day = e["DTSTART"]
        if "DTEND" in e:
            end, end_tz, _ = e["DTEND"]
            took = end.replace(tzinfo=end_tz) - start.replace(tzinfo=tz) if tz and end_tz else end - start
        else: took = e.get("long", DAY if day else dt.timedelta(0))
        took = max(took, dt.timedelta(0))
        single = "RECURRENCE-ID" in e
        starts = [here(at, tz) for at in (repeats(e["RRULE"], start, tz, took) if "RRULE" in e and not single else [start])]
        if not single:
            gone = moved.get(e.get("UID"), set()) | set(e["off"])
            starts = {at for at in starts + [here(*r[:2]) for r in e["more"]] if at not in gone}
        for at in starts:
            to = at + took
            if day: to = max(at, to - DAY)  # the last day is not part of it
            elif to > at and to.time() == dt.time(0): to -= dt.timedelta(minutes=1)
            if to < first or at >= last: continue
            out.append({"title": e.get("title") or "No title", "from": at.isoformat(timespec="minutes"), "to": to.isoformat(timespec="minutes"), "all": day, "place": e.get("place", "")})
    except (ValueError, OverflowError, TypeError, KeyError): pass  # one odd event does not hide the others
out.sort(key=lambda e: (e["from"], not e["all"], e["title"]))
json.dump({"name": name, "events": out[:MOST]}, sys.stdout)'''
calendars = {}  # {"google": [{"id", "name", "address"}], "icloud": {"email", "password", "list": [{"id", "name", "address"}]}, "hidden": [ids]}
cal_turn = threading.RLock()  # one conversation at a time
cal_wake = threading.Event()
cal_seen = {"events": {}, "read": {}, "problem": {}, "next": {}, "busy": None, "note": None, "count": 0}
cal_start = secrets.token_hex(3)

class CalError(Exception):
    def __init__(self, kind): super().__init__(kind); self.kind = kind

cal_plain = urllib.request.build_opener(NoFollow)

def cal_ask(address, method="GET", body=None, headers={}):
    try:
        with cal_plain.open(urllib.request.Request(address, body, {"User-Agent": "CommandCenter", **headers}, method=method), timeout=60) as r:
            answer = r.read(CAL_MOST + 1)
    except urllib.error.HTTPError as e:
        with e: raise CalError("refused" if e.code in (401, 403, 404, 410) else "away" if e.code == 429 or e.code >= 500 else "odd")
    except (OSError, http.client.HTTPException, ValueError): raise CalError("away")
    if len(answer) > CAL_MOST: raise CalError("big")
    return answer

def cal_apple(address):
    """Only Apple's own servers ever get the password."""
    part = urllib.parse.urlsplit(address)
    return part.scheme == "https" and part.port in (None, 443) and (part.hostname or "").endswith(".icloud.com")

def cal_dav(account, method, address, body, depth):
    if not cal_apple(address): raise CalError("odd")
    word = base64.b64encode(f"{account['email']}:{account['password']}".encode()).decode()
    answer = cal_ask(address, method, ('<?xml version="1.0" encoding="utf-8"?>' + body).encode(), {"Authorization": "Basic " + word, "Depth": str(depth), "Content-Type": "application/xml; charset=utf-8"})
    try: return ElementTree.fromstring(answer)
    except ElementTree.ParseError: raise CalError("odd")

DAV, CALDAV = "{DAV:}", "{urn:ietf:params:xml:ns:caldav}"
CAL_NS = 'xmlns="DAV:" xmlns:c="urn:ietf:params:xml:ns:caldav"'

def cal_find(account):
    """The calendars in an iCloud account."""
    def step(address, prop, tag):
        found = cal_dav(account, "PROPFIND", address, f"<propfind {CAL_NS}><prop>{prop}</prop></propfind>", 0).find(f".//{tag}/{DAV}href")
        if found is None or not found.text: raise CalError("odd")
        return urllib.parse.urljoin(address, found.text.strip())
    home = step(step(CAL_APPLE, "<current-user-principal/>", DAV + "current-user-principal"), "<c:calendar-home-set/>", CALDAV + "calendar-home-set")
    out = []
    for row in cal_dav(account, "PROPFIND", home, f"<propfind {CAL_NS}><prop><displayname/><resourcetype/><c:supported-calendar-component-set/></prop></propfind>", 1).iter(DAV + "response"):
        kinds = [c.get("name") for c in row.iter(CALDAV + "comp")]
        if row.find(f".//{DAV}resourcetype/{CALDAV}calendar") is None or kinds and "VEVENT" not in kinds: continue
        address = urllib.parse.urljoin(home, (row.findtext(DAV + "href") or "").strip())
        out.append({"id": "i" + hashlib.sha256(address.encode()).hexdigest()[:12], "name": (row.findtext(f".//{DAV}displayname") or "").strip()[:60] or "Calendar", "address": address})
    if not out: raise CalError("none")
    return out[:30]

def cal_days():
    today = datetime.date.today()
    return today - datetime.timedelta(CAL_BACK), today + datetime.timedelta(CAL_AHEAD)

def cal_read(cal, data):
    """Turns a calendar into a list of events, in a small program of its own. Nothing to do if nothing changed."""
    first, last = (d.isoformat() for d in cal_days())
    mark = hashlib.sha256(data + first.encode()).digest()
    if cal_seen["read"].get(cal["id"]) == mark: return None
    try:
        done = subprocess.run(["nice", "-n", "10", sys.executable, "-I", "-c", CAL_READER, first, last], input=data, capture_output=True, timeout=120)
        found = json.loads(done.stdout) if not done.returncode else None
    except (OSError, ValueError, subprocess.SubprocessError): found = None
    if found is None: raise CalError("odd")
    with lock:
        cal_seen["read"][cal["id"]], cal_seen["events"][cal["id"]] = mark, found["events"]; cal_seen["count"] += 1
    return found["name"]

def cal_google(cal): return cal_read(cal, cal_ask(cal["address"]))

def cal_icloud(account, cal):
    first, last = (d.strftime("%Y%m%dT000000Z") for d in cal_days())
    rows = cal_dav(account, "REPORT", cal["address"], f'<c:calendar-query {CAL_NS}><prop><c:calendar-data/></prop><c:filter><c:comp-filter name="VCALENDAR"><c:comp-filter name="VEVENT"><c:time-range start="{first}" end="{last}"/></c:comp-filter></c:comp-filter></c:filter></c:calendar-query>', 1)
    cal_read(cal, "\n".join(sorted(x.text or "" for x in rows.iter(CALDAV + "calendar-data"))).encode())

def cal_say(kind, who): return CAL_WORDS[who if kind == "refused" else kind].format(CAL_NAMES[who])

def look_at_calendars(who):
    """Reads every shown calendar of one service, and says when to look again."""
    with cal_turn:
        with lock: hidden, account, places = set(calendars.get("hidden", [])), calendars.get("icloud"), list(calendars.get("google", []))
        problem = None
        try:
            if who == "google":
                for cal in places:
                    if cal["id"] in hidden: continue
                    try: cal_google(cal)
                    except CalError as error: problem = problem or error.kind
            else:
                found = cal_find(account)
                with lock:
                    if found != account["list"] and calendars.get("icloud") is account:
                        account["list"] = found; cal_seen["count"] += 1; save(CALENDARS_SAVE, calendars)
                for cal in found:
                    if cal["id"] in hidden: continue
                    try: cal_icloud(account, cal)
                    except CalError as error: problem = problem or error.kind
        except CalError as error: problem = error.kind
        except Exception: problem = "odd"  # nothing about a calendar goes to the log
        cal_tidy()
        with lock:
            if not calendars.get(who): return  # removed in the meantime
            cal_seen["problem"][who] = problem and cal_say(problem, who)
            if set(calendars.get("hidden", [])) != hidden: cal_wake.set(); return  # you showed one meanwhile, so read it now
            cal_seen["next"][who] = time.monotonic() + {None: CAL_EVERY, "refused": CAL_REFUSED}.get(problem, CAL_SOON)

def cal_list(): return [("google", c) for c in calendars.get("google", [])] + [("icloud", c) for c in calendars.get("icloud", {}).get("list", [])]

def cal_tidy():
    """Forgets the events of calendars that are hidden or gone."""
    with lock:
        keep = {c["id"] for _, c in cal_list()} - set(calendars.get("hidden", []))
        for part in ("events", "read"):
            for old in [i for i in cal_seen[part] if i not in keep]: del cal_seen[part][old]

def watch_calendars():
    while True:
        cal_wake.clear()
        for who in CAL_NAMES:
            if calendars.get(who) and time.monotonic() >= cal_seen["next"].get(who, 0):
                try: look_at_calendars(who)
                except Exception: cal_seen["next"][who] = time.monotonic() + CAL_SOON
        cal_wake.wait(60 if calendars.get("google") or calendars.get("icloud") else 3600)

def calendar_job(who, job):
    with lock:
        if cal_seen["busy"]: raise Bad("Still busy. Try again in a moment.")
        cal_seen.update(busy="Adding " + CAL_NAMES[who], note=None)
    def run():
        note = None
        try:
            with cal_turn: job()
        except CalError as error: note = cal_say(error.kind, who) if error.kind != "refused" else CAL_WORDS[who + "-new"]
        except Exception: note = cal_say("odd", who)
        with lock: cal_seen.update(busy=None, note=note)
        cal_wake.set()
    threading.Thread(target=run, daemon=True).start()

def cal_agreed(q):
    if q.get("understood") is not True: raise Bad("Read what this means for your privacy first.")

def add_google(q):
    cal_agreed(q)
    address = q.get("address")
    if type(address) is not str or not re.fullmatch(CAL_GOOGLE, address.strip()): raise Bad("That is not a secret address in iCal format from Google Calendar.")
    address = address.strip()
    if any(c["address"] == address for c in calendars.get("google", [])): raise Bad("That calendar is already here.")
    if len(calendars.get("google", [])) >= 10: raise Bad("Ten Google calendars is the most.")
    def job():
        cal = {"id": "g" + secrets.token_hex(6), "name": "Google calendar", "address": address}
        cal["name"] = cal_google(cal) or cal["name"]
        with lock:
            calendars.setdefault("google", []).append(cal); cal_seen["count"] += 1; save(CALENDARS_SAVE, calendars)
            if not cal_seen["problem"].get("google"): cal_seen["next"]["google"] = time.monotonic() + CAL_EVERY
    calendar_job("google", job)

def add_icloud(q):
    cal_agreed(q)
    email, password = q.get("email"), q.get("password")
    if type(email) is not str or not re.fullmatch(r"[^\s@:]+@[^\s@:]+", email) or len(email) > 200: raise Bad("That is not an email address.")
    password = re.sub(r"[\s-]", "", password).lower() if type(password) is str else ""
    if not re.fullmatch(r"[a-z]{16}", password): raise Bad("An app-specific password has 16 letters. Never use your main Apple password here.")
    if calendars.get("icloud"): raise Bad("An iCloud account is already here.")
    def job():
        account = {"email": email, "password": password}
        account["list"] = cal_find(account)
        with lock:
            calendars["icloud"] = account; cal_seen["count"] += 1; cal_seen["next"].pop("icloud", None); save(CALENDARS_SAVE, calendars)
        look_at_calendars("icloud")
    calendar_job("icloud", job)

def remove_calendars(q):
    who = q.get("service")
    if who not in CAL_NAMES: raise Bad("That is not one of the choices.")
    if cal_seen["busy"]: raise Bad("Still busy. Try again in a moment.")
    with lock:
        calendars.pop(who, None); ids = {c["id"] for _, c in cal_list()}
        calendars["hidden"] = [i for i in calendars.get("hidden", []) if i in ids]
        cal_seen["problem"].pop(who, None); cal_seen["next"].pop(who, None); cal_seen["note"] = None; cal_seen["count"] += 1
        if calendars.get("google") or calendars.get("icloud"): save(CALENDARS_SAVE, calendars)
        else:
            try: os.unlink(CALENDARS_SAVE)
            except FileNotFoundError: pass
    cal_tidy()

def show_calendar(q):
    who = next((who for who, c in cal_list() if c["id"] == q.get("id")), None)
    if not who or type(q.get("on")) is not bool: raise Bad("That calendar is no longer here.")
    with lock:
        calendars["hidden"] = [i for i in calendars.get("hidden", []) if i != q["id"]] + ([] if q["on"] else [q["id"]])
        save(CALENDARS_SAVE, calendars); cal_seen["count"] += 1
        if q["on"]: cal_seen["next"].pop(who, None)
    cal_tidy()
    if q["on"]: cal_wake.set()

def calendars_state():
    hidden, rows, (first, last) = calendars.get("hidden", []), cal_list(), cal_days()
    return {"services": {who: {"on": bool(calendars.get(who)), "problem": cal_seen["problem"].get(who)} for who in CAL_NAMES}, "busy": cal_seen["busy"], "note": cal_seen["note"],
            "list": [{"id": c["id"], "name": c["name"], "service": who, "on": c["id"] not in hidden} for who, c in rows], "key": f"{cal_start}.{cal_seen['count']}" if rows else "", "first": first.isoformat(), "last": last.isoformat()}

class Calendars(Handler):
    """The page's usual server, with your events behind the same sign-in."""
    def do_GET(self):
        if self.path != "/events": return super().do_GET()
        if not self.allowed(): return
        with lock: events = [{**e, "cal": i} for i, some in cal_seen["events"].items() for e in some]
        self.json(200, {"events": sorted(events, key=lambda e: (e["from"], not e["all"], e["title"]))})
Handler = Calendars  # serve() uses this one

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

# What this Pi shows when it starts. LightDM signs in by itself and opens the session named in its settings.
LIGHTDM, BOOT_SOCKET, OWNER = "/etc/lightdm/lightdm.conf", RUN + "/pi-library-boot.sock", "/etc/pi-library/command-center.owner"

def ssh_is_on():
    """Whether anything on this Pi answers at the SSH port, from the kernel's own list."""
    for name in ("tcp", "tcp6"):
        try:
            with open(f"{NET_PROC}/{name}") as f: rows = [line.split() for line in f][1:]
        except OSError: continue
        if any(len(r) > 3 and r[1].endswith(":0016") and r[3] == "0A" for r in rows): return True
    return False

def boot_state():
    """None on a Pi without a desktop, where there is nothing to skip."""
    if not os.path.exists(BOOT_SOCKET): return None
    try:
        with open(LIGHTDM) as f: found = re.findall(r"^[ \t]*autologin-session[ \t]*=[ \t]*(.*?)[ \t]*$", f.read(), re.M)
    except (OSError, ValueError): return None
    try:
        with open(OWNER) as f: who = f.read().strip()
    except (OSError, ValueError): who = ""
    return {"straight": found[-1:] == ["pi-command-center"], "ssh": ssh_is_on(), "login": f"{who or 'pi'}@{socket.gethostname()}.local"}

def send_boot(word):
    try:
        with socket.socket(socket.AF_UNIX) as s:
            s.settimeout(8); s.connect(BOOT_SOCKET); s.sendall(f"{word}\n".encode()); answer = s.recv(500).decode(errors="replace").strip()
    except OSError as error: raise Bad(f"The start-up setting could not be reached ({error.strerror or error}).")
    if answer != "ok": raise Bad(answer or "That did not work.")

def set_boot(q):
    if type(q.get("straight")) is not bool: raise Bad("The desktop is either skipped or not.")
    send_boot("on" if q["straight"] else "off")

def open_desktop(_): send_boot("desktop")

def label(name):
    """Names this thread for the system, so that pi-boot times can tell which job uses the processor."""
    try:
        with open(f"/proc/self/task/{threading.get_native_id()}/comm", "w") as f: f.write(name[:15])
    except OSError: pass

def once_online(job, limit=90):
    """Runs a job that needs the network once there is one. The page itself does not wait, so the screen comes up sooner."""
    def start():
        label(job.__name__.removeprefix("watch_"))
        end = time.monotonic() + limit
        while default_route()[0] is None and time.monotonic() < end: time.sleep(1)
        job()
    return start

LIBRARY = "https://raw.githubusercontent.com/danijuan4/pi-project-library/main/projects.json"
NEWEST_EVERY = 900  # seconds
newest = {}  # project id -> the newest version in the library

def check_newest():
    with urllib.request.urlopen(LIBRARY, timeout=10) as answer: projects = json.loads(answer.read(2000000))
    found = {p["id"]: p["version"] for p in projects if p["id"] in ("control-panel", APP) and re.fullmatch(r"\d{1,4}\.\d{1,4}", p["version"])}
    with lock: newest.update(found)

def watch_newest():
    while True:
        try: check_newest()
        except Exception as error: print("newest versions:", error, flush=True)  # the last known ones stay
        time.sleep(NEWEST_EVERY)

# ---- one button that updates every Pi ----
ALL_WAIT, ALL_LIMIT = 2, 1800  # seconds between looks, and until it gives up on a Pi
everyone = {"busy": False, "say": "", "rows": []}  # one row for each Pi: id, name, state and text

def older(version, top):
    numbers = lambda v: [int(n) for n in re.findall(r"\d+", v or "0")]
    return numbers(version) < numbers(top)

def update_all(_):
    """Updates Control panel and Command center wherever there is a newer one. The Pis go side by side, and this Command center goes last, because it restarts."""
    with lock:
        if everyone["busy"]: raise Bad("All Pis are being updated already.")
        everyone.update(busy=True, say="Looking for new versions", rows=[])
        config.pop("all", None)
    threading.Thread(target=run_all, daemon=True).start()

def run_all():
    own, say = None, ""
    try:
        try: check_newest()
        except Exception as error:
            print("newest versions:", error, flush=True)
            say = "The project library can't be reached, so nothing was updated. Check the internet connection"
            return
        with lock:
            tops, pis = dict(newest), list(config["pis"])
            rows = [{"id": pi["id"], "name": pi["name"], "state": "running", "text": "Looking"} for pi in pis]
            everyone.update(say="", rows=rows)
        jobs = [threading.Thread(target=update_everything, args=(pi, row, tops), daemon=True) for pi, row in zip(pis, rows)]
        for job in jobs: job.start()
        for job in jobs: job.join()
        if older(VERSION, tops.get(APP)):
            own = next((row for row in rows if row.pop("own", False)), None)
            if not own: own = {"id": 0, "name": socket.gethostname()}; rows.append(own)
            problem = own.get("text") if own.get("state") == "failed" else None
            own.update(state="running", text="Updating Command Center")
            # Saved first, because the new version has to tell how it went.
            keep_all({"top": tops[APP], "id": own["id"], "problem": problem})
            begin(lambda: start_app_update(None))
            follow_own()
    except Bad as error:
        if own: own.update(state="failed", text=str(error))
    except Exception as error:  # never leave the button stuck
        print("update all:", repr(error), flush=True)
        say = "Something went wrong. Try again"
    finally:
        with lock: everyone.update(busy=False, say=say)
        keep_all(None)

def keep_all(own):
    with lock:
        config["all"] = {"at": time.time(), "own": own, "say": everyone["say"], "rows": [{k: row[k] for k in ("id", "name", "state", "text")} for row in everyone["rows"]]}
        try: save(SAVE, config)
        except OSError as error: print("could not save:", error, flush=True)

def begin(start):
    """An update right after another one can find the Pi still busy for a moment."""
    for left in range(9, -1, -1):
        try: return start()
        except Bad as error:
            if "busy" not in str(error) or not left: raise
        time.sleep(ALL_WAIT)

def update_everything(pi, row, tops):
    """Control panel first, because it is what starts the update of Command center on that Pi."""
    changed = False
    try:
        for app, part, path, name in (("control-panel", "app", "update-app", "Control Panel"), (APP, "center", "update-center", "Command Center")):
            now = ask(pi, "state")["system"]
            row["own"] = bool(now.get("id")) and now["id"] == machine()
            if part == "center" and (row["own"] or not now.get("center")): continue
            version = now.get("version") if part == "app" else now["center"].get("version")
            if app not in tops or not older(version, tops[app]): continue
            row["text"] = "Updating " + name
            begin(lambda: ask(pi, path, {}))
            if part == "app":
                with lock: updating[pi["id"]] = time.monotonic()
            follow(pi, part, tops[app])
            changed = True
        row.update(state="done", text="Updated" if changed else "Already up to date")
    except Bad as error: row.update(state="failed", text=str(error))
    except Exception as error:
        print("update all:", pi["name"], repr(error), flush=True)
        row.update(state="failed", text="Something went wrong. Try again")

def judge(status, version, top):
    """True when an update has ended well, False while it runs. Raises what went wrong."""
    if status and status["state"] == "running": return False
    if not older(version, top): return True
    if status and status["state"] == "failed": raise Bad(status["text"])
    raise Bad("The new version can't be downloaded yet. Try again in five minutes" if status and status["state"] == "done" else "The update stopped early. Try again")

def follow(pi, part, top):
    end = time.monotonic() + ALL_LIMIT
    while time.monotonic() < end:
        time.sleep(ALL_WAIT)
        try: now = ask(pi, "state")["system"]
        except Bad as error:  # it goes quiet while it restarts
            if str(error).startswith(("The password", "Too many", "This ")): raise
            continue
        status = now.get(part)
        if judge(status, now.get("version") if part == "app" else (status or {}).get("version"), top): return
    raise Bad("The update is taking too long. Look at that Pi")

def follow_own():
    """How this Command center's own update went. The new version picks this up where the old one stopped."""
    saved = config["all"]["own"]
    row = next(r for r in everyone["rows"] if r["id"] == saved["id"])
    end = time.monotonic() + ALL_LIMIT
    while not judge(app_status(), VERSION, saved["top"]):
        if time.monotonic() > end: raise Bad("The update is taking too long. Look at that Pi")
        time.sleep(ALL_WAIT)
    row.update(state="failed" if saved["problem"] else "done", text=saved["problem"] or "Updated")

def resume_all():
    saved = config.get("all")
    if not saved: return
    everyone.update(rows=saved["rows"], say=saved["say"], busy=bool(saved["own"]))
    if not saved["own"]: return
    def finish():
        try: follow_own()
        except Bad as error: next(r for r in everyone["rows"] if r["id"] == saved["own"]["id"]).update(state="failed", text=str(error))
        with lock: everyone["busy"] = False
        keep_all(None)
    threading.Thread(target=finish, daemon=True).start()

def all_state():
    """Good news stays for ten minutes, and problems for a day."""
    if everyone["busy"]: at = None
    else:
        saved = config.get("all")
        if not saved: return {"busy": False, "say": "", "rows": [], "at": None}
        bad = saved["say"] or any(row["state"] == "failed" for row in saved["rows"])
        if time.time() - saved["at"] > (86400 if bad else 600): return {"busy": False, "say": "", "rows": [], "at": None}
        at = time.strftime("%H:%M", time.localtime(saved["at"]))
    return {"busy": everyone["busy"], "say": everyone["say"], "at": at, "rows": [{k: row[k] for k in ("id", "name", "state", "text")} for row in everyone["rows"]]}

beta_seen = {"at": -1e9, "up": False}
def beta_up():
    """Whether the beta next to this one answers, so that the screen only offers it when it would open."""
    if time.monotonic() - beta_seen["at"] > 5:
        up = os.path.exists("/opt/pi-library/command-center-beta.py")
        if up:
            try: socket.create_connection(("127.0.0.1", 8082), .5).close()
            except OSError: up = False
        beta_seen.update(at=time.monotonic(), up=up)
    return beta_seen["up"]

def state():
    own = system()
    remember(0, own)
    def shown(p):
        now = seen.get(p["id"], {"state": None, "error": "Connecting..."})
        if still_rebooting(p["id"], now): return {"state": None, "error": "Rebooting. This takes a minute or two."}
        # It goes quiet for a moment when the new version starts.
        if not now["state"] and time.monotonic() - updating.get(p["id"], -1e9) < 180: return {"state": None, "error": "Updating Control panel. This takes a minute or two."}
        return now if not now["state"] else {**now, "state": {**now["state"], "system": with_last_update(p["id"], now["state"]["system"])}}
    beta = beta_up()
    with lock: return {"beta": beta, "speed": {"agreed": speeds["agreed"], "list": speeds["list"][:5], "stage": testing["stage"], "bps": testing["bps"], "error": testing["error"]}, "settings": {name: setting(name) for name in SETTINGS}, "tabs": tab_order(), "names": dict(config.get("names", {})), "screen": screen_state(), "newest": dict(newest), "all": all_state(), "ecoflow": ecoflow_state(), "internet": internet_state(), "starlink": starlink_state(), "weather": weather_state(), "wifi": wifi_state(), "thermostat": thermostat_state(), "arlo": arlo_state(), "boot": boot_state(), "ssh": ssh_is_on(), "calendars": calendars_state(), "system": with_last_update(0, own), "time": time.strftime("%H:%M"), "date": time.strftime("%A, %B ") + str(time.localtime().tm_mday),
        "pis": [{"id": p["id"], "name": p["name"], "address": p["address"], "encrypted": bool(p.get("key")), **shown(p)} for p in config["pis"]]}

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Command Center</title><meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover"><meta name="theme-color" content="#17182f"><meta name="apple-mobile-web-app-title" content="Command Center"><style>/* The font is Hanken Grotesk, under the SIL Open Font License 1.1. Its license is in font-license.txt, next to this project on GitHub. */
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

/* Smaller cards */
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

/* Color, light and charts */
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

/* Charts */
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

/* The merged version: Settings, calendar, clock screen and the last 24 hours */
.set3{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:.7rem;align-items:start}.tall .set3{grid-template-columns:minmax(0,1fr)}.set3 h2{font-size:.9rem;font-weight:600;color:var(--d);margin:0 0 .35rem .2rem}.set3 .box{padding:.15rem .8rem}
.item{display:flex;align-items:center;gap:.65rem;width:100%;min-height:3.05rem}.item+.item{border-top:1px solid color-mix(in srgb,var(--i) 11%,transparent)}.item .ic{width:1.75rem;height:1.75rem;padding:.3rem;border-radius:.55rem;background:var(--h);color:#fff;flex:none;stroke-width:2.1}.item>span{flex:1;line-height:1.15;overflow:hidden}.item b,.item small{display:block;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}.item b{font-weight:600}.item small{font-size:.81rem;color:var(--d)}.item>i{font-style:normal;opacity:.55}
.opts{display:grid;gap:0 1.6rem;padding:.25rem 1rem}.wide .opts.two2{grid-template-columns:1fr 1fr}.opts .row{min-height:3.1rem;border-top:1px solid color-mix(in srgb,var(--i) 11%,transparent)}.opts .row:first-child,.wide .opts.two2 .row:nth-child(2){border-top:0}.opts .row>span:first-child{overflow:hidden;text-overflow:ellipsis}.tall .opts .row{flex-wrap:wrap;padding:.35rem 0}.opts .acts{flex-wrap:nowrap;align-items:center}.opts .seg button{min-height:2.4rem;padding:0 .8rem}.opts .seg{flex-wrap:nowrap}
.sq{width:2.75rem;height:2.75rem;border-radius:.7rem;background:var(--f);text-align:center;font-size:1.1rem;flex:none}.sq:disabled,.btn:disabled{opacity:.35}.opts .row .ic.tag{width:1.5rem;height:1.5rem;padding:.24rem;border-radius:.5rem;background:var(--h);color:#fff;display:inline-block;vertical-align:-.4rem;margin-right:.5rem;stroke-width:2.2}.star{font-size:1.25rem;color:var(--d)}.star.on{color:#ffc21a}.tall .opts .row.pg{display:grid;grid-template-columns:1fr auto;row-gap:.2rem}.tall .opts .row.pg .acts{grid-column:1/-1;justify-content:space-between}
.fine{font-size:.9rem;color:var(--d);max-width:46rem;line-height:1.35}input[type=range]{width:min(16rem,48vw);accent-color:var(--act);height:2.75rem}code{font:700 1.3rem ui-monospace,monospace;background:var(--f);border-radius:.5rem;padding:.25rem .6rem;display:inline-block;-webkit-user-select:text;user-select:text}
.wide #view[data-long]{overflow-y:auto;scrollbar-width:none}.glass :is(.card,.box,.node,.batt,nav,#charts .tile){-webkit-backdrop-filter:blur(16px) saturate(1.5);backdrop-filter:blur(16px) saturate(1.5)}
/* The last 24 hours */
#last{display:flex;align-items:center;gap:1rem;min-height:2.75rem}#last #cap{width:auto;flex:0 1 auto;min-width:0}.wide #last #cap{flex:0 0 42%}#last #cap>span:first-child{line-height:1.2}#last .small{display:block;overflow:hidden;text-overflow:ellipsis}.card:has(.big.bad)>.trend{display:none}#rail{position:relative;flex:1;height:2.75rem;min-width:9rem;touch-action:none;cursor:ew-resize}#rail>i{position:absolute;left:0;right:0;top:.55rem;height:1.05rem;border-radius:.55rem;box-shadow:inset 0 0 0 1px #fff3}#rail>em{position:absolute;top:.8rem;width:.55rem;height:.55rem;border-radius:50%;margin-left:-.28rem;background:#ffffffd0;box-shadow:0 0 0 1.5px #0007}#rail>em.bad{background:#ff5a4e;width:.75rem;height:.75rem;top:.7rem;margin-left:-.38rem}#rail>small{position:absolute;bottom:0;font-size:.8rem;line-height:1;color:var(--d);transform:translateX(-50%);white-space:nowrap}#knob{position:absolute;top:.2rem;width:.4rem;height:1.75rem;border-radius:.3rem;margin-left:-.2rem;background:#fff;box-shadow:0 0 0 2px #0008}
.tall #last{flex-direction:column;align-items:stretch;gap:0}.tall #rail{flex:none;width:100%}.past .card{box-shadow:inset 0 0 0 1.5px #ffffff38}.past .card .step,.past .card.glow::before{visibility:hidden}
/* Calendar */
.cal{flex:1;display:grid;grid-template-columns:1.55fr 1fr;gap:.7rem}.tall .cal{grid-template-columns:minmax(0,1fr);flex:none}.cal .box{display:flex;flex-direction:column;gap:.35rem}.mon{display:grid;grid-template-columns:repeat(7,1fr);text-align:center;font-size:.81rem;font-weight:600;color:var(--d)}.days{flex:1;display:grid;grid-template-columns:repeat(7,1fr);grid-auto-rows:minmax(0,1fr)}.tall .days{grid-auto-rows:3rem}.days button,.days>span{display:grid;place-items:center;position:relative}.days b{display:grid;place-items:center;height:min(100%,2.5rem);aspect-ratio:1;border-radius:50%;font-weight:600}.days .feast b{box-shadow:inset 0 0 0 1.5px #ff7d5c;background:#ff7d5c2b}.days .today b{background:var(--act);color:#fff}.days .picked b{outline:2px solid var(--i);outline-offset:1px}.days i{position:absolute;bottom:0;display:flex;gap:.2rem}.days u,.hue{width:.38rem;height:.38rem;border-radius:50%;background:var(--c)}.hue{display:inline-block;width:.6rem;height:.6rem;margin-right:.45rem}
.agenda{flex:1;overflow-y:auto;scrollbar-width:none;display:flex;flex-direction:column;gap:.5rem}.agenda>*{flex:none}.agenda h3{margin:.2rem 0 0;font-size:1rem;font-weight:700}.agenda>div{display:grid;grid-template-columns:3.9rem minmax(0,1fr);gap:.5rem;line-height:1.2}.agenda .small{display:block}.agenda .when{color:var(--d);white-space:nowrap}.h-calendar{--h:#ff6a4d}.h-look{--h:#c05bff}.h-clock{--h:#f2a100}.h-this{--h:#6f86a8}.h-history{--h:#1fc7b6}.h-star{--h:#2f8fff}
/* Typing without a keyboard */
.over{--h:var(--h0);position:fixed;inset:0;z-index:8;background:#000a;display:grid;place-items:center}.pop{background:color-mix(in srgb,var(--g) 88%,#fff);border-radius:1.3rem;padding:1rem}.pop p{line-height:1.25}#pad .pop{width:min(21rem,94vw);display:grid;gap:min(.6rem,2vh)}#pad output{font-size:min(2rem,8vh);font-weight:700;letter-spacing:.2em;text-align:center;line-height:1}#pad .keys{display:grid;grid-template-columns:repeat(3,1fr);gap:.4rem}#pad .btn{min-height:clamp(2.4rem,11.5vh,3.4rem);font-size:1.2rem;padding:0}#pad .acts .btn{flex:1}
#board{background:var(--g);place-items:end center}#board>div{width:100%;height:100%;padding:min(.8rem,1.6vh) .5rem;display:flex;flex-direction:column;gap:min(.5rem,1.4vh)}#board p{margin:0 .3rem}.btop{display:flex;gap:.5rem}#board output{flex:1;background:var(--f);border-radius:.7rem;padding:0 .8rem;display:flex;align-items:center;overflow:hidden;white-space:pre;font-size:1.35rem;font-weight:700}#board output::after{content:"";width:2px;height:1.2em;background:var(--i);margin-left:2px}#board .keys{flex:1;display:grid;grid-auto-rows:minmax(0,1fr);gap:min(.4rem,1.2vh);max-height:27rem}#board .keys>div{display:flex;gap:min(.4rem,.8vw);justify-content:center}#board .keys .btn{flex:1 1 0;max-width:10%;min-width:0;min-height:0;padding:0;font-size:1.3rem}#board .keys .w{max-width:none;flex-grow:1.6;font-size:1rem}#board .keys .s{max-width:none;flex-grow:5}
#sheet form{width:min(40rem,96vw);display:grid;grid-template-columns:1fr 1fr;gap:min(.75rem,2vh) .9rem}#sheet :is(h2,p,.acts){grid-column:1/-1}#sheet label{display:grid;gap:.25rem;font-size:.9rem}#sheet label:last-of-type,.tall #sheet label{grid-column:1/-1}#sheet input{min-width:0;width:100%}#sheet input{font:inherit;font-size:1rem;min-height:2.75rem;border-radius:.7rem;border:0;background:var(--f);color:var(--i);padding:0 .8rem}#sheet .acts{flex-wrap:nowrap}#sheet .acts .btn{flex:1 1 auto;padding:0 .6rem;white-space:nowrap}
#shade{position:fixed;inset:0;z-index:10;background:#000;opacity:0;pointer-events:none}#asleep{position:fixed;inset:0;z-index:11}
/* The clock screen */
#rest{position:fixed;inset:0;z-index:9;background:#000;color:#fff;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:min(2.6vh,3.4vw);padding:3vh 4vw;text-align:center;overflow:hidden;cursor:pointer}#rest canvas{position:absolute;inset:0;width:100%;height:100%}#rest>div{position:relative}#rest>div:empty{display:none}
#rest-date{font-size:clamp(17px,min(5.4vh,5vw),44px);font-weight:600;color:#d5d7e2}#rest-day{font-size:clamp(16px,min(5vh,4.4vw),40px);font-weight:600;color:#ffdc85;margin-top:-.4em}#rest-time{font-size:min(31vw,50vh);font-weight:700;line-height:.86;letter-spacing:-.05em;white-space:nowrap;color:var(--c1)}#rest.busy #rest-time{font-size:min(31vw,40vh)}#rest-sky{font-size:clamp(17px,min(6vh,4.6vw),46px);font-weight:600}#rest-sky span{font-size:.72em;font-weight:500;color:#d5d7e2;margin-left:.6em}#rest-sky .wxi{width:1.5em;height:1.5em;vertical-align:-.35em}#rest-bad{display:grid;gap:min(1.4vh,8px);font-size:clamp(16px,min(4.6vh,4.2vw),34px);font-weight:600;color:#ffd166}#rest-bad .n3{color:#ff9d94}#rest.scenic{text-shadow:0 0 2px #000c,0 2px 10px #000b}#rest.scenic #rest-time{color:#fff;text-shadow:0 3px 22px #0008}#rest.scenic #rest-bad{background:#0009;border-radius:14px;padding:.35em .9em}
.tall .g3.six{grid-template-columns:1fr 1fr!important}.tall .card:not(.lead) .rings span{font-size:.75rem;letter-spacing:-.02em}.tall .card:not(.lead) .rings{gap:.25rem}
.short .days{grid-auto-rows:2.5rem}.tall .agenda{overflow:visible}.seg button{min-width:2.6rem}
.short .cal .box{min-height:0}.short .agenda{max-height:16rem}
</style></head><body><div id="paper"></div><canvas id="sky" hidden></canvas><canvas id="front" hidden></canvas><div id="app"><nav id="nav" aria-label="Pages"></nav><main><header id="top"></header><div id="view"></div></main></div><div id="pad" class="over" role="dialog" aria-label="Number pad" hidden><div class="pop"><p id="pad-say"></p><output id="pad-code"></output><div class="keys" id="pad-keys"></div><div class="acts"><button class="btn" id="pad-no">Cancel</button><button class="btn full" id="pad-yes">Save</button></div></div></div><div id="sheet" class="over" role="dialog" aria-labelledby="sheet-title" hidden><form id="f" class="pop"><h2 id="sheet-title"></h2><label>Name<input name="name" id="name" maxlength="40" autocapitalize="none" autocomplete="off"></label><label>Address<input name="address" id="address" placeholder="garage.local" autocapitalize="off" autocorrect="off" autocomplete="off"></label><label>Control Panel Password<input name="password" id="password" type="password" autocomplete="off"></label><p id="sheet-say" class="small" role="status"></p><div class="acts"><button type="button" class="btn" id="sheet-remove">Remove</button><button type="button" class="btn" id="sheet-no">Cancel</button><button class="btn full" id="sheet-yes">Save</button></div></form></div><div id="board" class="over" role="dialog" aria-labelledby="board-title" hidden><div><p id="board-title"></p><div class="btop"><button class="btn" id="board-no">Cancel</button><output id="board-text"></output><button class="btn" id="board-see">Show</button><button class="btn full" id="board-yes">Done</button></div><div class="keys" id="board-keys"></div></div></div><div id="shade"></div><div id="asleep" hidden></div><div id="rest" role="button" tabindex="0" aria-label="Clock. Touch to go back" hidden><canvas id="rest-back" hidden></canvas><canvas id="rest-move" hidden></canvas><div id="rest-date"></div><div id="rest-day"></div><div id="rest-time"></div><div id="rest-sky"></div><div id="rest-bad"></div></div><div id="toast" role="status" hidden></div>
<script>
// The previous look is a page of its own. Each device remembers which one it uses.
try{if(localStorage.look=="previous")location.replace("/previous")}catch{}
const $=i=>document.getElementById(i),root=document.documentElement,keep=(k,v)=>{try{if(v===undefined)return localStorage["cc-"+k];localStorage["cc-"+k]=v}catch{}};
const esc=t=>String(t??"").replace(/[&<>"']/g,c=>"&#"+c.charCodeAt(0)+";");
let S=null,offline=false,T=null;const st={page:"home",trail:[],lead:keep("lead")||"power",theme:keep("theme")||"sky",move:keep("move")=="on",later:"",sure:"",want:null,pics:{},live:null,films:{},sound:keep("sound")=="on"};
const I={weather:"M7 18h10a4 4 0 0 0 .6-7.9A6 6 0 0 0 6 11.5 3.4 3.4 0 0 0 7 18z",home:"M4 11 12 4l8 7v9H4z",power:"M13 3 5 14h6l-1 7 8-11h-6z",climate:"M12 3a2 2 0 0 1 2 2v9a4 4 0 1 1-4 0V5a2 2 0 0 1 2-2z",network:"M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM3 12h18M12 3c-5 6-5 12 0 18M12 3c5 6 5 12 0 18",pis:"M7 7h10v10H7zM10 3v4M14 3v4M10 17v4M14 17v4M3 10h4M3 14h4M17 10h4M17 14h4",cameras:"M3 7h12v10H3zM15 11l6-3v8l-6-3",settings:"M4 7h9M17 7h3M4 17h3M11 17h9M15 5v4M9 15v4"},ic=k=>`<svg class="ic" viewBox="0 0 24 24" aria-hidden="true"><path d="${I[k]}"/></svg>`;
// What the server calls each part, and the page it is on here.
const FROM={power:"power",thermostat:"climate",network:"network",starlink:"network",pis:"pis",cameras:"cameras"},TAB={power:"power",climate:"thermostat",network:"network",pis:"pis",cameras:"cameras"},WORDS={home:"Home",power:"Power",climate:"Climate",network:"Network",pis:"Pis",cameras:"Cameras",settings:"Settings"};
const shows=t=>t=="pis"||S.settings[t]!==false,order=()=>[...new Set(S.tabs.filter(shows).map(t=>FROM[t]).filter(Boolean))],nameOf=k=>S?.names?.[TAB[k]]||WORDS[k];
// The Pi's own screen.
const kiosk=location.hostname=="localhost";
// Colors. Sky follows the sun where you are, when the weather is set up.
const hex=c=>[1,3,5].map(i=>parseInt(c.slice(i,i+2),16)),mix=(a,b,f)=>"#"+hex(a).map((v,i)=>Math.round(v+(hex(b)[i]-v)*f).toString(16).padStart(2,"0")).join("");
const hour=t=>{const m=/^(\d\d?):(\d\d)/.exec(t||"");return m?+m[1]+m[2]/60:null};
function sky(h){const d=S?.weather?.reading,up=Math.min(hour(d?.sunrise)??7.2,10),down=Math.max(hour(d?.sunset)??17.5,14),n="#17182f",all=[[0,n],[up-1.2,n],[up,"#704255"],[up+1.7,"#1b5c86"],[down-1.8,"#17587f"],[down-.1,"#8a4534"],[down+1.3,"#3f2a52"],[Math.min(23.9,down+3.2),n],[24.1,n]],i=all.findIndex(s=>s[0]>h),[a,x]=all[i-1],[b,y]=all[i];return mix(x,y,(h-a)/(b-a))}
const LOOKS={"red": {"bg": "#14060a", "tile": "#2b131b", "ink": "#fff3f5", "soft": "#dcaeb9", "act": "#d1254e", "p1": "#a3153c", "p2": "#5b1450", "p3": "#7a2412", "link": "#ff8fa6"}, "blue": {"bg": "#050c18", "tile": "#11213a", "ink": "#f0f6ff", "soft": "#a6bcda", "act": "#2067d8", "p1": "#1a55b8", "p2": "#2b2f93", "p3": "#0b6a8c", "link": "#7db4ff"}, "green": {"bg": "#05100a", "tile": "#11271b", "ink": "#effaf3", "soft": "#a3c8b2", "act": "#167a49", "p1": "#12693f", "p2": "#0e5a5e", "p3": "#4a6a14", "link": "#74dba2"}, "purple": {"bg": "#0d0718", "tile": "#22163a", "ink": "#f7f2ff", "soft": "#c0aedd", "act": "#7a45d8", "p1": "#5a2bb0", "p2": "#92227f", "p3": "#233a9c", "link": "#bf9bff"}, "orange": {"bg": "#130a03", "tile": "#2d1b0d", "ink": "#fff6ee", "soft": "#dab99c", "act": "#b5500c", "p1": "#a34a0a", "p2": "#8a2130", "p3": "#7a6208", "link": "#ffb070"}, "gray": {"bg": "#0c0d0f", "tile": "#1f2226", "ink": "#f4f6f8", "soft": "#afb6be", "act": "#566473", "p1": "#46525f", "p2": "#2c3440", "p3": "#3d4247", "link": "#b9c9da"}, "midnight": {"bg": "#000", "tile": "#1c1c1e", "ink": "#fff", "soft": "#a5a5ad", "act": "#0a6fe0", "p1": "transparent", "p2": "transparent", "p3": "transparent"}, "daylight": {"bg": "#f2f2f7", "tile": "#fff", "ink": "#16161a", "soft": "#5f5f68", "act": "#0a66d6", "p1": "transparent", "p2": "transparent", "p3": "transparent"}, "matrix": {"bg": "#000500", "tile": "#04160a", "ink": "#dcffe6", "soft": "#8cc79d", "act": "#0c7a37", "p1": "#04351a", "p2": "#022a12", "p3": "#064a22", "link": "#5df08e"}, "space": {"bg": "#04061a", "tile": "#131838", "ink": "#f2f4ff", "soft": "#b0b8e0", "act": "#5b4be0", "p1": "#2a1c78", "p2": "#6a1f6e", "p3": "#0c3f73", "link": "#a9a0ff"}, "aurora": {"bg": "#030b14", "tile": "#0e222b", "ink": "#effcf7", "soft": "#a6cbc4", "act": "#6c42cc", "p1": "#0b4a4f", "p2": "#33246e", "p3": "#083a35", "link": "#7ee8c4"}, "ocean": {"bg": "#02131c", "tile": "#0a2936", "ink": "#ecfbff", "soft": "#9fcad8", "act": "#0a7489", "p1": "#0b6a84", "p2": "#0a4a7a", "p3": "#04303c", "link": "#6fd9ee"}, "campfire": {"bg": "#0f0703", "tile": "#29170d", "ink": "#fff4e8", "soft": "#d8b496", "act": "#b3420b", "p1": "#3d1b3a", "p2": "#4a1a22", "p3": "#b0440c", "link": "#ffb27a"}},NAMED=[["midnight","Midnight"],["daylight","Daylight"],["red","Red"],["blue","Blue"],["green","Green"],["purple","Purple"],["orange","Orange"],["gray","Gray"],["matrix","Matrix"],["space","Starry Night"],["aurora","Northern Lights"],["ocean","Ocean"],["campfire","Campfire"]];
const HUES={power:"#22b85f",climate:"#ff8a1f",network:"#2f8fff",pis:"#ff4f7b",cameras:"#9a7bff",weather:"#1fb6e8",0:"#8e93a3"};
// Sky follows the sun where you are, when the weather is set up.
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
 scenes(resting||S?.screen?.asleep?null:scene)}
// The scenes are drawn once, and only move when you turn that on.
function scenes(make){const key=[st.theme+st.rich,innerWidth,innerHeight,st.move&&!document.hidden,!!make].join();if(key==skyFor)return;const same=skyFor.split(",").slice(0,3).join()==key.split(",").slice(0,3).join();skyFor=key;clearInterval(skyTimer);$("sky").hidden=!make;$("front").hidden=!FRONT[st.theme];if(!make)return;
 if(!same){const size=canvas=>{const c=canvas.getContext("2d"),dots=Math.min(devicePixelRatio||1,2);canvas.width=innerWidth*dots;canvas.height=innerHeight*dots;canvas.style.width=innerWidth+"px";canvas.style.height=innerHeight+"px";c.dots=dots;c.scale(dots,dots);return c};skyStep=make(size($("sky")),innerWidth,innerHeight,st.rich);FRONT[st.theme]?.(size($("front")),innerWidth,innerHeight)}
 if(st.move&&!document.hidden)skyTimer=setInterval(...skyStep)}
// Words and units. Everything arrives in metric.
const unit=()=>S.settings.unit||S.pis.find(p=>p.state)?.state.unit||"F",far=c=>unit()=="F"?c*9/5+32:c,deg=(c,fine)=>c==null?"--":(unit()=="C"&&fine?far(c).toFixed(1):Math.round(far(c)))+"°",pct=v=>v==null?"--":Math.round(v)+"%",watts=v=>v==null?"--":Math.round(v).toLocaleString("en-US")+" W",speed=k=>k==null?"--":Math.round(unit()=="F"?k*.621371:k)+(unit()=="F"?" mph":" km/h");
const clock=t=>S.settings.clock==24?String(t??""):String(t??"").replace(/\b([01]?\d|2[0-3]):([0-5]\d)\b/g,(_,h,m)=>(h%12||12)+":"+m+(h<12?" AM":" PM")),lasts=m=>m>=2880?Math.round(m/1440)+" days":m>=60?Math.floor(m/60)+"h"+(m%60>=1?" "+Math.round(m%60)+"m":""):m<1?"under 1 min":Math.round(m)+" min",rate=b=>b==null?"--":b>=1e6?(b/1e6).toFixed(b>=1e7?0:1)+" Mbps":b>=1000?Math.round(b/1000)+" kbps":b?"Under 1 kbps":"0 kbps";
const cap=t=>String(t||"").replace(/^./,c=>c.toUpperCase()),title=t=>String(t||"").replace(/\b[a-z]/g,c=>c.toUpperCase()),signal=v=>v==null?"--":v>=-60?"Strong":v>=-70?"Fair":"Weak",model=m=>(m||"").replace(/^Raspberry /,"").replace(/ Rev .*/,"").replace(/ Plus/,"+");
// Chip limits in °C. A model that is not here gets no colors.
const steps=m=>/^Raspberry Pi 3 Model [AB] Plus/.test(m)?[60,80]:/^Raspberry Pi 5 Model/.test(m)?[75,80]:/^Raspberry Pi (Model|Zero|[1-4] Model|Compute Module|400|500)/.test(m)?[80,80]:null,level=(v,at)=>v==null||!at?"":v>=at[1]?"bad":v>=at[0]?"warn":"ok";
// Every Pi, and this one too when it is not on the list. Its number is 0 then.
const pis=()=>{const own=S.system.id&&S.pis.some(p=>p.state?.system.id==S.system.id);return[...S.pis,...(own?[]:[{id:0,name:S.system.host||"This Pi",state:{system:S.system,devices:[]}}])]},waiting=p=>!p.state&&/^(Reboot|Updat|Connect)/.test(p.error||"");
// Everything that needs a look, the worst first: how bad, the words, what to do, and its page.
function troubles(){if(offline)return[{n:3,words:"Command Center is not answering",more:"",page:"home"}];const all=[],say=(n,words,more,page)=>all.push({n,words,more,page}),down=S.internet?.up===false,off=(name,problem,page)=>{if(problem&&!down)say(1,name+" can't be reached",String(problem),page)};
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
const camera=(c,go,cls="")=>{const[t,bad]=told(c);return`<button class="card cam ${cls}" ${go=="cameras"?"":`data-cam="${c.id}"`} data-a="go:${go}" aria-label="${esc(c.name)}">${shot(c)}<p>${esc(c.name)} <span style="opacity:.9;font-weight:500">${bad?"⚠ ":""}${esc(t)}</span></p></button>`};
// Home cards. Each one works small, or as the large lead card.
const none=t=>`<p class="say">${t}</p>`;
const tapTo=k=>Charts.known(k)?`data-a="chart:${k}" role="button" tabindex="0"`:"",spark=k=>{const t=st.small&&Charts.trend([k]);return t?`<i class="spk">${t}</i>`:""},behind=k=>st.small?Charts.trend([k]):"",piHue=p=>{const i=S.pis.indexOf(p);return i<0||i>7?"var(--d)":`var(--s${i+1})`};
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
const pageOf=()=>({pi:"pis",notes:"home",colors:"settings",speed:"settings",nettest:"network",starlink:"network",set:"settings",calendar:"calendar",mine:"calendar",risk:"calendar"}[st.page.split("/")[0]]??st.page.split("/")[0]);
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
 power(){const e=S.ecoflow,r=e?.reading,n=(k,w)=>`<div style="--k:${COLOR[k]}" ${tapTo("power."+k)}><span class="dot">${w}</span><b>${watts(r[k])}</b>${spark("power."+k)}</div>`;if(!r)return head(nameOf("power"))+(e?empty("No Reading Right Now",esc(e.problem||"Waiting for the first reading.")+(e.at?" The last one came at "+clock(e.at)+".":"")):setup.power());
  const day=k=>Charts.dayWh(k),made=day("solar"),used=day("out");return head(nameOf("power"),`<span class="more" ${tapTo("power.in")}>In <b>${watts(r.in)}</b></span><span class="more" ${tapTo("power.out")}>Out <b>${watts(r.out)}</b></span>`)+`<div class="sank"><div class="col">${n("solar","Solar")}${n("wall","Wall")}</div>${ribbon([[25,r.solar,COLOR.solar],[75,r.wall,COLOR.wall]],i=>i?58:44)}<div class="batt" ${tapTo("power.battery")}>${ring(r.battery,full_(r.battery),`<b>${pct(r.battery)}</b>`)}<span class="small" style="color:inherit;margin-top:.5rem">${left(r)}</span></div>${ribbon([[16,r.ac,COLOR.ac],[50,r.usb,COLOR.usb],[84,r.dc,COLOR.dc]],i=>[41,52,61][i],1)}<div class="col">${n("ac","AC Outlets")}${n("usb","USB Ports")}${n("dc","12V Socket")}</div></div><p class="small">${made?`<b>${made.split(" in ")[0]}</b> from solar and <b>${(used||"").split(" in ")[0]}</b> used in 24 hours. `:""}Tap anything for its chart. Read at ${clock(e.at)}.</p>`},
 climate(){const t=S.thermostat,r=t?.reading,w=S.weather?.reading;if(!r)return head(nameOf("climate"))+(t?.signed?empty("No Reading Right Now",esc(t.problem||"Waiting for the thermostat.")):setup.climate());
  const row=(what,l)=>`<div class="set">${pm(what,-1)}<span style="text-align:center"><span class="small">${l}</span><br><b>${goal(what)}</b></span>${pm(what,1)}</div>`,hold=r.hold=="vacation"?"Vacation"+(r.until?" until "+clock(r.until):""):r.hold?r.until=="never"?"Held until you resume":r.until?"Held until "+clock(r.until):"Held":"On your schedule";
  return head(nameOf("climate"),`<span class="dim">${esc(t.name)}</span>`)+`<div class="two"><div class="box dial">${single(r)&&r.connected&&r.mode!="off"?"":`<span>${doing(r)}</span>`}${!r.connected?`<p>The thermostat is not connected to ecobee right now.</p>`:r.mode=="off"?`<div class="set"><b>Off</b></div>`:r.mode=="auto"?`<div class="pair">${row("heat","Heat to")}${row("cool","Cool to")}</div>`:arc(r)}<div class="trio"><div style="--k:var(--h-climate)" ${tapTo("heat.inside")}><span class="small">Inside</span><br><b>${deg(r.inside,1)}</b></div><div style="--k:var(--h-network)" ${tapTo("heat.humidity")}><span class="small">Humidity</span><br><b>${pct(r.humidity)}</b></div><div style="--k:var(--h-weather)" ${tapTo("weather.temp")}><span class="small">Outside</span><br><b>${deg(w?.temp)}</b></div></div></div><div class="list"><div class="box ctrls"><div class="row"><span>Mode</span>${seg("heat:mode",r.modes.map(m=>[m,m=="aux"?"Extra":cap(m)]),r.mode,"Mode")}</div>${r.comforts.length?`<div class="row ${r.comforts.length<5&&r.comforts.map(c=>c.name).join("").length>18?"stack":""}"><span>Comfort</span>${seg("heat:comfort",r.comforts.map(c=>[c.ref,c.name]),r.comfort,"Comfort").replace('"seg"',r.comforts.length>4?'"seg more5"':'"seg"')}</div>`:""}<div class="row"><span>Fan</span>${seg("heat:fan",[["auto","Auto"],["on","On"]],r.fan,"Fan")}</div><div class="row hold"><span>${esc(hold)}</span>${r.hold?`<button class="btn" data-a="heat:resume:">Resume Schedule</button>`:""}</div></div>${r.alert?`<div class="box row"><span><b>${esc(r.alert.text)}</b><br><span class="small">Message from your ecobee</span></span><button class="btn" data-a="dismiss:${esc(r.alert.ref)}">Dismiss</button></div>`:""}</div></div>`},
 network(){const i=S.internet||{},own=S.system.network||{},d=S.starlink,r=d?.reading,a=i.up===false&&i.router!="up",b=i.up===false&&i.router=="up",cards=[];
  if(shows("starlink"))cards.push(`<div class="box met" data-a="go:starlink" role="button" tabindex="0"><span>Starlink</span><b class="${r&&!r.online?"bad":""}">${r?r.online?rate(r.down):"Offline":"--"}</b><span class="small">${r?r.online?"Receiving. Sending "+rate(r.up)+(r.ms?", "+r.ms+" ms":""):esc(cap(r.why||"No connection")):d?.problem?"The dish can't be reached":"Looking for the dish"}</span>${spark("dish.down")}</div>`);
  for(const p of pis()){const n=p.state?.system.network;cards.push(`<button class="box met" style="--k:${piHue(p)}" data-a="${Charts.known("pi."+p.id+".down")?"chart:pi."+p.id+".down":"go:pi/"+p.id}"><span class="dot">${esc(p.name)}</span><b class="${p.state||waiting(p)?"":"bad"}">${!p.state?waiting(p)?"Waiting":"Offline":!n?"--":n.kind=="wifi"?signal(n.signal):n.kind=="cable"?"Cable":"None"}</b><span class="small">${!p.state?esc(p.error||"Not answering"):!n?"Update its Control Panel":(n.signal!=null?"Wi-Fi, "+n.signal+" dBm. ":"")+"Receiving "+rate(n.down)}</span>${spark("pi."+p.id+".down")}</button>`)}
  const c=cards.length,at=clock(i.drop).replace(/^Today/,"today"),drop=i.drop?(i.over?"Last drop: "+(i.minutes==null?"":lasts(i.minutes)+", ")+at:"Down since "+at)+".":"No drops seen"+(i.since?" since "+clock(i.since):"")+".";
  return head(nameOf("network"),`<button class="btn" data-a="go:nettest">Speed Test${S.speed?.list[0]?` <span style="opacity:.75">${rate(S.speed.list[0].down)}</span>`:""}</button>`)+`<div class="chain"><div class="node"><b>${esc(S.system.host||"This Pi")}</b><span class="small">This Pi</span></div><div class="link ${a?"cut":""}">${own.kind=="wifi"?signal(own.signal)+" Wi-Fi":own.kind=="cable"?"Cable":"No link"}</div><div class="node ${a?"off":""}"><b>Router</b><span class="small">${i.up==null?"Checking":a?"Not answering":"Answering"}</span></div><div class="link ${a||b?"cut":""}" ${tapTo("net.ms")}>${i.ms?i.ms+" ms":"--"}</div><div class="node ${i.up===false?"off":""}"><b>Internet</b><span class="small">${i.up==null?"Checking":i.up?"Up":"Down"}</span></div></div><p class="small">${i.up===false?(WHY[i.router]||"")+" ":""}${drop}</p><div class="g4 grow ${c<4?"c"+c:""}">${cards.join("")}</div>`},
 pis(){const all=pis(),a=S.all||{rows:[]},bad=a.rows.filter(r=>r.state=="failed"),say=a.busy?a.rows.filter(r=>r.state=="running").map(r=>r.name+": "+r.text)[0]||"Updating":a.say||(bad.length?bad.map(r=>r.name+": "+r.text).join(". "):a.at?(a.rows.some(r=>r.text=="Updated")?"All updated at ":"All up to date, checked at ")+clock(a.at):"");
  return head(nameOf("pis"),`<span class="say2 ${!a.busy&&(a.say||bad.length)?"bad":"dim"}" role="status">${esc(say)}</span>${a.busy||!S.pis.length?"":sure("update-all","","Update All Pis","Tap Again To Update All","full")}`)+`<div class="g3 ${all.length==1?"one1":all.length==2?"two2":all.length>3?"lots":""}">${all.map(p=>{const s=p.state?.system;return`<div class="box pi" style="--k:${piHue(p)}" data-a="go:pi/${p.id}" role="button" tabindex="0" aria-label="Open ${esc(p.name)}"><div><h2 class="dot">${esc(p.name)}</h2><span class="small ${s||waiting(p)?"":"bad"}">${s?esc(model(s.model)):esc(p.error||"Not answering")}</span></div>${meters(s)}<span class="small ver">${s?versions(p,s)+" ›":"Open ›"}</span></div>`}).join("")}</div>`},
 pi(id){const p=pis().find(p=>p.id==id),s=p?.state?.system;if(!p)return head("Pi")+empty("That Pi Is Not On The List","It may have been removed.");if(!s)return head(p.name)+empty(waiting(p)?"One Moment":"No Answer From "+esc(p.name),esc(p.error||"Not answering."),`<button class="btn" data-a="edit:${p.id}">Edit This Pi</button>`);
  const u=s.update,own=s.id==S.system.id,center=own?S.system.app:s.center,app=p.id?s.app:null,busy=u?.state=="running"||app?.state=="running"||center?.state=="running",lines=[[u?.text,u?.state=="failed"],[u?.restart&&"Reboot to finish",1],[app?.text,app?.state=="failed"],[center?.text,center?.state=="failed"]].filter(x=>x[0]),n=s.network||{};
  if(p.id&&p.encrypted===false)lines.unshift(["Not encrypted yet. Update Control Panel on this Pi",1]);const device=d=>{const v=d.value,say=v==null?"--":d.kind=="temperature"?deg(v,1):d.kind=="motion"?v?"Moving":"Quiet":d.kind=="contact"?v?"Open":"Closed":d.kind=="switch"?v?"On":"Off":v?v+"%":"Off";return`<div class="dev"><span>${esc(d.name)}</span>${d.kind=="switch"?`<button class="sw ${v?"on":""}" role="switch" aria-checked="${!!v}" aria-label="${esc(d.name)}" data-a="set:${p.id}:${d.id}:${v?0:100}"></button>`:d.kind=="speed"?`<div class="step" style="align-items:center"><button data-a="set:${p.id}:${d.id}:${Math.max(0,(v||0)-25)}" aria-label="${esc(d.name)} slower">−</button><b>${say}</b><button data-a="set:${p.id}:${d.id}:${Math.min(100,(v||0)+25)}" aria-label="${esc(d.name)} faster">+</button></div>`:`<b class="${d.kind=="contact"&&v?"warn":""}">${say}</b>`}</div>`};
  return head(p.name,`<span class="dim">${esc(model(s.model))}</span>`)+`<div class="two"><div class="box list">${meters(s,p.id)}<span class="small">On for ${lasts(s.up/60)}. ${n.address?esc(n.address)+", "+(n.kind=="wifi"?signal(n.signal)+" Wi-Fi":"cable"):""}</span></div><div class="list">${p.state.devices.length?`<div class="box">${p.state.devices.map(device).join("")}</div>`:""}<div class="box"><p class="small">${versions(p,s)}</p>${lines.map(([t,bad])=>`<p class="${bad?"bad":"small"}">${esc(clock(t))}</p>`).join("")}${busy?"":`<div class="acts" style="margin-top:.6rem">${u?sure("update",p.id,"Update System","Tap Again To Update"):""}${app?sure("update-app",p.id,"Update Control Panel","Tap Again To Update",newer(s.version,S.newest?.["control-panel"])?"full":""):""}${center?sure(own?"update-app":"update-center",own?0:p.id,"Update Command Center","Tap Again To Update",newer(own?S.system.version:s.center.version,S.newest?.["command-center"])?"full":""):""}${s.reboot?sure("reboot",p.id,"Reboot","Tap Again To Reboot"):""}</div>`}</div></div></div>`},
 cameras(id){const a=S.arlo,c=id&&a?.cameras.find(c=>c.id==id);if(!a?.signed)return head(nameOf("cameras"))+setup.cameras();
  if(c){const v=st.live?.id==id?st.live:null,can=a.live&&!c.off&&c.online!==false;return head(c.name,`<span id="told" role="status"></span><button class="btn" id="loud" data-a="loud" hidden></button>${!can?"":`<button class="btn" id="again" data-a="live:${c.id}" hidden>Go Live</button><button class="btn" id="pic" data-a="picture:${c.id}" hidden>New Picture</button>`}`,1)+`<div class="cams one"><div class="card cam" id="film">${shot(c)}</div></div>`}
  const n=a.cameras.length;return head(nameOf("cameras"),a.problem||a.note?`<span class="bad">${esc(a.problem||a.note)}</span>${a.asks&&kiosk?`<button class="btn full" data-a="${post("arlo-resend",{})}">Get A New Code</button>`:""}`:a.live?"":`<span class="dim">Connecting to Arlo</span>`)+(n?`<div class="cams ${n==1?"c1":n==2?"c2":n>3?"many":""}">${a.cameras.map(c=>camera(c,"cameras/"+c.id)).join("")}</div>`:empty("Every Camera Is Hidden","You can show them again in Settings.",`<button class="btn full" data-a="go:set/cameras">Open Camera Settings</button>`))},
 weather(){const w=S.weather,r=w?.place&&w.reading;if(!r)return head("Weather")+(w?.place?empty("No Weather Right Now",esc(w.problem||"Waiting for the first report.")):empty("No Place Is Set","Add a ZIP code to see the weather.",`<button class="btn full" data-a="zip">Add ZIP Code</button>`));
  const days=r.days.slice(0,5),lo=Math.min(...days.map(d=>d.low)),hi=Math.max(...days.map(d=>d.high)),wide=hi-lo||1;return head("Weather",`<span class="dim">${esc(w.place)}</span>`)+`<div class="two"><div class="box dial"><div class="hero" ${tapTo("weather.temp")}><span><span style="font-size:1.25rem">${esc(cap(r.sky))}</span><br><b style="font-size:5.4rem;line-height:1;letter-spacing:-.06em">${deg(r.temp)}</b></span>${wx(r.sky)}</div>${spark("weather.temp")}<div class="trio"><div style="--k:#ff8a3d" ${tapTo("weather.feels")}><span class="small">Feels like</span><br><b>${deg(r.feels)}</b></div><div style="--k:#1fc7b6" ${tapTo("weather.wind")}><span class="small">Wind</span><br><b>${speed(r.wind)}</b></div><div style="--k:#3d9bff" ${tapTo("weather.humidity")}><span class="small">Humidity</span><br><b>${pct(r.humidity)}</b></div></div><div class="flow dim"><span>Sunrise ${clock(r.sunrise)}</span><span>Sunset ${clock(r.sunset)}</span></div></div><div class="box list">${days.map(d=>{const a=(d.low-lo)/wide,b=(d.high-d.low)/wide;return`<div class="day"><span>${esc(d.day)}${d.rain>=10?`<br><span class="small">${d.rain}% rain</span>`:""}</span>${wx(d.sky,1)}<div class="lohi"><span class="dim">${deg(d.low)}</span><span class="tr"><i style="left:${(a*100).toFixed(1)}%;width:${Math.max(6,b*100).toFixed(1)}%;--w:${(100/Math.max(.06,b)).toFixed(0)}%;--x:${b<1?(a/(1-b)*100).toFixed(0):0}%"></i></span><span>${deg(d.high)}</span></div></div>`}).join("")}</div></div>`},
 nettest(){const t=S.speed||{list:[]},own=S.system.network||{},from=esc(S.system.host||"this Pi"),last=t.list[0],when=s=>{const d=new Date(s*1000),two=n=>String(n).padStart(2,"0");return d.toLocaleDateString("en-US",{month:"short",day:"numeric"})+", "+clock(two(d.getHours())+":"+two(d.getMinutes()))};
  if(!t.agreed)return head("Speed Test")+`<div class="box tell"><p>${from} sends test data to Cloudflare, a large internet company, and gets some back. That shows how fast your connection is.</p><div><div><b>What Cloudflare sees</b><p>Your home's internet address, your provider and a rough location. It says it shortens the address and doesn't share it with its partners. ${from} sends no names, readings or sign-ins.</p></div><div><b>Good to know</b><p>One test takes about 20 seconds and up to 260 MB, which counts if your plan has a limit. It only runs when someone taps the button. Results stay on ${from}.</p></div></div><div class="acts"><button class="btn full" data-a="nettest:1">I Understand, Run Test</button><button class="btn" data-a="back">Not Now</button></div></div>`;
  const big=(n,v,k,on)=>`<div class="box met fast" style="--h:${k}"><span class="dot" style="--k:${k}">${n}</span><b>${v}</b><span class="small">${on?"Measuring now":"&nbsp;"}</span></div>`,go=t.stage,val=(k,f)=>go?k==go&&t.bps?f(t.bps):k==go?"...":"--":last?f(last[k]):"--";
  return head("Speed Test",go?`<span class="dim" role="status">${{ms:"Checking the response time",down:"Downloading",up:"Uploading"}[go]}</span>`:`<button class="btn full" data-a="nettest">Run Test</button>`)+(t.error&&!go?`<p class="bad" role="alert">${esc(t.error)}</p>`:"")+`<div class="g3 speeds">${big("Download",val("down",rate),"#2f8fff",go=="down")}${big("Upload",val("up",rate),"#a98bff",go=="up")}${big("Response",go?go=="ms"?"...":"--":last?last.ms+" ms":"--","#1fc7b6",go=="ms")}</div><div class="box">${t.list.length?t.list.slice(0,3).map(r=>`<div class="ran"><span>${when(r.at)}</span><b>${rate(r.down)} down</b><b>${rate(r.up)} up</b><span class="dim">${r.ms} ms</span></div>`).join(""):"<p>No results yet.</p>"}</div><p class="small">Measured from ${from}${own.kind=="wifi"?" over its Wi-Fi, so your internet itself may be faster":own.kind=="cable"?" over its cable":""}. Up to 260 MB a test, with Cloudflare.</p>`},
 speed(){const r=st.speed,row=(n,v,w,c)=>`<div class="row"><span>${n}</span><span><b>${v}</b> <span class="${c}">${w}</span></span></div>`,ms=(n,v)=>row(n,(v/1000).toFixed(2)+" s",...(v<200?["Quick","ok"]:v<500?["Fine","ok"]:v<1000?["Slow","warn"]:["Too slow","bad"]));if(!r)return head("Screen Check")+empty("Checking","It opens each page a few times. This takes up to a minute.");
  return head("Screen Check",`<button class="btn full" data-a="speed">Check Again</button>`)+`<div class="two"><div class="box list">${r.pages.map(([n,v])=>ms(n,v)).join("")}</div><div class="list" style="justify-content:start"><div class="box">${row("Moving Effects",r.moving+" a second",...(r.moving>=24?["Smooth","ok"]:r.moving>=12?["Uneven","warn"]:["Too slow","bad"]))}<p class="small">How often the picture changes with Moving Effects on, in the ${esc((NAMED.find(x=>x[0]==st.theme)||["","Sky"])[1])} look. Your setting stays as it was.</p></div><div class="box"><p class="small">The times are how long each page takes to open on this screen, ${innerWidth} by ${innerHeight}.</p></div></div></div>`},
 colors(){return head("Colors")+`<div class="list" style="justify-content:start"><div class="box"><div class="sets" role="group" aria-label="Colors">${[["sky","Sky"],...NAMED].map(([k,n])=>`<button class="${k==st.theme?"on":""}" aria-pressed="${k==st.theme}" data-a="theme:${k}"><i style="background:${swatch(k)}"></i>${n}</button>`).join("")}</div></div>${opts([opt("Moving Effects",sw("move",st.move,"Moving effects")),opt("Extra Detail In Scenes",sw("own:rich",st.rich,"Extra detail")),opt("Frosted Glass",sw("own:glass",st.glass,"Frosted glass")),opt("Small Charts",sw("own:small",st.small,"Small charts"))],1)}</div>`},
 chart(){return'<div class="chartpage"><div id="charts"></div></div>'}};
function top_(){if(!S)return;const w=S.weather?.reading,small=innerWidth<600,d=S.date||"",short=d.replace(/^(\w{3})\w*, (\w{3})\w*/,"$1, $2");put("top",`<button data-a="go:set/clock" aria-label="Clock settings"><span class="host">${esc(S.system.host||"")}</span><span class="time">${clock(S.time)}</span></button><button class="date" data-a="nav:calendar" aria-label="Calendar">${esc(small?short:d)}</button><button class="wx" data-a="go:weather">${w?wx(w.sky)+deg(w.temp)+" "+esc(small?title(w.sky).split(" ").pop():title(w.sky)):"Weather"}</button><button class="gear" data-a="nav:settings" aria-label="Settings">${ic("settings")}</button>`)}
// Puts new words on the page only where something changed, and never under a finger.
const shown={};let held=false,stale=false;
function put(id,html){if(shown[id]===html)return false;shown[id]=html;$(id).innerHTML=html;return true}
function draw(){if(held){stale=true;return}stale=false;const w=innerWidth,h=innerHeight,tall=w<700&&h>w||h>w*1.1,short=!tall&&h<430;for(const[k,on]of Object.entries({tall,short,low:tall&&h<720,wide:!tall}))root.classList.toggle(k,on);root.style.fontSize=16*(tall?Math.max(1,Math.min(1.5,w/540)):short?.95:Math.max(1,Math.min(1.7,Math.min(w/800,h/480))))+"px";
 paint();const[k,x]=st.page.split("/"),group=k=="chart"?Charts.home():"",on=S?order():[],main=group||({pi:"pis",colors:"settings",speed:"settings",nettest:"network",starlink:"network",set:"settings",calendar:"",mine:"",risk:"",weather:"",notes:"home"}[k]??k);
 put("nav",["home",...on,"settings"].map(n=>`<button class="h-${n} ${n==main?"on":""} ${n=="settings"?"set":""}" data-a="nav:${n}" aria-label="${esc(nameOf(n))}" ${n==main?'aria-current="page"':""}>${ic(n)}<span>${esc(nameOf(n).length<9?nameOf(n):WORDS[n])}</span></button>`).join(""));
 if(!S){put("view",offline?empty("Not Answering","Command Center can't be reached. It tries again by itself."):"");return}
 dimmer();if(resting||kiosk&&S.screen?.asleep){stopLive();stopFilms();shown.view=""}if(resting){paint();rest_();return}
 top_();$("view").className=(["home","cameras"].includes(k)?"":"scrolls ")+hue(group||pageOf());$("view").dataset.page=k;$("view").toggleAttribute("data-long",!tall&&!root.classList.contains("fits"));root.classList.toggle("glass",st.glass);rest_();root.classList.toggle("moves",st.move);root.classList.toggle("fits",!tall&&h<=620);if(k=="chart"&&!T)return;
 if(k=="cameras"&&x&&S.arlo?.signed&&S.arlo.cameras.some(c=>c.id==x)){if(st.live?.id!=x||!st.live.tried&&S.arlo.live)goLive(x)}else if(st.live)stopLive();
 // A playing video stops when its page is drawn again, so then only the words around it change.
 const html=(offline?`<div class="alert" role="alert"><b>Not Answering</b><p>These are the last readings. It tries again by itself.</p></div>`:"")+PAGE[k](x);const playing=!x&&Object.values(st.films).some(v=>v.on&&v.video.isConnected)&&document.querySelectorAll("[data-cam]").length==S.arlo.cameras.length;if(st.live?.shown&&$("film")||playing&&many()){shown.view=""}else if(put("view",html)){if(st.live)$("film")?.append(st.live.video);if(k=="chart")Charts.load()}filming();films()}
function filming(){const v=st.live,t=$("told");if(!v||!t)return;const c=S.arlo.cameras.find(c=>c.id==v.id);if(!c)return;const[say,bad]=told(c);t.textContent=(v.say||say||"")+(c.battery!=null?" · Battery "+c.battery+"%":"");t.className=v.bad||bad&&!v.on?"bad":"dim";const b=(id,on)=>{if($(id))$(id).hidden=!on};b("loud",v.on&&v.shown);b("again",!v.on);b("pic",!v.on);if($("pic"))$("pic").disabled=c.taking;$("loud").textContent=v.quiet?"No Sound":v.video.muted?"Sound On":"Sound Off";$("loud").disabled=!!v.quiet}
// Live video. It ends by itself after five minutes, because it drains the camera's battery.
let player=null;const getPlayer=()=>player??=new Promise((yes,no)=>{const s=document.createElement("script");s.src="/dash.min.js";s.onload=()=>yes(window.dashjs);s.onerror=()=>{player=null;s.remove();no(Error("the video player is missing. Update Command Center again to get it"))};document.head.append(s)});
function stopLive(){const v=st.live;if(!v)return;st.live=null;v.end();shown.view=""}
// All at once, when that is chosen. Each waits for the one before, so that they don't all start together.
let queue=Promise.resolve();const many=()=>S?.arlo?.signed&&S.settings.live=="all"&&st.page=="cameras"&&!document.hidden&&!(kiosk&&S.screen?.asleep)&&!resting;
function stopFilms(){for(const id in st.films){st.films[id].end();delete st.films[id]}}
function films(){if(!many()){if(Object.keys(st.films).length){stopFilms();shown.view=""}return}const list=S.arlo.cameras;for(const id in st.films)if(!list.some(c=>c.id==id)){st.films[id].end();delete st.films[id]}
 for(const c of list)if(!st.films[c.id]&&S.arlo.live&&!c.off&&c.online!==false){const v=st.films[c.id]=makeLive(c,()=>st.films[c.id],queue);queue=queue.then(()=>Promise.race([v.settled,new Promise(f=>setTimeout(f,12000))]))}
 for(const box of document.querySelectorAll("[data-cam]")){const v=st.films[box.dataset.cam],c=list.find(c=>c.id==box.dataset.cam);if(!v||!c)continue;if(v.on&&v.video.parentNode!=box)box.insertBefore(v.video,box.querySelector("p"));const words=esc(c.name)+` <span style="opacity:.9;font-weight:500">${v.bad?"⚠ ":""}${esc(v.say)}</span>`,p=box.querySelector("p");if(p&&p.dataset.say!=words){p.dataset.say=words;p.innerHTML=words}}}
function goLive(id){if(st.live)stopLive();makeLive(S.arlo.cameras.find(c=>c.id==id),()=>st.live,null,v=>st.live=v)}
function makeLive(c,current,turn,keep_){const id=c.id,video=document.createElement("video"),v={id,video,on:false,shown:false,say:""};keep_?.(v);let settle;v.settled=new Promise(f=>settle=f);Object.assign(video,{muted:true,playsInline:true,disableRemotePlayback:true});video.style.opacity=0;
 v.end=()=>{settle();v.on=v.shown=false;clearTimeout(v.timer);video.remove();try{v.dash?.reset()}catch{}v.dash=null};if(!S.arlo.live&&!c.off&&c.online!==false)v.say="Connecting to Arlo";else v.tried=true;if(!S.arlo.live||c.off||c.online===false||document.hidden)return v;
 const stop=(say,bad)=>{if(current()!=v||!v.on)return;v.end();Object.assign(v,{say,bad});shown.view="";draw()},fail=why=>stop("No live video: "+why,true);v.on=true;v.say="Starting live video";
 video.addEventListener("playing",()=>{if(!v.on||v.shown)return;v.shown=true;v.say="Live";video.style.opacity=1;try{v.quiet=!v.dash.getTracksFor("audio").length}catch{}settle();clearTimeout(v.timer);v.timer=setTimeout(()=>stop("Live video paused to save the battery"),3e5);filming();films()});
 video.addEventListener("pause",()=>{if(v.on&&!video.muted){video.muted=true;video.play().catch(()=>{});filming()}});
 (async()=>{try{await turn;if(!v.on)return;v.timer=setTimeout(()=>fail("the camera may be busy or out of reach"),6e4);const dash=await getPlayer();if(!v.on)return;const r=await fetch("/arlo-live",{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify({id})});if(!r.ok)throw Error((await r.json()).error.replace(/\.$/,""));if(!v.on)return;
  const d=v.dash=dash.MediaPlayer().create();d.updateSettings({debug:{logLevel:0},streaming:{utcSynchronization:{enabled:false},timeShiftBuffer:{calcFromSegmentTimeline:true},manifestRequestTimeout:40000,buffer:{bufferTimeAtTopQuality:8,bufferToKeep:4}}});
  d.on("error",e=>{const x=e.error||{},code=x.code??"";fail([32,33,34].includes(code)||/codec|supported/i.test(x.message||"")?"this browser can't play the camera's video format (code "+code+")":"the video stopped (code "+code+")")});d.initialize(video,"/live/"+id+"/start.mpd",true)}catch(e){fail(e instanceof TypeError?"Command Center is not answering":e.message)}})();return v}
// Talking to this Pi
let toasted=0;function toast(t){$("toast").textContent=t;$("toast").hidden=false;clearTimeout(toasted);toasted=setTimeout(()=>$("toast").hidden=true,7000)}
// On its first visit, a device takes over the colors and effects that were chosen before. Moving effects start off.
function adopt(){const g=S.settings;if(!keep("theme"))keep("theme",st.theme=g.theme&&g.theme!="red"?g.theme:"sky");for(const[k,v]of[["rich",g.detail],["glass",g.glass],["small",g.trends!==false]])if(!keep(k)){st[k]=!!v;keep(k,v?"on":"off")}}
let turn=0;async function call(path,body){const mine=++turn;try{const r=await fetch("/"+path,body?{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify(body)}:{}),j=await r.json();if(!r.ok)throw Error(j.error||"That did not work.");if(!body&&(j.locked||S?.version&&j.version!=S.version)){location.reload();return true}offline=false;if(mine==turn||body){const first=!S;S=j;if(first)adopt()}draw();return true}
 catch(e){if(body)toast(e instanceof TypeError||e instanceof SyntaxError?"Command Center is not answering.":e.message);else{offline=true;draw()}return false}}
const go=p=>{if(p!=st.page)st.trail.push(st.page);open(p)},open=p=>{st.page=p;st.sure="";st.at=0;st.then=null;if(p!="calendar")st.month=st.day=null;shown.view="";draw();$("view").scrollTop=0};
const ACT={go,nav(p){st.trail=[];open(p)},back(){open(st.trail.pop()||"home")},later(w){st.later+="|"+w;draw()},lead(k){keep("lead",st.lead=k);draw()},theme(k){keep("theme",st.theme=k);draw();if(/^Apple/.test(navigator.vendor))try{sessionStorage.at=JSON.stringify([st.page,st.trail]);location.reload()}catch{}},move(){st.move=!st.move;keep("move",st.move?"on":"off");shown.view="";draw()},nettest(a){call("speed-test",a?{agreed:true}:{})},async speed(){if(st.checking)return;st.checking=true;const was=st.move,wait=n=>new Promise(f=>setTimeout(f,n)),frame=()=>new Promise(f=>requestAnimationFrame(()=>requestAnimationFrame(f))),trail=st.page=="speed"?st.trail:[...st.trail,st.page];st.speed=null;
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
document.addEventListener("visibilitychange",()=>{paint();if(document.hidden){stopLive();stopFilms();shown.view=""}else{call("state");past_()}});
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
let pastAgain=0;async function past_(){clearTimeout(pastAgain);if(!document.hidden)try{const r=await fetch("/history");if(!r.ok)throw 0;const t=await r.json();if(t.series&&Object.keys(t.series).length){const first=!T;T=t;events_();if(first||!st.page.startsWith("chart"))draw()}}catch{}if(!T)pastAgain=setTimeout(past_,20000)}

// ---- The merged version ----
const here=()=>S.system.host||"This Pi",el=(tag,props={},...kids)=>{const e=document.createElement(tag);Object.assign(e,props);e.append(...kids);return e};
Object.assign(I,{calendar:"M4 6h16v14H4zM4 10h16M8 3v5M16 3v5",colors:"M12 3a9 9 0 1 0 0 18c2 0 2-1.500 1.300-2.600-.8-1.300 0-2.900 1.700-2.900H18a3 3 0 0 0 3-3.200C20.700 7 16.800 3 12 3zM7.500 11h.01M10.500 7.500h.01M15 7.500h.01",clock:"M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 7v5l3.500 2",moon:"M19 14.500A8 8 0 0 1 9.500 5a8 8 0 1 0 9.500 9.500z",wifi:"M3 9a13 13 0 0 1 18 0M6.200 12.500a8.500 8.500 0 0 1 11.600 0M9.300 16a4 4 0 0 1 5.400 0M12 19.500h.01",screen:"M3 5h18v12H3zM8 21h8",boot:"M12 3v8M6.500 6.500a8 8 0 1 0 11 0",history:"M4 19h16M6 15l4-5 3.500 3L19 6",info:"M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 11v5M12 8h.01",dish:"M5 5a10 10 0 0 0 14 14zM12 12l4-4M9 20h6"});
const own=k=>keep(k)=="on";st.rich=own("rich");st.glass=own("glass");st.small=keep("small")!="off";
const post=(path,body)=>`post:${esc(path+"|"+JSON.stringify(body))}`,sw=(a,on,label)=>`<button class="sw ${on?"on":""}" role="switch" aria-checked="${!!on}" aria-label="${esc(label)}" data-a="${a}"></button>`,opt=(label,control,sub="",cls="")=>`<div class="row ${cls}"><span>${label}${sub?`<br><span class="small">${sub}</span>`:""}</span>${control}</div>`,opts=(rows,two)=>`<div class="box opts ${two?"two2":""}">${rows.join("")}</div>`,flip=(name,label,sub)=>opt(label,sw(post("setting",{name,value:!S.settings[name]}),S.settings[name],label),sub),choose=(name,label,list,now=S.settings[name],sub)=>opt(label,`<div class="seg" role="group" aria-label="${esc(label)}">${list.map(([v,n])=>`<button class="${v===now?"on":""}" aria-pressed="${v===now}" data-a="${post("setting",{name,value:v})}">${n}</button>`).join("")}</div>`,sub);
// A step that needs a second tap, with anything it has to say along.
const sure2=(path,body,words,again,cls="")=>{const k=path+"|"+JSON.stringify(body),on=st.sure==k;return`<button class="btn ${on?"hot":cls}" data-a="sure2:${esc(k)}">${on?again:words}</button>`},fine=t=>`<p class="fine">${t}</p>`;
// On a small screen that doesn't scroll, a long list turns pages.
const paged=(list,n)=>{if(!root.classList.contains("fits")||list.length<=n)return[list,""];const last=Math.ceil(list.length/n)-1,at=Math.min(st.at||0,last);return[list.slice(at*n,at*n+n),`<span class="small">${at+1} of ${last+1}</span><button class="sq" data-a="turn:-1" aria-label="Previous page" ${at?"":"disabled"}>‹</button><button class="sq" data-a="turn:1" aria-label="Next page" ${at<last?"":"disabled"}>›</button>`]};
const tabs5=()=>[...new Set(S.tabs.map(t=>FROM[t]).filter(Boolean))],ON=k=>k=="pis"||S.settings[TAB[k]]!==false;
const TOPICS=()=>[["Look",[["set/pages","home","h-look","Home And Pages",nameOf(order().includes(st.lead)?st.lead:order()[0])+" is large"],["colors","colors","h-look","Colors",(NAMED.find(x=>x[0]==st.theme)||["","Sky"])[1]],["set/clock","clock","h-clock","Clock And Units",(S.settings.clock==24?"24 hour":"12 hour")+", °"+unit()],["set/rest","moon","h-clock","Clock Screen",kiosk&&S.settings.standby?"After "+S.settings.standby+" min":{plain:"Plain",still:"Still scene",moving:"Moving scene"}[S.settings.scene||"plain"]],["calendar","calendar","h-calendar","Calendar",S.calendars?.list.length?S.calendars.list.filter(c=>c.on).length+" of yours":"US holidays"]]],
 ["Devices And Services",[["set/pis","pis","h-pis","Raspberry Pis",S.pis.filter(p=>p.state).length+" of "+S.pis.length+" online"],["set/weather","weather","h-weather","Weather",S.weather.zip_name?.split(",")[0]||S.weather.zip||(S.weather.gps?"GPS":S.weather.place||"Not set up")],["set/power","power","h-power","EcoFlow",S.ecoflow?S.ecoflow.name||"Connected":"Not set up"],["set/climate","climate","h-climate","Thermostat",S.thermostat?.signed?"Signed in":"Not signed in"],["set/cameras","cameras","h-cameras","Cameras",S.arlo?.signed?S.arlo.cameras.length+" shown":"Not signed in"]]],
 ["This Pi",[...(kiosk?[["set/wifi","wifi","h-this","Wi-Fi",S.wifi?.networks?.find(n=>n.on)?.ssid||"Not connected"],["set/screen","screen","h-this","Screen",(S.screen?.level??"--")+"% bright"]]:[]),["set/boot","boot","h-this","Start-Up",!S.boot?"No desktop":S.boot.straight?"Straight here":"Desktop first"],["set/history","history","h-history","History",S.settings.record===false?"Paused":"30 days"],["set/about","info","h-this","About","Version "+S.system.version]]]];
PAGE.settings=()=>head("Settings")+`<div class="set3">${TOPICS().map(([t,list])=>`<div><h2>${t}</h2><div class="box">${list.map(([to,i,h,n,now])=>`<button class="item ${h}" data-a="go:${to}">${ic(i)}<span><b>${n}</b><small>${esc(now)}</small></span><i>›</i></button>`).join("")}</div></div>`).join("")}</div>`;
const SET={
 pages(){const list=[...tabs5(),"starlink"],row=(k,i)=>{if(k=="starlink")return opt(`<span class="h-network">${ic("dish").replace('"ic"','"ic tag"')}</span>Starlink`,sw(post("setting",{name:"starlink",value:!S.settings.starlink}),S.settings.starlink,"Starlink"),"","pg");const n=esc(nameOf(k)),t=TAB[k],up=list[i-1],down=i+1<list.length-1?list[i+1]:null,step=o=>o?S.tabs.indexOf(TAB[o])-S.tabs.indexOf(t):0,lead=order().includes(st.lead)?st.lead:order()[0];
   return opt(`<span class="h-${k}">${ic(k).replace('"ic"','"ic tag"')}</span>${n}`,`<div class="acts">${ON(k)?`<button class="sq star ${k==lead?"on":""}" data-a="lead:${k}" aria-pressed="${k==lead}" aria-label="Show ${n} as the large card">★</button>`:""}<button class="sq" ${up?"":"disabled"} data-a="${post("move-tab",{tab:t,by:step(up)})}" aria-label="Move ${n} up">↑</button><button class="sq" ${down?"":"disabled"} data-a="${post("move-tab",{tab:t,by:step(down)})}" aria-label="Move ${n} down">↓</button><button class="btn" data-a="rename:${k}" aria-label="Rename ${n}">Rename</button>${k=="pis"?'<span class="small" style="width:3.4rem;text-align:center">Always on</span>':sw(post("setting",{name:t,value:!ON(k)}),ON(k),nameOf(k))}</div>`,"","pg")};
  return["Home And Pages",opts(list.map(row)),'<span class="dim small">★ is the large card on Home</span>']},
 clock:()=>["Clock And Units",opts([choose("clock","Clock",[[12,"12 Hour"],[24,"24 Hour"]]),choose("unit","Temperatures",[["F","°F"],["C","°C"]],unit())])+fine("Wind speed follows the temperatures, in mph or km/h. These count on every device.")],
 rest:()=>["Clock Screen",opts([...(kiosk?[choose("standby","Show it after",[[0,"Off"],[1,"1 Min"],[5,"5"],[15,"15"]])]:[]),choose("scene","Scene",[["plain","Plain"],["still","Still"],["moving","Moving"]],S.settings.scene||"plain")])+fine("It shows a large clock, the weather and any problems. Still and Moving add a picture for the season or a US holiday. If Moving is slow on a Pi 3, choose Still."+(kiosk?"":" On this device it only shows when you tap Show Now. The Pi's own screen can also show it by itself.")),'<button class="btn full" data-a="rest">Show Now</button>'],
 pis(){const[list,more]=paged(S.pis,6);return["Raspberry Pis",S.pis.length?opts(list.map(p=>{const i=S.pis.indexOf(p),n=esc(p.name);return opt(`<span class="dot" style="--k:${piHue(p)}">${n}</span>`,`<div class="acts"><button class="sq" ${i?"":"disabled"} data-a="${post("move-pi",{id:p.id,by:-1})}" aria-label="Move ${n} up">↑</button><button class="sq" ${i<S.pis.length-1?"":"disabled"} data-a="${post("move-pi",{id:p.id,by:1})}" aria-label="Move ${n} down">↓</button><button class="btn" data-a="edit:${p.id}" aria-label="Edit ${n}">Edit</button></div>`,esc(p.address.replace(/:8080$/,"")),"pg")})):fine("No Pis yet. Install Control Panel on a Pi, then add it here with the address and password it shows."),more+'<button class="btn full" data-a="edit:">Add A Pi</button>']},
 weather:()=>["Weather",opts([opt("ZIP Code",`<button class="btn" data-a="zip">${esc(S.weather.zip||"Add ZIP Code")}</button>`,esc(S.weather.zip_name||"")),flip("gps","GPS Receiver","For a camper or a car, with a USB receiver")])+fine("The weather comes from Open-Meteo, which gets the place and no name.")],
 power:()=>["EcoFlow",S.ecoflow?opts([opt("Your EcoFlow keys",sure2("remove-ecoflow",{},"Remove Keys","Tap Again To Remove"),"Saved on "+esc(here())+" only")]):setup.power()],
 climate:()=>["Thermostat",S.thermostat?.signed?opts([opt("Ecobee account",kiosk?sure2("thermostat-logout",{},"Sign Out","Tap Again To Sign Out"):"",kiosk?"Signed in on "+esc(here()):"Signed in. You can sign out on the Pi's own screen"),...(S.thermostat.others?.length?[opt("Show",`<div class="seg" role="group" aria-label="Thermostat">${S.thermostat.others.map(o=>`<button class="${o.on?"on":""}" aria-pressed="${o.on}" data-a="${post("thermostat-pick",{id:o.id})}">${esc(o.name)}</button>`).join("")}</div>`)]:[])]):setup.climate()],
 cameras(){const a=S.arlo;if(!a?.signed)return["Cameras",setup.cameras()];const[list,more]=paged(a.all||[],3);return["Cameras",opts([choose("live","Live Video",[["full","One Camera"],["all","All At Once"]],S.settings.live||"full"),...list.map(c=>{const i=a.all.indexOf(c),n=esc(c.name);return opt(n,`<div class="acts"><button class="sq" ${i?"":"disabled"} data-a="${post("move-camera",{id:c.id,by:-1})}" aria-label="Move ${n} up">↑</button><button class="sq" ${i<a.all.length-1?"":"disabled"} data-a="${post("move-camera",{id:c.id,by:1})}" aria-label="Move ${n} down">↓</button>${sw(post("show-camera",{id:c.id,on:!c.on}),c.on,"Show "+c.name)}</div>`)}),...(kiosk?[opt("Arlo account",sure2("arlo-logout",{},"Sign Out","Tap Again To Sign Out"))]:[])])+fine("All At Once drains the camera batteries faster. Hiding a camera changes nothing at Arlo."),more]},
 wifi(){const w=S.wifi;if(!w)return["Wi-Fi",fine("Wi-Fi can't be changed on this Pi.")];if(!w.busy&&Date.now()-(st.looked||0)>20000){st.looked=Date.now();setTimeout(()=>call("wifi-scan",{}))}const on=w.networks?.find(n=>n.on),[list,more]=paged(w.networks||[],5);return["Wi-Fi",opts(list.map(n=>{const bits=[n.on?"Connected":n.saved?"Saved":"",n.signal==null?"Out of reach":n.signal>=60?"Strong":n.signal>=40?"Fair":"Weak",n.kind=="open"?"No password":n.kind=="other"?"Needs a work or school sign-in":""].filter(Boolean).join(", ");return opt(esc(n.ssid),`<div class="acts">${n.saved&&!n.on&&!w.busy?sure2("wifi-forget",{ssid:n.ssid},"Forget","Tap Again"):""}${n.on||n.signal==null||w.busy||!n.saved&&n.kind=="other"?"":n.saved||n.kind=="open"?sure2("wifi-join",{ssid:n.ssid},"Connect","Tap Again","full"):`<button class="btn full" data-a="join:${esc(n.ssid)}">Connect</button>`}</div>`,bits)}))+fine(w.busy?esc(w.busy)+"...":w.note?`<span class="${w.failed?"bad":""}">${esc(w.note)}</span>`:"If a new network doesn't work, "+esc(here())+" goes back to the one it was on."),more+'<button class="btn" data-a="join:">Hidden Network</button><button class="btn" data-a="'+post("wifi-scan",{})+'">Search Again</button>']},
 screen:()=>["Screen",opts([opt("Brightness",`<input type="range" id="level" min="10" max="100" step="5" value="${sliding||(S.screen?.level??100)}" aria-label="Screen brightness">`),choose("idle","Dim After",[[0,"Off"],[5,"5 Min"],[15,"15"],[30,"30"]])])],
 boot(){const b=S.boot,on=b?.ssh??S.ssh;return["Start-Up",opts([...(b?[opt("Skip The Desktop",sw(post("boot",{straight:!b.straight}),b.straight,"Skip the desktop"),b.straight?"Starts straight into Command Center":"Starts the desktop first")]:[opt("Command Center",'<b class="ok">Starts By Itself</b>',esc(here())+" has no desktop, so there is nothing to skip")]),...(b&&kiosk?[opt("Desktop",`<button class="btn" data-a="${post("desktop",{})}">Open Desktop</button>`,"Until the next restart")]:[]),...(S.system.reboot?[opt("Restart This Pi",sure2("reboot",{pi:0},"Reboot","Tap Again To Reboot"))]:[]),opt("Remote Terminal (SSH)",`<b class="${on==null?"":on?"ok":"bad"}">${on==null?"--":on?"On":"Off"}</b>`,on?b?"ssh "+esc(b.login):"At "+esc(here())+".local":on==null?"":"Nothing on this Pi answers at the SSH port")])]},
 history:()=>["History",opts([flip("record","Keep History","Every reading, for 30 days"),flip("minutes","Keep Every Minute","For the last 7 days"),opt("Erase History",sure2("history-erase",{},"Erase","Tap Again To Erase"))])+fine("It stays on "+esc(here())+". A page that is off is not read, so it adds nothing. The history also shows when doors opened and things moved, to anyone with this password.")],
 about:()=>["About",opts([opt("Command Center "+esc(S.system.version),!S.system.app||S.system.app.state=="running"?"":sure("update-app",0,"Update","Tap Again To Update",newer(S.system.version,S.newest?.["command-center"])?"full":""),esc(clock(S.system.app?.text||""))||"On "+esc(here()),S.system.app?.state=="failed"?"bad":""),opt("Screen Check",'<button class="btn" data-a="speed">Check</button>',"How quickly pages open on this device"),...(S.beta?[opt("Beta","","The beta is still installed. Everything in it is here now, so you can remove it in pi-library")]:[]),opt("Previous Look",'<button class="btn" data-a="oldlook">Go Back</button>',"Command Center as it was before 2.0, with the same settings. Counts for this device")])]};
PAGE.set=k=>{const[t,body,x=""]=SET[k]();return head(t,x)+`<div class="list" style="justify-content:start">${body}</div>`};
// What to do where something isn't set up yet.
const box2=(...k)=>`<div class="box" style="display:grid;gap:.7rem;justify-items:start">${k.join("")}</div>`,say=t=>`<p>${t}</p>`,signin=(k,w)=>`<button class="btn full" data-a="signin:${k}">${w}</button>`;
const setup={power:()=>box2("<h2>Add Your EcoFlow Keys</h2>",say("On "+esc(here())+", open a terminal or connect with SSH, then type:"),"<code>pi-ecoflow</code>",fine("It asks for both keys. They stay on that Pi and are never sent over your Wi-Fi unencrypted.")),
 climate(){const t=S.thermostat;if(!t)return off_("climate","thermostat");if(t.busy)return busy_("Ecobee",t.busy);if(t.code&&kiosk)return box2("<h2>One More Step</h2>",said(t.note),say(t.code=="text"?"ecobee sent you a text message with a code.":"Open your authenticator app for the code."),`<div class="acts"><button class="btn full" data-a="code:thermostat">Enter Code</button><button class="btn" data-a="${post("thermostat-logout",{})}">Start Over</button></div>`);
  return box2("<h2>Sign In To Ecobee</h2>",said(t.note),...(kiosk?[say("Apple Home stays as it is. Your password goes only to ecobee and is not saved. "+esc(here())+" keeps a sign-in that you can remove here."),signin("climate","Sign In To Ecobee")]:[say("Sign in on "+esc(here())+" itself, not in this browser. Without a screen, connect with SSH, then type:"),"<code>pi-ecobee</code>",fine("Your password goes only to ecobee and is not saved.")]))},
 cameras(){const a=S.arlo;if(!a)return off_("cameras","cameras");const app=a.code=="app",where=a.code=="text"?"text message":"email";if(a.code&&kiosk)return box2("<h2>One More Step</h2>",said(a.note),say(app?"Arlo asked for your approval in its app. Approve it there, then tap Continue.":a.code=="text"?"Arlo sent a text message with a code.":"Arlo sent an email with a code, to the address of this Arlo account."),fine("It asks for this now and then, to be sure it's you."),`<div class="acts">${app?`<button class="btn full" data-a="${post("arlo-code",{})}">Continue</button>`:`<button class="btn full" data-a="code:arlo:${where}">Enter Code</button>`}<button class="btn" data-a="${post("arlo-resend",{})}">${app?"Ask Again":"Send A New Code"}</button><button class="btn" data-a="${post("arlo-logout",{})}">Start Over</button></div>`);
  if(a.busy)return busy_("Arlo",a.busy);return box2("<h2>Sign In To Arlo</h2>",said(a.note),say("Use a second Arlo account that you shared your cameras with. Your main one could get signed out of the Arlo app."),...(kiosk?[fine("Arlo has no other way to stay signed in, so "+esc(here())+" saves the password in a private file. Signing out deletes it."),signin("cameras","Sign In To Arlo")]:[say("Sign in on "+esc(here())+" itself, not in this browser. Without a screen, connect with SSH, then type:"),"<code>pi-arlo</code>"]))}};
const said=t=>t?`<p class="bad" role="alert">${esc(t)}</p>`:"",busy_=(n,t)=>box2(`<h2>${n}</h2>`,say(esc(t)+"..."),fine("This can take up to a minute.")),off_=(k,name)=>box2(`<h2>${esc(nameOf(k))} Is Off</h2>`,say("Turn it on first. Then you can sign in."),`<button class="btn full" data-a="${post("setting",{name,value:true})}">Turn On</button>`);
const SIGN={climate:["ecobee account","ecobee","thermostat-login"],cameras:["second Arlo account","Arlo","arlo-login"],icloud:["Apple Account","App-specific","calendar-icloud"]};
// Starlink.
PAGE.starlink=()=>{const d=S.starlink,r=d?.reading;if(!r)return head("Starlink")+empty(d?.problem=="away"?"The Dish Can't Be Reached":d?.problem?"The Dish Answered Differently":"Looking For The Dish",d?.problem=="away"?"Connect "+esc(here())+" to the dish's own Wi-Fi or router. The readings then show up here by themselves.":d?.problem?"Its software may have changed, and this version doesn't understand it yet.":"One moment.");
 const b=(n,v,s,k,bad)=>`<div class="box met" ${tapTo("dish."+k)}><span>${n}</span><b class="${bad?"bad":""}">${v}</b><span class="small">${s}</span>${spark("dish."+k)}</div>`,share=v=>v==null?"--":v+"%";
 return head("Starlink",`<span class="dim">On for ${lasts(r.uptime/60)}</span>`)+(r.alerts?.length?`<p class="warn">${r.alerts.map(esc).join(". ")}</p>`:"")+`<div class="g3 six">${b("Starlink",r.online?"Online":"Offline",esc(cap(r.why||"Connected")),"online",!r.online)}${b("Receiving",rate(r.down),"In use right now","down")}${b("Sending",rate(r.up),"In use right now","up")}${b("Response",r.ms==null?"--":r.ms+" ms","Lower is better","ms")}${b("Lost",share(r.lost),"Test signals without an answer","lost")}${b("Blocked View",share(r.blocked),r.blocked_now?"Something is in the way now":"Of the sky it looks at","blocked",r.blocked_now)}</div>`};
// ---- The last 24 hours, on Home. Drag it, and every card shows what it read then. ----
const EV={};async function events_(){if(!T)return;const keys=Object.keys(T.series).filter(k=>T.series[k].kind=="state");if(!keys.length)return;try{const r=await fetch(`/history/${Math.floor(T.from)}/${Math.floor(T.now)}/48/${keys.join(",")}`);if(!r.ok)throw 0;const s=(await r.json()).series;for(const k in EV)delete EV[k];for(const k in s)EV[k]=s[k].events||[];if(st.page=="home")draw()}catch{}}
const MARK=/online$|net\.internet|cam\..*state|projects$/,BADLY=/^(Offline|Down|Stopped|Not |Blocked)/,spots=()=>{const out=[];for(const k in EV){const pi=/^pi\.(\w+)\.(\w+)$/.exec(k),sw_=pi&&/^d/.test(pi[2]);if(!MARK.test(k)&&!sw_)continue;const who=pi?S.pis.find(p=>p.id==pi[1])?.name||here():"",name=sw_?T.series[k].name:k=="net.internet"?"The internet":k=="dish.online"?"Starlink":pi?who:T.series[k].name;EV[k].forEach(([t,v],i)=>{if(t>T.from&&v!=null&&i)out.push({t,bad:BADLY.test(v),words:sw_?`${name} on ${who}: ${v}`:BADLY.test(v)?`${name} went ${v=="Offline"?"offline":v=="Down"?"down":String(v).toLowerCase()}`:`${name} is back`})})}return out.sort((a,b)=>a.t-b.t)};
const then_=(k,t)=>{const e=EV[k];if(!e)return;let v;for(const[a,b]of e)if(a<=t)v=b;return v};
function past(t){const i=Math.max(0,Math.min(47,Math.round((t-T.from)/T.step-.5))),v=k=>T.series[k]?.v?.[i]??null,round=(k,n=0)=>{const x=v(k);return x==null?null:+x.toFixed(n)},c=JSON.parse(JSON.stringify(S));
 if(c.ecoflow?.reading){const r=c.ecoflow.reading,w=then_("power.way",t);for(const[a,b]of[["battery","battery"],["in","in"],["out","out"],["solar","solar"],["wall","wall"],["ac","ac"],["usb","usb"],["dc","dc"],["minutes","left"]])r[a]=round("power."+b);r.way=w=="Charging"?"charging":w=="Idle"?"idle":"discharging";if(r.battery==null)c.ecoflow={...c.ecoflow,reading:null,problem:"Nothing was recorded then"}}
 if(c.thermostat?.reading){const r=c.thermostat.reading,d=then_("heat.doing",t);r.inside=v("heat.inside");r.target=v("heat.target");r.doing=d=="Heating"?"heating":d=="Cooling"?"cooling":d=="Fan running"?"fan":"idle"}
 if(c.internet){c.internet.up=then_("net.internet",t)!="Down";c.internet.ms=c.internet.up?round("net.ms"):null}
 if(c.starlink?.reading){c.starlink.reading.online=then_("dish.online",t)!="Offline";c.starlink.reading.down=v("dish.down")}
 for(const p of c.pis){const k="pi."+p.id+".",x=round(k+"chip",1);if(x==null||then_(k+"online",t)=="Offline"){p.state=null;p.error="Not answering"}else if(p.state)p.state.system.chip=x;else p.state={unit:"F",devices:[],system:{projects:[],chip:x}}}
 return c}
const ago=t=>{const d=new Date(t*1000),two=n=>String(n).padStart(2,"0");return(d.toDateString()==new Date().toDateString()?"":"Yesterday, ")+clock(two(d.getHours())+":"+two(d.getMinutes()))};
function rewound(f){if(!st.then||!T)return f();const now=S,want=st.want;try{S=past(st.then);st.want=null;return f()}finally{S=now;st.want=want}}
const tiles_=()=>rewound(()=>{const on=order(),lead=on.includes(st.lead)?st.lead:on[0],rest=on.filter(k=>k!=lead),all=st.then?[]:troubles(),bad=all.filter(t=>t.n>2).find(t=>!st.later.split("|").includes(t.words)),one=(k,b)=>st.then&&k=="cameras"?`<div class="card h-cameras ${b?"lead":""}">${badge(k)}${none("Only the newest pictures are kept")}</div>`:card(k,b);
 return`<div id="tiles" class="n${rest.length} ${st.then?"past":""}"><div class="leadcol ${bad?"hasalert":""}">${bad?`<div class="alert" role="alert"><b>${esc(bad.words)}</b><p>${esc(bad.more||"")}</p><div><button data-a="go:${bad.page}">Open</button><button data-a="later:${esc(bad.words)}">Later</button></div></div>`:""}${lead?one(lead,1):""}</div>${rest.map(k=>one(k)).join("")}</div>`});
const line_=()=>{if(st.then){const near=spots().filter(e=>Math.abs(e.t-st.then)<1500).sort((a,b)=>b.bad-a.bad||Math.abs(a.t-st.then)-Math.abs(b.t-st.then))[0];return`<div id="cap"><span><b>${ago(st.then)}</b>${near?`<span class="small ${near.bad?"bad":""}">${esc(near.words)}</span>`:""}</span><button class="btn full go" data-a="now" style="min-height:2.5rem">Now</button></div>`}
 const all=troubles(),hot=all.filter(t=>t.n>2);return all.length?`<button id="cap" data-a="go:notes"><span><b class="${hot.length?"bad":""}">${all.length==1?"1 thing":all.length+" things"} to look at</b></span><b class="go">See All ›</b></button>`:`<div id="cap"><span><b class="ok">✓ All good</b> <span class="dim">· ${pis().length==1?"1 Pi":"All "+pis().length+" Pis"} online</span></span></div>`};
const at_=t=>Math.max(0,Math.min(100,(t-T.from)/(T.now-T.from)*100));
function rail(){if(!T||!Object.keys(T.series).length)return"";const n=24,stops=Array.from({length:n+1},(_,i)=>{const d=new Date((T.from+(T.now-T.from)*i/n)*1000);return heaven(d.getHours()+d.getMinutes()/60)[1]}),hours=[];for(let d=new Date(T.from*1000),i=0;i<30;i++){d=new Date(d.getFullYear(),d.getMonth(),d.getDate(),d.getHours()+1);const t=d/1000;if(t>=T.now)break;if(d.getHours()%6==0&&at_(t)>5&&at_(t)<93)hours.push([at_(t),d.getHours()==12&&S.settings.clock!=24?"Noon":clock(String(d.getHours()).padStart(2,"0")+":00").replace(":00 "," ")])}
 return`<div id="rail" role="slider" tabindex="0" aria-label="The last 24 hours" aria-valuemin="0" aria-valuemax="48" aria-valuenow="${st.then?Math.round(at_(st.then)*.48):48}" aria-valuetext="${st.then?ago(st.then):"Now"}"><i style="background:linear-gradient(90deg,${stops.join()})"></i>${spots().map(e=>`<em class="${e.bad?"bad":""}" style="left:${at_(e.t).toFixed(2)}%"></em>`).join("")}${hours.map(([x,w])=>`<small style="left:${x.toFixed(1)}%">${w}</small>`).join("")}<div id="knob" style="left:${st.then?at_(st.then).toFixed(2):100}%"></div></div>`}
PAGE.home=()=>tiles_()+`<div id="last">${line_()}${rail()}</div>`;
// While a finger drags, only the cards and the words change, so the strip stays under it.
function rewind(t){st.then=t>=T.now-T.step/2?null:Math.max(T.from+1,t);$("tiles").outerHTML=tiles_();$("cap").outerHTML=line_();const r=$("rail");$("knob").style.left=(st.then?at_(st.then):100)+"%";r.setAttribute("aria-valuetext",st.then?ago(st.then):"Now");r.setAttribute("aria-valuenow",st.then?Math.round(at_(st.then)*.48):48);shown.view=""}
// Swiping turns the month, as the arrows do.
{let at=null;addEventListener("touchstart",e=>{at=st.page=="calendar"&&e.touches.length==1?[e.touches[0].clientX,e.touches[0].clientY]:null},{passive:true});addEventListener("touchend",e=>{if(!at)return;const x=e.changedTouches[0].clientX-at[0],y=e.changedTouches[0].clientY-at[1];at=null;if(Math.abs(x)>70&&Math.abs(x)>2*Math.abs(y)){held=false;ACT.month(x<0?1:-1)}},{passive:true})}
let dragging=false;const railAt=e=>{const b=$("rail").getBoundingClientRect();rewind(T.from+Math.max(0,Math.min(1,(e.clientX-b.left)/b.width))*(T.now-T.from))};
addEventListener("pointerdown",e=>{const r=e.target.closest?.("#rail");if(!r)return;dragging=true;try{r.setPointerCapture(e.pointerId)}catch{}railAt(e)});addEventListener("pointermove",e=>{if(dragging)railAt(e)});for(const k of["pointerup","pointercancel"])addEventListener(k,()=>{dragging=false});
addEventListener("keydown",e=>{const by={ArrowLeft:-1,ArrowRight:1}[e.key];if(!by||e.target.id!="rail")return;e.preventDefault();rewind((st.then||T.now)+by*T.step);$("rail").focus()});
// ---- The calendar. The holidays are worked out from the rules, and your own events come from this Pi. ----
const midday=(y,m,d)=>new Date(y,m,d,12),nth=(y,m,day,n)=>{const first=midday(y,m,1);return midday(y,m,1+(day-first.getDay()+7)%7+(n-1)*7)},lastOf=(y,m,day)=>{const end=midday(y,m+1,0);return midday(y,m,end.getDate()-(end.getDay()-day+7)%7)},plus=(d,n)=>midday(d.getFullYear(),d.getMonth(),d.getDate()+n),dayKey=d=>d.getFullYear()*10000+(d.getMonth()+1)*100+d.getDate();
function easter(y){const a=y%19,b=y/100|0,c=y%100,d=b>>2,e=b%4,g=(8*b+13)/25|0,h=(19*a+b-d-g+15)%30,i=c>>2,k=c%4,l=(32+2*e+2*i-h-k)%7,m=(a+11*h+22*l)/451|0,n=h+l-7*m+114;return midday(y,(n/31|0)-1,n%31+1)}
// true: a federal holiday, when banks and post offices close.
const holidays=y=>[[midday(y,0,1),"New Year's Day",true],[nth(y,0,1,3),"Martin Luther King Jr. Day",true],[midday(y,1,14),"Valentine's Day"],[nth(y,1,1,3),"Presidents' Day",true],[nth(y,2,0,2),"Clocks go forward"],[midday(y,2,17),"St. Patrick's Day"],[easter(y),"Easter"],[nth(y,4,0,2),"Mother's Day"],[lastOf(y,4,1),"Memorial Day",true],[midday(y,5,19),"Juneteenth",true],[nth(y,5,0,3),"Father's Day"],[midday(y,6,4),"Independence Day",true],[nth(y,8,1,1),"Labor Day",true],[nth(y,9,1,2),"Columbus Day, Indigenous Peoples' Day",true],[midday(y,9,31),"Halloween"],[nth(y,10,0,1),"Clocks go back"],[midday(y,10,11),"Veterans Day",true],[nth(y,10,4,4),"Thanksgiving",true],[midday(y,11,24),"Christmas Eve"],[midday(y,11,25),"Christmas Day",true],[midday(y,11,31),"New Year's Eve"]].sort((a,b)=>a[0]-b[0]);
const holidaysOn=d=>holidays(d.getFullYear()).filter(([x])=>dayKey(x)==dayKey(d)).map(x=>x[1]);
let pretend=null;const today=()=>pretend||new Date();
// Which scene the clock screen shows on a day: a holiday, some of them from a few days before, or else the season.
function sceneOf(d){const y=d.getFullYear(),k=dayKey(d),from=(a,b)=>k>=dayKey(a)&&k<=dayKey(b),on=n=>holidays(y).find(x=>x[1]==n)[0],thanks=on("Thanksgiving"),egg=easter(y);
 for(const[key,a,b]of[["newyear",midday(y,11,31),midday(y,11,31)],["newyear",midday(y,0,1),midday(y,0,1)],["valentine",midday(y,1,10),midday(y,1,14)],["flag",on("Presidents' Day"),on("Presidents' Day")],["easter",plus(egg,-5),egg],["patrick",midday(y,2,14),midday(y,2,17)],["flag",on("Memorial Day"),on("Memorial Day")],["juneteenth",midday(y,5,19),midday(y,5,19)],["fourth",midday(y,6,2),midday(y,6,4)],["flag",on("Labor Day"),on("Labor Day")],["halloween",midday(y,9,18),midday(y,9,31)],["flag",midday(y,10,11),midday(y,10,11)],["thanks",plus(thanks,-3),thanks],["christmas",midday(y,11,1),midday(y,11,26)]])if(from(a,b))return key;
 return["winter","winter","spring","spring","spring","summer","summer","summer","fall","fall","fall","winter"][d.getMonth()]}
const ABOUT={
 "google": {
  "name": "Google",
  "how": "Google gives each calendar a private address that shows its events. You copy it from Google Calendar on a computer and paste it on this Pi. You don't sign in to Google here, and this Pi never has your Google password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every event in that one calendar, with its title, time, place and notes. It can't change anything."
    ]
   ],
   [
    "The risks",
    [
     "Anyone who gets the address can read that calendar without a password, until you reset it.",
     "The address is saved on this Pi, where only Command Center can read it. Someone who takes the SD card could still copy it.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then open that calendar's settings in Google Calendar and reset its secret address, so the old one stops working."
    ]
   ]
  ],
  "steps": [
   "On a computer, open Google Calendar, then Settings, and pick the calendar on the left.",
   "Under Integrate calendar, copy the secret address in iCal format."
  ],
  "type": "pi-calendar google",
  "steps2": "Connect to this Pi with SSH, type the command below, and paste the address.",
  "after": "Now reset the secret address in that calendar's settings in Google Calendar, so the old one stops working."
 },
 "icloud": {
  "name": "iCloud",
  "how": "Apple lets you make a separate password for one app, called an app-specific password. You make it at account.apple.com and type it here with your Apple Account's email. This Pi never has your main Apple password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every calendar in your iCloud account, with each event's title, time, place and notes. Command Center only reads them, and you choose which ones to show."
    ]
   ],
   [
    "The risks",
    [
     "Apple doesn't limit this password to calendars, or to reading. Someone who copied it might also get into your iCloud Mail and contacts, or change your calendars.",
     "Your email and this password are saved on this Pi, where only Command Center can read them. Someone who takes the SD card could still copy them.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then revoke the password at account.apple.com, under Sign-In and Security. It also stops working when you change your main Apple password."
    ]
   ]
  ],
  "steps": [
   "On your phone or computer, open account.apple.com, then Sign-In and Security, then App-Specific Passwords, and make one."
  ],
  "type": "pi-calendar icloud",
  "steps2": "On this Pi's own screen, add iCloud from the calendar and type it in. Without a screen, connect with SSH and type the command below.",
  "after": "Now revoke the password at account.apple.com, under Sign-In and Security."
 }
};
let mine=[],mineKey="";async function mine_(){const key=S?.calendars?.key||"";if(key==mineKey)return;mineKey=key;try{mine=key?(await(await fetch("/events")).json()).events||[]:[]}catch{mineKey=""}if(st.page=="calendar"){shown.view="";draw()}}
const PEN=["#4ea1ff","#5fcf80","#d98cff","#ffd24c","#ff7d9c","#ff8a4c"],penOf=id=>PEN[Math.max(0,S.calendars.list.findIndex(c=>c.id==id))%PEN.length],stamp=d=>d.getFullYear()+"-"+String(d.getMonth()+1).padStart(2,"0")+"-"+String(d.getDate()).padStart(2,"0"),eventsOn=d=>{const k=stamp(d);return mine.filter(e=>e.from.slice(0,10)<=k&&e.to.slice(0,10)>=k)};
PAGE.calendar=()=>{mine_();const now=today(),base=st.month?new Date(st.month):now,y=base.getFullYear(),m=base.getMonth(),start=midday(y,m,1).getDay(),count=midday(y,m+1,0).getDate(),feasts=holidays(y).filter(([d])=>d.getMonth()==m),word=(d,o)=>d.toLocaleDateString("en-US",o),same=st.month==null;
 const cells=Array.from({length:Math.ceil((start+count)/7)*7},(_,i)=>{const n=i-start+1;if(n<1||n>count)return"<span></span>";const d=midday(y,m,n),f=feasts.some(([x])=>x.getDate()==n),its=eventsOn(d),k=dayKey(d);return`<button class="${f?"feast":""} ${k==dayKey(now)?"today":""} ${k==st.day?"picked":""}" data-a="day:${k}" aria-label="${word(d,{month:"long",day:"numeric"})}${its.length?", "+its.length+" planned":""}"><b>${n}</b>${its.length?`<i>${[...new Set(its.map(x=>x.cal))].slice(0,3).map(c=>`<u style="--c:${penOf(c)}"></u>`).join("")}</i>`:""}</button>`}).join("");
 const picked=st.day?midday(st.day/1e4|0,(st.day/100|0)%100-1,st.day%100):null,first=picked||(same?now:midday(y,m,1)),last=picked||(same?plus(now,45):midday(y,m+1,0)),rows=[];let inMonth=m;for(let d=first;dayKey(d)<=dayKey(last);d=plus(d,1)){const all=[...holidays(d.getFullYear()).filter(([x])=>dayKey(x)==dayKey(d)).map(([,n,fed])=>[n,fed?"Federal holiday":"US holiday","#ff7d5c"]),...eventsOn(d).map(e=>[e.title,(e.all?"All day":e.from.slice(0,10)<stamp(d)?"Until "+clock(e.to.slice(11)):clock(e.from.slice(11)))+(e.place?", "+e.place:""),penOf(e.cal)])];/* Dates of another month stand under its name. */const over=all.length&&d.getMonth()!=inMonth?`<h3>${word(d,{month:"long",...(d.getFullYear()==y?{}:{year:"numeric"})})}</h3>`:"";if(over)inMonth=d.getMonth();all.forEach(([n,s,c],i)=>rows.push(`${i?"":over}<div><span class="when">${i?"":word(d,{weekday:"short"})+" "+d.getDate()}</span><span><i class="hue" style="--c:${c}"></i>${esc(n)}<span class="small">${esc(s)}</span></span></div>`))}
 return head("Calendar",`${same?"":'<button class="btn" data-a="month:0">Today</button>'}<button class="btn" data-a="go:mine">Your Calendars</button>`)+`<div class="cal"><div class="box"><div class="row" style="min-height:2.75rem"><b style="font-size:1.2rem">${word(midday(y,m,1),{month:"long",year:"numeric"})}</b><div class="acts"><button class="sq" data-a="month:-1" aria-label="Month before">‹</button><button class="sq" data-a="month:1" aria-label="Next month">›</button></div></div><div class="mon">${["Sun","Mon","Tue","Wed","Thu","Fri","Sat"].map(t=>`<span>${t}</span>`).join("")}</div><div class="days">${cells}</div></div><div class="box"><b>${picked?word(picked,{weekday:"long",month:"long",day:"numeric"}):same?"Coming Up":"This Month"}</b><div class="agenda">${rows.slice(0,30).join("")||'<p class="dim">Nothing planned</p>'}</div>${reach_(y,m,picked)}</div></div>`};
const reach_=(y,m,picked)=>{const c=S.calendars;if(!c?.list.length)return"";const a=stamp(picked||midday(y,m,1)),b=stamp(picked||midday(y,m+1,0)),word=t=>{const[y,m,d]=t.split("-");return midday(+y,m-1,+d).toLocaleDateString("en-US",{month:"short",day:"numeric",year:"numeric"})};return a<c.first||b>=c.last?`<p class="small">Your own events show from ${word(c.first)} to ${word(c.last)}.</p>`:""};
PAGE.mine=()=>{const c=S.calendars||{services:{},list:[]},rows=[];for(const[id,s]of Object.entries(c.services)){rows.push(opt(ABOUT[id].name,`<div class="acts">${s.on?sure2("calendar-remove",{service:id},"Remove","Tap Again To Remove"):""}${!s.on||id=="google"?`<button class="btn full" data-a="go:risk/${id}">${s.on?"Add Another":"Add "+ABOUT[id].name}</button>`:""}</div>`,s.problem?`<span class="bad">${esc(s.problem)}</span>`:s.on?"Connected":"Not connected"));for(const x of c.list.filter(x=>x.service==id))rows.push(opt(`<i class="hue" style="--c:${penOf(x.id)}"></i>${esc(x.name)}`,sw(post("calendar-show",{id:x.id,on:!x.on}),x.on,"Show "+x.name)))}
 return head("Your Calendars")+`<div class="list" style="justify-content:start">${c.busy?say(esc(c.busy)+"..."):""}${said(c.note)}${opts(rows)}${fine("US holidays are always shown. Your own calendars are optional, and nothing connects until you add one.")}</div>`};
// What each service means for your privacy comes first, one part at a time.
PAGE.risk=id=>{const a=ABOUT[id],n=a.parts.length,i=Math.min(st.at||0,n),[h,lines]=a.parts[i]||[];return head("Before You Add "+a.name,`<span class="small">${i+1} of ${n+1}</span>`)+`<div class="list" style="justify-content:start">${i<n?box2(...(i?[]:[say(a.how)]),`<h2>${h}</h2>`,...lines.map(say)):box2("<h2>How To Add It</h2>",...[...a.steps,...(id=="icloud"&&kiosk?["Type it in here. It has 16 letters. Your usual Apple password doesn't work here."]:[a.steps2])].map((x,j)=>say(j+1+". "+x)),id=="icloud"&&kiosk?signin("icloud","Type It In"):`<code>${a.type}</code>`)}<div class="acts">${i<n?`<button class="btn full" data-a="turn:1">${i==n-1?"I Understand, Continue":"Next"}</button><button class="btn" data-a="back">Not Now</button>`:`<button class="btn" data-a="back">Done</button>`}</div></div>`};
// ---- A keyboard, a number pad and the sheet for a Pi ----
const KEYS={abc:["1234567890","qwertyuiop","asdfghjkl","^zxcvbnm<","# .-_"],"#":["1234567890","@#$%&*()+=","!?\"':;/,.-_","^[]{}\\|~`<","# <>^"]};let board=null;
function openBoard(b){board={text:"",page:"abc",caps:false,see:!b.secret,yes:"Done",ok:()=>true,...b};$("board").hidden=false;$("board-title").textContent=b.title;$("board-title").className="";typed();keys_()}
function typed(){const t=board.text;$("board-text").textContent=board.see?t:"•".repeat(Math.max(0,t.length-1))+t.slice(-1);$("board-see").hidden=!board.secret;$("board-see").textContent=board.see?"Hide":"Show";$("board-yes").textContent=board.yes;$("board-yes").disabled=!board.ok(t)}
function press(k){if(k==""||board.text.length<(board.max||64))board.text=k==""?board.text.slice(0,-1):board.text+k;if(board.caps&&k){board.caps=false;keys_()}typed()}
function keys_(){const signs=board.page=="#",key=(t,label,cls,f)=>{const b=el("button",{className:"btn "+cls,textContent:t,onclick:f});if(label)b.setAttribute("aria-label",label);return b},put=c=>{const x=board.caps?c.toUpperCase():c;return key(x,"","",()=>press(x))};$("board-keys").replaceChildren(...KEYS[board.page].map((row,r)=>el("div",{},...[...row].flatMap((c,i)=>{if(r==3&&i==0)return signs?[]:[key("⇧","Shift","w"+(board.caps?" full":""),()=>{board.caps=!board.caps;keys_()})];if(r==3&&i==row.length-1)return[key("⌫","Delete","w",()=>press(""))];if(r==4&&i==0)return[key(signs?"abc":"#+=",signs?"Letters":"Signs","w",()=>{board.page=signs?"abc":"#";board.caps=false;keys_()})];return r==4&&c==" "?[key("Space","","s",()=>press(" "))]:[put(c)]}))))}
const shut=()=>{board=null;$("board").hidden=true;$("board-text").textContent=""};$("board-no").onclick=shut;$("board-see").onclick=()=>{board.see=!board.see;typed()};$("board-yes").onclick=async()=>{const b=board;$("board-yes").disabled=true;if(await b.done(b.text)){if(board===b)shut()}else if(board===b){$("board-title").textContent=$("toast").textContent||"That did not work.";$("board-title").className="bad";typed()}};
addEventListener("keydown",e=>{if(!board||e.ctrlKey||e.altKey||e.metaKey)return;if(e.key=="Enter"){if(!$("board-yes").disabled)$("board-yes").onclick()}else if(e.key=="Escape")shut();else if(e.key=="Backspace")press("");else if(e.key.length==1)press(e.key);else return;e.preventDefault()});
let code="",padFor=null;const pad_=()=>{$("pad-code").textContent=code.padEnd(padFor.size,"–");$("pad-yes").disabled=code?code.length<padFor.size:!padFor.off;$("pad-yes").textContent=code||!padFor.off?padFor.yes:"Turn Off"};function showPad(p){padFor=p;code=p.code||"";$("pad-say").textContent=p.say;$("pad").hidden=false;pad_()}
$("pad-keys").append(...["1","2","3","4","5","6","7","8","9","Clear","0","⌫"].map(k=>{const b=el("button",{className:"btn",textContent:k,onclick(){code=k=="Clear"?"":/\d/.test(k)?(code.length<padFor.size?code+k:code):code.slice(0,-1);pad_()}});if(k=="⌫")b.setAttribute("aria-label","Delete");return b}));$("pad-no").onclick=()=>$("pad").hidden=true;$("pad-yes").onclick=async()=>{$("pad-yes").disabled=true;if(await padFor.done(code))$("pad").hidden=true;else{$("pad-say").textContent=$("toast").textContent;pad_()}};
let editing=null,sureRemove=false;function openSheet(p){editing=p||null;sureRemove=false;$("f").reset();$("sheet-title").textContent=p?"Edit "+p.name:"Add A Pi";$("name").value=p?.name||"";$("address").value=p?p.address.replace(/:8080$/,""):"";$("password").placeholder=p?"Leave empty to keep it":"";$("sheet-remove").hidden=!p;$("sheet-remove").textContent="Remove";$("sheet-yes").textContent=p?"Save":"Add";$("sheet-say").textContent=p?p.state?limits(p.state.system):p.error:"Control Panel shows the address and password when you install it.";$("sheet").hidden=false}
const HOT=[[/^Raspberry Pi 3 Model [AB] Plus/,60,"slows down slightly"],[/^Raspberry Pi 5 Model/,75,"its fan runs at full speed"],[/^Raspberry Pi (Model|Zero|[1-4] Model|Compute Module|400|500)/]],limits=s=>{const m=s.model,h=HOT.find(h=>h[0].test(m||""));return!m?"Model not known yet.":!h?model(m)+": no verified temperature limits, so its chip has no color.":model(m)+": "+(h[1]?"yellow from "+deg(h[1])+" ("+h[2]+"), ":"")+"red from "+deg(80)+", when it slows down."};
const closeSheet=()=>{$("sheet").hidden=true;$("f").reset()};$("sheet-no").onclick=closeSheet;$("sheet-remove").onclick=async()=>{if(!sureRemove){sureRemove=true;$("sheet-remove").textContent="Tap Again To Remove";return}if(await call("remove-pi",{id:editing.id}))closeSheet()};$("f").noValidate=true;$("f").onsubmit=async e=>{e.preventDefault();const q=Object.fromEntries(new FormData($("f")));if(!q.name.trim()||!q.address.trim()||!editing&&!q.password){$("sheet-say").textContent="Fill in every field first.";return}if(await call(editing?"edit-pi":"add-pi",{...q,...(editing?{id:editing.id}:{})}))closeSheet();else $("sheet-say").textContent=$("toast").textContent};
if(kiosk)for(const[id,t]of[["name","Name"],["address","Address, such as garage.local or 192.168.1.20"],["password","Control Panel password"]]){const e=$(id);e.readOnly=true;e.onclick=()=>secret(id=="password",{title:t,text:e.value,done:v=>{e.value=v.trim();return true}})}
// Passwords are only ever typed on a real Pi.
const secret=(is,b)=>{if(is&&window.PREVIEW)return toast("In the preview, no passwords are asked for.");openBoard({...b,secret:is})};
// ---- The clock screen ----
const SCENES=(()=>{const R=Math.random,TAU=Math.PI*2,sin=Math.sin,cos=Math.cos,many=(n,f)=>Array.from({length:n},(_,i)=>f?f(i):[R(),R(),R(),R()]),hash=n=>{const x=sin(n*127.1+3.7)*43758.5453;return x-Math.floor(x)};
 const sky=(c,w,h,...k)=>{const g=c.createLinearGradient(0,0,0,h);k.forEach((x,i)=>g.addColorStop(i/(k.length-1),x));c.fillStyle=g;c.fillRect(0,0,w,h)},glow=(c,x,y,r,color)=>{const g=c.createRadialGradient(x,y,0,x,y,r);g.addColorStop(0,color);g.addColorStop(1,color.slice(0,7)+"00");c.fillStyle=g;c.fillRect(x-r,y-r,r*2,r*2)};
 const disc=(c,x,y,r,color)=>{c.fillStyle=color;c.beginPath();c.arc(x,y,r,0,TAU);c.fill()},oval=(c,x,y,a,b,color,turn=0)=>{c.fillStyle=color;c.beginPath();c.ellipse(x,y,a,b,turn,0,TAU);c.fill()},shape=(c,color,...p)=>{c.fillStyle=color;c.beginPath();p.forEach(([x,y],i)=>i?c.lineTo(x,y):c.moveTo(x,y));c.closePath();c.fill()},at=(c,x,y,turn,size,f)=>{c.save();c.translate(x,y);c.rotate(turn);c.scale(size,size);f();c.restore()};
 const stars=(c,w,h,n,to=.6)=>{for(let i=0;i<n;i++)disc(c,R()*w,R()*h*to,.4+R()*.9,`rgba(235,240,255,${.25+R()*.6})`)};
 const moon=(c,x,y,r,color="#f2ecd8")=>{glow(c,x,y,r*4.5,"#cdd8ff38");disc(c,x,y,r,color);for(const[a,b,s]of[[-.35,-.25,.2],[.3,.15,.26],[-.1,.45,.14],[.35,-.45,.11]])disc(c,x+a*r,y+b*r,s*r,"#00000014")};
 const heart=(c,color)=>{c.fillStyle=color;c.beginPath();c.moveTo(0,.9);c.bezierCurveTo(-1.5,-.1,-.85,-1.1,0,-.4);c.bezierCurveTo(.85,-1.1,1.5,-.1,0,.9);c.fill()};
 const star=(c,x,y,r,color,n=5,inner=.4)=>{c.fillStyle=color;c.beginPath();for(let i=0;i<n*2;i++){const a=i*Math.PI/n-Math.PI/2,q=i%2?r*inner:r;c.lineTo(x+cos(a)*q,y+sin(a)*q)}c.fill()};
 // A pine with snow on its branches.
 const fir=(c,x,y,s,color,snow)=>{c.fillStyle="#2a1b14";c.fillRect(x-s*.035,y-s*.12,s*.07,s*.14);for(let i=3;i>=0;i--){const top=y-s+i*s*.2,half=s*(.13+i*.07),low=top+s*.33;shape(c,color,[x,top],[x+half,low],[x-half,low]);if(snow){c.fillStyle=snow;c.beginPath();c.moveTo(x,top);c.lineTo(x+half*.55,top+s*.18);c.quadraticCurveTo(x+half*.25,top+s*.14,x+half*.1,top+s*.21);c.quadraticCurveTo(x-half*.2,top+s*.12,x-half*.5,top+s*.17);c.fill()}}};
 const fall=(p,t,w,h,speed,sway)=>{const y=(p[1]*(h+60)+t*speed*(.6+p[2]*.8))%(h+60)-30;return[p[0]*w+sin(t*(.4+p[3]*.6)+p[0]*20)*sway,y]};
 const snowfall=(w,h)=>{const all=many(Math.min(170,Math.round(w*h/5200)));return(c,t)=>{all.forEach((p,i)=>{const near=i%3,[x,y]=fall(p,t,w,h,[22,38,62][near],[8,14,24][near]);disc(c,x,y,[1,1.7,2.8][near],["#ffffff80","#ffffffb8","#ffffffdd"][near])})}};
 const pumpkin=(c,x,y,s,face)=>{for(const[a,b,k]of[[-.62,.42,"#a84a0c"],[.62,.42,"#a84a0c"],[-.34,.46,"#c85e12"],[.34,.46,"#c85e12"],[0,.44,"#e07520"]])oval(c,x+a*s,y-s*.6,b*s,s*.6,k);c.strokeStyle="#4c6a24";c.lineWidth=s*.15;c.lineCap="round";c.beginPath();c.moveTo(x,y-s*1.15);c.quadraticCurveTo(x,y-s*1.4,x+s*.2,y-s*1.45);c.stroke();if(face)carve(c,x,y,s,"#2a0d02")};
 const carve=(c,x,y,s,color)=>{for(const k of[-1,1])shape(c,color,[x+k*s*.36,y-s*.95],[x+k*s*.56,y-s*.66],[x+k*s*.18,y-s*.66]);shape(c,color,[x,y-s*.68],[x+s*.1,y-s*.54],[x-s*.1,y-s*.54]);c.fillStyle=color;c.beginPath();c.moveTo(x-s*.62,y-s*.48);c.quadraticCurveTo(x,y-s*.3,x+s*.62,y-s*.48);c.quadraticCurveTo(x+s*.4,y-s*.1,x+s*.2,y-s*.14);c.lineTo(x+s*.16,y-s*.26);c.lineTo(x,y-s*.24);c.lineTo(x-s*.06,y-s*.1);c.quadraticCurveTo(x-s*.45,y-s*.12,x-s*.62,y-s*.48);c.fill()};
 const leaf=(c,color)=>{c.fillStyle=color;c.beginPath();c.moveTo(0,-1);c.bezierCurveTo(.75,-.55,.7,.35,0,.8);c.bezierCurveTo(-.7,.35,-.75,-.55,0,-1);c.fill();c.strokeStyle="#0003";c.lineWidth=.1;c.beginPath();c.moveTo(0,-.8);c.lineTo(0,1.25);c.stroke()};
 const maple=(c,color)=>{c.fillStyle=color;c.beginPath();for(const[x,y]of[[0,-1.1],[.22,-.6],[.5,-.75],[.45,-.3],[1,-.35],[.75,0],[.9,.2],[.35,.45],[.4,.7],[.06,.6],[.06,1.1],[-.06,1.1],[-.06,.6],[-.4,.7],[-.35,.45],[-.9,.2],[-.75,0],[-1,-.35],[-.45,-.3],[-.5,-.75],[-.22,-.6]])c.lineTo(x,y);c.fill()};
 const LEAVES=["#d9541e","#e88a1a","#c23a1c","#efb02e","#a8501c"],leaves=(w,h,n)=>{const all=many(Math.min(46,n||Math.round(w*h/15000)));return(c,t)=>all.forEach((p,i)=>{const[x,y]=fall(p,t,w,h,34,46);at(c,x,y,sin(t*(.7+p[3])+i)*1.4+i,Math.min(w,h)*(.012+p[2]*.014),()=>{c.scale(.45+.55*Math.abs(cos(t*(.8+p[2])+i)),1);(i%2?maple:leaf)(c,LEAVES[i%5])})})};
 const fallLand=(c,w,h)=>{sky(c,w,h,"#160d1f","#4a2030","#7a3a1c");const s=Math.min(w,h);glow(c,w*.5,h*.86,s*.9,"#ff9a3c40");ridge(c,w,h,.82,.08,"#4a2418",.8);ridge(c,w,h,.9,.06,"#341710",2.2);const tree=(x,y,z,k)=>{c.strokeStyle="#1d0f0a";c.lineCap="round";for(const[a,b,l]of[[0,-1,.1],[-.28,-1.1,.05],[.3,-1.15,.05]]){c.lineWidth=z*l;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo(x,y-z*.5,x+a*z,y+b*z);c.stroke()}for(let i=0;i<46;i++){const q=R()*TAU,r=Math.sqrt(R())*z*.62;disc(c,x+cos(q)*r,y-z*1.25+sin(q)*r*.78,z*(.07+R()*.09),LEAVES[(i+k)%5]+(i%3?"cc":"88"))}};
  tree(w*.07,h*.97,s*.36,0);tree(w*.94,h*.96,s*.42,2);tree(w*.2,h*.92,s*.17,1);tree(w*.8,h*.91,s*.15,3);ridge(c,w,h,.975,.03,"#1f0d08",.3)};
 const skyline=(c,w,h,dark)=>{const s=Math.min(w,h);for(const[top,tone,lit]of[[.2,"#141a3a",0],[.13,dark,.42]]){let x=-5;while(x<w){const a=s*(.05+R()*.075),b=h*(top*(.45+R()*.9));c.fillStyle=tone;c.fillRect(x,h-b,a+1,b);if(R()<.25)c.fillRect(x+a*.46,h-b-s*.05,a*.08,s*.05);if(lit)for(let i=x+a*.16;i<x+a*.8;i+=a*.24)for(let j=h-b+s*.018;j<h-4;j+=s*.026)if(R()<lit){c.fillStyle=R()<.75?"#ffd98a90":"#a9d0ff70";c.fillRect(i,j,a*.1,s*.011)}x+=a}}};
 const fireworks=(w,h,colors)=>{const s=Math.min(w,h),shells=5,P=3.6;return(c,t)=>{for(let i=0;i<shells;i++){const q=t/P+i/shells,n=Math.floor(q)*shells+i,u=(q%1)*P,x=w*(.1+.8*hash(n)),y=h*(.12+.4*hash(n+.5)),k=colors[Math.floor(hash(n+.3)*colors.length)],k2=colors[Math.floor(hash(n+.8)*colors.length)];
   if(u<.8){const v=1-(1-u/.8)**2;for(let j=0;j<5;j++){const z=Math.max(0,v-j*.035);disc(c,x+sin(z*9+n)*2,h-(h-y)*z,1.9-j*.3,"#ffe0a0")}continue}
   const v=(u-.8)/(P-.8),size=s*(.17+.15*hash(n+.7)),open=1-(1-Math.min(1,v*1.35))**3,fade=Math.max(0,1-v)**1.3;if(v<.12)glow(c,x,y,size*1.2,k+"66");c.globalAlpha=fade;const rays=hash(n+.2)<.5?26:34;for(let j=0;j<rays;j++){const a=j/rays*TAU+n,ring=j%2?1:.62,q=size*open*ring;for(let m=0;m<4;m++){const z=Math.max(0,q-m*size*.05*(1-v*.4));disc(c,x+cos(a)*z,y+sin(a)*z+v*v*size*.55,(2.3-m*.45)*(v>.6&&(j+Math.floor(t*12))%3==0?.3:1),j%2?k:k2)}}c.globalAlpha=1}}};
 const grass=(c,w,h,y,colors,n,tall)=>{c.lineCap="round";for(let i=0;i<n;i++){const x=R()*w,b=h*tall*(.5+R()),lean=(R()-.5)*h*.03;c.strokeStyle=colors[i%colors.length];c.lineWidth=1.5+R()*2;c.beginPath();c.moveTo(x,h*y+h*.05);c.quadraticCurveTo(x,h*y-b*.5,x+lean,h*y-b);c.stroke()}};
 const flower=(c,x,y,r,color,heart="#ffd766")=>{for(let i=0;i<5;i++){const a=i/5*TAU-Math.PI/2;disc(c,x+cos(a)*r*.62,y+sin(a)*r*.62,r*.48,color)}disc(c,x,y,r*.32,heart)};
 // Flowers on stems that sway, all from one side to the other.
 const meadow=(w,h,n)=>{const s=Math.min(w,h),all=many(n,i=>{const edge=R()**1.4*.42;return{x:w*(i%2?edge:1-edge),tall:s*(.06+R()*.12),r:s*(.011+R()*.013),k:["#f49ac1","#fff0f5","#c9a2ff","#ffd166","#ff8f8f"][i%5],a:R()*7}});return(c,t)=>{c.lineCap="round";for(const f of all){const x=f.x+sin(t*.9+f.a+f.x*.01)*f.tall*.13,y=h*.975-f.tall;c.strokeStyle="#3f7a3f";c.lineWidth=2;c.beginPath();c.moveTo(f.x,h);c.quadraticCurveTo(f.x,y+f.tall*.5,x,y);c.stroke();flower(c,x,y,f.r,f.k)}}};
 const winter=(c,w,h,moonAt=.84)=>{const s=Math.min(w,h);sky(c,w,h,"#050918","#0f1d42","#28406f");stars(c,w,h,120);if(moonAt)moon(c,w*moonAt,h*.17,s*.07);ridge(c,w,h,.82,.1,"#22335f",.4);ridge(c,w,h,.89,.06,"#33487a",2);for(let i=0;i<w/38;i++){const x=R()*w,e=Math.abs(x/w-.5)*2;if(e>.35)fir(c,x,h*(.9+R()*.03),s*(.07+e*.1),"#152a3c","#6d84b4")}};
 const cabin=(c,x,y,s)=>{glow(c,x+s*.4,y-s*.2,s*1.3,"#ffb84d44");c.fillStyle="#3a2318";c.fillRect(x,y-s*.42,s*.8,s*.44);c.fillStyle="#2b1911";for(let i=1;i<5;i++)c.fillRect(x,y-s*.42+i*s*.085,s*.8,1.5);c.fillStyle="#4a2d20";c.fillRect(x+s*.56,y-s*.9,s*.11,s*.3);shape(c,"#8ba0cc",[x-s*.1,y-s*.4],[x+s*.4,y-s*.82],[x+s*.9,y-s*.4]);c.fillStyle="#ffcf70";c.fillRect(x+s*.12,y-s*.29,s*.18,s*.16);c.fillRect(x+s*.52,y-s*.29,s*.16,s*.31);c.fillStyle="#3a2318";c.fillRect(x+s*.2,y-s*.29,1.5,s*.16);c.fillRect(x+s*.12,y-s*.215,s*.18,1.5)};
 const smoke=(x,y,s)=>(c,t)=>{for(let i=0;i<6;i++){const u=(t*.16+i/6)%1;disc(c,x+sin(u*5+i)*s*.05+u*s*.35,y-u*s*.9,s*(.04+u*.1),`rgba(190,205,235,${.3*(1-u)*Math.min(1,u*6)})`)}};
 const both=(...f)=>(c,t)=>{for(const x of f)x(c,t)};
 const BULBS=["#ff5a5a","#ffd24a","#57d977","#5aa9ff","#ff8ae0"];
 return{
  winter(c,w,h){const s=Math.min(w,h),z=s*.24,x=w*.1,y=h*.93;winter(c,w,h);cabin(c,x,y,z);ridge(c,w,h,.965,.03,"#4a6196",1);return both(smoke(x+z*.61,y-z*.92,z),snowfall(w,h))},
  christmas(c,w,h){const s=Math.min(w,h),z=s*.24,x=w*.06,y=h*.93,tx=w*.88,ty=h*.965,T=s*.56;winter(c,w,h,0);cabin(c,x,y,z);ridge(c,w,h,.965,.03,"#4a6196",1);glow(c,tx,ty-T*.45,T*.75,"#ffd98a30");fir(c,tx,ty,T,"#17502f","#9fb6de66");star(c,tx,ty-T*1.02,T*.075,"#ffdf70");for(const[a,b,k]of[[-.24,.13,"#c43a3a"],[-.08,.1,"#3f77d0"],[.12,.14,"#d9a53a"]]){c.fillStyle=k;c.fillRect(tx+a*T,ty-b*T+T*.02,T*.13,b*T);c.fillStyle="#fff9";c.fillRect(tx+a*T+T*.055,ty-b*T+T*.02,T*.02,b*T)}
   const lights=[];for(let i=0;i<4;i++)for(let j=0;j<=i+2;j++){const half=T*(.1+i*.062),v=j/(i+2)*2-1;lights.push([tx+v*half,ty-T+T*(.27+i*.2)-(1-v*v)*-T*.03,(i*3+j)%5])}
   const n=Math.max(9,Math.round(w/62)),string=many(n,i=>{const u=(i+.5)/n,span=u*3%1;return[u*w,h*.012+4*span*(1-span)*h*.055,i%5]});c.strokeStyle="#0a1a12";c.lineWidth=2.5;c.beginPath();for(let x=0;x<=w;x+=6){const q=x/w*3%1;c.lineTo(x,h*.006+4*q*(1-q)*h*.055)}c.stroke();
   const twinkle=(c,t)=>{for(const[i,[x,y,k]]of[...lights,...string].entries()){const big=i>=lights.length,on=.45+.55*Math.max(0,sin(t*1.7+k*1.26+(big?0:i*.4))),r=big?s*.011:T*.013;c.globalAlpha=on*.35;disc(c,x,y+(big?r:0),r*2.6,BULBS[k]);c.globalAlpha=.4+on*.6;disc(c,x,y+(big?r:0),r,BULBS[k])}c.globalAlpha=.6+.4*sin(t*2);glow(c,tx,ty-T*1.02,T*.2,"#ffe9a0aa");c.globalAlpha=1};
   return both(twinkle,smoke(x+z*.61,y-z*.92,z),snowfall(w,h))},
  newyear(c,w,h){sky(c,w,h,"#04050f","#0b1030","#26204f");stars(c,w,h,90);skyline(c,w,h,"#080b1c");return fireworks(w,h,["#ffd35c","#fff1c4","#7ad0ff","#ff7ab8","#b48cff","#6ff0b0"])},
  fourth(c,w,h){sky(c,w,h,"#03050f","#0a1230","#1c2350");stars(c,w,h,90);skyline(c,w,h,"#070a18");return fireworks(w,h,["#ff4d57","#ffffff","#5b8cff"])},
  valentine(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#1c0414","#4a0a2c","#7a1638");for(let i=0;i<16;i++)glow(c,R()*w,R()*h,s*(.06+R()*.16),["#ff5a8a26","#ffb0c81c","#ff304f22"][i%3]);const all=many(Math.min(34,Math.round(w*h/14000)));return(c,t)=>all.forEach((p,i)=>{const z=s*(.014+p[2]*p[2]*.05),y=h+z*2-(p[1]*(h+z*4)+t*(16+p[2]*26))%(h+z*4);c.globalAlpha=.4+.5*p[3];at(c,p[0]*w+sin(t*.6+i)*18,y,sin(t*.8+i)*.3,z*(1+.05*sin(t*3+i)),()=>heart(c,["#ff4d7a","#ff8fae","#e0244f","#ffc2d3"][i%4]));c.globalAlpha=1})},
  patrick(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#031410","#07332a","#14553a");const px=w*.88,py=h*.95,r=Math.max(w*.55,h*.8);["#e0483f","#f08a2c","#f2cf3a","#3fb45c","#3f86e0","#8a5ad0"].forEach((k,i)=>{c.strokeStyle=k+"66";c.lineWidth=s*.022;c.beginPath();c.arc(px-r,py,r-i*s*.022,Math.PI,TAU);c.stroke()});ridge(c,w,h,.88,.06,"#0f4a2c",.5);ridge(c,w,h,.95,.04,"#0a3420",2.2);const z=s*.1;for(let i=0;i<24;i++)disc(c,px+(R()-.5)*z*1.7,py-z*.95-R()*z*.4*(1-Math.abs(i%2)),z*.14,i%2?"#ffcf3f":"#e8a91e");oval(c,px,py-z*.35,z,z*.7,"#0c0f12");c.fillStyle="#1b2126";c.fillRect(px-z*1.02,py-z*.98,z*2.04,z*.2);
   const all=many(Math.min(30,Math.round(w*h/17000)));return(c,t)=>{all.forEach((p,i)=>{const[x,y]=fall(p,t,w,h,24,30);at(c,x,y,t*(p[3]-.5)*1.4+i,s*(.012+p[2]*.016),()=>{c.strokeStyle="#4fae5a";c.lineWidth=.22;c.beginPath();c.moveTo(0,0);c.quadraticCurveTo(.1,1,.5,1.6);c.stroke();for(const a of[0,2.094,4.189]){c.save();c.rotate(a);c.translate(0,-.75);c.scale(.72,.8);heart(c,i%3?"#4fc26a":"#2f9a50");c.restore()}})});for(let i=0;i<4;i++){const q=(t*.5+i/4)%1;c.globalAlpha=sin(q*Math.PI);star(c,px+(hash(i+Math.floor(t*.5+i/4)*7)-.5)*z*1.6,py-z*1.1,z*.2,"#fff6c8",4,.2);c.globalAlpha=1}}},
  spring(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#141230","#40295a","#8a4a6a");glow(c,w*.5,h*.95,s*.9,"#ffb3a040");ridge(c,w,h,.86,.06,"#2c3a3a",.8);ridge(c,w,h,.94,.04,"#1d2e24",2);grass(c,w,h,.97,["#2c5a34","#3a7040","#234a2c"],Math.round(w/5),.05);
   const branch=(x,y,a,len,wide)=>{const x2=x+cos(a)*len,y2=y+sin(a)*len;c.strokeStyle="#2a1622";c.lineCap="round";c.lineWidth=wide;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo((x+x2)/2+len*.06,(y+y2)/2-len*.08,x2,y2);c.stroke();if(wide>s*.004)for(const k of[-.45,.38])branch(x+(x2-x)*(.5+R()*.4),y+(y2-y)*(.5+R()*.4),a+k*(.7+R()*.5),len*.55,wide*.55);for(let i=0;i<4;i++)flower(c,x2+(R()-.5)*len*.45,y2+(R()-.5)*len*.35,s*(.013+R()*.009),["#ffb7d0","#ffd9e6","#f58fb4"][i%3],"#c2446e")};
   branch(-5,h*.1,.12,s*.34,s*.022);branch(w+5,h*.04,Math.PI-.3,s*.4,s*.026);const all=many(Math.min(42,Math.round(w*h/12000)));return both(meadow(w,h,Math.min(40,Math.round(w/26))),(c,t)=>all.forEach((p,i)=>{const[x0,y]=fall(p,t,w,h,24,34),x=(x0+t*(8+p[2]*8))%(w+40)-20;at(c,x,y,t*(.5+p[3])+i,s*(.007+p[2]*.007),()=>{c.scale(1,.5+.4*sin(t*1.4+i));oval(c,0,0,1,.75,i%3?"#ffc4d8":"#ff9dbd")})}))},
  easter(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#10213f","#38507e","#a87a94");glow(c,w*.5,h*.9,s*.9,"#ffe0a040");ridge(c,w,h,.84,.07,"#2f5a48",.4);ridge(c,w,h,.92,.05,"#234a34",2.1);
   const egg=(x,y,r,a,b,k)=>{at(c,x,y,k*.12,r,()=>{c.beginPath();c.moveTo(0,-1.3);c.bezierCurveTo(.75,-1.3,1,-.1,1,.2);c.bezierCurveTo(1,1.2,-1,1.2,-1,.2);c.bezierCurveTo(-1,-.1,-.75,-1.3,0,-1.3);c.fillStyle=a;c.fill();c.clip();c.strokeStyle=b;c.lineWidth=.16;if(k%2){for(const q of[-.55,0,.5]){c.beginPath();for(let i=-5;i<=5;i++)c.lineTo(i*.22,q+(i%2?.13:-.13));c.stroke()}}else for(let i=0;i<9;i++)disc(c,(i%3-1)*.55+(i>2&&i<6?.27:0),-.75+Math.floor(i/3)*.6,.14,b);oval(c,-.4,-.45,.18,.36,"#ffffff40",.3)})};
   const by=h*.93,bx=w*.86,z=s*.13;for(const k of[-1,1]){oval(c,bx+k*z*.22,by-z*1.75,z*.15,z*.52,"#e9dfe4",k*.16);oval(c,bx+k*z*.22,by-z*1.72,z*.07,z*.38,"#f2a9bd",k*.16)}oval(c,bx,by-z*.45,z*.62,z*.6,"#e9dfe4");disc(c,bx,by-z*1.1,z*.42,"#f5edf0");for(const k of[-1,1])disc(c,bx+k*z*.16,by-z*1.16,z*.05,"#2a1c26");oval(c,bx,by-z*1.02,z*.06,z*.04,"#f08aa4");
   egg(w*.06,h*.915,s*.05,"#f7a8c4","#fff",1);egg(w*.135,h*.93,s*.058,"#8fd0f5","#fff6c0",2);egg(w*.215,h*.94,s*.045,"#ffe08a","#e86a8a",3);egg(w*.76,h*.94,s*.045,"#c3a5f5","#fff",4);egg(w*.955,h*.93,s*.052,"#9fe0a8","#fff",5);grass(c,w,h,.985,["#3f8a4a","#4fa05a","#2f6e3c"],Math.round(w/4),.06);
   const all=many(6);return both(meadow(w,h,Math.min(22,Math.round(w/45))),(c,t)=>all.forEach((p,i)=>{const x=w*(.5+.5*sin(t*(.09+p[0]*.06)+i*2.1)),y=h*(.3+.42*p[1])+sin(t*(.7+p[2])+i)*h*.07,open=.25+.75*Math.abs(sin(t*6+i)),k=["#ffd166","#ff9dbd","#8fd0ff"][i%3];at(c,x,y,.25*sin(t+i),s*(.02+p[3]*.01),()=>{for(const m of[-1,1]){c.save();c.scale(m*open,1);oval(c,.55,-.35,.6,.5,k,-.5);oval(c,.45,.4,.42,.36,k,.5);disc(c,.6,-.35,.18,"#fff8");c.restore()}oval(c,0,0,.09,.6,"#2a1c26")})}))},
  summer(c,w,h){const s=Math.min(w,h),sea=h*.7,sx=w*.5,r=s*.17;sky(c,w,h,"#1a1240","#6a2560","#c04a4a","#5a2038");stars(c,w,h,40,.3);glow(c,sx,sea,s*.85,"#ffb05066");disc(c,sx,sea-r*.15,r,"#ff9d54");const g=c.createLinearGradient(0,sea,0,h);g.addColorStop(0,"#a04250");g.addColorStop(.35,"#4a2450");g.addColorStop(1,"#1a1238");c.fillStyle=g;c.fillRect(0,sea,w,h-sea);
   const front=(c)=>{ridge(c,w,h,.97,.03,"#120a1e",.4);const palm=(x,y,z,lean)=>{const tx=x+lean*z*.5,ty=y-z;c.strokeStyle="#120a1e";c.lineCap="round";c.lineWidth=z*.055;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo(x+lean*z*.05,y-z*.6,tx,ty);c.stroke();for(const a of[-2.9,-2.3,-1.6,-.9,-.25,.35,2.75]){const l=z*.48,ex=tx+cos(a)*l,ey=ty+sin(a)*l*.55+l*.32;c.fillStyle="#120a1e";c.beginPath();c.moveTo(tx,ty);c.quadraticCurveTo(tx+cos(a)*l*.55,ty+sin(a)*l*.8-l*.12,ex,ey);c.quadraticCurveTo(tx+cos(a)*l*.45,ty+sin(a)*l*.45+l*.14,tx,ty);c.fill()}};palm(w*.07,h,s*.72,.35);palm(w*.17,h*1.01,s*.46,.5);palm(w*.95,h,s*.64,-.4)};front(c);
   // Waves of light on the water, and gulls. The palms go over them again, so nothing shines through a trunk.
   const waves=many(46),top=document.createElement("canvas");top.width=c.canvas.width;top.height=c.canvas.height;{const q=top.getContext("2d");q.scale(c.dots,c.dots);front(q)}
   return(c,t)=>{waves.forEach((p,i)=>{const d=p[1]**1.5,y=sea+4+d*(h-sea)*.9,near=1-Math.min(1,Math.abs(p[0]-.5)*(3.4-d*1.6)),x=w*p[0]+sin(t*.5+i)*14;c.fillStyle=near>0?`rgba(255,196,120,${(.15+.6*near)*(.55+.45*sin(t*1.6+i*2))})`:`rgba(230,150,170,${.2*(.5+.5*sin(t*1.2+i))})`;c.fillRect(x-w*(.015+d*.05),y,w*(.03+d*.1),1.2+d*2.4)});c.strokeStyle="#1a1030";c.lineCap="round";for(let i=0;i<4;i++){const x=(w*(i*.09+.1)+t*(14+i*2))%(w*1.2)-w*.1,y=h*(.13+i*.035)+sin(t*.6+i)*6,z=s*(.016+i%2*.006),f=sin(t*(3+i*.3)+i)*.7;c.lineWidth=2;c.beginPath();c.moveTo(x-z*1.6,y-z*f);c.quadraticCurveTo(x-z*.7,y-z*.7,x,y);c.quadraticCurveTo(x+z*.7,y-z*.7,x+z*1.6,y-z*f);c.stroke()}c.drawImage(top,0,0,w,h)}},
  juneteenth(c,w,h){const s=Math.min(w,h),x=w/2,y=h*.44;sky(c,w,h,"#04102e","#0c2a66","#123a86");stars(c,w,h,60,.7);c.fillStyle="#8a1424";c.beginPath();c.moveTo(0,h*.86);c.quadraticCurveTo(x,h*.62,w,h*.86);c.lineTo(w,h);c.lineTo(0,h);c.fill();c.strokeStyle="#ff7b7b55";c.lineWidth=3;c.beginPath();c.moveTo(0,h*.86);c.quadraticCurveTo(x,h*.62,w,h*.86);c.stroke();
   return(c,t)=>{for(let i=0;i<24;i++){const a=i/24*TAU+t*.05,far=s*(.62+.1*sin(t*1.3+i*1.7)),near=s*.44;c.strokeStyle=`rgba(255,255,255,${.16+.16*sin(t*1.3+i*1.7)})`;c.lineWidth=s*.012;c.lineCap="round";c.beginPath();c.moveTo(x+cos(a)*near,y+sin(a)*near);c.lineTo(x+cos(a)*far,y+sin(a)*far);c.stroke()}c.globalAlpha=.24+.05*sin(t*1.1);star(c,x,y,s*.42,"#ffffff");c.globalAlpha=1}},
  fall(c,w,h){fallLand(c,w,h);return leaves(w,h)},
  thanks(c,w,h){fallLand(c,w,h);const s=Math.min(w,h),x=w*.85,y=h*.95,z=s*.17;pumpkin(c,w*.1,h*.965,s*.075);pumpkin(c,w*.19,h*.975,s*.052);pumpkin(c,w*.03,h*.98,s*.05);
   const bird=(c,t)=>{const sway=sin(t*1.2)*.03;for(const[n,r,q,k]of[[11,1.25,.2,["#8a2f14","#c4641c","#e0a030"]],[9,.95,.17,["#6a2a14","#e8b85a","#a8481a"]]])for(let i=0;i<n;i++){const a=-Math.PI+(i+.5)/n*Math.PI+sway*(i-n/2)*.35;at(c,x,y-z*.42,a+Math.PI/2,z,()=>{oval(c,0,-r*.62,q,r*.5,k[i%3]);oval(c,0,-r*.98,q*.55,r*.13,"#fbe3b0aa")})}oval(c,x,y-z*.42,z*.42,z*.48,"#5a3018");oval(c,x,y-z*.34,z*.28,z*.34,"#7a4424");const nod=sin(t*1.6)*z*.03;oval(c,x,y-z*.92+nod,z*.13,z*.26,"#7a4424");disc(c,x,y-z*1.12+nod,z*.17,"#8a5030");for(const k of[-1,1]){disc(c,x+k*z*.07,y-z*1.15+nod,z*.045,"#fff");disc(c,x+k*z*.07,y-z*1.15+nod,z*.022,"#1a0d08")}shape(c,"#f2b13a",[x-z*.06,y-z*1.08+nod],[x+z*.06,y-z*1.08+nod],[x,y-z*.96+nod]);oval(c,x+z*.05,y-z*.95+nod,z*.035,z*.1,"#d03a2c");c.strokeStyle="#e09a30";c.lineWidth=z*.045;for(const k of[-1,1]){c.beginPath();c.moveTo(x+k*z*.15,y);c.lineTo(x+k*z*.15,y+z*.13);c.lineTo(x+k*z*.27,y+z*.15);c.stroke()}};
   return both(leaves(w,h,Math.round(w*h/20000)),bird)},
  halloween(c,w,h){const s=Math.min(w,h),mx=w*.76,my=h*.24;sky(c,w,h,"#0a0416","#2c1040","#7a3414");stars(c,w,h,50,.4);glow(c,mx,my,s*.55,"#ffb35a44");moon(c,mx,my,s*.15,"#f7d796");ridge(c,w,h,.84,.08,"#1c0a26",.3);
   const twig=(x,y,a,l,k)=>{const x2=x+cos(a)*l,y2=y+sin(a)*l;c.strokeStyle="#0b0510";c.lineCap="round";c.lineWidth=k;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo((x+x2)/2+l*.12,(y+y2)/2,x2,y2);c.stroke();if(k>1.3)for(const q of[-.6,.1,.65])twig(x2,y2,a+q*(.8+R()*.4),l*(.58+R()*.12),k*.56)};twig(w*.06,h,-1.42,s*.27,s*.04);
   const hx=w*.84,hy=h*.93,z=s*.2;c.fillStyle="#0b0510";c.fillRect(hx,hy-z*.8,z*.62,z*.85);c.fillRect(hx+z*.5,hy-z*1.15,z*.3,z*1.2);shape(c,"#0b0510",[hx-z*.08,hy-z*.78],[hx+z*.28,hy-z*1.18],[hx+z*.64,hy-z*.78]);shape(c,"#0b0510",[hx+z*.44,hy-z*1.13],[hx+z*.65,hy-z*1.65],[hx+z*.86,hy-z*1.13]);ridge(c,w,h,.945,.04,"#0b0510",1.8);
   const windows=[[.1,-.6],[.36,-.6],[.6,-.95],[.36,-.28]],lamps=[[w*.17,h*.975,s*.085],[w*.28,h*.985,s*.055],[w*.72,h*.985,s*.06]];for(const[x,y,q]of lamps)pumpkin(c,x,y,q,true);const bats=many(9);
   return(c,t)=>{windows.forEach(([a,b],i)=>{c.fillStyle=`rgba(255,180,70,${.55+.3*sin(t*(2+i)+i)})`;c.fillRect(hx+a*z,hy+b*z,z*.12,z*.17)});lamps.forEach(([x,y,q],i)=>{const f=.72+.16*sin(t*7+i*2)+.12*sin(t*11.3+i);c.globalAlpha=f;glow(c,x,y-q*.6,q*1.9,"#ff9a2e4d");carve(c,x,y,q,"#ffcf4a");c.globalAlpha=1});bats.forEach((p,i)=>{const v=22+p[2]*30,x=(p[0]*w*1.3+t*v)%(w*1.3)-w*.15,y=h*(.08+p[1]*.55)+sin(t*(.8+p[3])+i*2)*h*.06,q=s*(.016+p[3]*.018),f=sin(t*(7+p[2]*3)+i);at(c,i%2?x:w-x,y,.15*sin(t+i),q,()=>{c.fillStyle="#120818";oval(c,0,0,.32,.5,"#120818");for(const m of[-1,1]){shape(c,"#120818",[m*.08,-.4],[m*.3,-.8],[m*.3,-.2]);c.beginPath();c.moveTo(m*.2,-.2);c.quadraticCurveTo(m*1.1,-.9*f-.4,m*2.1,-.5*f);c.quadraticCurveTo(m*1.6,.1-.3*f,m*1.35,.45-.35*f);c.quadraticCurveTo(m*1,.05,m*.75,.45);c.quadraticCurveTo(m*.4,.15,m*.2,.4);c.fill()}})})}},
  // The flag waves in thin upright strips, each a little higher or lower and lighter or darker than the one before.
  flag(c,w,h){const s=Math.min(w,h),wide=Math.max(w*1.06,h*1.75),tall=wide/1.9,f=document.createElement("canvas"),q=f.getContext("2d"),W=f.width=760,H=f.height=400;for(let i=0;i<13;i++){q.fillStyle=i%2?"#c9c4c4":"#a01c30";q.fillRect(0,i*H/13,W,H/13+1)}q.fillStyle="#1c2a5c";q.fillRect(0,0,W*.4,H*7/13);for(let r=0;r<9;r++)for(let i=0;i<(r%2?5:6);i++)star(q,W*.4*((i*2+(r%2?2:1))/12),H*7/13*((r+1)/10),H*.0308,"#e8e8ee");
   c.fillStyle="#04060e";c.fillRect(0,0,w,h);const dx=Math.max(6,Math.ceil(wide/130)),n=Math.ceil(wide/dx),x0=Math.floor((w-n*dx)/2),y0=(h-tall)/2;return(c,t)=>{for(let i=0;i<n;i++){const u=i/n,a=u*8.5-t*1.7,amp=s*.035*(.35+u),x=x0+i*dx;c.drawImage(f,u*W,0,W/n,H,x,y0+sin(a)*amp,dx,tall);c.fillStyle=`rgba(0,0,0,${.5+cos(a)*.17})`;c.fillRect(x,0,dx,h)}}}
 }})();
let resting=false;const stage={look:"",timer:0,draw:null};
function rest_(){if(!resting||!S)return;if(kiosk&&!byHand&&!S.settings.standby)return wake();const two=n=>String(n).padStart(2,"0"),n=new Date,now=offline?two(n.getHours())+":"+two(n.getMinutes()):S.time;const w=S.weather?.reading,d=w?.days?.[0],bad=troubles(),most=bad.length>3?2:3,set=(id,h)=>{if($(id).innerHTML!==h)$(id).innerHTML=h};set("rest-date",esc(S.date));set("rest-day",holidaysOn(today()).map(esc).join(", "));set("rest-time",clock(now).replace(/ [AP]M$/,""));$("rest").classList.toggle("busy",!!bad.length);set("rest-sky",w?wx(w.sky)+deg(w.temp)+(d?`<span>High ${deg(d.high)}, low ${deg(d.low)}</span>`:""):"");set("rest-bad",bad.slice(0,most).map(t=>`<span class="n${t.n}">${esc(t.words)}</span>`).join("")+(bad.length>most?`<span>And ${bad.length-most} more</span>`:""));scenery()}
function scenery(){const mode=S.settings.scene||"plain",name=resting&&mode!="plain"?st.scene||sceneOf(today()):"",still=mode!="moving"||document.hidden||matchMedia("(prefers-reduced-motion:reduce)").matches,look=[name,innerWidth,innerHeight,still].join();if(look==stage.look)return;stage.look=look;clearInterval(stage.timer);const back=$("rest-back"),move=$("rest-move");$("rest").classList.toggle("scenic",!!name);back.hidden=move.hidden=!name;if(!name)return;const w=innerWidth,h=innerHeight,dots=Math.min(devicePixelRatio||1,2,1920/w),open=e=>{e.width=Math.round(w*dots);e.height=Math.round(h*dots);const c=e.getContext("2d");c.scale(dots,dots);c.dots=dots;return c},c=open(move),f=SCENES[name](open(back),w,h);stage.draw=()=>{c.clearRect(0,0,w,h);f(c,performance.now()/1000+20)};stage.draw();if(!still)stage.timer=setInterval(stage.draw,66)}
// Dims after a while without a touch. The touch that wakes the screen presses nothing else.
let touched=Date.now(),slept=0,byHand=false;for(const e of["pointerdown","pointermove","keydown"])addEventListener(e,()=>{touched=Date.now()},{capture:true,passive:true});
const wake=()=>{touched=Date.now();slept=0;if(resting){resting=false;$("rest").hidden=true;scenery();draw()}if(S?.screen?.asleep)call("sleep",{on:false})},startRest=()=>{resting=true;$("rest").hidden=false;stage.look="";paint();rest_()};for(const i of["asleep","rest"])$(i).onclick=()=>setTimeout(wake,60);
addEventListener("keydown",e=>{if(!resting&&!(kiosk&&S?.screen?.asleep))return;e.preventDefault();e.stopImmediatePropagation();wake()},true);
// Live video ends by itself after a few minutes, and the clock waits for that.
const filmsOn=()=>!!st.live?.on||Object.values(st.films).some(v=>v.on);
function idle(){if(!kiosk||!S?.settings)return false;const quiet=Date.now()-touched,{standby,idle:after}=S.settings;if(standby&&!resting&&quiet>=standby*60000&&!filmsOn()){byHand=false;startRest()}
 if(!after||!S.screen||S.screen.asleep||quiet<after*60000||Date.now()-slept<60000)return false;slept=Date.now();call("sleep",{on:true});return true}
// Brightness: the Pi's own backlight where it has one, and a shade over the page where it doesn't.
let sliding=0,wanted=null,sending=false;function dimmer(){const d=S?.screen;if(!kiosk||!d)return;const at=sliding||d.level;$("shade").style.opacity=d.light?0:(100-(d.asleep?10:at))/100*.85;$("asleep").hidden=!d.asleep}
async function dim(done){wanted={level:sliding,done};dimmer();if(sending)return;sending=true;while(wanted){const next=wanted;wanted=null;if(!await call("brightness",next))break}sending=false;if(done)sliding=0;dimmer()}
Object.assign(ACT,{post(x){const i=x.indexOf("|");call(x.slice(0,i),JSON.parse(x.slice(i+1)))},sure2(k){const i=k.indexOf("|");if(st.sure==k){st.sure="";draw();call(k.slice(0,i),JSON.parse(k.slice(i+1)));return}st.sure=k;draw();setTimeout(()=>{if(st.sure==k){st.sure="";draw()}},5000)},turn(n){st.at=(st.at||0)+ +n;draw()},now(){st.then=null;draw()},rest(){byHand=true;startRest()},
 own(k){st[k]=!st[k];keep(k,st[k]?"on":"off");skyFor="";draw()},month(n){const b=st.month?new Date(st.month):today(),d=midday(b.getFullYear(),b.getMonth()+ +n,1),t=today();st.day=null;st.month=n=="0"||d.getFullYear()==t.getFullYear()&&d.getMonth()==t.getMonth()?null:+d;draw()},day(k){st.day=st.day==k?null:+k;draw()},
 rename(k){const t=TAB[k];openBoard({title:"New name, up to 20 letters. Leave it empty for "+WORDS[k]+".",text:S.names?.[t]||"",max:20,yes:"Save",done:name=>call("name-tab",{tab:t,name})})},edit(id){openSheet(S.pis.find(p=>p.id==id))},zip(){showPad({size:5,say:"ZIP code for weather from Open-Meteo",code:S.weather.zip,off:!!S.weather.zip,yes:"Save",done:v=>call("zip",{zip:v})})},
 join(ssid){const ask=(n,hidden)=>secret(true,{title:"Password for "+n+". Your other Pis only show up here while they are on the same network.",yes:"Connect",ok:v=>v.length>7,done:v=>call("wifi-join",{ssid:n,password:v,...(hidden?{hidden}:{})})});ssid?ask(ssid):openBoard({title:"Name of the hidden network, exactly as it is spelled",yes:"Next",ok:v=>v.trim(),done:v=>{setTimeout(()=>ask(v,true));return true}})},
 code(x){const[who,where]=x.split(":");showPad({size:6,say:"The six digits from "+(who=="arlo"?"Arlo's "+where:S.thermostat.code=="text"?"the text message":"your app"),yes:"Continue",done:v=>call(who+"-code",{code:v})})},signin(k){if(window.PREVIEW)return toast("In the preview, no passwords are asked for.");const[who,name,path]=SIGN[k];openBoard({title:"Email for your "+who,yes:"Next",ok:v=>/^[^\s@]+@[^\s@]+$/.test(v),done:email=>{setTimeout(()=>openBoard({title:name+" password for "+email,secret:true,yes:k=="icloud"?"Add":"Sign In",ok:v=>v.length>0,async done(password){if(k!="icloud")return call(path,{email,password});if(!/^[a-z]{16}$/i.test(password.replace(/[\s-]/g,""))){toast("That is not an app-specific password, which has 16 letters. Your usual Apple password doesn't work here. Make one at account.apple.com.");return false}const good=await call(path,{email,password,understood:true});if(good){st.trail=["settings","calendar"];open("mine")}return good}}));return true}})},oldlook(){if(window.PREVIEW)return toast("On your Pi, this opens Command Center as it was.");try{localStorage.look="previous"}catch{}location.href="/previous"}});
document.addEventListener("input",e=>{if(e.target.id=="level"){sliding=+e.target.value;dim(false)}});document.addEventListener("change",e=>{if(e.target.id=="level"){sliding=+e.target.value;dim(true)}});

try{const at=JSON.parse(sessionStorage.at||"null");sessionStorage.removeItem("at");if(at){st.page=at[0];st.trail=at[1]}}catch{}
draw();past_();setInterval(past_,300000);(async()=>{while(true){if(!document.hidden&&!idle())await call("state");await new Promise(f=>setTimeout(f,2000))}})();
</script></body></html>
""" + f"<!-- {VERSION} -->"  # so that the previous look reloads after an update too
PREVIOUS = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#a80f38"><title>Command center</title><style>
:root,[data-theme]{color-scheme:dark;--on:var(--ink);--ok:#6fdc97;--warm:#ffd166;--hotter:#ff9d4d;--bad:#ff7b7b;--fill:#ffffff17;--line:#ffffff1c;--edge:#ffffff12;--thumb:#ffffff33;--round:18px}
:root,[data-theme=red]{--bg:#14060a;--tile:#2b131b;--ink:#fff3f5;--soft:#dcaeb9;--off:#5c2c3a;--good:#6fdc9d;--head:#7d0f2d;--tab:#4d0b1e;--act:#d1254e;--link:#ff8fa6;--p1:#a3153c;--p2:#5b1450;--p3:#7a2412}
[data-theme=blue]{--bg:#050c18;--tile:#11213a;--ink:#f0f6ff;--soft:#a6bcda;--off:#2a4468;--head:#123f85;--tab:#0b2a5c;--act:#2067d8;--link:#7db4ff;--p1:#1a55b8;--p2:#2b2f93;--p3:#0b6a8c}
[data-theme=green]{--bg:#05100a;--tile:#11271b;--ink:#effaf3;--soft:#a3c8b2;--off:#2a4f3b;--head:#0d5633;--tab:#083a23;--act:#167a49;--link:#74dba2;--p1:#12693f;--p2:#0e5a5e;--p3:#4a6a14}
[data-theme=purple]{--bg:#0d0718;--tile:#22163a;--ink:#f7f2ff;--soft:#c0aedd;--off:#463168;--head:#4a2389;--tab:#321662;--act:#7a45d8;--link:#bf9bff;--p1:#5a2bb0;--p2:#92227f;--p3:#233a9c}
[data-theme=orange]{--bg:#130a03;--tile:#2d1b0d;--ink:#fff6ee;--soft:#dab99c;--off:#5a3a20;--head:#7d3506;--tab:#552403;--act:#b5500c;--link:#ffb070;--p1:#a34a0a;--p2:#8a2130;--p3:#7a6208}
[data-theme=gray]{--bg:#0c0d0f;--tile:#1f2226;--ink:#f4f6f8;--soft:#afb6be;--off:#434a52;--head:#30363d;--tab:#1f2429;--act:#566473;--link:#b9c9da;--p1:#46525f;--p2:#2c3440;--p3:#3d4247}
[data-theme=midnight]{--p1:transparent;--p2:transparent;--p3:transparent;--bg:#000;--tile:#1c1c1e;--ink:#fff;--soft:#a5a5ad;--off:#3a3a3e;--good:#30d158;--head:#0b2a55;--tab:#161618;--act:#0a6fe0}
[data-theme=daylight]{--p1:transparent;--p2:transparent;--p3:transparent;color-scheme:light;--bg:#f2f2f7;--tile:#fff;--ink:#16161a;--soft:#5f5f68;--off:#e3e3ea;--good:#2fb552;--head:#cfe0fb;--tab:#e6e6ec;--act:#0a66d6;--on:#fff;--ok:#1b7437;--warm:#855600;--hotter:#ad4300;--bad:#c2162b;--fill:#0000000f;--line:#0000001a;--edge:#ffffff00;--thumb:#fff}
[data-theme=matrix]{--bg:#000500;--tile:#04160a;--ink:#dcffe6;--soft:#8cc79d;--off:#13482a;--head:#02200d;--tab:#01140a;--act:#0c7a37;--link:#5df08e;--p1:#04351a;--p2:#022a12;--p3:#064a22}
[data-theme=space]{--bg:#04061a;--tile:#131838;--ink:#f2f4ff;--soft:#b0b8e0;--off:#343c74;--head:#1a1650;--tab:#110e38;--act:#5b4be0;--link:#a9a0ff;--p1:#2a1c78;--p2:#6a1f6e;--p3:#0c3f73}
[data-theme=aurora]{--bg:#030b14;--tile:#0e222b;--ink:#effcf7;--soft:#a6cbc4;--off:#27505a;--head:#123b4a;--tab:#0b2733;--act:#6c42cc;--link:#7ee8c4;--p1:#0b4a4f;--p2:#33246e;--p3:#083a35}
[data-theme=ocean]{--bg:#02131c;--tile:#0a2936;--ink:#ecfbff;--soft:#9fcad8;--off:#1b5064;--head:#075a70;--tab:#043d4d;--act:#0a7489;--bar:#0a4a60;--link:#6fd9ee;--p1:#0b6a84;--p2:#0a4a7a;--p3:#04303c}
[data-theme=campfire]{--bg:#0f0703;--tile:#29170d;--ink:#fff4e8;--soft:#d8b496;--off:#573824;--head:#7a2a08;--tab:#521a03;--act:#b3420b;--link:#ffb27a;--p1:#3d1b3a;--p2:#4a1a22;--p3:#b0440c}

[data-theme=matrix] :is(.tile,.btn:not(#home,#up,.seg .btn,[role=switch])){box-shadow:inset 0 0 0 1px #1d6b38}[data-theme=matrix] :is(body,button,input){font-family:ui-monospace,"DejaVu Sans Mono",monospace;letter-spacing:-.03em}[data-theme=matrix] #tabs button{letter-spacing:-.08em}@media(min-width:701px){[data-theme=matrix].fit #tabs.four button{font-size:min(16px,calc((100vw - 120px)/var(--w,42)/1.1))}[data-theme=matrix].fit #tabs.five button{font-size:min(16px,calc((100vw - 90px)/var(--w,49)/1.1))}}
#sky{position:fixed;inset:0;z-index:-1;pointer-events:none}
*{box-sizing:border-box;min-width:0}html,body{height:100%}body{margin:0;background:var(--bg);color:var(--ink);font:17px/1.35 -apple-system,system-ui,"Inter",sans-serif;letter-spacing:-.011em;-webkit-font-smoothing:antialiased;-webkit-tap-highlight-color:transparent;-webkit-user-select:none;user-select:none;touch-action:manipulation}
header{background:var(--bar,var(--bg));padding:12px 18px 10px;display:flex;align-items:center;gap:18px;position:sticky;top:0;z-index:1}#time{font-size:38px;font-weight:700;letter-spacing:-.03em;line-height:1;font-variant-numeric:tabular-nums}#date{flex:1;color:var(--soft)}#host{font-size:12px;line-height:1;opacity:.72;max-width:150px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;padding-bottom:2px}#host:empty{display:none}
main{padding:4px 14px 30px}.pi,#everyone{display:flex;flex-wrap:wrap;align-items:baseline;gap:4px 16px;margin:16px 4px 10px}h2{font-size:24px;font-weight:700;letter-spacing:-.022em;margin:0}.stat{color:var(--soft);font-size:16px}.hot{color:var(--warm);font-weight:700}.lv{font-weight:700;color:var(--ok)}.lv1{color:var(--warm)}.lv2{color:var(--hotter)}.lv3{color:var(--bad)}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,180px),1fr));gap:12px}
.tile{background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);padding:14px 16px;min-height:112px;display:flex;flex-direction:column;justify-content:space-between;gap:8px;overflow-wrap:anywhere;font-size:18px;text-align:left}
.big{font-size:36px;font-weight:700;letter-spacing:-.03em;line-height:1.05}button.tile{border:0;color:var(--ink);font:inherit;cursor:pointer}button.tile[aria-pressed=true]{background:var(--act);color:var(--on)}
.steps .big{font-size:22px;white-space:nowrap}.opt.memo{margin:4px 4px 12px;flex-wrap:nowrap}.opt.memo>div{flex:none}.steps.heat .big{font-size:32px}@media(max-width:600px){.fit .steps.heat .big{font-size:22px}}.steps{display:grid;grid-template-columns:48px 1fr 48px;align-items:center;text-align:center;gap:6px}.btn{font:inherit;font-weight:600;min-height:46px;border:0;border-radius:13px;background:var(--off);color:var(--ink);cursor:pointer;padding:8px 14px}
.on .btn{background:var(--act);color:var(--on)}.acts{display:flex;flex-wrap:wrap;gap:10px;flex-basis:100%}#tabs{display:flex;gap:4px;flex-basis:100%;padding:3px;border-radius:15px;background:var(--fill);overflow-x:auto;scrollbar-width:none}#tabs::-webkit-scrollbar{display:none}#tabs button{flex:1 0 auto;font:inherit;font-weight:600;min-height:44px;padding:8px 16px;border:0;border-radius:12px;background:none;color:var(--ink);cursor:pointer}#tabs button[aria-selected=true]{background:var(--thumb);box-shadow:0 1px 4px #0003}header{flex-wrap:wrap}@media(min-width:600px){.three{grid-template-columns:repeat(3,1fr)}}html.fit,.fit body{height:100%;overflow:clip}.fit body{display:flex;flex-direction:column}.fit header{background:none;padding:7px 14px 0;gap:4px 14px;flex:none}.fit #time{font-size:min(30px,7.5vh)}.fit header .btn{min-height:var(--tap);padding:4px 14px}.fit #tabs{gap:2px;padding:2px;overflow:hidden}.fit #tabs button{flex:1 1 auto;white-space:nowrap;font-size:min(17px,calc((100vw - 96px)/var(--w,32)));padding:4px min(14px,1.6vw);min-height:var(--tap)}html.fit{--tap:clamp(38px,9.2vh,44px)}
.fit main{flex:1;min-height:0;padding:0 12px 8px;overflow:clip}.fit .view{zoom:var(--z,1)}.fit .view .btn{min-width:calc(var(--tap)/var(--z,1));min-height:calc(var(--tap)/var(--z,1))}.fit .view .opt .btn{min-width:calc((var(--tap) + 4px)/var(--z,1))}.fit .grid:not(.three,.opts,.days){grid-template-columns:repeat(auto-fill,minmax(min(100%,calc(92px + 88px/var(--z,1))),1fr))}.fit .steps{grid-template-columns:calc(var(--tap)/var(--z,1)) 1fr calc(var(--tap)/var(--z,1))}.fit .pi,.fit #everyone{margin:10px 4px 8px}.fit .away{display:none!important}
.grid.opts{grid-template-columns:repeat(auto-fit,minmax(min(100%,340px),1fr));gap:6px 28px;margin:12px 4px}.opt{display:flex;justify-content:space-between;align-items:center;gap:14px;font-size:18px}.opt>div{display:flex;gap:6px;flex:none}.fit .grid.opts{grid-template-columns:1fr 1fr}@media(max-width:600px) and (orientation:portrait){.fit .grid.opts{grid-template-columns:1fr}}.opt.wide{grid-column:1/-1;flex-wrap:wrap}.opt.wide>div{flex-wrap:wrap;flex:0 1 auto}.opt .btn{min-width:56px;padding:8px 12px}.opt .btn[aria-pressed=true]{background:var(--act);color:var(--on)}
#dim #level{flex:0 1 210px;width:100%;min-width:0;min-height:0;height:calc(var(--tap,44px)/var(--z,1));padding:0;border:0;margin:0;background:none;appearance:none;touch-action:none;cursor:pointer}#level::-webkit-slider-runnable-track{height:8px;border-radius:4px;background:var(--off)}#level::-webkit-slider-thumb{appearance:none;width:30px;height:30px;margin-top:-11px;border-radius:50%;background:#fff;box-shadow:0 2px 6px #0005}#shade{position:fixed;inset:0;z-index:9;background:#000;opacity:0;pointer-events:none}#weather{text-transform:capitalize;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex:0 1 auto}.days{grid-template-columns:repeat(5,1fr);margin-top:12px}.days .big{font-size:26px}.days .tile{min-height:104px;padding:12px}.sky::first-letter{text-transform:uppercase}.fit #weather{max-width:calc(100vw - 550px)}@media(max-width:760px){.fit.wx #date{display:none}.fit #weather{max-width:calc(100vw - 310px);margin-left:auto}}@media(max-width:600px){html:not(.fit) .days{grid-template-columns:1fr 1fr}}
#pad{position:fixed;inset:0;z-index:8;background:#000b;display:grid;place-items:center}#pad>div{background:var(--tile);border-radius:var(--round);padding:min(16px,3vh);width:min(340px,94vw);display:grid;gap:min(10px,2vh)}#pad p{margin:0;font-size:min(16px,5vh)}#pad-code{font-size:min(34px,8vh);font-weight:800;letter-spacing:.2em;text-align:center;line-height:1}#keys-0-9{display:grid;grid-template-columns:repeat(3,1fr);gap:6px}#pad .btn{min-height:clamp(38px,11.8vh,54px);font-size:20px;padding:0}#pad .acts{flex-wrap:nowrap}#pad .acts .btn{flex:1}#pad-yes{background:var(--act);color:var(--on)}#pad .btn:disabled{opacity:.4}
.over{position:fixed;inset:0;z-index:8;background:#000b;display:grid;place-items:center}.go{background:var(--act);color:var(--on)}
@media(max-width:600px){html:not(.fit,.widgets).wx #date{display:none}html:not(.fit,.widgets).wx #weather{margin-left:auto}}
#crumb{display:flex;align-items:center;gap:14px;margin:14px 4px 8px}.fit #crumb{margin:8px 2px 4px;min-height:var(--tap)}#crumb h2{font-size:24px}#crumb.top{margin-left:6px}.widgets #crumb.top{display:none}#up{background:none;color:var(--link,var(--ink));padding-left:4px!important;flex:none;min-height:var(--tap,44px);padding:4px 14px}
.menu{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,300px),1fr));gap:8px 12px;margin:8px 4px}.fit .menu{grid-template-columns:1fr 1fr;gap:7px 10px;margin:4px 0}@media(min-width:700px){.fit .menu{grid-template-columns:repeat(3,1fr)}}.item{display:flex;align-items:center;gap:10px;text-align:left;background:var(--tile)}.item b{flex:none;max-width:70%}.item .stat{flex:1;text-align:right;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;font-weight:400}.item i{font-style:normal;opacity:.4;font-size:22px;line-height:1}
.themes{grid-template-columns:repeat(auto-fill,minmax(min(100%,170px),1fr));gap:8px;margin:8px 4px}.fit .themes{grid-template-columns:repeat(auto-fill,minmax(min(100%,170px),1fr))!important}.themes .btn{display:flex;align-items:center;gap:10px;text-align:left;background:var(--tile);padding:8px 12px}.themes .btn[aria-pressed=true]{background:var(--act);color:var(--on)}.dot{width:46px;height:34px;border-radius:9px;flex:none;position:relative;overflow:hidden;background:radial-gradient(circle at 10% 0,var(--p1),transparent 75%),radial-gradient(circle at 100% 10%,var(--p2,transparent),transparent 70%),var(--bg);box-shadow:0 0 0 1.5px #ffffff59,0 0 0 2.5px #0003}.dot::before,.dot::after{content:"";position:absolute;bottom:5px;height:15px;border-radius:4px}.dot::before{left:5px;width:21px;background:var(--tile);box-shadow:inset 0 0 0 1px #8885}.dot::after{right:5px;width:11px;background:var(--act)}
#list .row{background:var(--tile);border-radius:var(--round);padding:10px 14px;max-width:none;margin:10px 0}#list b{font-size:21px;margin-right:10px}
#sheet form{background:var(--tile);border-radius:var(--round);padding:min(18px,3vh) 18px;margin:0;width:min(640px,96vw);max-height:100%;overflow:auto;gap:min(12px,2vh) 14px;grid-template-columns:1fr 1fr}#sheet h2,#sheet p,#sheet .acts{grid-column:1/-1;margin:0}#sheet p:empty{display:none}#sheet input{min-height:clamp(38px,10vh,48px);padding:4px 12px}#sheet .acts{flex-wrap:nowrap}#sheet .acts .btn{flex:1 1 auto;white-space:nowrap;font-size:min(18px,3.4vw,5.4vh);min-height:clamp(38px,10vh,48px);padding:4px 8px}@media(max-width:460px){#sheet form{grid-template-columns:1fr}}
#board{background:var(--bg);place-items:end center}#board>div{width:100%;height:100%;padding:min(12px,1.6vh) 8px;display:flex;flex-direction:column;gap:min(8px,1.4vh)}#board-title{margin:0 4px;font-size:min(17px,4.6vh);line-height:1.2}#board-top{display:flex;gap:8px}#board-top .btn{min-height:clamp(38px,11vh,52px);padding:4px 12px}#board-text{flex:1;background:var(--tile);border-radius:10px;padding:0 12px;display:flex;align-items:center;justify-content:flex-end;overflow:hidden;white-space:pre;font-size:22px;font-weight:700}#board-text::after{content:"";width:2px;height:1.2em;background:var(--ink);margin-left:2px;flex:none}
#board-keys{flex:1;display:grid;grid-auto-rows:minmax(0,1fr);gap:min(6px,1.2vh);max-height:420px}#board-keys>div{display:flex;gap:min(6px,.8vw);justify-content:center}#board-keys .btn{flex:1 1 0;max-width:10%;min-height:0;padding:0;font-size:22px}#board-keys .wide{max-width:none;flex-grow:1.6;font-size:17px}#board-keys .space{max-width:none;flex-grow:5}
#asleep{position:fixed;inset:0;z-index:10}
.plain{all:unset;cursor:pointer;position:relative}.plain:disabled{cursor:default}.plain::before{content:"";position:absolute;left:-8px;right:-8px;top:50%;height:44px;margin-top:-22px}.plain:focus-visible{outline:3px solid var(--ink);outline-offset:3px;border-radius:6px}.plain:active:not(:disabled){opacity:.6}
#calendar{display:grid;grid-template-columns:minmax(0,1.7fr) minmax(0,1fr);gap:12px;margin-top:14px}#calendar .tile{min-height:0;justify-content:flex-start}.cal-top{display:flex;align-items:center;gap:8px}.cal-top h2{flex:1;font-size:clamp(18px,2.6vw,26px);white-space:nowrap}.cal-top .btn{min-width:46px;padding:4px 14px}.cal-names,.cal-days{display:grid;grid-template-columns:repeat(7,1fr);text-align:center}.cal-names{font-size:14px;font-weight:600;color:var(--soft)}.cal-days{flex:1;grid-auto-rows:minmax(44px,1fr)}
.cal-days>span{display:grid;place-items:center;position:relative}.cal-days b{display:grid;place-items:center;width:min(38px,100%);aspect-ratio:1;border-radius:50%;font-weight:500;font-variant-numeric:tabular-nums}.cal-days .feast b{background:var(--fill);color:var(--link,var(--ink));font-weight:700;box-shadow:inset 0 0 0 1.5px var(--link,var(--ink))}.cal-days .today b{background:var(--act);color:var(--on);font-weight:700}
.feasts{gap:10px!important;font-size:17px}.feasts>div{display:flex;gap:12px;align-items:baseline}.feasts .when{flex:none;width:3.6em;color:var(--link,var(--ink));font-weight:700}.feasts .stat{display:block;font-size:14px}.feasts .is-now{font-weight:700}.feasts p{margin:auto 0 0;font-size:15px}
.fit #calendar{margin-top:8px;grid-template-rows:minmax(0,1fr)}.fit #calendar .tile{padding:10px 12px;gap:6px}.fit .cal-top .btn{min-height:var(--tap);min-width:var(--tap)}.fit .cal-days{grid-auto-rows:minmax(0,1fr)}.fit .cal-days b{width:auto;height:min(100%,44px)}.fit .feasts{font-size:clamp(14px,2vw,20px)}
.feasts{height:0;min-height:100%!important}.feasts .list{flex:1;min-height:0;overflow-y:auto;display:flex;flex-direction:column;align-items:stretch;gap:inherit}.feasts .list>div{display:flex;gap:12px;align-items:baseline}@media(orientation:portrait){.feasts{height:auto;min-height:0!important}.fit .feasts{max-height:42vh}}.feasts .btn{flex:none;font-size:16px}.feasts p.stat{margin-top:0}.feasts .hue,.own .hue{flex:none;display:inline-block;width:10px;height:10px;border-radius:50%;background:var(--c);margin-right:7px}.cal-days .plain{display:grid;place-items:center;position:relative;min-width:0;min-height:0}.cal-days .plain::before{inset:0;height:auto;margin:0}.cal-days .picked b{outline:2px solid var(--ink);outline-offset:2px}.cal-days i{position:absolute;bottom:1px;display:flex;gap:3px}.cal-days i u{width:6px;height:6px;border-radius:50%;background:var(--c)}
#calendar .own{grid-column:1/-1;overflow-y:auto;gap:10px;font-size:17px;line-height:1.4}.own h2{font-size:clamp(18px,2.6vw,26px)}.own h3{margin:6px 0 0;font-size:17px}.own ul{margin:0;padding-left:22px;display:grid;gap:5px}.own p{margin:0;max-width:760px}.own .row{display:flex;align-items:center;gap:12px;flex-wrap:wrap}.own .row>:first-child{flex:1}.own .acts{margin:6px 0 0}
@media(max-height:400px){.fit .feasts .btn{font-size:14px;padding:4px 6px}.fit .feasts{gap:5px!important}.fit .feasts .stat:not(p){display:none}.fit .cal-days b{font-size:14px}.fit .cal-names{font-size:12px}}@media(orientation:portrait){#calendar,.fit #calendar{grid-template-columns:1fr;grid-template-rows:auto}.fit #calendar{grid-template-rows:minmax(0,1fr) auto}}
/* The clock while nobody uses the screen. It is always dark, whatever the theme, and nothing on it moves. */
#rest{position:fixed;inset:0;z-index:9;background:#000;color:#fff;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:min(2.6vh,3.4vw);padding:3vh 4vw;text-align:center;overflow:hidden;cursor:none;--soft:#b4b4bd;--warm:#ffd166;--bad:#ff7b7b}#rest[hidden]{display:none}
[data-theme]:not([data-theme=midnight],[data-theme=daylight]) #rest:not(.scenic){--face:var(--link)}
#rest canvas{position:absolute;inset:0;width:100%;height:100%}#rest canvas[hidden],#rest-day:empty,#rest-bad:empty{display:none}#rest>div{position:relative}#rest-day{font-size:clamp(16px,min(5vh,4.4vw),40px);font-weight:600;color:var(--warm);margin-top:-.4em}
/* Over a scene the words are white, with a soft dark edge, so they can be read on anything. */
#rest.scenic{--face:#fff;--soft:#eef0f8;--warm:#ffdc85;--bad:#ffb0b0;text-shadow:0 0 2px #000c,0 2px 10px #000b}#rest.scenic #rest-time{text-shadow:0 3px 22px #0008}#rest.scenic #rest-sky .sky-ic{filter:drop-shadow(0 1px 4px #000a)}#rest.scenic #rest-bad{background:#0009;border-radius:14px;padding:.35em .9em}
#rest-date{font-size:clamp(17px,min(5.4vh,5vw),44px);font-weight:600;color:var(--soft)}#rest-time{font-size:min(31vw,52vh);font-weight:700;line-height:.86;letter-spacing:-.045em;font-variant-numeric:tabular-nums;color:var(--face,#fff);white-space:nowrap}#rest.busy #rest-time{font-size:min(31vw,40vh)}
#rest-sky{display:flex;align-items:center;justify-content:center;gap:.5em;font-size:clamp(17px,min(6vh,4.6vw),46px);font-weight:600;max-width:100%}#rest-sky .sky-ic{position:static;flex:none;width:1.7em;height:1.7em}#rest-sky .sky-ic svg{width:100%;height:100%}#rest-sky .stat{font-size:.72em;font-weight:500}
#rest-bad{display:grid;gap:min(1.4vh,8px);font-size:clamp(16px,min(5vh,4.2vw),36px);font-weight:600;max-width:100%;color:var(--warm)}#rest-bad .n3{color:var(--bad)}#rest-bad span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}#rest-bad .stat{font-size:.8em;font-weight:500}
@media(max-width:600px){html:not(.fit) .row{flex-wrap:wrap}}.moves{flex:none;flex-wrap:nowrap;gap:8px}.move{min-width:48px;font-size:22px}.move:disabled{opacity:.3;cursor:default}
@media(max-width:600px){.fit :is(#opts,#area-page .opts){grid-template-columns:1fr}}.always{align-self:center;text-align:center}#area-page :is(.always,[role=switch]){width:78px}#area-page .opt.wide{flex-wrap:nowrap}#area-page .opt.wide>div{flex:none}@media(max-width:600px){html:not(.fit) #area-page .opt.wide{flex-wrap:wrap}.fit #area-page .btn{padding:4px 8px;min-width:calc((var(--tap) + 2px)/var(--z,1))}.fit #area-page :is(.always,[role=switch]){width:60px}}
.fit #tabs.four button{font-size:min(17px,calc((100vw - 120px)/var(--w,42)))}.fit #tabs.four.five{gap:5px}.fit #tabs.five button{font-size:min(17px,calc((100vw - 90px)/var(--w,49)));padding:4px min(10px,1vw)}@media(max-width:700px){.fit #tabs.four button{white-space:normal;font-size:12px;line-height:1.1}.fit #tabs.five button{min-width:min-content;padding:4px 3px;font-size:min(12px,2.5vw)}[data-theme=matrix].fit #tabs.five button{font-size:min(11px,2.3vw)}}
.fit #tabs.long.long button{white-space:normal;overflow-wrap:anywhere;min-width:38px;font-size:min(13px,2.5vw)!important;line-height:1.1;padding:3px 5px}
#pages{display:none}.fit #pages.on{display:flex;flex:none;justify-content:space-between;align-items:center;gap:12px;padding:0 14px 8px}#pages .btn:disabled{visibility:hidden}
.mid{font-size:28px}.net{justify-content:start;gap:6px}.both{display:flex;justify-content:space-between;gap:10px;font-size:22px;margin-bottom:4px}.small{min-height:44px;font-size:16px;align-self:center}.sure{background:#ffd166;color:#2a1600}.alert{background:#ffd166;color:#2a1600}input{font:inherit;min-height:48px;border-radius:10px;border:1px solid var(--soft);background:var(--bg);color:var(--ink);padding:8px 12px;width:100%;-webkit-user-select:text;user-select:text}
form{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,200px),1fr));gap:12px;align-items:end;max-width:900px;margin:12px 4px}label{display:grid;gap:4px;font-size:16px}
#msg{color:var(--warm);font-weight:700;margin:8px 4px}#msg:empty{display:none}.fit #msg{position:fixed;z-index:2;top:0;left:0;right:130px;min-height:54px;margin:0;padding:6px 14px;display:flex;align-items:center;background:var(--bg);font-size:clamp(14px,2.4vw,18px);line-height:1.2}.fit #msg:empty{display:none}[hidden]{display:none!important}:focus-visible{outline:3px solid var(--ink);outline-offset:2px}.row .btn{flex:none}.row{display:flex;justify-content:space-between;align-items:center;gap:12px;margin:8px 4px;max-width:900px}
/* The widget home page. Each widget sizes its text by its own box, so three or six of them fill any screen. */
#home{display:none}.widgets #tabs{display:none}#weather b{font-weight:700}#weather span{white-space:pre}.widgets header #weather{margin-left:auto}@media(max-width:900px){.widgets.inside #weather span{display:none}}@media(max-width:700px){.widgets #weather span{display:none}}@media(max-width:600px){.widgets #weather span,.widgets.inside header #weather{display:none}}.widgets.inside #home{display:block}.widgets.inside #date{font-size:min(24px,5.2vw);font-weight:700;letter-spacing:-.022em;color:var(--ink)}.fit.widgets header{padding-bottom:6px}.fit.widgets #date{display:block}@media(max-width:600px){.widgets #date{font-size:14px;line-height:1.2}.widgets.inside #date{font-size:18px}html.widgets:not(.fit) header{padding:10px 12px;gap:10px}html.widgets:not(.fit) #time{font-size:30px}.widgets header .btn{padding:4px 10px;font-size:16px}}
#cards{display:grid;grid-auto-flow:dense;grid-template-columns:repeat(2,1fr);grid-auto-rows:minmax(168px,1fr);gap:12px;margin-top:12px}#cards.odd>.first{grid-column:span 2}
@media(min-width:601px),(orientation:landscape){#cards{grid-template-columns:repeat(3,1fr)}#cards.n1{grid-template-columns:1fr}#cards:is(.n2,.n4){grid-template-columns:1fr 1fr}#cards.odd:is(.n1,.n3)>.first{grid-column:auto}}
@media(orientation:portrait){#cards,#cards:is(.n2,.n4){grid-template-columns:1fr 1fr}#cards.odd:is(.n1,.n3)>.first{grid-column:span 2}}
@media(orientation:portrait){#cards.n6:has(#card-cameras)>:is(.first,#card-cameras){grid-column:span 2}}
@media(orientation:landscape){.fit #cards.n7{grid-template-columns:repeat(4,1fr)}}
.fit #cards{gap:8px;margin-top:8px;grid-auto-rows:minmax(0,1fr)}
/* On a phone or tablet the widgets share the height that is left too, so the main page never scrolls. */
html:not(.fit) body{height:auto;min-height:100%}html:not(.fit):has(#view-home:not([hidden])) :is(body,main,#view-home:not([hidden])){display:flex;flex-direction:column}html:not(.fit):has(#view-home:not([hidden])) body{height:100dvh}html:not(.fit):has(#view-home:not([hidden])) :is(main,#view-home,#cards){flex:1 1 0;min-height:0}html:not(.fit):has(#view-home:not([hidden])) main{padding-bottom:16px}html:not(.fit) #cards{margin-top:4px;grid-auto-rows:minmax(72px,1fr)}
@media(orientation:landscape) and (max-height:500px){html.widgets:not(.fit):has(#view-home:not([hidden])) header{padding-top:6px;padding-bottom:4px}html.widgets:not(.fit):has(#view-home:not([hidden])) #time{font-size:28px}html.widgets:not(.fit):has(#view-home:not([hidden])) header .btn{min-height:44px;padding:4px 14px}html:not(.fit) #cards{gap:8px}html:not(.fit) #cards.n7{grid-template-columns:repeat(4,1fr)}}
button.card{container-type:size;min-height:0;padding:0;overflow:hidden;position:relative}button.card *{pointer-events:none}.card>span{position:absolute;inset:0;padding:min(14px,8cqh) min(16px,7cqw);display:flex;flex-direction:column;gap:min(6px,3cqh)}
.card span{white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.card .name{font-size:clamp(13px,min(10cqh,7cqw),20px);font-weight:600;color:var(--soft);flex:none}.card .main{font-size:clamp(20px,min(23.5cqh,15.5cqw),62px);font-weight:700;letter-spacing:-.035em;line-height:1.1;flex:none}.card .main.long{font-size:clamp(17px,min(18cqh,11cqw),46px)}
.card .lines{display:flex;flex-direction:column;justify-content:flex-end;gap:min(3px,1cqh);flex:1;min-height:0}.card .lines>span{font-size:clamp(13px,min(10.5cqh,7.2cqw),20px);line-height:1.25;flex:none}.card .pair{display:flex;justify-content:space-between;gap:10px}.card .pair>:first-child{flex:none;max-width:55%}
.card .bar{height:min(10px,6cqh);border-radius:5px;background:var(--off);flex:none}.card .bar>i{display:block;height:100%;border-radius:5px;background:var(--good)}.card .bar.lv1>i{background:var(--warm)}.card .bar.lv3>i{background:var(--bad)}
@container (max-height:125px){.card .lines>.less{display:none}}
.film{display:block;width:100%;height:100%;object-fit:cover;background:#0006}.cams{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(100%,320px),1fr));gap:8px;margin-top:8px;justify-content:center}.fit .cams{margin-top:8px}
.shot{position:relative;display:block;padding:0;border:0;border-radius:var(--round);overflow:hidden;aspect-ratio:16/9;background:var(--tile);color:#fff;font:inherit;text-align:left;cursor:pointer}.shot>.under{position:absolute;inset:auto 0 0;padding:26px 10px 8px;background:linear-gradient(transparent,#000c);display:flex;flex-wrap:wrap;gap:0 10px;align-items:baseline;line-height:1.25;font-size:clamp(13px,calc(var(--shot,320px)*.05),18px)}.shot b{font-size:1.1em}.shot .stat,#full .stat{color:#fffd;font-size:inherit}.shot .hot,#full .hot{font-size:inherit}
#full{position:fixed;inset:0;z-index:7;background:#000;color:#fff}#full-film{position:absolute;inset:0;cursor:pointer}video.film{position:absolute;inset:0;opacity:0}video.film.on{opacity:1}#full-film .film{position:absolute;inset:0;object-fit:contain;background:none}#full-film video.on{background:#000}.live{font-weight:700}.live::before{content:"";display:inline-block;width:.65em;height:.65em;border-radius:50%;background:#ff4d4d;margin-right:.45em}#full-bar{position:absolute;inset:auto 0 0;display:flex;align-items:center;gap:8px;padding:34px max(12px,env(safe-area-inset-right)) max(12px,env(safe-area-inset-bottom)) max(14px,env(safe-area-inset-left));background:linear-gradient(transparent,#000d);font-size:17px}#full-bar>span{flex:1;min-width:0;display:grid;line-height:1.3}#full-bar b{font-size:20px}#full-bar .btn{flex:none}#full-bar .btn:disabled{opacity:.5}
.card>.films{padding:0;display:grid;grid-template-columns:1fr;gap:2px}.card>.films.f2,.card>.films.f4{grid-template-columns:1fr 1fr}.card>.films.f3{grid-template-columns:1fr 1fr}.films.f3>:first-child{grid-row:span 2}.films .film{min-height:0}.card>.over-film{background:linear-gradient(#000a,transparent 38%,transparent 62%,#000b)}.over-film .name,.over-film .stat{color:#fff}
#grow{position:fixed;z-index:3;background:var(--tile);border-radius:22px;transform-origin:0 0;pointer-events:none;will-change:transform,opacity}
/* The polish: a page's title with Home on its left, icons, switches, groups, and gauges for each Pi. */
html,body{overscroll-behavior-x:none}button{-webkit-tap-highlight-color:transparent}.btn,button.tile,.shot,#tabs button{transition:transform .16s,background-color .16s}:is(.btn,button.tile,.shot):active:not(:disabled){transform:scale(.965)}@media(prefers-reduced-motion:reduce){*{transition:none!important}}
html:not(.fit) .themes .btn{padding:10px 12px}[data-theme=midnight]{--link:#4ba3ff}[data-theme=daylight]{--link:#0a62cf}#home,#up{color:var(--link,var(--ink))}
#home{order:-1;background:none;padding:4px 10px 4px 0!important;font-weight:600;white-space:nowrap}.widgets.inside header>div:first-child{order:1;text-align:right}.widgets.inside #settings{order:2}.widgets.inside #time{font-size:min(22px,5vh + 6px);font-weight:600}.widgets.inside #host{margin-left:auto}
#settings{display:flex;align-items:center;gap:8px}#settings svg{width:1.3em;height:1.3em;flex:none}#settings.done{background:var(--act);color:var(--on)}#settings.done svg{display:none}
@media(max-width:600px){#settings:not(.done){width:46px;padding:0!important;justify-content:center;border-radius:50%!important;position:relative}#settings:not(.done) span{position:absolute;opacity:0;width:1px;height:1px;overflow:hidden}html.widgets:not(.fit) header{gap:8px 10px}html.widgets.inside:not(.fit) #time{font-size:17px}html:not(.fit) .pi{margin-top:14px}
 html:not(.fit,.widgets) header{gap:12px 10px}html:not(.fit,.widgets) #time{font-size:32px}html:not(.fit,.widgets) #weather{max-width:calc(100vw - 260px);padding:8px 12px;font-size:15px}html:not(.fit,.widgets) #tabs{margin:0 -18px;padding:0 18px;width:100vw;flex-basis:100vw;background:none;border-radius:0;gap:8px}html:not(.fit) #tabs button{flex:none;border-radius:22px;background:var(--tile);white-space:nowrap}html:not(.fit) #tabs button[aria-selected=true]{background:var(--act);color:var(--on)}}
svg{fill:none;stroke:currentColor;stroke-width:2;stroke-linecap:round;stroke-linejoin:round}svg .f{fill:currentColor}
.ic{display:inline-grid;place-items:center;flex:none;--c:#8e8e93}.ic svg{width:100%;height:100%}
.ic-pis{--c:#ff4f74}.ic-power{--c:#34c759}.ic-network,.ic-wifi{--c:#2f8fff}.ic-starlink,.ic-main{--c:#7471ff}.ic-thermostat,.ic-screen{--c:#ff9500}.ic-weather{--c:#35aee8}.ic-theme{--c:#bf5af2}.ic-boot{--c:#ff5147}.ic-history{--c:#30b0c7}
.card .name .ic{width:1.25em;height:1.25em;margin-right:.4em;vertical-align:-.24em;color:var(--c)}.over-film .name .ic{color:#fff}
.item .ic{width:30px;height:30px;padding:5px;border-radius:8px;background:var(--c);color:#fff}.item b{font-weight:600}.fit .item{gap:8px;padding:6px 10px}.fit .item b{font-size:16px;letter-spacing:-.02em}.fit .item .stat{font-size:14px}.three:has(>:nth-child(2):last-child){grid-template-columns:1fr 1fr}.always.always{width:62px!important;font-size:14px;line-height:1.15}@media(orientation:landscape) and (min-width:601px){html:not(.fit) #cards.n7>#card-cameras{grid-column:span 2}}
.sky-ic{position:absolute;right:min(14px,6cqw);top:min(12px,7cqh);width:min(40cqh,26cqw,84px);height:min(40cqh,26cqw,84px)}.card .sky-ic svg,.days .sky-ic svg{width:100%;height:100%}.sun{fill:#ffc21a;stroke:#ffc21a}.puff{fill:#b9cbe0;stroke:#b9cbe0}.drops{stroke:#4aa8ff}.flakes{stroke:#8fd0ff}.zap{fill:#ffc21a;stroke:none}.moon{fill:#c9cdf2;stroke:none}[data-theme=daylight] .puff{fill:#93a7be;stroke:#93a7be}
.part{font-size:15px;font-weight:600;color:var(--soft);letter-spacing:0;margin:18px 6px 4px}.fit .part{margin:8px 4px 3px;font-size:14px}.fit .menu+.part{margin-top:10px}
[role=switch]{position:relative;background:none!important;color:transparent!important;font-size:0!important;width:62px!important;min-width:62px!important;padding:0!important}[role=switch]::before{content:"";position:absolute;left:5px;top:50%;width:52px;height:32px;margin-top:-16px;border-radius:16px;background:var(--off);transition:background-color .2s}[role=switch]::after{content:"";position:absolute;left:7px;top:50%;width:28px;height:28px;margin-top:-14px;border-radius:50%;background:#fff;box-shadow:0 2px 5px #0005;transition:transform .2s}[role=switch][aria-checked=true]::before{background:#2fb552}[role=switch][aria-checked=true]::after{transform:translateX(20px)}[role=switch]:active{transform:none!important}
.seg{background:var(--fill);border-radius:14px;gap:2px!important;padding:2px}.seg .btn{background:none;border-radius:12px}.seg .btn[aria-pressed=true]{box-shadow:0 1px 4px #0003}
.box{background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);padding:14px 16px;margin:14px 0 12px;gap:6px 14px;align-items:center}.fit .box{margin:8px 0;padding:10px 14px}.box .stat,.box .hot{font-size:15px}.box .acts{gap:8px}.fit .box .acts{flex:0 1 auto;margin-left:auto}@media(min-width:601px){.fit .box{padding:7px 14px;gap:4px 14px}.fit .box:not(:first-child){margin-top:7px}}
.meters{display:grid;grid-template-columns:repeat(4,1fr);gap:8px 18px;flex-basis:100%}@media(max-width:600px){html:not(.fit) .meters{grid-template-columns:1fr 1fr}}.meters .stat{display:flex;flex-wrap:wrap;justify-content:space-between;gap:1px 6px;align-content:end}.meters .stat::after{content:"";flex-basis:100%;height:6px;border-radius:3px;background:linear-gradient(var(--m,var(--ok)),var(--m,var(--ok))) 0/var(--v,0%) 100% no-repeat,var(--fill)}
@media(max-height:400px),(max-width:500px){.fit .tile{padding:12px 11px}.fit .tile.turns{padding:0}.fit .turns>.tap{padding:10px 11px 6px}.fit .turns>button{padding:2px 11px 10px}.fit button.card{padding:0}.fit .box{padding:8px 11px;margin:6px 0}.fit .steps.heat .big,.fit .steps .big{font-size:18px;letter-spacing:-.04em}.fit .steps{gap:2px}}@media(max-width:500px){.fit .three:has(>:nth-child(3) .steps){grid-template-columns:3fr 5fr 5fr;gap:8px}.fit .tile:has(.heat){padding-left:7px;padding-right:7px}}@media(max-height:340px){.fit .tile{min-height:calc(42px/var(--z,1));gap:4px;padding:8px 11px}.fit .box{padding:6px 10px;gap:3px 12px}.fit .box .acts{gap:5px}}#everyone{align-items:center;background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);padding:10px 16px;margin:14px 0 12px}#everyone .stat,#everyone .hot{font-size:15px}#everyone .acts{flex:0 1 auto;margin-left:auto}#everyone:has(>.acts:only-child){background:none;box-shadow:none;padding:0;margin:10px 0}.fit #everyone{margin:6px 0;padding:6px 14px}.fit #everyone:has(>.acts:only-child){margin:6px 0;padding:0}.net{gap:4px}.mid{font-size:26px}
@media(min-width:601px){html:not(.fit) main{padding:4px 22px 34px}html:not(.fit) header{padding-left:26px;padding-right:22px}}
/* On a phone or tablet, Settings are lists in one box each. */
html:not(.fit) .menu{gap:0 28px;margin:4px 0 0;background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);overflow:hidden;grid-template-columns:1fr}html:not(.fit) .item{background:none;border-radius:0;min-height:54px;padding:8px 16px;position:relative}html:not(.fit) .item+.item::before{content:"";position:absolute;left:56px;right:0;top:0;border-top:1px solid var(--line)}html:not(.fit) .item:active{transform:none;background:var(--fill)}
html:not(.fit) .grid.opts{gap:0;grid-template-columns:1fr;margin:12px 0;background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge)}html:not(.fit) .opts .opt{min-height:58px;padding:6px 14px 6px 16px}html:not(.fit) .opts .opt+.opt{border-top:1px solid var(--line)}
@media(min-width:601px){html:not(.fit) #view-settings,html:not(.fit) #crumb{max-width:860px;margin-left:auto;margin-right:auto}}
.shot,#full,.over-film{--soft:#fffd;--warm:#ffd166;--bad:#ff7b7b;--ok:#6fdc97}#full .btn{background:#ffffff2e;color:#fff}
.over,#pad{background:#0009}#sheet form,#pad>div{border-radius:24px}[data-theme=daylight] .film{background:#0002}
/* Frosted glass, a choice for each Pi. The blur is what costs time, so it is off until someone asks for it. */
/* Behind everything: three soft pools of the theme's own colors, painted once. */
#paper{position:fixed;inset:0;z-index:-3;pointer-events:none;opacity:.42;background:radial-gradient(65% 75% at 8% 0%,var(--p1,transparent),transparent 72%),radial-gradient(60% 70% at 98% 15%,var(--p2,transparent),transparent 72%),radial-gradient(80% 70% at 65% 108%,var(--p3,transparent),transparent 72%)}#sky{z-index:-2}#front{position:fixed;inset:0;z-index:-1;pointer-events:none}
.glass #paper{opacity:.9}.glass[data-theme=midnight]{--p1:#0a5cc0;--p2:#6a2ab0;--p3:#0b6d86}.glass[data-theme=daylight]{--p1:#7fb4ff;--p2:#d6a4ff;--p3:#8fe3ea}.glass[data-theme=daylight] #paper{opacity:.55}
[data-theme=ocean] #paper{opacity:1;background:linear-gradient(#0c5a74,#063448 38%,#02131c 88%)}[data-theme=campfire] #paper{opacity:1;background:radial-gradient(ellipse 60% 48% at 50% 104%,#b0480f,#5a220a 45%,transparent 78%),linear-gradient(#0d0a1c,#1c0d12 60%,#160a04)}[data-theme=aurora] #paper{opacity:1;background:linear-gradient(#03101f,#062630 70%,#041a1e)}
[data-theme]:not(.glass,[data-theme=midnight],[data-theme=daylight]) :is(.tile:not([aria-pressed=true],.alert),.box){background-image:linear-gradient(#ffffff0d,#ffffff00 60%)}
.glass{--edge:#ffffff24;--glass:#2c2c405c;--fill:#ffffff1f}.glass:not([data-theme=daylight]){--soft:#d3d3df;--bad:#ff9d9d;--hotter:#ffb07a}.glass:is([data-theme=gray],[data-theme=ocean],[data-theme=green]){--glass:#0c14187a}.glass[data-theme=daylight]{--soft:#4c4c55;--glass:#ffffffc7;--edge:#ffffffb3;--fill:#00000012}
.glass :is(.tile:not([aria-pressed=true],.alert),.box,#everyone:not(:has(>.acts:only-child)),#list .row),.glass.fit .item,.glass.fit .themes .btn:not([aria-pressed=true]),html.glass:not(.fit) :is(.menu,.grid.opts){background:var(--glass);-webkit-backdrop-filter:blur(22px) saturate(1.5) brightness(var(--dim,.78));backdrop-filter:blur(22px) saturate(1.5) brightness(var(--dim,.78));box-shadow:inset 0 0 0 1px var(--edge),inset 0 1px 0 #ffffff30,0 8px 24px #0002}
.glass .btn:not(.go,.sure,[aria-pressed=true],#home,#up,.item,.seg .btn,.on .btn,.done){background:#ffffff26}.glass[data-theme=daylight] .btn:not(.go,.sure,[aria-pressed=true],#home,#up,.item,.seg .btn,.on .btn,.done){background:#ffffffa6}.glass[data-theme=space]{--glass:#14143699}.glass[data-theme=campfire]{--glass:#1c120c80}.glass header{background:none}.glass:not(.fit) header{background:var(--glass);-webkit-backdrop-filter:blur(24px) saturate(1.6);backdrop-filter:blur(24px) saturate(1.6)}.glass :is(#sheet form,#pad>div){background:var(--tile)}
/* Charts. One line takes the theme's own color. Two or more take fixed ones, in this order, checked for color blindness on every theme. */
:root,[data-theme]{--s1:#338ced;--s2:#e76624;--s3:#00a888;--s4:#d28e05;--s5:#e24d8b;--s6:#0aac23;--s7:#9887ef;--s8:#eb6263}[data-theme=daylight]{--s1:#257de0;--s2:#f47230;--s3:#00b894;--s4:#f2a600;--s5:#ee7fac;--s6:#008a17;--s7:#6a4ce2;--s8:#ec4647}
.trend{display:block;width:100%;height:100%;overflow:visible;stroke:none}.trend path{vector-effect:non-scaling-stroke}.trend .l,.plot .l{fill:none;stroke:var(--c,var(--link));stroke-width:2}.trend .a,.plot .a{fill:var(--c,var(--link));opacity:.13;stroke:none}
.card>.trend{position:absolute;left:0;right:0;bottom:0;height:56%;-webkit-mask:linear-gradient(#000 38%,#0005 72%);mask:linear-gradient(#000 38%,#0005 72%)}.card>.trend .l{opacity:.6}.card>.trend:has(.own){left:35%;right:auto;width:35%;height:44%;bottom:9%;-webkit-mask:none;mask:none}.card>.trend .own .l{opacity:1}.card>.trend .a{opacity:.13}.pair>.mine::before{content:"";display:inline-block;width:.6em;height:.6em;border-radius:50%;background:var(--c);margin-right:.45em}
#charts .btn:disabled{opacity:.4}.withline{display:flex;align-items:center;gap:12px}.withline>.big{flex:none;max-width:100%}.withline>i{flex:1 1 0;height:1em;font-size:30px;min-width:0;overflow:hidden;padding:2px 0}.withline>i .trend{overflow:visible}.withline>i .l{opacity:.8}
.dig{cursor:pointer}.tile.dig{transition:transform .16s}.tile.dig:active{transform:scale(.975)}.meters .dig::after{order:9}
.own-line{align-self:flex-start}.tap{position:relative}.tap::before{content:"";position:absolute;inset:-10px -8px}.arrow::after{content:"\203a";margin-left:.35em;opacity:.55;font-weight:600}.tap:active{opacity:.6}
@media(max-width:600px) and (orientation:portrait){#full-bar{flex-wrap:wrap}#full-bar>span:first-child{flex:1 0 100%}}.net:has(.tap){gap:0}.net .line{padding:5px 0}.net .tap{padding-right:16px}.net .line.tap{padding-top:9px;padding-bottom:9px}.net .tap::before{inset:0 -8px}.net .tap::after{position:absolute;right:0;margin:0;font-size:18px}@media(max-width:600px){.fit .net .line,.fit .net .line.tap{padding:3px 10px 3px 0}.fit .net .both.tap{padding:0}.fit .net .both.tap::after{display:none}.opt .arrow::after{display:none}}
.turns{padding:0;gap:0}.turns>.tap{padding:14px 16px 10px}.turns>.tap::before{inset:0}.turns>button{flex:1;display:flex;align-items:flex-end;padding:4px 16px 14px;border:0;background:none;color:inherit;font:inherit;text-align:left;cursor:pointer}.fit .tile.turns{padding:0}.fit .turns>button{min-height:calc(var(--tap)/var(--z,1))}.tile.turns.is-on{background:var(--act);color:var(--on)}
#charts{display:flow-root}.where{display:flex;flex-wrap:wrap;align-items:center;gap:6px 14px;margin:12px 0 10px}.where>div:first-child{display:flex;align-items:center;gap:4px;flex:1 1 auto}.where h2{font-size:22px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}.where .up{background:none;color:var(--link,var(--ink));padding-left:2px;white-space:nowrap;flex:none}.where .seg{display:flex}.where .seg .btn{min-height:40px;padding:4px 14px;white-space:nowrap}.where .btn[aria-pressed=true]{background:var(--act);color:var(--on)}.where .stat,.where>.btn{white-space:nowrap}
.fit .where{margin:4px 0 6px;flex-wrap:nowrap}.fit .where h2{font-size:20px}
.strip{display:flex;border-radius:6px;overflow:hidden;background:var(--fill)}.strip i{display:block;height:100%;flex:none;box-shadow:inset 1px 0 0 var(--tile)}
.sums{display:grid;grid-template-columns:repeat(4,1fr);gap:10px;margin:0 0 10px}.sums .tile{min-height:0;padding:10px 14px;gap:1px}.sums .tile b{font-size:24px;letter-spacing:-.02em;white-space:nowrap}.sums .tile span{font-size:15px}.sums.five{grid-template-columns:1.25fr repeat(4,1fr)}.plot .wh{fill:var(--link)}.plot .wh.off{opacity:.4}@media(max-width:600px){.sums,.sums.five{grid-template-columns:1fr 1fr;gap:8px}.sums.five>:first-child{grid-column:span 2}}
.fit .sums{gap:8px;margin-bottom:8px}.fit .sums .tile{flex-direction:row;flex-wrap:wrap;justify-content:flex-start;align-items:baseline;padding:6px 12px;gap:0 8px;min-height:0}.fit .sums .tile b{font-size:20px}.fit .sums .tile .stat{font-size:13px}.fit .sums.five .tile{padding:6px 10px;gap:0 6px}.fit .sums.five .tile b{font-size:18px}
.sheet{gap:8px;padding:12px 14px;justify-content:flex-start;min-height:0;margin-bottom:12px}.read{display:flex;flex-wrap:wrap;align-items:center;gap:4px 16px;min-height:44px;font-size:16px}.read>.btn{margin-left:auto}.read b{white-space:nowrap}.key{display:inline-flex;align-items:center;gap:7px;white-space:nowrap}.key::before{content:"";width:16px;height:3px;border-radius:2px;background:var(--c,var(--link))}.key.block::before{width:12px;height:12px;border-radius:3px}
.plot{position:relative;height:clamp(230px,44vh,430px);touch-action:pan-y;cursor:crosshair;outline-offset:4px}.plot svg{position:absolute;inset:0;width:100%;height:100%;overflow:visible;stroke:none}.plot text{font-size:13px;fill:var(--soft);font-variant-numeric:tabular-nums;letter-spacing:0}.plot .g{stroke:var(--line);stroke-width:1}.plot .lim{stroke:var(--soft);stroke-width:1.5;stroke-dasharray:6 4}.plot .x{stroke:var(--ink);stroke-width:1;opacity:.6}.plot .d{fill:var(--c,var(--link));stroke:var(--tile);stroke-width:2}.plot .a{opacity:.2}
.bars{height:30px}.sheet h3{margin:0;font-size:17px;font-weight:600}
.hours{position:relative;height:300px;cursor:pointer;touch-action:pan-y}.ramp{display:inline-block;width:110px;height:10px;border-radius:5px}
table.days-by{width:100%;border-collapse:collapse;font-size:16px;font-variant-numeric:tabular-nums}.days-by th{font-weight:500;color:var(--soft);text-align:right;padding:4px 6px}.days-by td{white-space:nowrap;text-align:right;padding:9px 6px;border-top:1px solid var(--line)}.days-by :is(th,td):first-child{text-align:left}.days-by tbody tr{cursor:pointer}.days-by button{all:unset;cursor:pointer}.days-by button:focus-visible{outline:3px solid var(--ink)}.span{position:relative;display:block;height:8px;border-radius:4px;background:var(--fill);min-width:60px}.span i{position:absolute;top:0;bottom:0;border-radius:4px;background:var(--link)}
.fit #charts.one{display:flex;flex-direction:column;height:100%}.fit .one .sheet{flex:1;min-height:0;margin:0;padding:6px 12px 8px;gap:4px}.fit .one :is(.plot,.hours){flex:1;height:auto;min-height:0}.fit .one .bars{height:18px;flex:none}.fit .read{min-height:var(--tap);flex-wrap:nowrap;overflow:hidden;white-space:nowrap;font-size:15px}.fit .one .grow{flex:1;overflow:hidden}@media(max-height:400px){.fit .one .sums,.fit .one .bars.strip{display:none}.fit .where h2{font-size:17px}.fit .where .seg .btn{font-size:14px;min-height:38px;padding:2px 8px}.fit .where>.btn{font-size:14px;padding:2px 10px}.fit .where .seg{width:auto}.fit .where{flex-wrap:nowrap;gap:6px}.fit .one .sheet{padding:2px 10px 6px}}
@media(max-width:600px){.fit .where{flex-wrap:wrap}.where .seg{width:100%}.where .seg .btn{flex:1;padding:4px 6px}.days-by .wide{display:none}html:not(.fit) .steps.heat{grid-template-columns:42px 1fr 42px;gap:2px}html:not(.fit) .steps.heat .btn{padding:0}html:not(.fit) .steps.heat .big{font-size:24px}.sheet .days-by{font-size:15px}.ramp{width:64px}.read{gap:4px 10px}}
</style><script>
// The last theme goes on before anything shows, because Safari picks the color of its own bar from the top of the page as it opens.
const wear=(t,glass)=>{document.documentElement.dataset.theme=t;document.documentElement.classList.toggle("glass",!!glass);document.querySelector("meta[name=theme-color]").content=(e=>(e.getPropertyValue("--bar")||e.getPropertyValue("--bg")).trim())(getComputedStyle(document.documentElement))};
let opened="red",glassy=false;try{opened=localStorage.theme||"red";glassy=localStorage.glass=="on"}catch{}wear(opened,glassy);
</script></head><body><div id="paper"></div><canvas id="sky" hidden></canvas><canvas id="front" hidden></canvas><header><div><div id="host"></div><div id="time"><button class="plain" id="now" aria-label="Clock settings"></button></div></div><div id="date"><button class="plain" id="day"></button></div><button class="btn" id="weather" hidden></button><button class="btn" id="home">‹ Home</button><button class="btn" id="settings"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M19.2 10.2L22.1 10.5L22.1 13.5L19.2 13.8L18.3 15.8L20.2 18.1L18.1 20.2L15.8 18.3L13.8 19.2L13.5 22.1L10.5 22.1L10.2 19.2L8.2 18.3L5.9 20.2L3.8 18.1L5.7 15.8L4.8 13.8L1.9 13.5L1.9 10.5L4.8 10.2L5.7 8.2L3.8 5.9L5.9 3.8L8.2 5.7L10.2 4.8L10.5 1.9L13.5 1.9L13.8 4.8L15.8 5.7L18.1 3.8L20.2 5.9L18.3 8.2z"/><circle cx="12" cy="12" r="3"/></svg><span>Settings</span></button><div id="tabs" role="tablist"><button role="tab" id="tab-pis" aria-controls="view-pis">Pi Monitoring</button><button role="tab" id="tab-power" aria-controls="view-power">EcoFlow Power Monitoring</button><button role="tab" id="tab-network" aria-controls="view-network">Network Monitoring</button><button role="tab" id="tab-starlink" aria-controls="view-starlink" hidden>Starlink Monitoring</button><button role="tab" id="tab-thermostat" aria-controls="view-thermostat" hidden>Thermostat</button><button role="tab" id="tab-cameras" aria-controls="view-cameras" hidden>Cameras</button></div></header><main><p id="msg" role="status"></p>
<div id="view-home" class="view" role="region" aria-label="Home" hidden><div id="cards"></div></div>
<div id="view-pis" class="view" role="tabpanel" aria-labelledby="tab-pis"><div id="pis"></div></div>
<div id="view-network" class="view" role="tabpanel" aria-labelledby="tab-network" hidden><div id="network"></div></div>
<div id="view-starlink" class="view" role="tabpanel" aria-labelledby="tab-starlink" hidden><div id="starlink"></div></div>
<div id="view-thermostat" class="view" role="tabpanel" aria-labelledby="tab-thermostat" hidden><div id="thermostat"></div></div>
<div id="view-cameras" class="view" role="tabpanel" aria-labelledby="tab-cameras" hidden><div id="cameras"></div></div>
<div id="view-calendar" class="view" role="region" aria-label="Calendar" hidden><div id="calendar"></div></div>
<div id="view-charts" class="view" role="region" aria-label="Charts" hidden><div id="charts"></div></div>
<div id="view-weather" class="view" role="region" aria-label="Weather" hidden><div id="forecast"></div></div>
<nav id="crumb" aria-label="Settings" hidden><button class="btn" id="up"></button><h2 id="topic"></h2></nav>
<div id="view-settings" class="view" role="region" aria-label="Settings" hidden><div class="area" id="area-menu"></div><div class="area" id="area-pis" hidden><div id="list"></div><div class="acts" style="margin:14px 4px"><button class="btn" id="add">Add A Pi</button></div></div><div class="area" id="area-wifi" hidden></div><div class="area" id="area-screen" hidden><div class="grid opts" id="opts"><label class="opt" id="dim" hidden><span>Brightness</span><input type="range" id="level" min="10" max="100" step="5" aria-label="Screen brightness"></label></div></div><div class="area" id="area-page" hidden></div></div>
<div id="view-power" class="view" role="tabpanel" aria-labelledby="tab-power" hidden><div id="power"></div><section id="keys" hidden><h2 style="margin:20px 4px 8px">Add your EcoFlow keys</h2><p style="margin:8px 4px">On this screen's Pi, open a terminal or connect with SSH, then type:</p><p style="margin:8px 4px"><code style="font-size:24px;font-weight:700">pi-ecoflow</code></p><p class="stat" style="margin:8px 4px;max-width:640px">It asks for both keys. They stay on that Pi and are never sent over your Wi-Fi unencrypted.</p></section></div></main><nav id="pages" aria-label="Pages"><button class="btn" id="back">Previous Page</button><span id="page" class="stat"></span><button class="btn" id="next">Next Page</button></nav><div id="grow" hidden></div><div id="full" role="dialog" hidden></div><div id="rest" role="button" aria-label="Clock. Touch to go back" hidden><canvas id="rest-back" hidden></canvas><canvas id="rest-move" hidden></canvas><div id="rest-date"></div><div id="rest-day"></div><div id="rest-time"></div><div id="rest-sky"></div><div id="rest-bad"></div></div><div id="shade"></div><div id="pad" role="dialog" aria-label="ZIP code" hidden><div><p id="pad-say"></p><output id="pad-code"></output><div id="keys-0-9"></div><div class="acts"><button class="btn" id="pad-no">Cancel</button><button class="btn" id="pad-yes">Save</button></div></div></div><div id="sheet" class="over" role="dialog" aria-labelledby="sheet-title" hidden><form id="f"><h2 id="sheet-title"></h2><label>Name<input name="name" id="name" maxlength="40" autocapitalize="none" autocomplete="off" placeholder="garage" required></label><label>Address<input name="address" id="address" placeholder="garage.local" autocapitalize="off" autocorrect="off" autocomplete="off" required></label><label>Control panel password<input name="password" id="password" type="password" autocomplete="off"></label><p id="sheet-say" class="stat" role="status"></p><div class="acts"><button type="button" class="btn" id="sheet-remove">Remove</button><button type="button" class="btn" id="sheet-no">Cancel</button><button class="btn go" id="sheet-yes">Save</button></div></form></div>
<div id="board" class="over" role="dialog" aria-labelledby="board-title" hidden><div><p id="board-title"></p><div id="board-top"><button class="btn" id="board-no">Cancel</button><output id="board-text"></output><button class="btn" id="board-see">Show</button><button class="btn go" id="board-yes">Done</button></div><div id="board-keys"></div></div></div><div id="asleep" hidden></div><script>
"use strict";
// Our own icons, all on a 24 by 24 grid. They are drawn here, so a Pi needs no icon font.
const ICONS={pis:'<rect x="6" y="6" width="12" height="12" rx="2.5"/><path d="M9.5 2.5V6m5-3.5V6m-5 12v3.5m5-3.5v3.5M2.5 9.5H6m-3.5 5H6m12-5h3.5m-3.5 5h3.5"/>',power:'<path class="f" d="M13 2.5 5.5 13.5h5L10 21.5l8-11.5h-5.5z"/>',network:'<circle cx="12" cy="12" r="9"/><ellipse cx="12" cy="12" rx="4" ry="9"/><path d="M3 12h18"/>',starlink:'<path class="f" d="M4 10a8 8 0 0 0 10 10z"/><path d="m9 15 4-4m1-5a5 5 0 0 1 4 4M14 2.5a8.5 8.5 0 0 1 7.5 7.5"/>',thermostat:'<path d="M9.5 5a2.5 2.5 0 0 1 5 0v8.6a4.3 4.3 0 1 1-5 0z"/><path d="M12 9v8"/>',cameras:'<rect class="f" x="2.5" y="6.5" width="13" height="11" rx="3"/><path class="f" d="m18 11 3.5-2.5v7L18 13z"/>',
 weather:'<path class="f" d="M7 18.5a4 4 0 0 1-.5-8A5.5 5.5 0 0 1 17 9.6a4.5 4.5 0 0 1-.5 8.9z"/>',main:'<rect x="3.5" y="3.5" width="7" height="7" rx="2"/><rect x="13.5" y="3.5" width="7" height="7" rx="2"/><rect x="3.5" y="13.5" width="7" height="7" rx="2"/><rect x="13.5" y="13.5" width="7" height="7" rx="2"/>',wifi:'<path d="M2.5 9.5a13.5 13.5 0 0 1 19 0M6 13.2a8.5 8.5 0 0 1 12 0M9.3 16.6a3.9 3.9 0 0 1 5.4 0"/><path d="M12 19.8v.01"/>',screen:'<circle class="f" cx="12" cy="12" r="4"/><path d="M12 2.5v2m0 15v2M2.5 12h2m15 0h2M5.3 5.3l1.4 1.4m10.6 10.6 1.4 1.4m0-13.4-1.4 1.4M6.7 17.3l-1.4 1.4"/>',history:'<path d="M3.5 3.5v17h17"/><path d="m7 15 4-4.500 3 2.500 5.500-7"/>',theme:'<path class="f" d="M12 3.5s6 6.3 6 10.3a6 6 0 0 1-12 0c0-4 6-10.3 6-10.3z"/>',clock:'<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3.5 2"/>',boot:'<path d="M12 3v8"/><path d="M7 6.300a8 8 0 1 0 10 0"/>'};
const drawing=inside=>'<svg viewBox="0 0 24 24" aria-hidden="true">'+inside+"</svg>",icon=k=>el("span",{className:"ic ic-"+k,innerHTML:drawing(ICONS[k]||ICONS.main)});
const PUFF='<path class="puff" d="M7.5 18a3.6 3.6 0 0 1-.4-7.2 5 5 0 0 1 9.5-.9A4.1 4.1 0 0 1 16.3 18z"/>',HIGH='<path class="puff" d="M7.5 14.5a3.4 3.4 0 0 1-.4-6.8 5 5 0 0 1 9.5-.9 3.9 3.9 0 0 1-.3 7.7z"/>';
function skyIcon(words){const w=(words||"").toLowerCase(),is=x=>x.test(w),sun='<circle class="sun" cx="12" cy="12" r="4.5"/><path class="sun" d="M12 2.5v1.8m0 15.4v1.8M2.5 12h1.8m15.4 0h1.8M5.3 5.3l1.3 1.3m10.8 10.8 1.3 1.3m0-13.4-1.3 1.3M6.6 17.4l-1.3 1.3"/>';
 const inside=is(/thunder/)?HIGH+'<path class="zap" d="m12.5 12.5-4 5.5h3L10.5 22l4.5-6h-3z"/>':is(/snow/)?HIGH+'<path class="flakes" d="M8 18v.01M12 20v.01M16 18v.01M10 22v.01M14 22v.01"/>':is(/rain|drizzle|shower/)?HIGH+'<path class="drops" d="m8.5 17.5-1 3m5-3-1 3m5-3-1 3"/>':is(/partly|mainly|mostly/)?'<circle class="sun" cx="16" cy="8" r="4"/>'+PUFF:is(/clear|sun/)?sun:PUFF;return el("span",{className:"sky-ic",innerHTML:drawing(inside)})}
const $=i=>document.getElementById(i);let S,busy=false,resting=false,shown="",offline=false;
const el=(tag,props={},...kids)=>{const e=document.createElement(tag);Object.assign(e,props);e.append(...kids);return e};
async function call(path,body){busy=true;try{const r=await fetch("/"+path,body?{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify(body)}:{}),j=await r.json();if(!r.ok)throw Error(j.error);S=j;if(path!="state"||offline)$("msg").textContent="";offline=false;draw();return true}
 catch(e){offline=e instanceof TypeError;$("msg").textContent=offline?"The command center is not answering.":e.message;if(resting)rest();return false}finally{busy=false;if(path!="brightness")fit()}}
// The slider is only on the Pi's own screen. It sends one step at a time, and always the last one.
let sliding=false,wanted=null,sending=false;
function dimmer(){if(!kiosk||!S.screen)return;$("dim").hidden=false;if(!sliding&&!sending)$("level").value=S.screen.level;$("shade").style.opacity=S.screen.light?0:(100-(S.screen.asleep?10:$("level").value))/100*.85;$("asleep").hidden=!S.screen.asleep}
async function dim(done){wanted={level:+$("level").value,done};if(S.screen&&!S.screen.light)dimmer();if(sending)return;sending=true;while(wanted){const next=wanted;wanted=null;if(!await call("brightness",next))break}sending=false;dimmer()}
$("level").oninput=()=>{sliding=true;dim(false)};// Sliding back to where it started gives no change event, so letting go counts too.
$("level").onchange=$("level").onpointerup=$("level").onpointercancel=()=>{if(sliding){sliding=false;dim(true)}};
const temp=(c,u)=>c==null?"--":Math.round((u=="F"?c*9/5+32:c)*10)/10+"\u00b0"+u;
const up=s=>s>=172800?Math.floor(s/86400)+" days":s>=7200?Math.floor(s/3600)+" hours":Math.floor(s/60)+" minutes";
function tile(pi,d,u){const v=d.value,k=`pi.${pi.id}.d${d.id}`,set=value=>call("set",{pi:pi.id,id:d.id,value}),name=el("span",{textContent:d.name});
 // A tap switches it, and a tap on its name opens its chart.
 if(d.kind=="switch"){const big=el("span",{className:"big",textContent:v==null?"--":v?"On":"Off"}),b=el("button",{onclick:()=>set(v?0:100)},...(known(k)?[big]:[name,big]));b.setAttribute("aria-pressed",!!v);if(!known(k)){b.className="tile";return b}b.setAttribute("aria-label",d.name+": "+big.textContent);return el("div",{className:"tile turns"+(v?" is-on":"")},tap(name,k),b)}
 if(d.kind=="speed"){const step=n=>{const b=el("button",{className:"btn",textContent:n>0?"+":"\u2212",onclick:()=>set(Math.max(0,Math.min(100,(v||0)+n)))});b.setAttribute("aria-label",d.name+(n>0?" faster":" slower"));return b};return el("div",{className:"tile"+(v?" on":"")},tap(name,k),el("div",{className:"steps"},step(-25),tap(el("span",{className:"big",textContent:v==null?"--":v?v+"%":"Off"}),k,false),step(25)))}
 const words=v==null?"--":d.kind=="temperature"?temp(v,u):d.kind=="motion"?(v?"Moving":"Quiet"):(v?"Open":"Closed");return dig(el("div",{className:"tile"+(d.kind=="contact"&&v?" alert":"")},name,el("span",{className:"big",textContent:words})),k)}
const THEMES=[["midnight","Midnight"],["daylight","Daylight"],["red","Red"],["blue","Blue"],["green","Green"],["purple","Purple"],["orange","Orange"],["gray","Gray"],["matrix","Matrix"],["space","Starry Night"],["aurora","Northern Lights"],["ocean","Ocean"],["campfire","Campfire"]];
// Backgrounds that move. Each step draws only what changed, a few times a second, so a Pi 3 can keep up.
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
let sky={key:"",timer:0};
function paint(){const{theme,motion,glass,detail}=S.settings,still=!motion||resting||S.screen?.asleep||document.hidden||matchMedia("(prefers-reduced-motion:reduce)").matches,key=[[theme,!!detail].join("+"),!!glass,still,innerWidth,innerHeight].join();if(key==sky.key)return;
 const same=sky.key.split(",")[0]==[theme,!!detail].join("+")&&sky.key.endsWith([innerWidth,innerHeight].join());sky.key=key;clearInterval(sky.timer);wear(theme,S.settings.glass);try{localStorage.theme=theme;localStorage.glass=S.settings.glass?"on":"off"}catch{}
 const make=SKIES[theme],canvas=$("sky");canvas.hidden=!make;$("front").hidden=!FRONT[theme];if(!make){sky.step=null;return}
 if(!same||!sky.step){const size=canvas=>{const c=canvas.getContext("2d"),dots=Math.min(devicePixelRatio||1,2);canvas.width=innerWidth*dots;canvas.height=innerHeight*dots;canvas.style.width=innerWidth+"px";canvas.style.height=innerHeight+"px";c.dots=dots;c.scale(dots,dots);return c};sky.step=make(size(canvas),innerWidth,innerHeight,!!detail);FRONT[theme]?.(size($("front")),innerWidth,innerHeight)}
 if(!still)sky.timer=setInterval(...sky.step)}
// Safari keeps its bar's first color once you have touched the page, so there a new theme opens the page again.
const rebar=/^Apple/.test(navigator.vendor);
function reopen(){if(!rebar||S.settings.theme==opened||!$("sheet").hidden||!$("pad").hidden||board)return false;try{if(localStorage.theme!=S.settings.theme)return false;sessionStorage.area=JSON.stringify([[area,trail],tab])}catch{return false}location.reload();return true}
addEventListener("resize",()=>{if(S?.settings)paint()});document.addEventListener("visibilitychange",()=>{if(S?.settings)paint()});
const unit=own=>S.settings.unit||own;
const hours=t=>S.settings.clock==12?String(t).replace(/\b([01]?\d|2[0-3]):([0-5]\d)\b/g,(_,h,m)=>(h%12||12)+":"+m+(h<12?" AM":" PM")):t;
const NAMES={pis:"Pi Monitoring",power:"EcoFlow Power Monitoring",network:"Network Monitoring",starlink:"Starlink Monitoring",thermostat:"Thermostat",cameras:"Cameras",weather:"Weather",calendar:"Calendar",settings:"Settings",charts:"Charts"},SHORT={pis:"Raspberry Pis",power:"EcoFlow",network:"Network",starlink:"Starlink"};
// A name you gave a tab counts everywhere. Without one, widgets and Settings use the short name.
const nameOf=(t,short)=>S?.names?.[t]||short&&SHORT[t]||NAMES[t];
const rename=t=>openBoard({title:"New name, up to 20 letters. Leave it empty for "+(widgets&&SHORT[t]||NAMES[t])+".",text:S.names?.[t]||"",max:20,yes:"Save",ok:()=>true,done:v=>call("name-tab",{tab:t,name:v})});
// Settings: a list of topics, and each opens its own small page.
// Every setting has one place. "look" is how the pages look, "things" is what they read, and "own" is about this Pi itself.
const PAGES=["power","network","starlink","thermostat","cameras"],TOPICS=[["look","Look"],["things","Devices And Services"],["own","This Pi"]];
const topics=()=>[["main","Main Screen",()=>widgets?"Widgets":"Tabs","look"],["theme","Theme",()=>THEMES.find(([k])=>k==S.settings.theme)?.[1]||"","look"],["clock","Clock And Units",()=>S.settings.clock+" h, \u00b0"+unit("F"),"look"],
 ["pis",nameOf("pis",true),()=>{const n=S.pis.length,on=S.pis.filter(p=>p.state).length;return n?on==n?"All online":on+" of "+n:"Add one"},"things"],["weather","Weather",()=>S.weather.zip_name?.split(",")[0]||S.weather.zip||(S.weather.gps?"GPS":"Not set up"),"things"],
 ...S.tabs.filter(t=>["power","thermostat","cameras"].includes(t)).map(t=>[t,nameOf(t,true),()=>S.settings[t]?"":"Off","things"]),
 ...(kiosk?[["wifi","Wi-Fi",()=>S.wifi?.networks?.find(n=>n.on)?.ssid||"","own"],["screen","Screen",()=>S.screen?S.screen.level+"%":"","own"]]:[]),...(S.boot?[["boot","Start-Up",()=>S.boot.straight?"Straight here":"Desktop first","own"]]:[]),["history","History",()=>S.settings.record===false?"Paused":"30 days","own"]];
function options(u){const set=(name,value)=>()=>call("setting",{name,value}),opt=(words,...k)=>{const seg=k.at(-1)=="seg"&&!!k.pop();return el("div",{className:"opt"},el("span",{textContent:words}),el("div",{className:seg?"seg":""},...k))},named=(b,label)=>{b.setAttribute("aria-label",label);return b},grid=(...k)=>[el("div",{className:"grid opts"},...k)],line=t=>el("p",{className:"stat",style:"margin:8px 4px;max-width:640px",textContent:t});
 const show=(name,words,label=words)=>{const on=S.settings[name],b=named(el("button",{className:"btn",textContent:on?"On":"Off",onclick:set(name,!on)}),label);b.setAttribute("role","switch");b.setAttribute("aria-checked",on);return opt(words,b)};
 const pick=(name,words,now,...choices)=>opt(words,...choices.map(([value,t])=>{const b=named(el("button",{className:"btn",textContent:t,onclick:set(name,value)}),words+": "+t);b.setAttribute("aria-pressed",value===now);return b}),"seg");
 const item=(k,t,now,id="go-"+k)=>el("button",{className:"btn item",id,onclick:()=>openArea(k,[...trail,area])},icon(k),el("b",{textContent:t}),el("span",{className:"stat",textContent:now}),el("i",{textContent:"\u203a"}));
 const nameButton=t=>named(el("button",{className:"btn",textContent:"Rename",onclick:()=>rename(t)}),"Rename "+nameOf(t,widgets));
 {const all=topics();$("area-menu").replaceChildren(...TOPICS.flatMap(([g,t])=>[el("h2",{className:"part",textContent:t}),el("div",{className:"menu"},...all.filter(x=>x[3]==g).map(([k,t,now])=>item(k,t,now())),...(g=="own"?[el("button",{className:"btn item",id:"new-look",onclick(){try{localStorage.look="new"}catch{}location.href="/"}},icon("main"),el("b",{textContent:"New Look"}),el("span",{className:"stat",textContent:"Version 2"}),el("i",{textContent:"\u203a"}))]:[]))]))}
 for(const e of[...$("opts").children])if(e!=$("dim"))e.remove();  // the slider may be under a finger, so it stays
 if(kiosk){$("opts").append(pick("idle","Dim after (min)",S.settings.idle,[0,"Off"],[5,"5"],[15,"15"],[30,"30"]));$("area-wifi").replaceChildren(...wireless(opt))}
 const PAGE={
  main(){return grid(pick("layout","Layout",S.settings.layout||"tabs",["tabs","Tabs"],["widgets","Widgets"]),...S.tabs.map((t,i)=>{const name=nameOf(t,widgets),row=t in S.settings?show(t,name):opt(name),move=(by,sign,way)=>named(el("button",{className:"btn move",textContent:sign,disabled:!S.tabs[i+by],onclick:()=>call("move-tab",{tab:t,by})}),"Move "+name+" "+way);row.classList.add("wide");row.lastChild.prepend(move(-1,"\u2191","left"),move(1,"\u2193","right"),nameButton(t));if(!(t in S.settings))row.lastChild.append(el("span",{className:"stat always",textContent:"Always on"}));return row}))},
  weather(){const gps=show("gps","GPS receiver");if(gpsWords())gps.firstChild.append(el("br"),el("span",{className:"stat",textContent:gpsWords()}));return grid(opt("ZIP code"+(S.weather.zip_name?", "+S.weather.zip_name:""),el("button",{className:"btn",textContent:S.weather.zip||"Add ZIP Code",onclick:openPad})),gps)},
  theme(){const all=el("div",{className:"grid themes"},...THEMES.map(([k,t])=>{const dot=el("span",{className:"dot"}),b=named(el("button",{className:"btn",onclick:set("theme",k)},dot,t),"Colors: "+t);dot.dataset.theme=k;b.setAttribute("aria-pressed",k==S.settings.theme);return b}));return[all,...grid(...(SKIES[S.settings.theme]?[show("motion","Moving background"),show("detail","Extra detail")]:[]),show("glass","Frosted glass"),show("trends","Small charts on the pages")),line((SKIES[S.settings.theme]?"Glass and extra detail look":"Glass looks")+" best on an iPad or a Pi 5. On the screen of a Pi 3 "+(SKIES[S.settings.theme]?"they":"it")+" can feel slow.")]},
  clock:()=>[...grid(pick("clock","Clock",S.settings.clock,[12,"12 Hour"],[24,"24 Hour"]),pick("unit","Temperatures",u,["F","\u00b0F"],["C","\u00b0C"]),...(kiosk?[pick("standby","Clock screen after (min)",S.settings.standby,[0,"Off"],[1,"1"],[5,"5"],[15,"15"]),pick("scene","Scene",S.settings.scene||"plain",["plain","Plain"],["still","Still"],["moving","Moving"]),opt("See the clock screen",el("button",{className:"btn",textContent:"Show Now",onclick:startRest}))]:[]),opt("Calendar",el("button",{className:"btn",textContent:"Open",onclick:()=>go("calendar")}))),line("Wind speed follows the temperatures, in mph or km/h."),...(kiosk?[line("When nobody touches this screen for a while, it can show a large clock, the weather and any problems. Still and Moving add a picture for the season or US holiday. If Moving is slow on a Pi 3, choose Still.")]:[])],
  history:()=>[...grid(show("record","Keep history"),show("minutes","Keep every minute")),...(T?.problem?[line(T.problem)]:[]),line("Every reading is kept for 30 days on "+here()+", with its low, average and high for each 5 minutes. With Keep Every Minute on, the last 7 days are also kept minute by minute."),line("A tab that is off is not read, so it adds nothing to the history. The history also shows when doors opened and things moved, to anyone with this password."),el("div",{className:"acts",style:"margin:14px 4px"},sureButton(0,"history-erase","Erase History","Tap Again To Erase"))],
  boot(){const b=S.boot,on=b.straight,skip=named(el("button",{className:"btn",textContent:on?"On":"Off",onclick:()=>call("boot",{straight:!on})}),"Skip the desktop");skip.setAttribute("role","switch");skip.setAttribute("aria-checked",on);
   return[...grid(opt("Skip the desktop",skip),...(kiosk?[opt("Desktop, until the next restart",el("button",{className:"btn",textContent:"Open Desktop",onclick:()=>call("desktop",{})}))]:[]),opt("Restart this Pi",sureButton(0,"reboot","Reboot","Tap Again To Reboot")),opt("Remote terminal (SSH)",el("span",{className:b.ssh?"stat":"hot",textContent:b.ssh?"On":"Off"}))),
    line(on?"This Pi starts straight into Command Center. The desktop stays installed.":"This Pi starts its desktop first, then opens Command Center on top."),
    el("p",{className:b.ssh?"stat":"hot",style:"margin:8px 4px;max-width:640px"},...(b.ssh?["To use its terminal from another device, either way: ",el("code",{textContent:"ssh "+b.login})]:["SSH is off, so you can't open a terminal on this Pi from another device that way."]))]}};
 // Main Screen is the only place that names a page and turns it on or off. One that is off says so here, and leads there.
 const page=t=>[...(S.settings[t]?[]:[line("This "+(widgets?"widget":"tab")+" is off. You can turn it on in Main Screen."),el("div",{className:"menu"},item("main","Main Screen","","to-main"))]),...(t=="cameras"?grid(pick("live","Live video",S.settings.live||"full",["full","Full Screen"],["all","All"]),...(kiosk&&S.arlo?.signed?[opt("Arlo account",sureButton(0,"arlo-logout","Sign Out Of Arlo","Tap Again To Sign Out"))]:[])):[]),
  ...(t=="power"?[S.ecoflow?el("div",{className:"acts",style:"margin:14px 4px"},sureButton(0,"remove-ecoflow","Remove EcoFlow Keys","Tap Again To Remove")):line("No EcoFlow keys yet. Its page says how to add them.")]:[]),
  ...(t=="thermostat"?S.thermostat?.signed?kiosk?[...grid(opt("Ecobee account",sureButton(0,"thermostat-logout","Sign Out Of Ecobee","Tap Again To Sign Out")))]:[line("Signed in to Ecobee. You can sign out on the Pi's own screen.")]:[line("Not signed in to Ecobee yet. Its page says how.")]:[]),
  ...(t=="cameras"&&S.arlo?.all?.length?[line("Hiding a camera changes nothing at Arlo. All live drains the camera batteries faster, and may be too much for a small Pi."),...grid(...S.arlo.all.map((c,i,all)=>{const move=(by,sign,way)=>named(el("button",{className:"btn move",textContent:sign,disabled:!all[i+by],onclick:()=>call("move-camera",{id:c.id,by})}),"Move "+c.name+" "+way),b=named(el("button",{className:"btn",textContent:c.on?"On":"Off",onclick:()=>call("show-camera",{id:c.id,on:!c.on})}),"Show "+c.name);b.setAttribute("role","switch");b.setAttribute("aria-checked",c.on);const row=opt(c.name,move(-1,"\u2191","up"),move(1,"\u2193","down"),b);row.classList.add("wide");return row}))]:[])];
 const own=PAGES.includes(area)?page(area):PAGE[area]?.();if(own)$("area-page").replaceChildren(...own);
}
// Wi-Fi of the Pi this screen is on, and only from this screen.
const here=()=>S.system.host||"This Pi";
function wireless(opt){const w=S.wifi,note=(t,hot)=>el("span",{className:hot?"hot":"stat",textContent:t});if(!w)return[el("div",{className:"pi"},note("Wi-Fi can't be changed on this Pi"))];
 const on=w.networks?.find(n=>n.on),head=el("div",{className:"pi"},el("h2",{textContent:on?on.ssid:"Wi-Fi"}),note(w.busy?w.busy+"...":w.note||(on?here()+" is connected":w.networks?"Not connected":"Not searched yet"),w.failed&&!w.busy));if(w.busy&&/^(Conn|Forg)/.test(w.busy))return[head,el("p",{style:"margin:8px 4px",textContent:"This can take up to a minute. If it doesn't work, "+here()+" goes back to the network it was on."})];
 const type=(n,hidden)=>openBoard({title:"Password for "+n.ssid+". Your other Pis only show up here while they are on the same network.",secret:true,yes:"Connect",ok:v=>v.length>7,done:v=>call("wifi-join",{ssid:n.ssid,password:v,...(hidden?{hidden}:{})})}),
  button=(t,label,f)=>{const b=el("button",{className:"btn",textContent:t,onclick:f});b.setAttribute("aria-label",label);return b},
  row=n=>{const bits=[n.on?"Connected":n.saved?"Saved":"",n.signal==null?"Out of reach":n.signal>=60?"Strong":n.signal>=40?"Fair":"Weak",n.kind=="open"?"No password":n.kind=="other"?"Can't be added here":""].filter(Boolean),b=[];
   if(n.saved&&!n.on)b.push(sureButton(n.ssid,"wifi-forget","Forget","Tap Again To Forget",0,{ssid:n.ssid}));
   if(!n.on&&n.signal!=null){if(n.saved||n.kind=="open")b.push(sureButton(n.ssid,"wifi-join","Connect","Tap Again To Connect",0,{ssid:n.ssid}));else if(n.kind!="other")b.push(button("Connect","Connect to "+n.ssid,()=>type(n)))}
   const o=opt(n.ssid,...b);o.firstChild.append(el("br"),note(bits.join(", ")));return o};
 return[head,el("div",{className:"grid opts"},...(w.networks||[]).map(row)),...(w.networks?[el("div",{className:"acts",style:"margin:12px 4px"},el("button",{className:"btn",textContent:"Search Again",disabled:!!w.busy,onclick:()=>call("wifi-scan",{})}),el("button",{className:"btn",textContent:"Hidden Network",disabled:!!w.busy,onclick:()=>openBoard({title:"Name of the hidden network, exactly as it is spelled",yes:"Next",ok:v=>v.trim(),done:v=>{setTimeout(()=>type({ssid:v},true));return true}})}))]:[])]}
// A keyboard, because the touch screen may have none. A real one works too.
const KEYS={abc:["1234567890","qwertyuiop","asdfghjkl","^zxcvbnm<","# .-_"],"#":["1234567890","@#$%&*()+=","!?\"':;/,.-_","^[]{}\\|~`<","# <>^"]};
let board=null;
function openBoard(b){board={text:"",page:"abc",caps:false,see:!b.secret,yes:"Done",...b};$("board").hidden=false;$("board-title").textContent=b.title;$("board-title").className="";typed();keys()}
function typed(){const t=board.text;$("board-text").textContent=board.see?t:"\u2022".repeat(Math.max(0,t.length-1))+t.slice(-1);$("board-see").hidden=!board.secret;$("board-see").textContent=board.see?"Hide":"Show";$("board-yes").textContent=board.yes;$("board-yes").disabled=!board.ok(t)}
function press(k){if(board.text.length<(board.max||64)||k=="")board.text=k==""?board.text.slice(0,-1):board.text+k;if(board.caps&&k){board.caps=false;keys()}typed()}
function keys(){const signs=board.page=="#",rows=KEYS[board.page],key=(t,label,cls,f)=>{const b=el("button",{className:"btn "+cls,textContent:t,onclick:f});if(label)b.setAttribute("aria-label",label);return b},put=c=>key(board.caps?c.toUpperCase():c,"","",()=>press(board.caps?c.toUpperCase():c));
 $("board-keys").replaceChildren(...rows.map((row,r)=>el("div",{},...[...row].flatMap((c,i)=>{const last=i==row.length-1;
  if(r==3&&i==0)return signs?[]:[key("\u21e7","Shift","wide"+(board.caps?" go":""),()=>{board.caps=!board.caps;keys()})];
  if(r==3&&last)return[key("\u232b","Delete","wide",()=>press(""))];
  if(r==4&&i==0)return[key(signs?"abc":"#+=",signs?"Letters":"Signs","wide",()=>{board.page=signs?"abc":"#";board.caps=false;keys()})];
  if(r==4&&c==" ")return[key("Space","","space",()=>press(" "))];
  return[put(c)]}))))}
const shut=()=>{board=null;$("board").hidden=true;$("board-text").textContent=""};
$("board-no").onclick=shut;$("board-see").onclick=()=>{board.see=!board.see;typed()};
$("board-yes").onclick=async()=>{const b=board;$("board-yes").disabled=true;if(await b.done(b.text)){if(board===b)shut()}else if(board===b){$("board-title").textContent=$("msg").textContent;$("board-title").className="hot";$("msg").textContent="";typed()}};
addEventListener("keydown",e=>{if(!board||e.ctrlKey||e.altKey||e.metaKey)return;if(e.key=="Enter"){if(!$("board-yes").disabled)$("board-yes").onclick()}else if(e.key=="Escape")shut();else if(e.key=="Backspace")press("");else if(e.key.length==1)press(e.key);else return;e.preventDefault()});
let armed={key:null,until:0};
function sureButton(id,path,label,again,on=id,body={pi:id}){const key=path+id,sure=armed.key===key&&Date.now()<armed.until,b=el("button",{className:"btn small"+(sure?" sure":""),textContent:sure?again:label});b.setAttribute("aria-label",b.textContent+", "+(body.ssid||(on?S.pis.find(p=>p.id==on).name:"this screen")));
 b.onclick=()=>{shown="";if(sure){armed.key=null;call(path,body)}else{armed={key,until:Date.now()+5000};draw();setTimeout(()=>{shown="";draw()},5100)}};return b}
function updater(id,s){const p0=S.pis.find(p=>p.id==id),up=s.update,own=!id||S.system.id&&s.id==S.system.id,apps=[[id,s.app]],out=[];if(id&&own)apps.push([0,S.system.app]);else if(id&&s.center)apps.push([id,s.center,"update-center"]);
 const note=(t,hot)=>out.push(el("span",{className:hot?"hot":"stat",textContent:hours(t)}));
 if(up?.text)note(up.text,up.state=="failed");if(up?.restart)note("Reboot to finish",true);for(const[,a]of apps)if(a?.text)note(a.text,a.state=="failed");
 if(p0&&!p0.encrypted)note("Not encrypted yet. Update Control Panel on this Pi",true);
 if(up?.state=="running"||apps.some(([,a])=>a?.state=="running"))return out;
 if(id&&!("app"in s))note("Install Control panel again on this Pi to get all the buttons");
 const buttons=[];if(up)buttons.push(sureButton(id,"update","Update System","Tap Again To Update"));for(const[n,a,path="update-app"]of apps)if(a){const b=sureButton(n,path,"Update "+a.name.replace(/\b[a-z]/g,c=>c.toUpperCase()),"Tap Again To Update",id),panel=/panel/i.test(a.name),v=panel?s.version:n?s.center?.version:S.system.version;if(v&&order(v)<order(newest(panel?"control-panel":"command-center")||v))b.classList.add("go");buttons.push(b)}if(s.reboot)buttons.push(sureButton(id,"reboot","Reboot","Tap Again To Reboot"));
 if(buttons.length)out.push(el("div",{className:"acts"},...buttons));return out}
// One button for Control panel and Command center on every Pi. While it works, each Pi says how far it is.
function everyone(){if(!S.pis.length)return[];const a=S.all||{rows:[]},bad=a.rows.filter(r=>r.state=="failed"),out=[],note=(t,hot)=>out.push(el("span",{className:hot?"hot":"stat",textContent:t}));
 if(a.say)note(a.say,!a.busy);for(const r of a.busy?a.rows:bad)note(r.name+": "+r.text,r.state=="failed");
 if(!a.busy){if(a.at&&!a.say&&!bad.length)note((a.rows.some(r=>r.text=="Updated")?"All Pis updated at ":"All Pis are up to date, checked at ")+hours(a.at));const b=sureButton("","update-all","Update All Pis","Tap Again To Update All",0,{});b.setAttribute("aria-label",b.textContent);out.push(el("div",{className:"acts"},b))}
 return[el("div",{id:"everyone"},...out)]}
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
const TONE=["--ok","--warm","--hotter","--bad"];
function reading(label,words,n,names,full){const say=n?" "+names[n-1]:"";return el("span",{className:"stat",style:`--v:${Math.max(2,Math.min(100,full))}%;--m:var(${TONE[n]})`},label+" ",el("span",{className:"lv lv"+n,textContent:words+say}))}
// The library's list can be a few minutes old, so a version already running somewhere counts as out too.
const order=v=>v.split(".").reduce((n,x)=>n*1e4+ +x,0);
function newest(app){const all=[S.newest?.[app],...(app=="control-panel"?S.pis.map(p=>p.state?.system.version):[S.system.version,...S.pis.map(p=>p.state?.system.center?.version)])].filter(Boolean);return all.sort((a,b)=>order(b)-order(a))[0]}
function version(name,app,v){const top=newest(app);if(!v)return el("span",{className:"hot",textContent:name+" is older than 1.10"});
 if(order(v)<order(top))return el("span",{className:"hot",textContent:name+" "+v+", "+top+" is out"});return el("span",{className:"stat",textContent:name+" "+v+(S.newest?.[app]?", newest":"")})}
function health(id,name,s,u){const down=s.projects.filter(p=>!p.running).map(p=>p.name),use=(label,v,k)=>dig(reading(label,v+"%",[0,1,3][level(v,[75,90])],["High","","Very High"],v),`pi.${id}.${k}`),meters=[
  dig(s.chip==null?el("span",{className:"stat",textContent:"Chip --"}):chipSteps(s.model)?reading("Chip",temp(s.chip,u),level(s.chip,chipSteps(s.model)),["Warm","Hot, Slowed","Too Hot"],s.chip/.85):el("span",{className:"stat",textContent:"Chip "+temp(s.chip,u)}),`pi.${id}.chip`),
  use("Memory",s.memory,"memory"),use("Busy",s.load,"load"),use("Storage",s.disk,"disk")],bits=[tap(el("span",{className:"stat",textContent:"On for "+up(s.up)}),`pi.${id}.online`)];
 if(down.length)bits.push(tap(el("span",{className:"hot",textContent:"Stopped: "+down.join(", ")}),`pi.${id}.projects`));return el("div",{className:"pi box"},el("h2",{textContent:name}),...(s.model?[el("span",{className:"stat",textContent:shortModel(s.model)})]:[]),...bits,...(id?[version("Control panel","control-panel",s.version)]:[]),...(!id||S.system.id&&s.id==S.system.id?[version("Command center","command-center",S.system.version)]:s.center?[version("Command center","command-center",s.center.version)]:[]),el("div",{className:"meters"},...meters),...updater(id,s))}
const lasts=m=>m>=2880?Math.round(m/1440)+" days":m>=60?Math.floor(m/60)+"h"+(m%60?" "+Math.round(m%60)+"m":""):Math.round(m)+" min";
function power(){const e=S.ecoflow;$("keys").hidden=!!e;if(!e)return[];const r=e.reading,box=(name,big,small,cls,k,also)=>dig(el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),...(small?[tap(el("span",{className:"stat own-line",textContent:small}),"power."+also)]:[])),"power."+k),w=v=>v==null?"--":v+" W",watt=(name,v,k)=>dig(el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big",textContent:w(v)}),...(dayWh(k)?[el("span",{className:"stat",textContent:dayWh(k)})]:[])),"power."+k);
 const out=[el("div",{className:"pi"},el("h2",{textContent:e.name}),...(e.at?[el("span",{className:"stat",textContent:(r?"Read at ":"Last read at ")+hours(e.at)})]:[]),...(e.problem?[el("span",{className:"hot",textContent:e.problem})]:r?[]:[el("span",{className:"stat",textContent:"Waiting for the first reading"})]))];
 if(r){const low=r.battery==null?0:r.battery<=10?3:r.battery<=20?1:0,way={charging:"Charging",discharging:"In use",idle:"Idle"}[r.way]||"";
  out.push(el("div",{className:"grid three"},box("Battery",r.battery==null?"--":r.battery+"%",(low?(low==3?"Very Low. ":"Low. "):"")+way,r.battery==null?"":"lv lv"+low,"battery",way&&"way"),box(r.way=="charging"?"Full in":"Time left",r.minutes?lasts(r.minutes):"--","","","left"),watt("Power in",r.in,"in"),watt("From solar",r.solar,"solar"),watt("From the wall",r.wall,"wall"),watt("Power out",r.out,"out"),...[["AC outlets","ac"],["USB ports","usb"],["12V socket","dc"]].filter(([,k])=>r[k]!=null).map(([n,k])=>watt(n,r[k],k))))}
 return out}
const rate=b=>b==null?"--":b>=1e6?(b/1e6).toFixed(b>=1e7?0:1)+" Mbps":b>=1000?Math.round(b/1000)+" kbps":b?"Under 1 kbps":"0 kbps";
// How strong Wi-Fi has to be is our own choice: -60 dBm and up is good, below -70 is weak.
function online(name,s,error){const n=s?.network,mine=S.pis.find(p=>p.name==name&&p.state?.system==s),off=!s&&/^Not answering/.test(error||""),at="pi."+(mine?.id||0)+".",row=(...k)=>el("span",{className:"stat line"},...k),t=el("div",{className:"tile net"},tap(el("div",{className:"both"},el("b",{textContent:name}),el("span",{className:"lv lv"+(s?0:off?3:1),textContent:s?"Online":off?"Offline":"Check"})),(mine||S.pis.find(p=>p.name==name))?`pi.${(mine||S.pis.find(p=>p.name==name)).id}.online`:""));
 if(!s)t.append(row(error||""));else if(!n)t.append(row("Update Control Panel on this Pi to see its network"));else{const g=n.signal,l=g>=-60?0:g>=-70?1:3;t.append(row(n.address||"No address"),n.kind=="wifi"?tap(row("Wi-Fi ",g==null?"":el("span",{className:"lv lv"+l,textContent:["Strong","Fair","","Weak"][l]+", "+g+" dBm"})),at+"signal"):row(n.kind=="cable"?"Cable":"No connection"),tap(row("Receiving "+rate(n.down)),at+"down"),tap(row("Sending "+rate(n.up)),at+"up"))}return t}
function net(){const i=S.internet,box=(name,big,small,cls,k)=>dig(el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),el("span",{className:"stat",textContent:small})),"net."+k),own=S.system,listed=own.id&&S.pis.some(p=>p.state?.system.id==own.id);
 const why={up:"Your router still answers, so the problem is beyond it",down:"Your router does not answer either",none:"This screen's Pi has no network connection"}[i.router]||"",lasted=i.minutes==null?"":i.minutes<1?"less than a minute":lasts(i.minutes);
 return[el("div",{className:"grid three",style:"margin-top:14px"},box("Internet",i.up==null?"--":i.up?"Up":"Down",i.up==null?"Checking":i.up?"Checked every 10 seconds":why,i.up==null?"":"lv lv"+(i.up?0:3),"internet"),box("Response time",i.ms==null?"--":i.ms+" ms","Lower is better","","ms"),
  i.drop?box("Last dropped",hours(i.drop),i.over?"For "+lasted:"Still down, "+lasted+" so far","mid"):box("Last dropped","Never",i.since?"Since watching began, "+hours(i.since):"","mid")),
  el("div",{className:"grid three",style:"margin-top:12px"},...S.pis.map(p=>online(p.name,p.state?.system,p.error)),...(listed?[]:[online("This screen",own)]))]}
const mild=(c,u)=>c==null?"--":Math.round(u=="F"?c*9/5+32:c)+"\u00b0",speed=(k,u)=>k==null?"--":Math.round(u=="F"?k*.621371:k)+(u=="F"?" mph":" km/h"),myUnit=()=>unit(S.pis.find(p=>p.state)?.state.unit||"F");
function sayWeather(){const w=S.weather,r=w.reading,u=myUnit(),on=!!w.place;$("weather").hidden=!on;document.documentElement.classList.toggle("wx",on);if(on)$("weather").replaceChildren(...(r?[el("b",{textContent:mild(r.temp,u)+u}),el("span",{textContent:r.sky?" "+r.sky:""})]:["Weather"]))}
function forecast(u){const w=S.weather,r=w.reading;u=myUnit();const head=el("div",{className:"pi"},el("h2",{textContent:w.place||"No place set"}),el("span",{className:"stat",textContent:r?"Read at "+hours(w.at):w.place?(w.problem?"":"Getting the weather"):"Add a ZIP code in Settings"}),...(w.problem?[el("span",{className:"hot",textContent:w.problem})]:[]),...(gpsWords()&&!w.gps.found?[el("span",{className:"stat",textContent:"GPS: "+gpsWords()})]:[]),el("span",{className:"stat",textContent:"Weather data by Open-Meteo.com"}));
 if(!r)return[head];const box=(name,big,small)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big mid",textContent:big}),el("span",{className:"stat sky",textContent:small}));
 return[head,el("div",{className:"grid three"},dig(box("Now",mild(r.temp,u)+u,(r.sky?r.sky+", ":"")+"feels like "+mild(r.feels,u)),"weather.temp"),dig(box("Wind",speed(r.wind,u),"Gusts to "+speed(r.gusts,u)),"weather.wind"),dig(box("Humidity",r.humidity==null?"--":Math.round(r.humidity)+"%",r.sunrise&&r.sunset?"Sun "+hours(r.sunrise)+" to "+hours(r.sunset):""),"weather.humidity")),
  el("div",{className:"grid days"},...r.days.map(d=>el("div",{className:"tile"},el("span",{textContent:d.day}),el("span",{className:"big",textContent:mild(d.high,u)+" / "+mild(d.low,u)}),el("span",{className:"stat sky",textContent:(d.sky||"--")+(d.rain==null?"":", "+Math.round(d.rain)+"% rain")}))))]}
function gpsWords(){const g=S.weather.gps;return!g?"":g.found?(g.problem?g.problem+". Using the last position":"Position found"):g.problem?g.problem+(S.weather.zip?". Using the ZIP code":""):"Looking for a position"}
// A number pad, because the touch screen may have no keyboard.
let code="",padFor=null;
function pad(){$("pad-code").textContent=code.padEnd(padFor.size,"\u2013");$("pad-yes").disabled=code?code.length<padFor.size:!padFor.off;$("pad-yes").textContent=code||!padFor.off?padFor.yes:"Turn Off"}
function showPad(p){padFor=p;code=p.code||"";$("pad").setAttribute("aria-label",p.name);$("pad-say").textContent=p.say;$("pad").hidden=false;pad()}
const openPad=()=>showPad({size:5,name:"ZIP code",say:"ZIP code for weather from Open-Meteo",code:S.weather.zip,off:!!S.weather.zip,yes:"Save",wait:"Looking it up",done:v=>call("zip",{zip:v})});
$("keys-0-9").append(...["1","2","3","4","5","6","7","8","9","Clear","0","\u232b"].map(k=>{const b=el("button",{className:"btn",textContent:k,onclick(){code=k=="Clear"?"":/\d/.test(k)?(code.length<padFor.size?code+k:code):code.slice(0,-1);pad()}});if(!/\w/.test(k))b.setAttribute("aria-label","Delete");return b}));
$("pad-no").onclick=()=>{$("pad").hidden=true};
$("pad-yes").onclick=async()=>{$("pad-say").textContent=code?padFor.wait:"";$("pad-yes").disabled=true;if(await padFor.done(code))$("pad").hidden=true;else{$("pad-say").textContent=$("msg").textContent;$("msg").textContent="";pad()}};
// The thermostat. Quick taps on - and + add up, and are sent together a moment later.
let aim=null;
function heating(){const t=S.thermostat;if(!t)return[];const u=myUnit(),r=t.reading,note=(x,hot)=>el("span",{className:hot?"hot":"stat",textContent:x}),line=x=>el("p",{style:"margin:8px 4px;max-width:700px",textContent:x}),btn=(x,f,label)=>{const b=el("button",{className:"btn",textContent:x,onclick:f});if(label)b.setAttribute("aria-label",label);return b};
 const head=(name,...k)=>el("div",{className:"pi"},el("h2",{textContent:name}),...k),said=t.busy?[note(t.busy+"...")]:t.note?[note(t.note,true)]:[],acts=(...k)=>el("div",{className:"acts",style:"margin:14px 4px"},...k);
 if(!t.signed){if(!kiosk)return[head("ecobee",...said),line("Sign in on "+here()+" itself, not in this browser. On its own screen, use this tab. Without a screen, open a terminal or connect with SSH, then type:"),el("p",{style:"margin:8px 4px"},el("code",{style:"font-size:24px;font-weight:700",textContent:"pi-ecobee"})),line("Your password goes only to ecobee and is not saved.")];
  if(t.busy)return[head("ecobee",...said),line("This can take up to a minute.")];
  if(t.code)return[head("ecobee",...said),line(t.code=="text"?"ecobee sent you a text message with a code.":"Open your authenticator app for the code."),acts(btn("Enter Code",()=>showPad({size:6,name:"Verification code",say:"The six digits from "+(t.code=="text"?"the text message":"your app"),yes:"Continue",wait:"Checking",done:v=>call("thermostat-code",{code:v})})),btn("Start Over",()=>call("thermostat-logout",{})))];
  return[head("ecobee",...said),line("Sign in with your ecobee account. Apple Home stays as it is."),line("Your password goes only to ecobee and is not saved. "+here()+" keeps a sign-in that you can remove here."),acts(btn("Sign In To Ecobee",()=>openBoard({title:"Email for your ecobee account",yes:"Next",ok:v=>/^[^\s@]+@[^\s@]+$/.test(v),done:async email=>{openBoard({title:"ecobee password for "+email,secret:true,yes:"Sign In",ok:v=>v.length>0,done:v=>call("thermostat-login",{email,password:v})});return true}})))]}
 const pick=t.others.length?[el("div",{className:"acts",style:"margin:4px"},...t.others.map(o=>{const b=btn(o.name,()=>{flushAim();call("thermostat-pick",{id:o.id})},"Show "+o.name);b.setAttribute("aria-pressed",o.on);return b}))]:[];
 if(!r)return[head(t.name,...said,t.problem?note(t.problem,true):note("Reading the thermostat"))];
 if(!r.connected)return[head(t.name,note("Not connected to ecobee. Check the thermostat's Wi-Fi",true)),...pick];
 const status={heating:"Heating",cooling:"Cooling",fan:"Fan running",extra:"Extra heat running",idle:r.mode=="off"?"Off":"Idle"}[r.doing],how=r.mode=="off"?"":r.hold=="vacation"?"Vacation"+(r.until?" until "+hours(r.until):""):r.hold?(r.until=="never"?"Held until you resume the schedule":r.until?"Held until "+hours(r.until):"Held"):"On your schedule";
 const send=(what,value)=>call("thermostat",{what,value}),deg=c=>mild(c,u)+(c==null?"":u),box=(name,big,small,also)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big",textContent:big}),...(small?[tap(el("span",{className:"stat own-line",textContent:small}),"heat."+also)]:[]));
 const turn=(what,name,cls)=>{const now=aim?.what==what?aim.value:r[what],step=n=>{const b=btn(n>0?"+":"\u2212",()=>{const c=aim?.what==what?aim.value:r[what],v=u=="F"?(Math.round(c*9/5+32)+n-32)*5/9:Math.round(c*2)/2+n*.5;if(aim&&aim.what!=what)flushAim();clearTimeout(aim?.timer);aim={what,value:Math.round(Math.max(7,Math.min(33.4,v))*100)/100,timer:setTimeout(flushAim,900)};shown="";draw()},name+(n>0?" warmer":" cooler"));if(now==null)b.disabled=true;return b};
  return el("div",{className:"tile"},tap(el("span",{className:"own-line",textContent:name}),"heat."+what),el("div",{className:"steps heat"},step(-1),tap(el("span",{className:"big",textContent:now==null?"--":u=="C"?now.toFixed(1)+"\u00b0C":deg(now)}),"heat."+what,false),step(1)))};
 const T=s=>s[0].toUpperCase()+s.slice(1),row=(words,...k)=>el("div",{className:"opt wide"},tap(el("span",{textContent:words}),"heat."+words.toLowerCase()),el("div",{},...k)),choice=(what,value,on,label,name=T(value))=>{const b=btn(name,()=>send(what,value),label+": "+name);b.setAttribute("aria-pressed",on);return b};
 return[head(t.name,...said,tap(note(status),"heat.doing"),...(how?[note(how)]:[])),...(r.alert?[el("div",{className:"opt wide memo"},note(r.alert.text,true),el("div",{},btn("Dismiss",()=>call("thermostat-dismiss",{ref:r.alert.ref}),"Dismiss this message")))]:[]),...pick,el("div",{className:"grid three"},dig(box("Inside",u=="C"&&r.inside!=null?r.inside.toFixed(1)+"\u00b0C":deg(r.inside),r.humidity==null?"":"Humidity "+Math.round(r.humidity)+"%","humidity"),"heat.inside"),...(r.mode=="auto"?[turn("heat","Heat to"),turn("cool","Cool to")]:r.mode=="off"?[box("Set to","Off","No heating or cooling")]:[turn("target",r.mode=="cool"?"Cool to":"Heat to")])),
  el("div",{className:"grid opts"},row("Mode",...r.modes.map(m=>m=="off"&&r.mode!="off"?sureButton("","thermostat","Off","Tap Again To Turn Off",0,{what:"mode",value:"off"}):choice("mode",m,r.mode==m,"Mode",m=="aux"?"Aux Heat":T(m)))),
   ...(r.comforts.length?[row("Comfort",...r.comforts.map(c=>choice("comfort",c.ref,r.comfort==c.ref,"Comfort",c.name)),...(r.hold?[btn("Resume Schedule",()=>send("resume",true))]:[]))]:[]),...(r.fan?[row("Fan",choice("fan","auto",r.fan=="auto","Fan"),choice("fan","on",r.fan=="on","Fan"))]:[]))]}
// The cameras. A picture is made smaller once, then drawn wherever it shows, so big ones don't slow a Pi 3 down.
const films={};let zoomed=null,drawn="";
function film(c,where){const f=films[c.id]??={key:null,spots:{},image:null},v=f.spots[where]??=el("canvas",{width:640,height:360,className:"film"});v.setAttribute("role","img");v.setAttribute("aria-label","Latest picture from "+c.name);
 if(!c.picture){f.key=f.image=null;for(const x of Object.values(f.spots)){x.width=x.width;delete x.dataset.drawn}}else if(c.picture!=f.key){const key=f.key=c.picture;(async()=>{try{const r=await fetch("/camera/"+c.id);if(!r.ok)throw 0;const image=await createImageBitmap(await r.blob(),{resizeWidth:960,resizeQuality:"medium"});if(f.key!=key)return;f.image?.close();f.image=image;for(const x of Object.values(f.spots))show(x,image)}catch{if(f.key==key)setTimeout(()=>{if(f.key==key)f.key=null;shown=""},5000)}})()}
 function show(x,i){x.width=i.width;x.height=i.height;x.getContext("2d").drawImage(i,0,0);x.dataset.drawn=1}
 if(f.image&&!v.dataset.drawn)show(v,f.image);return v}
function cameras(){const a=S.arlo;if(!a)return[];const note=(x,hot)=>el("span",{className:hot?"hot":"stat",textContent:x}),line=x=>el("p",{style:"margin:8px 4px;max-width:700px",textContent:x}),head=(...k)=>el("div",{className:"pi"},el("h2",{textContent:"Arlo"}),...k),said=a.busy?[note(a.busy+"...")]:a.note?[note(a.note,true)]:[];
 const ssh=()=>el("p",{style:"margin:8px 4px"},el("code",{style:"font-size:24px;font-weight:700",textContent:"pi-arlo"})),acts=(...k)=>el("div",{className:"acts",style:"margin:14px 4px"},...k),btn=(x,f)=>el("button",{className:"btn",textContent:x,onclick:f});
 if(a.code&&kiosk){const app=a.code=="app",where=a.code=="text"?"text message":"email";
  return[head(...said),line(app?"Arlo asked for your approval in its app. Approve it there, then tap Continue.":a.code=="text"?"Arlo sent a text message with a code.":"Arlo sent an email with a code, to the address of this Arlo account."),line("It asks for this now and then, to be sure it's you."),acts(app?btn("Continue",()=>call("arlo-code",{})):btn("Enter Code",()=>showPad({size:6,name:"Verification code",say:"The six digits from Arlo's "+where,yes:"Continue",wait:"Checking",done:v=>call("arlo-code",{code:v})})),btn(app?"Ask Again":"Send A New Code",()=>call("arlo-resend",{})),btn("Start Over",()=>call("arlo-logout",{})))]}
 if(!a.signed){if(!kiosk)return[head(...said),line("Sign in on "+here()+" itself, not in this browser. On its own screen, use this tab. Without a screen, open a terminal or connect with SSH, then type:"),ssh(),line("Use a second Arlo account that you shared your cameras with.")];
  if(a.busy)return[head(...said),line("This can take up to a minute.")];
  return[head(...said),line("Use a second Arlo account that you shared your cameras with. Your main one could get signed out of the Arlo app."),line("Arlo has no other way to stay signed in, so "+here()+" saves the password in a private file. Signing out deletes it."),el("div",{className:"acts",style:"margin:14px 4px"},el("button",{className:"btn",textContent:"Sign In To Arlo",onclick:()=>openBoard({title:"Email for your second Arlo account",yes:"Next",ok:v=>/^[^\s@]+@[^\s@]+$/.test(v),done:async email=>{openBoard({title:"Arlo password for "+email,secret:true,yes:"Sign In",ok:v=>v.length>0,done:v=>call("arlo-login",{email,password:v})});return true}})}))]}
 const ask=!a.asks?[]:kiosk?[acts(btn("Get A New Code",()=>call("arlo-resend",{})))]:[line("On "+here()+"'s own screen, use this tab to enter one. Without a screen, open a terminal or connect with SSH, then type:"),ssh()];
 const grid=el("div",{className:"cams"},...a.cameras.map(c=>{const v=S.settings.live=="all"?lives[c.id]:null,[words,hot]=v?[v.say,!v.on]:told(c),b=el("button",{className:"shot",onclick:()=>{zoomed=c.id;if(able(c))goLive(c.id);full()}},film(c,"page"),...(v?.on&&c.id!=zoomed?[v.video]:[]),el("span",{className:"under"},el("b",{textContent:c.name}),el("span",{className:v?.on&&v.shown?"live":hot?"hot":"stat",textContent:words||(c.picture?"":"No picture yet")})));b.setAttribute("aria-label",c.name+(words?", "+words:"")+". Open full screen");return b}));
 const fine=kiosk&&a.live&&!a.problem&&!said.length;  // then the pictures get all the room
 return[...(fine?[]:[head(...said,a.problem?note(a.problem,true):note(a.live?"Connected":"Connecting"))]),...ask,...(S.settings.live=="all"&&a.live&&a.cameras.some(c=>lives[c.id]&&!lives[c.id].on)?[acts(btn("Go Live Again",()=>{for(const id in lives)if(!lives[id].on)delete lives[id];redraw()}))]:[]),...(!a.cameras.length&&a.all.length?[line("Every camera is hidden. To show one, tap Settings, then turn it on.")]:[]),grid]}
// What to know about a camera in a few words, and whether it is trouble.
function told(c){const low=c.battery!=null&&c.battery<=20&&!c.charging,power=c.battery==null?"":"Battery "+c.battery+"%"+(c.charging?", charging":low?", low":""),bad=c.off?"Switched off in the Arlo app":c.online===false?"Not connected":c.note;return bad?[bad,true]:c.taking?["Taking a picture..."]:[[c.at&&hours(c.at),power].filter(Boolean).join(" \u00b7 "),low]}
// All of them on one screen: as many next to each other as makes the pictures largest.
function spread(){const g=document.querySelector("#cameras .cams"),n=g?.children.length;if(!n)return false;const gap=8,W=g.clientWidth,H=document.querySelector("main").getBoundingClientRect().bottom-8-g.getBoundingClientRect().top;let best=0,columns=1;for(let c=1;c<=n;c++){const r=Math.ceil(n/c),w=Math.min((W-gap*(c-1))/c,(H-gap*(r-1))/r*16/9);if(w>best){best=w;columns=c}}best=Math.floor(best);g.style.gridTemplateColumns=`repeat(${columns},${best}px)`;g.style.setProperty("--shot",best+"px");return true}
// Live video. It ends by itself after a while, because it drains the battery of the camera.
const WATCH=5*60e3,lives={};let player=null,early=false,queue=Promise.resolve(),sound=false;try{sound=localStorage.sound=="on"}catch{}
const getPlayer=()=>player??=new Promise((yes,no)=>{const s=el("script",{src:"/dash.min.js",onload:()=>yes(window.dashjs),onerror:()=>{player=null;s.remove();no(Error("The video player is missing. Update Command center again to get it."))}});document.head.append(s)});
const redraw=()=>{shown="";if(S){draw();fit()}},able=c=>S.arlo.live&&!c.off&&c.online!==false;
function goLive(id,turn){if(lives[id]?.on)return lives[id];const video=el("video",{className:"film",muted:true,playsInline:true,disableRemotePlayback:true}),v=lives[id]={on:true,video,say:"Starting live video..."};let settle;v.settled=new Promise(f=>settle=f);
 const say=(words,on)=>{if(lives[id]!=v)return;Object.assign(v,{say:words,on:on==true});if(!v.on)end();settle();redraw()},end=()=>{v.on=false;settle();clearTimeout(v.timer);video.remove();try{v.dash?.reset()}catch{}v.dash=null},fail=why=>{if(v.on)say("No live video: "+why)};
 v.stop=()=>{delete lives[id];end()};
 video.addEventListener("playing",()=>{if(!v.on||v.shown)return;v.shown=true;video.classList.add("on");try{v.quiet=!v.dash.getTracksFor("audio").length}catch{}clearTimeout(v.timer);v.timer=setTimeout(()=>say("Live video paused to save the battery"),WATCH);say("Live",true)});
 video.addEventListener("pause",()=>{if(v.on&&!video.muted){video.muted=true;video.play().catch(()=>{});redraw()}});  // some browsers want a tap before each sound
 (async()=>{try{await turn;if(!v.on)return;v.timer=setTimeout(()=>fail("the camera may be busy or out of reach"),60000);const dash=await getPlayer();if(!v.on)return;const r=await fetch("/arlo-live",{method:"POST",headers:{"X-Panel":"1"},body:JSON.stringify({id})});if(!r.ok)throw Error((await r.json()).error.replace(/\.$/,""));if(!v.on)return;
  const d=v.dash=dash.MediaPlayer().create();d.updateSettings({debug:{logLevel:0},streaming:{utcSynchronization:{enabled:false},timeShiftBuffer:{calcFromSegmentTimeline:true},manifestRequestTimeout:40000,buffer:{bufferTimeAtTopQuality:8,bufferToKeep:4}}});
  d.on("error",e=>{const x=e.error||{},code=x.code??"";fail([32,33,34].includes(code)||/codec|supported/i.test(x.message||"")?"this browser can't play the camera's video format (code "+code+")":"the video stopped (code "+code+")")});
  d.initialize(video,"/live/"+id+"/start.mpd",true)}catch(e){fail(e instanceof TypeError?"the Command Center is not answering":e.message)}})();return v}
// Which cameras are live: only the one on the whole screen, or all of them if this Pi is set to that. Each waits for the one before, so they don't all start at once.
function tend(){const a=S?.arlo,here=a?.signed&&!$("view-cameras").hidden&&!document.hidden&&!(kiosk&&S.screen?.asleep),all=here&&S.settings.live=="all",keep=!here?[]:a.cameras.filter(c=>all||c.id==zoomed).map(c=>c.id);
 for(const id in lives)if(!keep.includes(id))lives[id].stop();
 if(here&&!early){early=true;getPlayer().catch(()=>{})}  // loading it takes a Pi 3 a few seconds
 if(all)for(const c of a.cameras)if(!lives[c.id]&&able(c)){const v=goLive(c.id,queue);queue=queue.then(()=>Promise.race([v.settled,new Promise(f=>setTimeout(f,12000))]))}
 for(const id in lives){const v=lives[id],loud=sound&&id==zoomed&&v.shown&&!v.quiet;if(v.on&&v.video.muted==loud)v.video.muted=!loud}}
// One camera on the whole screen.
function full(){tend();const box=$("full"),c=$("view-cameras").hidden?null:S?.arlo?.signed&&S.arlo.cameras.find(c=>c.id==zoomed);if(!c){zoomed=null;if(!box.hidden){box.hidden=true;box.replaceChildren();drawn=""}return}
 const [words,hot]=told(c),a=S.arlo,shut=()=>{const id=zoomed;zoomed=null;full();redraw();[...document.querySelectorAll("#cameras .shot")][a.cameras.findIndex(x=>x.id==id)]?.focus({preventScroll:true})},opened=box.hidden;
 const v=lives[c.id],key=JSON.stringify([c,a.live,v?.say,v?.on,v?.shown,v?.video.muted]);if(!opened&&box.dataset.key==key)return;box.dataset.key=key;
 if(opened){const take=el("button",{className:"btn",id:"full-take"}),close=el("button",{className:"btn",id:"full-shut",textContent:"Close",onclick:shut});box.replaceChildren(el("div",{id:"full-film",onclick:shut}),el("div",{id:"full-bar"},el("span",{},el("b",{}),el("span",{})),take,el("button",{className:"btn",id:"full-sound"}),el("button",{className:"btn",id:"full-live",textContent:"Go Live"}),close));box.hidden=false;close.focus({preventScroll:true})}
 box.setAttribute("aria-label",c.name);const seen=[film(c,"full"),...(v?.on?[v.video]:[])],now=$("full-film").children;if(now.length!=seen.length||seen.some((x,i)=>x!=now[i]))$("full-film").replaceChildren(...seen);
 const [name,say]=$("full-bar").firstChild.children;name.textContent=c.name;const battery=c.battery==null?"":" \u00b7 Battery "+c.battery+"%";say.className=v?(v.on?(v.shown?"live":"stat"):"hot"):hot?"hot":"stat";say.textContent=v?v.say+(v.shown||!v.on?battery:""):words||(c.picture?"":"No picture yet");$("full-live").hidden=!!v?.on||!able(c);$("full-live").onclick=()=>{goLive(c.id);full()};
 const loud=$("full-sound");loud.hidden=!(v?.on&&v.shown);loud.disabled=!!v?.quiet;loud.textContent=v?.quiet?"No Sound":v?.video.muted?"Turn Sound On":"Turn Sound Off";loud.onclick=()=>{sound=v.video.muted;try{localStorage.sound=sound?"on":"off"}catch{}v.video.muted=!sound;full()};
 const take=$("full-take");take.textContent=c.taking?"Taking...":"New Picture";take.hidden=!!v?.on;take.disabled=c.taking||!able(c);for(const[e,k]of[[name,"state"],[say,"battery"]]){e.onclick=e.onkeydown=null;for(const x of["role","tabindex","aria-label"])e.removeAttribute(x);if(k!="battery"||e.textContent.includes("Battery"))tap(e,`cam.${c.id}.${k}`)}
 take.onclick=()=>{if(S.settings.live!="all")delete lives[c.id];call("arlo-picture",{id:c.id})}}
addEventListener("visibilitychange",()=>{full()});
addEventListener("keydown",e=>{if(e.key=="Escape"&&!$("full").hidden)$("full-shut").click()});
async function flushAim(){const a=aim;if(!a)return;clearTimeout(a.timer);await call("thermostat",{what:a.what,value:a.value});if(aim===a){aim=null;shown="";draw();fit()}}
function dish(){const d=S.starlink;if(!d)return[];const r=d.reading,note=(t,hot)=>el("span",{className:hot?"hot":"stat",textContent:t}),head=(...k)=>el("div",{className:"pi"},el("h2",{textContent:"Starlink"}),...k);
 if(!r)return[head(!d.problem?note("Looking for the dish"):d.problem=="away"?note("The dish can't be reached",true):note("The dish answered in a way this version doesn't understand. Its software may have changed.",true)),
  ...(d.problem=="away"?[el("p",{style:"margin:8px 4px;max-width:640px",textContent:"Connect "+(S.system.host||"this Pi")+" to the dish's own Wi-Fi or router. The readings then show up here by themselves."})]:[])];
 const box=(name,big,small,cls,k)=>dig(el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),...(small?[el("span",{className:"stat",textContent:small})]:[])),"dish."+k),share=v=>v==null?"--":v+"%";
 return[head(note("On for "+up(r.uptime)),...(r.software?[note("Software "+r.software)]:[]),...r.notes.map(t=>note(t)),...r.alerts.map(t=>note(t,true))),
  el("div",{className:"grid three"},box("Starlink",r.online?"Online":"Offline",r.why||"","lv lv"+(r.online?0:3),"online"),box("Receiving",rate(r.down),"In use right now","mid","down"),box("Sending",rate(r.up),"In use right now","mid","up"),
   box("Response time",r.ms==null?"--":r.ms+" ms","Lower is better","","ms"),box("Lost right now",share(r.lost),"Test signals without an answer","","lost"),box("Blocked view",share(r.blocked),r.blocked_now?"Something is in the way now":"Of the sky the dish looks at",r.blocked_now?"lv lv3":"","blocked"))]}
// The Pi's own screen never scrolls. Everything shrinks a little until it fits, but buttons keep their size.
// If that is not enough, the rest goes on another page. Phones and tablets scroll as usual.
const SMALLEST=innerHeight<400?.6:.7,kiosk=location.hostname=="localhost",fitted={};document.documentElement.classList.toggle("fit",kiosk);
function blocks(box){return[...box.children].flatMap(e=>e.hidden||!e.getClientRects().length?[]:e.matches(".grid,.menu,.area,section,#pis,#power,#network,#starlink,#thermostat,#cameras,#forecast,#charts,#list")?blocks(e):[e])}
let measured="";
function tabs(){const key=[$("tabs").textContent,$("tabs").className.replace("long","").trim(),$("tabs").offsetWidth,document.documentElement.dataset.theme].join("|");if(key==measured)return;measured=key;const all=[...$("tabs").children].filter(b=>b.offsetWidth),l=$("tabs").classList;l.remove("long");l.toggle("long",all.some(b=>b.scrollWidth>b.clientWidth+1||b.getBoundingClientRect().right>innerWidth||innerWidth>700&&parseFloat(getComputedStyle(b).fontSize)<12))}
function fit(){if(!kiosk||resting)return;tabs();const main=document.querySelector("main"),v=document.querySelector(".view:not([hidden])");if(v.id=="view-home"){$("pages").classList.remove("on");$("cards").style.height=main.getBoundingClientRect().bottom-8-$("cards").getBoundingClientRect().top+"px";return}if(v.id=="view-calendar"){v.style.setProperty("--z",1);$("pages").classList.remove("on");$("calendar").style.height=main.getBoundingClientRect().bottom-8-$("calendar").getBoundingClientRect().top+"px";return}if(v.id=="view-charts"&&spot()?.k){v.style.setProperty("--z",1);$("pages").classList.remove("on");$("charts").style.height=main.getBoundingClientRect().bottom-8-$("charts").getBoundingClientRect().top+"px";document.querySelector("#charts .plot")?.redo?.();return}$("charts").style.height="";if(v.id=="view-cameras"){v.style.setProperty("--z",1);if(spread()){$("pages").classList.remove("on");v.querySelectorAll(".away").forEach(e=>e.classList.remove("away"));return}}const f=fitted[v.id+(v.id=="view-settings"?area:"")]??={z:1,page:0,since:0};
 const room=()=>main.getBoundingClientRect().bottom-8-v.getBoundingClientRect().top,tall=()=>v.getBoundingClientRect().height,at=z=>{v.style.setProperty("--z",z);return tall()<=room()+.5};
 v.querySelectorAll(".away").forEach(e=>e.classList.remove("away"));$("pages").classList.remove("on");
 // Growing back waits a while, so the text does not keep changing size.
 let z=Date.now()-f.since>20000?1:f.z;while(!at(z)&&z>SMALLEST)z=Math.max(SMALLEST,Math.round((z-.03)*100)/100);
 if(z<f.z||z==1)f.since=z<1?Date.now():0;f.z=z;if(at(z)){f.page=0;return}
 $("pages").classList.add("on");const all=blocks(v),space=room();
 const split=z=>{v.style.setProperty("--z",z);const spot=all.map(e=>e.getBoundingClientRect()),pages=[];let page=null,top=0,extra=0,title=null;
  all.forEach((e,i)=>{const head=e.matches(".pi,.part"),end=spot[head&&all[i+1]?.matches(".tile,.row")?i+1:i].bottom;
   if(!page||end-top+extra>space&&!(!head&&page.length==1&&page[0]===title)){const again=page&&!head&&title!=null&&e.matches(".tile");
    page=again?[title]:[];pages.push(page);extra=again?spot[title].height+18*z:12*z;top=spot[i].top}
   if(head)title=i;page.push(i)});return pages};
 // The largest text that needs no more pages than the smallest text does.
 const few=split(SMALLEST).length;let pages;z=1;while((pages=split(z)).length>few&&z>SMALLEST)z=Math.max(SMALLEST,Math.round((z-.03)*100)/100);
 f.page=Math.min(f.page,pages.length-1);const show=new Set(pages[f.page]);all.forEach((e,i)=>e.classList.toggle("away",!show.has(i)));
 while(!at(z)&&z>.4)z=Math.round((z-.03)*100)/100;  // one part alone can still be too tall
 $("page").textContent="Page "+(f.page+1)+" of "+pages.length;$("back").disabled=!f.page;$("next").disabled=f.page==pages.length-1;
 $("back").onclick=()=>{f.page--;fit()};$("next").onclick=()=>{f.page++;fit()}}
// On the Pi's own screen, a swipe turns the page too.
let from=null;addEventListener("touchstart",e=>{const t=e.touches[0];from=kiosk&&e.touches.length==1&&$("pages").classList.contains("on")&&!e.target.closest("#level,.over,#pad,#full")?[t.clientX,t.clientY]:null},{passive:true});
addEventListener("touchend",e=>{if(!from)return;const t=e.changedTouches[0],x=t.clientX-from[0],y=t.clientY-from[1];from=null;if(Math.abs(x)>70&&Math.abs(x)>2*Math.abs(y)){const b=$(x<0?"next":"back");if(!b.disabled)b.click()}},{passive:true});
addEventListener("resize",()=>{for(const k in fitted)fitted[k].since=0;fit()});document.fonts?.ready.then(fit);
const first=()=>{for(const k in fitted)fitted[k].page=0};
// Where you are in Settings, and the pages you came through. The Settings button opens what goes with the page you are on.
let area="menu",trail=[],searched=0;
const AREAS=["menu","pis","wifi","screen","page"];
function openArea(a,from){a={network:"wifi",starlink:"menu"}[a]||a;if(!kiosk&&(a=="wifi"||a=="screen"))a="menu";from=a=="menu"?[]:from||["menu"];area=a;trail=from;shown="";if(S)options(myUnit());for(const k of AREAS)$("area-"+k).hidden=k!=(AREAS.includes(a)?a:"page");crumb();first();if(a=="wifi"&&S?.wifi&&!S.wifi.busy&&Date.now()-searched>20000){searched=Date.now();call("wifi-scan",{})}else fit()}
function crumb(){$("crumb").classList.toggle("top",area=="menu");const say=k=>k=="menu"?"Settings":S&&topics().find(([t])=>t==k)?.[1]||"",back=trail.at(-1);$("topic").textContent=say(area);$("up").hidden=!back;$("up").textContent="\u2039 "+(back=="menu"?"All Settings":back?say(back):"")}
$("up").onclick=()=>{openArea(trail.at(-1),trail.slice(0,-1));scrollTo(0,0)};
const VIEWS=["home","pis","power","network","starlink","thermostat","cameras","weather","calendar","charts","settings"];
// With widgets, the home page takes the place of the row of tabs.
let tab="pis",before="pis",widgets=false;try{widgets=localStorage.layout=="widgets"}catch{}
const place=()=>location.hash.slice(1);
const shows=v=>!$("tab-"+v)?.hidden&&(v!="home"||widgets);
function view(){const on=VIEWS.find(v=>place().split("/")[0]==v&&shows(v)&&(v!="charts"||spot()))||(widgets?"home":S?.tabs?.find(shows)||"pis"),extra=on=="settings";if(!extra)tab=on;if(!extra&&on!="weather"&&on!="calendar"&&on!="charts")before=on;for(const v of VIEWS){$("view-"+v).hidden=v!=on;$("tab-"+v)?.setAttribute("aria-selected",v==on)}
 document.documentElement.classList.toggle("widgets",widgets);document.documentElement.classList.toggle("inside",widgets&&on!="home");full();$("settings").lastChild.textContent=extra?"Done":"Settings";$("settings").classList.toggle("done",extra);$("home").hidden=extra&&tab=="home";$("tab-"+on)?.scrollIntoView({inline:"center",block:"nearest"});$("crumb").hidden=!extra;title();if(on=="calendar"&&S){month=picked=own=null;calendar()}if(on=="charts"){loadChart()}fit()}
function title(){const on=VIEWS.find(v=>!$("view-"+v).hidden),named=widgets&&on!="home";$("day").disabled=named;$("day").setAttribute("aria-label",named?nameOf(on,true):(S?.date||"")+". Calendar");$("day").textContent=on=="charts"&&widgets?nameOf(backTo(spot()?.g||"net"),true):widgets&&on!="home"?nameOf(on,true):S?.date||""}
const go=v=>{history.pushState(null,"","#"+v);first();view();scrollTo(0,0)};
for(const v of VIEWS)if($("tab-"+v))$("tab-"+v).onclick=()=>go(v);
$("settings").onclick=()=>{if($("settings").classList.contains("done"))return go(tab);openArea(tab=="home"?"menu":tab);go("settings")};$("now").onclick=()=>{openArea("clock");go("settings")};$("day").onclick=()=>go($("view-calendar").hidden?"calendar":before);$("weather").onclick=()=>go($("view-weather").hidden?"weather":before);
// A widget grows into its page, and the page shrinks back into it. One plain box moves, so a Pi 3 can keep up.
function grow(v,open){const c=$("card-"+v),from=open&&c?.getBoundingClientRect();go(open?v:"home");
 const small=from||c?.getBoundingClientRect();if(!small?.width||matchMedia("(prefers-reduced-motion:reduce)").matches||!$("grow").animate)return;
 const top=document.querySelector("header").getBoundingClientRect().bottom,w=innerWidth,h=innerHeight-top,g=$("grow");Object.assign(g.style,{left:0,top:top+"px",width:w+"px",height:h+"px"});g.hidden=false;
 const at={transform:`translate(${small.left}px,${small.top-top}px) scale(${small.width/w},${small.height/h})`,opacity:1},full={transform:"none",opacity:1};
 g.getAnimations().forEach(x=>x.cancel());g.animate(open?[at,{...full,offset:.65},{transform:"none",opacity:0}]:[{...full,opacity:.9},{...at,offset:.75},{...at,opacity:0}],{duration:open?300:260,easing:"ease-out"}).onfinish=()=>{g.hidden=true}}
$("home").onclick=()=>{const v=VIEWS.find(v=>!$("view-"+v).hidden);grow(v=="charts"&&spot()?backTo(spot().g):v,false)};
// Charts, in three steps: a trend on each widget and reading, the chart of one reading, and a closer look at one day or a few hours.
// T has the last 24 hours of everything, for the small ones. seenChart has what the open chart needs.
let T=null,seenChart=null,range=86400,face="chart",compare=false,cursor=null;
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
const known=k=>!!T?.series[k],toChart=k=>{const on=VIEWS.find(v=>!$("view-"+v).hidden);if(on!="charts")cameFrom=on;openChart(groupOf(k)+"/"+k)};
// The page a chart was opened from, or else the one its reading belongs to.
let cameFrom="";const backTo=g=>cameFrom&&shows(cameFrom)?cameFrom:homeOf(g);
// Makes a reading open its chart, with a small line next to its number when there is room.
function dig(e,k,small=true){if(!known(k))return e;e.classList.add("dig");e.tabIndex=0;e.setAttribute("role","button");e.setAttribute("aria-label",e.textContent+". Open its chart");e.onclick=x=>{x.stopPropagation();toChart(k)};e.onkeydown=x=>{if(x.key=="Enter"||x.key==" "){x.preventDefault();x.stopPropagation();toChart(k)}};
 const big=e.querySelector(":scope>.big"),t=small&&big&&T.series[k].v&&trend([k]);if(t&&S.settings.trends!==false){const i=el("i",{innerHTML:t}),w=el("div",{className:"withline"});big.replaceWith(w);w.append(big,i)}return e}
// The same for words in a line, which get a small arrow. They can be inside a tile that opens another chart.
const tap=(e,k,arrow=true)=>{if(!known(k))return e;dig(e,k,false).classList.add("tap");if(arrow)e.classList.add("arrow");return e};
async function past(path=""){const r=await fetch("/history"+path);if(!r.ok)throw 0;return r.json()}
let asked=0;
async function trends(){if(document.hidden||resting||!S)return;asked=Date.now();try{const t=await past();if(!t.series||!Object.keys(t.series).length){setTimeout(trends,30000);return}T=t;shown="";for(const c of $("cards").children)c.dataset.key="";draw();fit()}catch{}}
// Where you are: charts/group/reading, or charts/group/reading/from-to for a closer look.
const spot=()=>{const[v,g,k,z]=place().split("/");return v=="charts"&&k&&(g.startsWith("pi.")||GROUPS[g])?{g,k,zoom:z?.split("-").map(Number)}:null};
function openChart(path){cursor=null;if(path.split("/").length<4)face="chart";go("charts/"+path)}
const span=s=>{if(s.zoom)return s.zoom;const now=Math.floor(Date.now()/1000);return[now-range,now]};
let listAt=0;  // where the list of changes starts
async function loadChart(){if(spot()&&S&&Date.now()-asked>60000)await trends();const s=spot();if(!s||!T||!S)return;const[a,b]=span(s),kind=T.series[s.k]?.kind,keys=[s.k,...(kind=="state"?[]:mates(s.k)),...(s.g.startsWith("pi.")&&known(s.g+".online")&&!s.k.endsWith(".online")?[s.g+".online"]:[])],id=[place(),range,compare].join();
 if(seenChart?.id!=id){listAt=0;if(seenChart)$("charts").style.opacity=.5}
 try{const d=await past(`/${a}/${b}/720/${keys.join(",")}`);if(id!=[place(),range,compare].join())return;seenChart={id,a,b,...d};drawChart()}catch{if(!seenChart||seenChart.id!=id){seenChart=null;$("charts").replaceChildren(whereBar(s),el("p",{className:"hot",style:"margin:8px 4px",textContent:"The history could not be read. It tries again in a minute."}))}}$("charts").style.opacity="";fit()}
const piColor=g=>{const i=S.pis.findIndex(p=>"pi."+p.id==g);return i<0||i>7?"var(--soft)":`var(--s${i+1})`};
const mates=k=>{const p=/^pi\.\w+\.(\D\w*)$/.exec(k);return p?(compare?S.pis.map(x=>`pi.${x.id}.${p[1]}`).filter(x=>x!=k&&known(x)):[]).slice(0,7):(WITH[k]||[]).filter(known)};
const toggle=(words,on,f,label)=>{const b=el("button",{className:"btn",textContent:words,onclick:f});b.setAttribute("aria-pressed",on);if(label)b.setAttribute("aria-label",label);return b};
function whereBar(s,...more){const up=el("button",{className:"btn up",textContent:"\u2039 "+(s.zoom?"Back":s.g.startsWith("pi.")?groupName(s.g):nameOf(backTo(s.g),true)),onclick(){s.zoom?openChart(s.g+"/"+s.k):go(backTo(s.g))}}),name=T?.series[s.k]?.name||"",short=kiosk||innerWidth<700;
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
function drawChart(){const s=spot(),box=$("charts");if(!s||!seenChart||!T)return;const kept=scrollY;box.className="one";
 if(!T.series[s.k]||!seenChart.series[s.k]){box.replaceChildren(whereBar(s),el("div",{className:"tile sheet"},el("p",{className:"stat",textContent:"There is no history of this reading any more."})));return}
 (T.series[s.k].kind=="state"?oneState:oneNumber)(s,box);if(!kiosk)scrollTo(0,kept)}
const sayWhen=t=>seenChart.b-seenChart.a>8*DAY?dayAt(t):dayAt(t,{weekday:"short"})+" "+clockAt(t);
function ticks(lo,hi,n,kind){const raw=(hi-lo)/n,steps=kind=="minutes"?[15,30,60,120,240,480,720,1440,2880,5760]:null;let step;if(steps)step=steps.find(x=>x>=raw)||raw;else{const p=10**Math.floor(Math.log10(raw));step=[1,2,2.5,5,10].find(x=>x*p>=raw*.999)*p}const out=[];for(let v=Math.floor(lo/step+1e-6)*step;v<hi+step*.999;v+=step)out.push(Math.abs(v)<step/1e6?0:v);return out}
function times(a,b,wide){const week=b-a>2*DAY&&b-a<9*DAY&&wide/7>34,n=wide/(b-a>2*DAY?58:66),step=week?DAY:[900,1800,3600,7200,10800,14400,21600,43200,DAY,2*DAY,5*DAY,7*DAY,10*DAY].find(x=>(b-a)/x<=n)||10*DAY,out=[];if(step<DAY){for(let t=midnight(a);t<=b;t+=step)if(t>=a)out.push([t,clockAt(t)])}else for(let i=0,t;(t=midnight(a,i))<=b;i+=step/DAY)if(t>=a)out.push([t,week?dayAt(t,{weekday:"short"}):dayAt(t)]);return out}
function limitsOf(k){const last=k.split(".").at(-1);if(last=="chip"){const p=S.pis.find(p=>k.startsWith("pi."+p.id+".")),st=chipSteps(p?p.state?.system.model:S.system.model);return st?[[st[1],"Slows down"]]:[]}return last=="disk"||last=="memory"?[[90,"Very high"]]:last=="battery"?[[20,"Low"]]:[]}
function oneNumber(s,box){const m=T.series[s.k],K=myKind(m.kind),to=K.to||(v=>v),more=Object.keys(seenChart.series).filter(k=>k!=s.k&&seenChart.series[k].points),main=seenChart.series[s.k].points,long=seenChart.b-seenChart.a>2*DAY,all=[s.k,...more];
 const order=/^pi\./.test(s.k)?S.pis.map(p=>"pi."+p.id):null,color=k=>!more.length?"var(--link)":order?piColor(groupOf(k)):`var(--s${1+[...all].sort().indexOf(k)})`,label=k=>order?groupName(groupOf(k)):T.series[k].name;
 let lo=[0,Infinity],hi=[0,-Infinity],sum=0;for(const p of main){sum+=p[2];if(p[1]<lo[1])lo=[p[0],p[1]];if(p[3]>hi[1])hi=[p[0],p[3]]}
 const cell=(name,v,when)=>el("div",{className:"tile"},el("span",{textContent:name}),el("b",{textContent:shown1(m.kind,v)}),el("span",{className:"stat",textContent:when||"\u00a0"}));
 const power=m.kind=="watts",total=power&&energy(main),there=power&&main.reduce((n,p)=>n+lasted(p),0),whole=Math.min(seenChart.b,seenChart.now)-seenChart.a,frame=s.zoom?"":"In "+(range==DAY?"24 hours":range/DAY+" days"),amount=n=>n>=2*DAY?Math.round(n/DAY*10)/10+" days":Math.round(n/360)/10+" hours";
 const canCompare=order&&S.pis.filter(p=>known(`pi.${p.id}.${s.k.split(".")[2]}`)).length>1,tools=[...(power?[el("div",{className:"seg"},...[["Watts",false],["Wh",true]].map(([t,on])=>toggle(t,asWh==on,()=>{asWh=on;cursor=null;face="chart";drawChart();fit()},on?"Show energy in watt hours":"Show power in watts")))]:[]),...(canCompare&&!(kiosk&&s.zoom)?[toggle(kiosk?"Compare":"Compare Pis",compare,()=>{compare=!compare;cursor=null;loadChart()})]:[]),...(kiosk&&long&&main.length?[toggle("By Hour",face=="hours",()=>{face=face=="hours"?"chart":"hours";drawChart();fit()})]:[])];
 const sub=s.zoom?el("span",{className:"stat",textContent:s.zoom[1]-s.zoom[0]>40000?dayAt(seenChart.a,{weekday:"long",month:"long",day:"numeric"}):dayAt(seenChart.a)+", "+clockAt(seenChart.a)+" to "+clockAt(seenChart.b)}):null;
 const out=[whereBar(s,...(sub?[sub]:[]),...tools)];
 if(!main.length){box.replaceChildren(...out,el("div",{className:"tile sheet"},el("p",{className:"stat",textContent:"Nothing was recorded in this time."})));return}
 out.push(el("div",{className:"sums"+(power?" five":"")},...(power?[cell("Energy",null,there<whole*.95?"Recorded "+amount(there)+" of "+amount(whole):frame)]:[]),s.zoom?cell("Average",sum/main.length):cell("Now",m.last),s.zoom?cell("Change",null):cell("Average",sum/main.length),cell("Low",lo[1],sayWhen(lo[0])),cell("High",hi[1],sayWhen(hi[0]))));
 if(power)out.at(-1).children[0].children[1].textContent=wh(total);
 if(s.zoom){const d=to(main.at(-1)[2])-to(main[0][2]),c=out.at(-1).children[power?2:1];c.children[1].textContent=(d>0?"+":d<0?"\u2212":"")+K.say(Math.abs(d));c.children[2].textContent="Start to end"}
 const read=el("div",{className:"read"}),plot=el("div",{className:"plot",tabIndex:0}),chart=el("div",{className:"tile sheet"},read,plot);plot.setAttribute("role","img");plot.setAttribute("aria-label",`${m.name}: average ${shown1(m.kind,sum/main.length)}, low ${shown1(m.kind,lo[1])}, high ${shown1(m.kind,hi[1])}. Use the arrow keys to read it`);
 const on=s.g+".online",state=seenChart.series[on]?.events;if(state?.some(e=>e[1]!="Online"&&e[1]!=null))chart.append(el("div",{className:"bars strip",title:"Online"}));
 if(kiosk&&face=="hours"&&long)out.push(byHour(s,main,m));else out.push(chart);
 if(!kiosk&&long)out.push(byHour(s,main,m),byDay(s,main,m));box.replaceChildren(...out);if(!chart.isConnected)return;
 if(power&&asWh)return energyBars(s,plot,read,main,total);
 // The big chart is drawn at its real size, so its text stays sharp.
 plot.redo=()=>{const W=plot.clientWidth,H=plot.clientHeight;if(!W||!H)return;const conv=l=>l.map(p=>[p[0],...p.slice(1).map(to)]),lists=all.map(k=>conv(seenChart.series[k].points)),r0=reach(m.kind,all.map(k=>seenChart.series[k].points)),limits=limitsOf(s.k).filter(([v])=>v<=r0[1]+8&&v>=r0[0]-8);
  let[r1,r2]=[to(r0[0]),to(r0[1])];for(const[v]of limits){r1=Math.min(r1,to(v));r2=Math.max(r2,to(v))}const ys=K.top&&r2>=100?[0,25,50,75,100]:ticks(r1,r2,Math.max(2,Math.min(5,Math.floor(H/55))),m.kind);if(K.zero&&ys[0]<0)ys.shift();const y1=ys[0],y2=ys.at(-1),L=8+Math.max(...ys.map(v=>K.say(v).length))*7.6,B=22,x=t=>L+(t-seenChart.a)/(seenChart.b-seenChart.a)*(W-L-6),y=v=>8+(1-(v-y1)/(y2-y1))*(H-B-8);
  let g=ys.map(v=>`<path class="g" d="M${L} ${y(v).toFixed(1)}H${W}"/><text x="${L-8}" y="${(y(v)+4.5).toFixed(1)}" text-anchor="end">${K.say(v)}</text>`).join("");for(const[t,w]of times(seenChart.a,seenChart.b,W-L)){const at=x(t);if(at<L+14||at>W-18)continue;g+=`<text x="${at.toFixed(1)}" y="${H-4}" text-anchor="middle">${w}</text>`}
  for(const[v,w]of limits)g+=`<path class="lim" d="M${L} ${y(to(v)).toFixed(1)}H${W}"/><text x="${W-4}" y="${(y(to(v))-6).toFixed(1)}" text-anchor="end">${w}, ${K.say(to(v))}</text>`;
  lists.forEach((l,i)=>{g+=`<g style="--c:${color(all[i])}">${line(l,x,y,seenChart.step,!more.length&&"band")}</g>`});
  plot.innerHTML=`<svg viewBox="0 0 ${W} ${H}">${g}<g class="mark"></g></svg>`;
  const strip0=chart.querySelector(".bars");if(strip0){const b=strip(state,seenChart.a,seenChart.b,"bars");b.style.marginLeft=L+"px";b.style.marginRight="6px";strip0.replaceWith(b)}
  const near=t=>{let best=null;for(const p of main)if(!best||Math.abs(p[0]-t)<Math.abs(best[0]-t))best=p;return best};
  const mark=()=>{const g=plot.querySelector(".mark"),p=cursor!=null&&near(cursor);if(!p){g.innerHTML="";const keys=[...(power&&kiosk&&innerHeight<=400?[el("b",{textContent:wh(total)})]:[]),...(more.length?all.map(k=>el("span",{className:"key",style:"--c:"+color(k),textContent:label(k)})):[el("span",{className:"key",textContent:"Average"}),...(seenChart.step>=300?[el("span",{className:"key block",style:"--c:color-mix(in srgb,var(--link) 35%,transparent)",textContent:"Low to high"})]:[])])];read.replaceChildren(...keys,...(innerWidth>500?[el("span",{className:"stat",textContent:"Touch the chart to read it"})]:[]));return}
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
  const mark=()=>{for(const e of plot.querySelectorAll(".wh"))e.classList.toggle("off",on!=null&&e.dataset.i!=on);const q=bars[on];if(!q){read.replaceChildren(...(kiosk&&innerHeight<=400?[el("b",{textContent:wh(total)})]:[]),el("span",{className:"key block",style:"--c:var(--link)",textContent:"Energy each "+each}),...(innerWidth>500?[el("span",{className:"stat",textContent:"Touch a bar to read it"})]:[]));return}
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
 const names=[...by].sort((a,b)=>b[1]-a[1]),bar=strip(ev,seenChart.a,seenChart.b);bar.style.height=kiosk?"44px":"64px";const axis=el("div",{style:"position:relative;height:18px"});for(const[t,w]of times(seenChart.a,seenChart.b,Math.min(innerWidth,1200)-60)){const at=(t-seenChart.a)/(seenChart.b-seenChart.a)*100;if(at>3&&at<96)axis.append(el("span",{className:"stat",style:`position:absolute;left:${at}%;transform:translateX(-50%);white-space:nowrap;font-size:13px`,textContent:w}))}
 const rows=pieces(ev,seenChart.a,end).filter(p=>p[2]!=null).reverse(),fits=kiosk?Math.max(2,Math.floor((innerHeight-290)/41)):60,room=rows.length>fits&&kiosk?Math.max(1,fits-1):fits;listAt=Math.min(listAt,Math.max(0,Math.ceil(rows.length/room)-1)*room);
 const turnTo=(words,n,off)=>el("button",{className:"btn small",textContent:words,disabled:off,onclick(){listAt=n;drawChart();fit()}});
 const zoomTo=(f)=>openChart(`${s.g}/${s.k}/${midnight(f)}-${midnight(f,1)}`),long=seenChart.b-seenChart.a>2*DAY,sub=s.zoom?[el("span",{className:"stat",textContent:dayAt(seenChart.a,{weekday:"long",month:"long",day:"numeric"})})]:[];
 box.replaceChildren(whereBar(s,...sub),el("div",{className:"sums"},...names.slice(0,kiosk?3:4).map(([v,n])=>el("div",{className:"tile"},el("span",{className:"key block",style:"--c:"+stateColor(v),textContent:v}),el("b",{textContent:share(n)}),el("span",{className:"stat",textContent:said(n)})))),el("div",{className:"tile sheet"},bar,axis,el("div",{className:"grow"},el("table",{className:"days-by"},el("tbody",{},...rows.slice(listAt,listAt+room).map(([f,t,v])=>el("tr",long?{onclick:()=>zoomTo(f)}:{},el("td",{},el("span",{className:"key block",style:"--c:"+stateColor(v),textContent:v})),el("td",{textContent:f<=seenChart.a?"Since before":dayAt(f,innerWidth<600?undefined:{weekday:"short",month:"short",day:"numeric"})+", "+clockAt(f)}),el("td",{textContent:t>=seenChart.now-3?"Now, "+said(t-f):said(t-f)}))))),...(rows.length>room?[el("div",{style:"display:flex;align-items:center;gap:10px;margin:8px 6px 0"},turnTo("\u2039 Newer",listAt-room,!listAt),el("span",{className:"stat",style:"flex:1;text-align:center",textContent:`${listAt+1} to ${Math.min(rows.length,listAt+room)} of ${rows.length}`}),turnTo("Older \u203a",listAt+room,listAt+room>=rows.length))]:[]))))}
addEventListener("resize",()=>document.querySelector("#charts .plot")?.redo?.());
setInterval(()=>{if(document.hidden||resting)return;if(spot()&&!spot().zoom)loadChart()},60000);setInterval(trends,300000);
// What each widget says: one main thing, then a few lines. Trouble comes first.
const CARDS={
 pis(){const all=S.pis,own=!all.length,list=(own?[{name:here(),state:{system:S.system,devices:[],unit:"F"}}]:all).map(p=>{const s=p.state?.system;if(!s)return{n:3,name:p.name,say:/^Not answering/.test(p.error||"")?"Offline":/^(Reboot|Updat|Connect)/.test(p.error||"")?p.error.split(/[. ]/)[0]:"Check"};
   const hot=chipSteps(s.model)&&s.chip!=null?level(s.chip,chipSteps(s.model)):0,full=[["Storage",s.disk],["Memory",s.memory],["Busy",s.load]].map(([k,v])=>[k,v,[0,1,3][level(v,[75,90])]]).sort((a,b)=>b[2]-a[2])[0],down=s.projects.filter(x=>!x.running)[0],open=p.state.devices.find(d=>d.kind=="contact"&&d.value);
   return down?{n:3,name:p.name,say:down.name+" stopped"}:hot>1||hot&&hot>=full[2]?{n:hot,name:p.name,say:temp(s.chip,unit(p.state.unit))}:full[2]?{n:full[2],name:p.name,say:full[0]+" "+full[1]+"%"}:open?{n:1,name:p.name,say:open.name+" open"}:{n:0,name:p.name,say:s.chip==null?"Online":temp(s.chip,unit(p.state.unit))}});
  const up=all.filter(p=>p.state).length,rows=list.map((x,i)=>({...x,i,c:!own&&all.length>1&&known(`pi.${all[i].id}.chip`)?piColor("pi."+all[i].id):""})).sort((a,b)=>b.n-a.n||a.i-b.i),most=rows.length>3?2:3;
  return{name:"Raspberry Pis",main:own?"1 online":up==all.length?(up==1?"1 online":"All "+up+" online"):up+" of "+all.length+" online",long:true,lv:own||up==all.length?0:3,lines:[...rows.slice(0,most).map((x,i)=>[[x.name,x.say],"lv lv"+x.n,i>1?"less":"",x.c]),...(rows.length>most?[["And "+(rows.length-most)+" more","","less"]]:[])]}},
 power(){const e=S.ecoflow,r=e?.reading,w=v=>v==null?"--":v+" W";if(!r)return{name:"EcoFlow",main:"--",lines:[[!e?"Tap to set it up":e.problem?"Can't be reached":"Waiting for a reading",e?.problem?"hot":""]]};const n=r.battery==null?0:r.battery<=10?3:r.battery<=20?1:0;
  return{name:"EcoFlow",main:r.battery==null?"--":r.battery+"%",lv:n,bar:r.battery,lines:[e.problem?["Last read at "+hours(e.at),"hot"]:[({charging:"Charging",discharging:"In use",idle:"Idle"}[r.way]||"")+(r.minutes?", "+lasts(r.minutes)+(r.way=="charging"?" to full":" left"):"")],["In "+w(r.in)+", out "+w(r.out),"","less"]]}},
 network(){const i=S.internet;return{name:"Internet",main:i.up==null?"--":i.up?"Up":"Down",lv:i.up==null?null:i.up?0:3,lines:[[i.up==null?"Checking":i.up?i.ms==null?"":"Response "+i.ms+" ms":{up:"The router still answers",down:"The router is down too",none:"No network connection"}[i.router]||"",i.up===false?"hot":""],[i.drop?"Dropped "+hours(i.drop).replace(/^[TY]o?(?=\w*day)/,x=>x.toLowerCase()):"No drops seen","","less"]]}},
 starlink(){const d=S.starlink,r=d?.reading;if(!r)return{name:"Starlink",main:"--",lines:[[d?.problem?"The dish can't be reached":"Looking for the dish",d?.problem?"hot":""]]};
  return{name:"Starlink",main:r.online?"Online":"Offline",lv:r.online?0:3,long:true,lines:[...(r.alerts[0]||r.blocked_now?[[r.alerts[0]||"Something is in the way","hot"]]:[]),["\u2193 "+rate(r.down)],["\u2191 "+rate(r.up),"","less"]]}},
 thermostat(){const t=S.thermostat,r=t?.reading,u=myUnit(),say=(x,hot)=>({name:"Thermostat",main:"--",lines:[[x,hot?"hot":""]]});if(!t?.signed)return say("Tap to sign in");if(!r)return t.problem?say("Can't be reached",true):say("Reading it");if(!r.connected)return say("Not connected",true);const deg=c=>mild(c,u);
  return{name:"Thermostat",main:deg(r.inside)+(r.inside==null?"":u),lines:[...(r.alert?[["It has a message","hot"]]:[]),[{heating:"Heating",cooling:"Cooling",fan:"Fan running",extra:"Extra heat running",idle:r.mode=="off"?"Off":"Idle"}[r.doing]||""],...(r.mode=="off"?[]:[[r.mode=="auto"?"Set to "+deg(r.heat)+" to "+deg(r.cool):"Set to "+deg(r.target),"","less"]])]}},
 cameras(){const a=S.arlo,say=(x,hot)=>({name:"Cameras",main:"--",lines:[[x,hot?"hot":""]]});if(!a?.signed)return say("Tap to sign in");if(!a.cameras.length)return a.all.length?say("All hidden"):a.problem?say("Can't be reached",true):say("Connecting");
  const pictured=a.cameras.filter(c=>c.picture),low=a.cameras.filter(c=>c.battery!=null&&c.battery<=20&&!c.charging)[0],gone=a.cameras.filter(c=>c.online===false)[0],newest=pictured.reduce((x,c)=>!x||(c.newest||0)>(x.newest||0)?c:x,null),trouble=a.problem?"Can't be reached":gone?gone.name+" not connected":low?low.name+" battery "+low.battery+"%":"";
  if(!pictured.length)return{name:"Cameras",main:a.cameras.length+(a.cameras.length==1?" camera":" cameras"),long:true,lines:[[trouble||"No pictures yet",trouble?"hot":""]]};
  return{name:"Cameras",films:pictured.slice(0,pictured.length<4?pictured.length:4).map(c=>({id:c.id,name:c.name,picture:c.picture})),lines:[[trouble||(newest.at?newest.name+", "+hours(newest.at):newest.name),trouble?"hot":""]]}}};
const LINES={pis:()=>S.pis.length?S.pis.map(p=>`pi.${p.id}.chip`):["pi.0.chip"],power:()=>["power.battery"],network:()=>["net.ms"],starlink:()=>["dish.down"],thermostat:()=>["heat.inside"]};
// The lines of the Pis go between their names and what they say, and are left out where those meet.
function between(b){const t=b.querySelector(":scope>.trend:has(.own)"),R=b.getBoundingClientRect(),f=R.width/b.offsetWidth;if(!t||!f)return;let a=.35*R.width,z=.7*R.width;for(const p of b.querySelectorAll(".pair")){const n=p.firstChild.getBoundingClientRect(),v=p.lastChild.getBoundingClientRect();if(!n.width)continue;a=Math.max(a,n.right-R.left+8*f);z=Math.min(z,v.left-R.left-8*f)}t.style.left=a/f+"px";t.style.width=Math.max(0,z-a)/f+"px";t.style.visibility=z-a<36*f?"hidden":""}
const spaced=new ResizeObserver(all=>all.forEach(e=>between(e.target)));
// The widgets stay in place and only what they say changes, so a tap is never lost.
function cards(){const list=S.tabs.filter(shows),box=$("cards");if([...box.children].map(c=>c.dataset.v).join()!=list.join())box.replaceChildren(...list.map(v=>{const b=el("button",{className:"tile card",id:"card-"+v,onclick:()=>grow(v,true)});b.dataset.v=v;if(v=="pis")spaced.observe(b);return b}));
 box.className="n"+list.length+(list.length%2?" odd":"");
 for(const v of list){const c=CARDS[v](),b=$("card-"+v),key=JSON.stringify([c,S.names?.[v]]);b.classList.toggle("first",v=="pis");if(b.dataset.key==key)continue;b.dataset.key=key;
  if(c.films){b.replaceChildren(el("span",{className:"films f"+c.films.length},...c.films.map(x=>film(x,"card"))),el("span",{className:"over-film"},el("span",{className:"name"},icon(v),S.names?.[v]||c.name),el("span",{className:"lines"},el("span",{className:c.lines[0][1]||"stat",textContent:c.lines[0][0]}))));continue}
  const lines=S.settings.trends!==false&&LINES[v]&&trend(LINES[v]().filter(known));b.innerHTML=lines||"";b.append(el("span",{},el("span",{className:"name"},icon(v),S.names?.[v]||c.name||NAMES[v]),el("span",{className:"main"+(c.long?" long":"")+(c.lv==null?"":" lv lv"+c.lv),textContent:c.main}),...(c.bar==null?[]:[el("span",{className:"bar lv"+c.lv},el("i",{style:"width:"+Math.max(2,Math.min(100,c.bar))+"%"}))]),
   el("span",{className:"lines"},...c.lines.filter(l=>l[0]).map(([x,cls,less,c])=>Array.isArray(x)?el("span",{className:"pair "+(less||"")},el("span",{textContent:x[0],...(c?{className:"mine",style:"--c:"+c}:{})}),el("span",{className:cls,textContent:x[1]})):el("span",{className:(cls||"stat")+" "+(less||""),textContent:x})))));if(v=="pis")between(b)}}
onhashchange=view;view();let again=null;try{again=JSON.parse(sessionStorage.area);sessionStorage.removeItem("area")}catch{}openArea(...(again?.[0]||["menu"]));if(again)tab=again[1];
function draw(){if(S.locked)return location.reload();if(S.version!=(window.V??=S.version))return location.reload();$("host").textContent=S.system.host||"";$("now").textContent=hours(S.time);$("now").setAttribute("aria-label",hours(S.time)+". Clock settings");title();dimmer();paint();if(reopen())return;if(resting)return rest();sayWeather();if(!$("view-calendar").hidden)calendar();const key=JSON.stringify([S.newest,S.all,S.pis,S.system.chip,S.system.memory,S.system.load,S.system.disk,S.system.update,S.system.app,S.settings,S.ecoflow,S.internet,S.starlink,S.weather,S.wifi,S.thermostat,S.arlo,S.system.network,S.tabs,S.names,S.boot,S.beta,S.screen?.level]);if(key==shown)return;shown=key;const flip=widgets!=(S.settings.layout=="widgets");if(flip){widgets=!widgets;tab=widgets?"home":S.tabs.find(shows)||"pis";try{localStorage.layout=widgets?"widgets":"tabs"}catch{}}const kids=everyone();let u=unit("F");
 for(const p of S.pis){if(!p.state){kids.push(el("div",{className:"pi"},el("h2",{textContent:p.name}),el("span",{className:"hot",textContent:p.error})));continue}
  u=unit(p.state.unit);kids.push(health(p.id,p.name,p.state.system,u));if(p.state.devices.length)kids.push(el("div",{className:"grid"},...p.state.devices.map(d=>tile(p,d,u))))}
 if(!S.pis.length)kids.push(el("p",{style:"margin:16px 4px",textContent:"No Pis yet. Tap Settings to add one."}));
 if(!S.system.id||!S.pis.some(p=>p.state?.system.id==S.system.id))kids.push(health(0,"This screen",S.system,u));$("pis").replaceChildren(...kids);$("power").replaceChildren(...power());$("network").replaceChildren(...net());$("starlink").replaceChildren(...dish());$("thermostat").replaceChildren(...heating());full();const filmed=JSON.stringify([S.arlo,S.settings.live,S.settings.clock,here(),zoomed,...Object.entries(lives).map(([k,v])=>[k,v.say,v.on,v.shown])]);if(filmed!=drawn){drawn=filmed;$("cameras").replaceChildren(...cameras())}$("forecast").replaceChildren(...forecast(u));
 const hide={power:!S.settings.power,network:!S.settings.network,starlink:!S.settings.starlink,thermostat:!S.settings.thermostat,cameras:!S.settings.cameras},change=Object.keys(hide).filter(v=>$("tab-"+v).hidden!=hide[v]);for(const v of change)$("tab-"+v).hidden=hide[v];const order=S.tabs.join(),moved=order!=$("tabs").dataset.order;if(moved){$("tabs").dataset.order=order;$("tabs").append(...S.tabs.map(t=>$("tab-"+t)))}
 {const n=1+Object.values(hide).filter(h=>!h).length;$("tabs").classList.toggle("four",n>3);$("tabs").classList.toggle("five",n>4);
  // The text of the tabs gets smaller as their names get longer, and goes on two lines when that is not enough.
  const names=S.tabs.filter(t=>!hide[t]).map(t=>nameOf(t)),all=names.join("").length*.585;for(const t of S.tabs)$("tab-"+t).textContent=nameOf(t);$("tabs").style.setProperty("--w",Math.max(all,20));}options(u);crumb();if(widgets)cards();if(change.length||moved||flip)view();
 $("list").replaceChildren(...S.pis.map((p,i)=>{const move=(by,sign,words)=>{const m=el("button",{className:"btn move",textContent:sign,disabled:!S.pis[i+by],onclick:()=>call("move-pi",{id:p.id,by})});m.setAttribute("aria-label","Move "+p.name+" "+words);return m},off=!p.state&&/^Not answering/.test(p.error||""),edit=el("button",{className:"btn",textContent:"Edit",onclick:()=>openSheet(p)});edit.setAttribute("aria-label","Edit "+p.name);
  return el("div",{className:"row"},el("span",{},el("b",{textContent:p.name}),el("span",{className:"lv lv"+(p.state?0:off?3:1),textContent:p.state?"Online":off?"Offline":"Check"}),el("br"),el("span",{className:"stat",textContent:[p.state?.system.model&&shortModel(p.state.system.model),p.address.replace(/:8080$/,"")].filter(Boolean).join(", ")})),el("div",{className:"acts moves"},...(S.pis.length>1?[move(-1,"\u2191","up"),move(1,"\u2193","down")]:[]),edit))}));
 if(!S.pis.length)$("list").append(el("p",{style:"margin:14px 4px",textContent:"No Pis yet. Install Control panel on a Pi, then add it here with the address and password it shows."}))}
// One sheet both adds and edits a Pi. On the Pi's own screen, its fields open the keyboard above.
let editing=null,sureRemove=false;
function openSheet(p){editing=p||null;sureRemove=false;$("f").reset();$("sheet-title").textContent=p?"Edit "+p.name:"Add A Pi";$("name").value=p?.name||"";$("address").value=p?p.address.replace(/:8080$/,""):"";$("password").placeholder=p?"Leave empty to keep it":"";$("password").required=!p;$("sheet-remove").hidden=!p;$("sheet-remove").textContent="Remove";$("sheet-remove").classList.remove("sure");$("sheet-yes").textContent=p?"Save":"Add";$("sheet-yes").disabled=false;
 tell(p?(p.state?limits(p.state.system,unit(p.state.unit)):p.error):"Control panel shows the address and password when you install it.");$("sheet").hidden=false}
const tell=(t,hot)=>{$("sheet-say").textContent=t;$("sheet-say").className=hot?"hot":"stat"},failed=()=>{tell($("msg").textContent,true);$("msg").textContent=""};
$("add").onclick=()=>openSheet();$("sheet-no").onclick=()=>{$("sheet").hidden=true;$("f").reset()};
$("sheet-remove").onclick=async()=>{if(!sureRemove){sureRemove=true;$("sheet-remove").textContent="Tap Again To Remove";$("sheet-remove").classList.add("sure");return}if(await call("remove-pi",{id:editing.id}))$("sheet-no").onclick();else failed()};
$("f").noValidate=kiosk;
$("f").onsubmit=async e=>{e.preventDefault();const q=Object.fromEntries(new FormData($("f")));if(!q.name.trim()||!q.address.trim()||!editing&&!q.password)return tell("Fill in every field first.",true);tell("Looking for it");$("sheet-yes").disabled=true;const ok=await call(editing?"edit-pi":"add-pi",{...q,...(editing?{id:editing.id}:{})});$("sheet-yes").disabled=false;if(ok)$("sheet-no").onclick();else failed()};
if(kiosk)for(const[id,title]of[["name","Name"],["address","Address, such as garage.local or 192.168.1.20"],["password","Control panel password"]]){const e=$(id);e.readOnly=true;e.onclick=()=>openBoard({title,text:e.value,secret:id=="password",ok:()=>true,done:v=>{e.value=v.trim();return true}});e.onkeydown=k=>{if(k.key=="Enter"){k.preventDefault();e.onclick()}}}
// Dims after a while without a touch. The touch that wakes the screen presses nothing else.
let touched=Date.now();for(const e of["pointerdown","pointermove","keydown"])addEventListener(e,()=>{touched=Date.now()},{capture:true,passive:true});
const wake=()=>{touched=Date.now();slept=0;if(resting){resting=false;$("rest").hidden=true;scenery();draw();fit()}if(S.screen?.asleep)call("sleep",{on:false})};for(const i of["asleep","rest"]){$(i).onclick=wake;$(i).onpointerup=()=>setTimeout(wake,80)}
addEventListener("keydown",e=>{if(!resting&&!(kiosk&&S?.screen?.asleep))return;e.preventDefault();e.stopImmediatePropagation();wake()},true);
// Everything that needs a look, the worst first. While the internet is down, what depends on it is not listed too.
function troubles(){if(offline)return[[3,"Command Center is not answering"]];const all=[],say=(n,words)=>all.push([n,words]),down=S.internet?.up===false,far=(name,problem)=>{if(problem&&!down)say(1,name+" can't be reached")},own=S.system.id&&S.pis.some(p=>p.state?.system.id==S.system.id);
 for(const p of[...S.pis,...(own?[]:[{name:here(),state:{system:S.system,devices:[],unit:"F"}}])]){const s=p.state?.system;if(!s){if(!/^(Reboot|Updat|Connect)/.test(p.error||""))say(3,p.name+(/^Not answering/.test(p.error||"")?" is offline":" needs a look"));continue}
  for(const x of s.projects)if(!x.running)say(3,x.name+" stopped on "+p.name);const steps=chipSteps(s.model);if(steps&&s.chip!=null&&level(s.chip,steps)>1)say(3,p.name+" is hot, "+temp(s.chip,unit(p.state.unit)));if(s.disk>=90)say(3,p.name+" storage is "+s.disk+"% full");if(s.memory>=90)say(1,p.name+" memory is "+s.memory+"% full");for(const d of p.state.devices)if(d.kind=="contact"&&d.value)say(1,d.name+" is open")}
 if(down&&shows("network"))say(3,"The internet is down");
 if(shows("power")&&S.ecoflow){const e=S.ecoflow,r=e.reading;far("EcoFlow",e.problem);if(r?.battery!=null&&r.battery<=20&&r.way!="charging")say(r.battery<=10?3:1,"EcoFlow battery is at "+r.battery+"%")}
 if(shows("starlink")&&S.starlink){const r=S.starlink.reading;if(!r){if(S.starlink.problem)say(1,"The Starlink dish can't be reached")}else{if(!r.online)say(3,"Starlink is offline");for(const x of r.alerts)say(1,"Starlink: "+x);if(r.blocked_now)say(1,"Something is in the way of Starlink")}}
 if(shows("thermostat")&&S.thermostat?.signed){const t=S.thermostat,r=t.reading;far("The thermostat",t.problem);if(r&&!r.connected)say(1,"The thermostat is not connected");if(r?.alert)say(1,"The thermostat has a message")}
 if(shows("cameras")&&S.arlo?.signed){far("Arlo",S.arlo.problem);for(const c of S.arlo.cameras){if(c.online===false)say(1,c.name+" is not connected");else if(c.battery!=null&&c.battery<=20&&!c.charging)say(1,c.name+" battery is at "+c.battery+"%")}}
 return all.sort((a,b)=>b[0]-a[0])}
// ---- The calendar: US holidays, worked out from the rules, so no list has to be kept up to date. ----
const midday=(y,m,d)=>new Date(y,m,d,12),nth=(y,m,day,n)=>{const first=midday(y,m,1);return midday(y,m,1+(day-first.getDay()+7)%7+(n-1)*7)},lastOf=(y,m,day)=>{const end=midday(y,m+1,0);return midday(y,m,end.getDate()-(end.getDay()-day+7)%7)},plus=(d,n)=>midday(d.getFullYear(),d.getMonth(),d.getDate()+n),dayKey=d=>d.getFullYear()*10000+(d.getMonth()+1)*100+d.getDate();
function easter(y){const a=y%19,b=y/100|0,c=y%100,d=b>>2,e=b%4,g=(8*b+13)/25|0,h=(19*a+b-d-g+15)%30,i=c>>2,k=c%4,l=(32+2*e+2*i-h-k)%7,m=(a+11*h+22*l)/451|0,n=h+l-7*m+114;return midday(y,(n/31|0)-1,n%31+1)}
// true: a federal holiday, when banks and post offices close.
const holidays=y=>[[midday(y,0,1),"New Year's Day",true],[nth(y,0,1,3),"Martin Luther King Jr. Day",true],[midday(y,1,14),"Valentine's Day"],[nth(y,1,1,3),"Presidents' Day",true],[nth(y,2,0,2),"Clocks go forward"],[midday(y,2,17),"St. Patrick's Day"],[easter(y),"Easter"],[nth(y,4,0,2),"Mother's Day"],[lastOf(y,4,1),"Memorial Day",true],[midday(y,5,19),"Juneteenth",true],[nth(y,5,0,3),"Father's Day"],[midday(y,6,4),"Independence Day",true],[nth(y,8,1,1),"Labor Day",true],[nth(y,9,1,2),"Columbus Day, Indigenous Peoples' Day",true],[midday(y,9,31),"Halloween"],[nth(y,10,0,1),"Clocks go back"],[midday(y,10,11),"Veterans Day",true],[nth(y,10,4,4),"Thanksgiving",true],[midday(y,11,24),"Christmas Eve"],[midday(y,11,25),"Christmas Day",true],[midday(y,11,31),"New Year's Eve"]].sort((a,b)=>a[0]-b[0]);
const holidaysOn=d=>holidays(d.getFullYear()).filter(([x])=>dayKey(x)==dayKey(d)).map(x=>x[1]);
let pretend=null;const today=()=>pretend||new Date();
// Which scene the clock screen shows on a day: a holiday, some of them from a few days before, or else the season.
function sceneOf(d){const y=d.getFullYear(),k=dayKey(d),from=(a,b)=>k>=dayKey(a)&&k<=dayKey(b),on=n=>holidays(y).find(x=>x[1]==n)[0],thanks=on("Thanksgiving"),egg=easter(y);
 for(const[key,a,b]of[["newyear",midday(y,11,31),midday(y,11,31)],["newyear",midday(y,0,1),midday(y,0,1)],["valentine",midday(y,1,10),midday(y,1,14)],["flag",on("Presidents' Day"),on("Presidents' Day")],["easter",plus(egg,-5),egg],["patrick",midday(y,2,14),midday(y,2,17)],["flag",on("Memorial Day"),on("Memorial Day")],["juneteenth",midday(y,5,19),midday(y,5,19)],["fourth",midday(y,6,2),midday(y,6,4)],["flag",on("Labor Day"),on("Labor Day")],["halloween",midday(y,9,18),midday(y,9,31)],["flag",midday(y,10,11),midday(y,10,11)],["thanks",plus(thanks,-3),thanks],["christmas",midday(y,11,1),midday(y,11,26)]])if(from(a,b))return key;
 return["winter","winter","spring","spring","spring","summer","summer","summer","fall","fall","fall","winter"][d.getMonth()]}
// ---- The scenes. Each draws what stands still once, and returns what draws the moving part at a time t, in seconds. ----
const SCENES=(()=>{const R=Math.random,TAU=Math.PI*2,sin=Math.sin,cos=Math.cos,many=(n,f)=>Array.from({length:n},(_,i)=>f?f(i):[R(),R(),R(),R()]),hash=n=>{const x=sin(n*127.1+3.7)*43758.5453;return x-Math.floor(x)};
 const sky=(c,w,h,...k)=>{const g=c.createLinearGradient(0,0,0,h);k.forEach((x,i)=>g.addColorStop(i/(k.length-1),x));c.fillStyle=g;c.fillRect(0,0,w,h)},glow=(c,x,y,r,color)=>{const g=c.createRadialGradient(x,y,0,x,y,r);g.addColorStop(0,color);g.addColorStop(1,color.slice(0,7)+"00");c.fillStyle=g;c.fillRect(x-r,y-r,r*2,r*2)};
 const disc=(c,x,y,r,color)=>{c.fillStyle=color;c.beginPath();c.arc(x,y,r,0,TAU);c.fill()},oval=(c,x,y,a,b,color,turn=0)=>{c.fillStyle=color;c.beginPath();c.ellipse(x,y,a,b,turn,0,TAU);c.fill()},shape=(c,color,...p)=>{c.fillStyle=color;c.beginPath();p.forEach(([x,y],i)=>i?c.lineTo(x,y):c.moveTo(x,y));c.closePath();c.fill()},at=(c,x,y,turn,size,f)=>{c.save();c.translate(x,y);c.rotate(turn);c.scale(size,size);f();c.restore()};
 const stars=(c,w,h,n,to=.6)=>{for(let i=0;i<n;i++)disc(c,R()*w,R()*h*to,.4+R()*.9,`rgba(235,240,255,${.25+R()*.6})`)};
 const moon=(c,x,y,r,color="#f2ecd8")=>{glow(c,x,y,r*4.5,"#cdd8ff38");disc(c,x,y,r,color);for(const[a,b,s]of[[-.35,-.25,.2],[.3,.15,.26],[-.1,.45,.14],[.35,-.45,.11]])disc(c,x+a*r,y+b*r,s*r,"#00000014")};
 const heart=(c,color)=>{c.fillStyle=color;c.beginPath();c.moveTo(0,.9);c.bezierCurveTo(-1.5,-.1,-.85,-1.1,0,-.4);c.bezierCurveTo(.85,-1.1,1.5,-.1,0,.9);c.fill()};
 const star=(c,x,y,r,color,n=5,inner=.4)=>{c.fillStyle=color;c.beginPath();for(let i=0;i<n*2;i++){const a=i*Math.PI/n-Math.PI/2,q=i%2?r*inner:r;c.lineTo(x+cos(a)*q,y+sin(a)*q)}c.fill()};
 // A pine with snow on its branches.
 const fir=(c,x,y,s,color,snow)=>{c.fillStyle="#2a1b14";c.fillRect(x-s*.035,y-s*.12,s*.07,s*.14);for(let i=3;i>=0;i--){const top=y-s+i*s*.2,half=s*(.13+i*.07),low=top+s*.33;shape(c,color,[x,top],[x+half,low],[x-half,low]);if(snow){c.fillStyle=snow;c.beginPath();c.moveTo(x,top);c.lineTo(x+half*.55,top+s*.18);c.quadraticCurveTo(x+half*.25,top+s*.14,x+half*.1,top+s*.21);c.quadraticCurveTo(x-half*.2,top+s*.12,x-half*.5,top+s*.17);c.fill()}}};
 const fall=(p,t,w,h,speed,sway)=>{const y=(p[1]*(h+60)+t*speed*(.6+p[2]*.8))%(h+60)-30;return[p[0]*w+sin(t*(.4+p[3]*.6)+p[0]*20)*sway,y]};
 const snowfall=(w,h)=>{const all=many(Math.min(170,Math.round(w*h/5200)));return(c,t)=>{all.forEach((p,i)=>{const near=i%3,[x,y]=fall(p,t,w,h,[22,38,62][near],[8,14,24][near]);disc(c,x,y,[1,1.7,2.8][near],["#ffffff80","#ffffffb8","#ffffffdd"][near])})}};
 const pumpkin=(c,x,y,s,face)=>{for(const[a,b,k]of[[-.62,.42,"#a84a0c"],[.62,.42,"#a84a0c"],[-.34,.46,"#c85e12"],[.34,.46,"#c85e12"],[0,.44,"#e07520"]])oval(c,x+a*s,y-s*.6,b*s,s*.6,k);c.strokeStyle="#4c6a24";c.lineWidth=s*.15;c.lineCap="round";c.beginPath();c.moveTo(x,y-s*1.15);c.quadraticCurveTo(x,y-s*1.4,x+s*.2,y-s*1.45);c.stroke();if(face)carve(c,x,y,s,"#2a0d02")};
 const carve=(c,x,y,s,color)=>{for(const k of[-1,1])shape(c,color,[x+k*s*.36,y-s*.95],[x+k*s*.56,y-s*.66],[x+k*s*.18,y-s*.66]);shape(c,color,[x,y-s*.68],[x+s*.1,y-s*.54],[x-s*.1,y-s*.54]);c.fillStyle=color;c.beginPath();c.moveTo(x-s*.62,y-s*.48);c.quadraticCurveTo(x,y-s*.3,x+s*.62,y-s*.48);c.quadraticCurveTo(x+s*.4,y-s*.1,x+s*.2,y-s*.14);c.lineTo(x+s*.16,y-s*.26);c.lineTo(x,y-s*.24);c.lineTo(x-s*.06,y-s*.1);c.quadraticCurveTo(x-s*.45,y-s*.12,x-s*.62,y-s*.48);c.fill()};
 const leaf=(c,color)=>{c.fillStyle=color;c.beginPath();c.moveTo(0,-1);c.bezierCurveTo(.75,-.55,.7,.35,0,.8);c.bezierCurveTo(-.7,.35,-.75,-.55,0,-1);c.fill();c.strokeStyle="#0003";c.lineWidth=.1;c.beginPath();c.moveTo(0,-.8);c.lineTo(0,1.25);c.stroke()};
 const maple=(c,color)=>{c.fillStyle=color;c.beginPath();for(const[x,y]of[[0,-1.1],[.22,-.6],[.5,-.75],[.45,-.3],[1,-.35],[.75,0],[.9,.2],[.35,.45],[.4,.7],[.06,.6],[.06,1.1],[-.06,1.1],[-.06,.6],[-.4,.7],[-.35,.45],[-.9,.2],[-.75,0],[-1,-.35],[-.45,-.3],[-.5,-.75],[-.22,-.6]])c.lineTo(x,y);c.fill()};
 const LEAVES=["#d9541e","#e88a1a","#c23a1c","#efb02e","#a8501c"],leaves=(w,h,n)=>{const all=many(Math.min(46,n||Math.round(w*h/15000)));return(c,t)=>all.forEach((p,i)=>{const[x,y]=fall(p,t,w,h,34,46);at(c,x,y,sin(t*(.7+p[3])+i)*1.4+i,Math.min(w,h)*(.012+p[2]*.014),()=>{c.scale(.45+.55*Math.abs(cos(t*(.8+p[2])+i)),1);(i%2?maple:leaf)(c,LEAVES[i%5])})})};
 const fallLand=(c,w,h)=>{sky(c,w,h,"#160d1f","#4a2030","#7a3a1c");const s=Math.min(w,h);glow(c,w*.5,h*.86,s*.9,"#ff9a3c40");ridge(c,w,h,.82,.08,"#4a2418",.8);ridge(c,w,h,.9,.06,"#341710",2.2);const tree=(x,y,z,k)=>{c.strokeStyle="#1d0f0a";c.lineCap="round";for(const[a,b,l]of[[0,-1,.1],[-.28,-1.1,.05],[.3,-1.15,.05]]){c.lineWidth=z*l;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo(x,y-z*.5,x+a*z,y+b*z);c.stroke()}for(let i=0;i<46;i++){const q=R()*TAU,r=Math.sqrt(R())*z*.62;disc(c,x+cos(q)*r,y-z*1.25+sin(q)*r*.78,z*(.07+R()*.09),LEAVES[(i+k)%5]+(i%3?"cc":"88"))}};
  tree(w*.07,h*.97,s*.36,0);tree(w*.94,h*.96,s*.42,2);tree(w*.2,h*.92,s*.17,1);tree(w*.8,h*.91,s*.15,3);ridge(c,w,h,.975,.03,"#1f0d08",.3)};
 const skyline=(c,w,h,dark)=>{const s=Math.min(w,h);for(const[top,tone,lit]of[[.2,"#141a3a",0],[.13,dark,.42]]){let x=-5;while(x<w){const a=s*(.05+R()*.075),b=h*(top*(.45+R()*.9));c.fillStyle=tone;c.fillRect(x,h-b,a+1,b);if(R()<.25)c.fillRect(x+a*.46,h-b-s*.05,a*.08,s*.05);if(lit)for(let i=x+a*.16;i<x+a*.8;i+=a*.24)for(let j=h-b+s*.018;j<h-4;j+=s*.026)if(R()<lit){c.fillStyle=R()<.75?"#ffd98a90":"#a9d0ff70";c.fillRect(i,j,a*.1,s*.011)}x+=a}}};
 const fireworks=(w,h,colors)=>{const s=Math.min(w,h),shells=5,P=3.6;return(c,t)=>{for(let i=0;i<shells;i++){const q=t/P+i/shells,n=Math.floor(q)*shells+i,u=(q%1)*P,x=w*(.1+.8*hash(n)),y=h*(.12+.4*hash(n+.5)),k=colors[Math.floor(hash(n+.3)*colors.length)],k2=colors[Math.floor(hash(n+.8)*colors.length)];
   if(u<.8){const v=1-(1-u/.8)**2;for(let j=0;j<5;j++){const z=Math.max(0,v-j*.035);disc(c,x+sin(z*9+n)*2,h-(h-y)*z,1.9-j*.3,"#ffe0a0")}continue}
   const v=(u-.8)/(P-.8),size=s*(.17+.15*hash(n+.7)),open=1-(1-Math.min(1,v*1.35))**3,fade=Math.max(0,1-v)**1.3;if(v<.12)glow(c,x,y,size*1.2,k+"66");c.globalAlpha=fade;const rays=hash(n+.2)<.5?26:34;for(let j=0;j<rays;j++){const a=j/rays*TAU+n,ring=j%2?1:.62,q=size*open*ring;for(let m=0;m<4;m++){const z=Math.max(0,q-m*size*.05*(1-v*.4));disc(c,x+cos(a)*z,y+sin(a)*z+v*v*size*.55,(2.3-m*.45)*(v>.6&&(j+Math.floor(t*12))%3==0?.3:1),j%2?k:k2)}}c.globalAlpha=1}}};
 const grass=(c,w,h,y,colors,n,tall)=>{c.lineCap="round";for(let i=0;i<n;i++){const x=R()*w,b=h*tall*(.5+R()),lean=(R()-.5)*h*.03;c.strokeStyle=colors[i%colors.length];c.lineWidth=1.5+R()*2;c.beginPath();c.moveTo(x,h*y+h*.05);c.quadraticCurveTo(x,h*y-b*.5,x+lean,h*y-b);c.stroke()}};
 const flower=(c,x,y,r,color,heart="#ffd766")=>{for(let i=0;i<5;i++){const a=i/5*TAU-Math.PI/2;disc(c,x+cos(a)*r*.62,y+sin(a)*r*.62,r*.48,color)}disc(c,x,y,r*.32,heart)};
 // Flowers on stems that sway, all from one side to the other.
 const meadow=(w,h,n)=>{const s=Math.min(w,h),all=many(n,i=>{const edge=R()**1.4*.42;return{x:w*(i%2?edge:1-edge),tall:s*(.06+R()*.12),r:s*(.011+R()*.013),k:["#f49ac1","#fff0f5","#c9a2ff","#ffd166","#ff8f8f"][i%5],a:R()*7}});return(c,t)=>{c.lineCap="round";for(const f of all){const x=f.x+sin(t*.9+f.a+f.x*.01)*f.tall*.13,y=h*.975-f.tall;c.strokeStyle="#3f7a3f";c.lineWidth=2;c.beginPath();c.moveTo(f.x,h);c.quadraticCurveTo(f.x,y+f.tall*.5,x,y);c.stroke();flower(c,x,y,f.r,f.k)}}};
 const winter=(c,w,h,moonAt=.84)=>{const s=Math.min(w,h);sky(c,w,h,"#050918","#0f1d42","#28406f");stars(c,w,h,120);if(moonAt)moon(c,w*moonAt,h*.17,s*.07);ridge(c,w,h,.82,.1,"#22335f",.4);ridge(c,w,h,.89,.06,"#33487a",2);for(let i=0;i<w/38;i++){const x=R()*w,e=Math.abs(x/w-.5)*2;if(e>.35)fir(c,x,h*(.9+R()*.03),s*(.07+e*.1),"#152a3c","#6d84b4")}};
 const cabin=(c,x,y,s)=>{glow(c,x+s*.4,y-s*.2,s*1.3,"#ffb84d44");c.fillStyle="#3a2318";c.fillRect(x,y-s*.42,s*.8,s*.44);c.fillStyle="#2b1911";for(let i=1;i<5;i++)c.fillRect(x,y-s*.42+i*s*.085,s*.8,1.5);c.fillStyle="#4a2d20";c.fillRect(x+s*.56,y-s*.9,s*.11,s*.3);shape(c,"#8ba0cc",[x-s*.1,y-s*.4],[x+s*.4,y-s*.82],[x+s*.9,y-s*.4]);c.fillStyle="#ffcf70";c.fillRect(x+s*.12,y-s*.29,s*.18,s*.16);c.fillRect(x+s*.52,y-s*.29,s*.16,s*.31);c.fillStyle="#3a2318";c.fillRect(x+s*.2,y-s*.29,1.5,s*.16);c.fillRect(x+s*.12,y-s*.215,s*.18,1.5)};
 const smoke=(x,y,s)=>(c,t)=>{for(let i=0;i<6;i++){const u=(t*.16+i/6)%1;disc(c,x+sin(u*5+i)*s*.05+u*s*.35,y-u*s*.9,s*(.04+u*.1),`rgba(190,205,235,${.3*(1-u)*Math.min(1,u*6)})`)}};
 const both=(...f)=>(c,t)=>{for(const x of f)x(c,t)};
 const BULBS=["#ff5a5a","#ffd24a","#57d977","#5aa9ff","#ff8ae0"];
 return{
  winter(c,w,h){const s=Math.min(w,h),z=s*.24,x=w*.1,y=h*.93;winter(c,w,h);cabin(c,x,y,z);ridge(c,w,h,.965,.03,"#4a6196",1);return both(smoke(x+z*.61,y-z*.92,z),snowfall(w,h))},
  christmas(c,w,h){const s=Math.min(w,h),z=s*.24,x=w*.06,y=h*.93,tx=w*.88,ty=h*.965,T=s*.56;winter(c,w,h,0);cabin(c,x,y,z);ridge(c,w,h,.965,.03,"#4a6196",1);glow(c,tx,ty-T*.45,T*.75,"#ffd98a30");fir(c,tx,ty,T,"#17502f","#9fb6de66");star(c,tx,ty-T*1.02,T*.075,"#ffdf70");for(const[a,b,k]of[[-.24,.13,"#c43a3a"],[-.08,.1,"#3f77d0"],[.12,.14,"#d9a53a"]]){c.fillStyle=k;c.fillRect(tx+a*T,ty-b*T+T*.02,T*.13,b*T);c.fillStyle="#fff9";c.fillRect(tx+a*T+T*.055,ty-b*T+T*.02,T*.02,b*T)}
   const lights=[];for(let i=0;i<4;i++)for(let j=0;j<=i+2;j++){const half=T*(.1+i*.062),v=j/(i+2)*2-1;lights.push([tx+v*half,ty-T+T*(.27+i*.2)-(1-v*v)*-T*.03,(i*3+j)%5])}
   const n=Math.max(9,Math.round(w/62)),string=many(n,i=>{const u=(i+.5)/n,span=u*3%1;return[u*w,h*.012+4*span*(1-span)*h*.055,i%5]});c.strokeStyle="#0a1a12";c.lineWidth=2.5;c.beginPath();for(let x=0;x<=w;x+=6){const q=x/w*3%1;c.lineTo(x,h*.006+4*q*(1-q)*h*.055)}c.stroke();
   const twinkle=(c,t)=>{for(const[i,[x,y,k]]of[...lights,...string].entries()){const big=i>=lights.length,on=.45+.55*Math.max(0,sin(t*1.7+k*1.26+(big?0:i*.4))),r=big?s*.011:T*.013;c.globalAlpha=on*.35;disc(c,x,y+(big?r:0),r*2.6,BULBS[k]);c.globalAlpha=.4+on*.6;disc(c,x,y+(big?r:0),r,BULBS[k])}c.globalAlpha=.6+.4*sin(t*2);glow(c,tx,ty-T*1.02,T*.2,"#ffe9a0aa");c.globalAlpha=1};
   return both(twinkle,smoke(x+z*.61,y-z*.92,z),snowfall(w,h))},
  newyear(c,w,h){sky(c,w,h,"#04050f","#0b1030","#26204f");stars(c,w,h,90);skyline(c,w,h,"#080b1c");return fireworks(w,h,["#ffd35c","#fff1c4","#7ad0ff","#ff7ab8","#b48cff","#6ff0b0"])},
  fourth(c,w,h){sky(c,w,h,"#03050f","#0a1230","#1c2350");stars(c,w,h,90);skyline(c,w,h,"#070a18");return fireworks(w,h,["#ff4d57","#ffffff","#5b8cff"])},
  valentine(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#1c0414","#4a0a2c","#7a1638");for(let i=0;i<16;i++)glow(c,R()*w,R()*h,s*(.06+R()*.16),["#ff5a8a26","#ffb0c81c","#ff304f22"][i%3]);const all=many(Math.min(34,Math.round(w*h/14000)));return(c,t)=>all.forEach((p,i)=>{const z=s*(.014+p[2]*p[2]*.05),y=h+z*2-(p[1]*(h+z*4)+t*(16+p[2]*26))%(h+z*4);c.globalAlpha=.4+.5*p[3];at(c,p[0]*w+sin(t*.6+i)*18,y,sin(t*.8+i)*.3,z*(1+.05*sin(t*3+i)),()=>heart(c,["#ff4d7a","#ff8fae","#e0244f","#ffc2d3"][i%4]));c.globalAlpha=1})},
  patrick(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#031410","#07332a","#14553a");const px=w*.88,py=h*.95,r=Math.max(w*.55,h*.8);["#e0483f","#f08a2c","#f2cf3a","#3fb45c","#3f86e0","#8a5ad0"].forEach((k,i)=>{c.strokeStyle=k+"66";c.lineWidth=s*.022;c.beginPath();c.arc(px-r,py,r-i*s*.022,Math.PI,TAU);c.stroke()});ridge(c,w,h,.88,.06,"#0f4a2c",.5);ridge(c,w,h,.95,.04,"#0a3420",2.2);const z=s*.1;for(let i=0;i<24;i++)disc(c,px+(R()-.5)*z*1.7,py-z*.95-R()*z*.4*(1-Math.abs(i%2)),z*.14,i%2?"#ffcf3f":"#e8a91e");oval(c,px,py-z*.35,z,z*.7,"#0c0f12");c.fillStyle="#1b2126";c.fillRect(px-z*1.02,py-z*.98,z*2.04,z*.2);
   const all=many(Math.min(30,Math.round(w*h/17000)));return(c,t)=>{all.forEach((p,i)=>{const[x,y]=fall(p,t,w,h,24,30);at(c,x,y,t*(p[3]-.5)*1.4+i,s*(.012+p[2]*.016),()=>{c.strokeStyle="#4fae5a";c.lineWidth=.22;c.beginPath();c.moveTo(0,0);c.quadraticCurveTo(.1,1,.5,1.6);c.stroke();for(const a of[0,2.094,4.189]){c.save();c.rotate(a);c.translate(0,-.75);c.scale(.72,.8);heart(c,i%3?"#4fc26a":"#2f9a50");c.restore()}})});for(let i=0;i<4;i++){const q=(t*.5+i/4)%1;c.globalAlpha=sin(q*Math.PI);star(c,px+(hash(i+Math.floor(t*.5+i/4)*7)-.5)*z*1.6,py-z*1.1,z*.2,"#fff6c8",4,.2);c.globalAlpha=1}}},
  spring(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#141230","#40295a","#8a4a6a");glow(c,w*.5,h*.95,s*.9,"#ffb3a040");ridge(c,w,h,.86,.06,"#2c3a3a",.8);ridge(c,w,h,.94,.04,"#1d2e24",2);grass(c,w,h,.97,["#2c5a34","#3a7040","#234a2c"],Math.round(w/5),.05);
   const branch=(x,y,a,len,wide)=>{const x2=x+cos(a)*len,y2=y+sin(a)*len;c.strokeStyle="#2a1622";c.lineCap="round";c.lineWidth=wide;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo((x+x2)/2+len*.06,(y+y2)/2-len*.08,x2,y2);c.stroke();if(wide>s*.004)for(const k of[-.45,.38])branch(x+(x2-x)*(.5+R()*.4),y+(y2-y)*(.5+R()*.4),a+k*(.7+R()*.5),len*.55,wide*.55);for(let i=0;i<4;i++)flower(c,x2+(R()-.5)*len*.45,y2+(R()-.5)*len*.35,s*(.013+R()*.009),["#ffb7d0","#ffd9e6","#f58fb4"][i%3],"#c2446e")};
   branch(-5,h*.1,.12,s*.34,s*.022);branch(w+5,h*.04,Math.PI-.3,s*.4,s*.026);const all=many(Math.min(42,Math.round(w*h/12000)));return both(meadow(w,h,Math.min(40,Math.round(w/26))),(c,t)=>all.forEach((p,i)=>{const[x0,y]=fall(p,t,w,h,24,34),x=(x0+t*(8+p[2]*8))%(w+40)-20;at(c,x,y,t*(.5+p[3])+i,s*(.007+p[2]*.007),()=>{c.scale(1,.5+.4*sin(t*1.4+i));oval(c,0,0,1,.75,i%3?"#ffc4d8":"#ff9dbd")})}))},
  easter(c,w,h){const s=Math.min(w,h);sky(c,w,h,"#10213f","#38507e","#a87a94");glow(c,w*.5,h*.9,s*.9,"#ffe0a040");ridge(c,w,h,.84,.07,"#2f5a48",.4);ridge(c,w,h,.92,.05,"#234a34",2.1);
   const egg=(x,y,r,a,b,k)=>{at(c,x,y,k*.12,r,()=>{c.beginPath();c.moveTo(0,-1.3);c.bezierCurveTo(.75,-1.3,1,-.1,1,.2);c.bezierCurveTo(1,1.2,-1,1.2,-1,.2);c.bezierCurveTo(-1,-.1,-.75,-1.3,0,-1.3);c.fillStyle=a;c.fill();c.clip();c.strokeStyle=b;c.lineWidth=.16;if(k%2){for(const q of[-.55,0,.5]){c.beginPath();for(let i=-5;i<=5;i++)c.lineTo(i*.22,q+(i%2?.13:-.13));c.stroke()}}else for(let i=0;i<9;i++)disc(c,(i%3-1)*.55+(i>2&&i<6?.27:0),-.75+Math.floor(i/3)*.6,.14,b);oval(c,-.4,-.45,.18,.36,"#ffffff40",.3)})};
   const by=h*.93,bx=w*.86,z=s*.13;for(const k of[-1,1]){oval(c,bx+k*z*.22,by-z*1.75,z*.15,z*.52,"#e9dfe4",k*.16);oval(c,bx+k*z*.22,by-z*1.72,z*.07,z*.38,"#f2a9bd",k*.16)}oval(c,bx,by-z*.45,z*.62,z*.6,"#e9dfe4");disc(c,bx,by-z*1.1,z*.42,"#f5edf0");for(const k of[-1,1])disc(c,bx+k*z*.16,by-z*1.16,z*.05,"#2a1c26");oval(c,bx,by-z*1.02,z*.06,z*.04,"#f08aa4");
   egg(w*.06,h*.915,s*.05,"#f7a8c4","#fff",1);egg(w*.135,h*.93,s*.058,"#8fd0f5","#fff6c0",2);egg(w*.215,h*.94,s*.045,"#ffe08a","#e86a8a",3);egg(w*.76,h*.94,s*.045,"#c3a5f5","#fff",4);egg(w*.955,h*.93,s*.052,"#9fe0a8","#fff",5);grass(c,w,h,.985,["#3f8a4a","#4fa05a","#2f6e3c"],Math.round(w/4),.06);
   const all=many(6);return both(meadow(w,h,Math.min(22,Math.round(w/45))),(c,t)=>all.forEach((p,i)=>{const x=w*(.5+.5*sin(t*(.09+p[0]*.06)+i*2.1)),y=h*(.3+.42*p[1])+sin(t*(.7+p[2])+i)*h*.07,open=.25+.75*Math.abs(sin(t*6+i)),k=["#ffd166","#ff9dbd","#8fd0ff"][i%3];at(c,x,y,.25*sin(t+i),s*(.02+p[3]*.01),()=>{for(const m of[-1,1]){c.save();c.scale(m*open,1);oval(c,.55,-.35,.6,.5,k,-.5);oval(c,.45,.4,.42,.36,k,.5);disc(c,.6,-.35,.18,"#fff8");c.restore()}oval(c,0,0,.09,.6,"#2a1c26")})}))},
  summer(c,w,h){const s=Math.min(w,h),sea=h*.7,sx=w*.5,r=s*.17;sky(c,w,h,"#1a1240","#6a2560","#c04a4a","#5a2038");stars(c,w,h,40,.3);glow(c,sx,sea,s*.85,"#ffb05066");disc(c,sx,sea-r*.15,r,"#ff9d54");const g=c.createLinearGradient(0,sea,0,h);g.addColorStop(0,"#a04250");g.addColorStop(.35,"#4a2450");g.addColorStop(1,"#1a1238");c.fillStyle=g;c.fillRect(0,sea,w,h-sea);
   const front=(c)=>{ridge(c,w,h,.97,.03,"#120a1e",.4);const palm=(x,y,z,lean)=>{const tx=x+lean*z*.5,ty=y-z;c.strokeStyle="#120a1e";c.lineCap="round";c.lineWidth=z*.055;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo(x+lean*z*.05,y-z*.6,tx,ty);c.stroke();for(const a of[-2.9,-2.3,-1.6,-.9,-.25,.35,2.75]){const l=z*.48,ex=tx+cos(a)*l,ey=ty+sin(a)*l*.55+l*.32;c.fillStyle="#120a1e";c.beginPath();c.moveTo(tx,ty);c.quadraticCurveTo(tx+cos(a)*l*.55,ty+sin(a)*l*.8-l*.12,ex,ey);c.quadraticCurveTo(tx+cos(a)*l*.45,ty+sin(a)*l*.45+l*.14,tx,ty);c.fill()}};palm(w*.07,h,s*.72,.35);palm(w*.17,h*1.01,s*.46,.5);palm(w*.95,h,s*.64,-.4)};front(c);
   // Waves of light on the water, and gulls. The palms go over them again, so nothing shines through a trunk.
   const waves=many(46),top=document.createElement("canvas");top.width=c.canvas.width;top.height=c.canvas.height;{const q=top.getContext("2d");q.scale(c.dots,c.dots);front(q)}
   return(c,t)=>{waves.forEach((p,i)=>{const d=p[1]**1.5,y=sea+4+d*(h-sea)*.9,near=1-Math.min(1,Math.abs(p[0]-.5)*(3.4-d*1.6)),x=w*p[0]+sin(t*.5+i)*14;c.fillStyle=near>0?`rgba(255,196,120,${(.15+.6*near)*(.55+.45*sin(t*1.6+i*2))})`:`rgba(230,150,170,${.2*(.5+.5*sin(t*1.2+i))})`;c.fillRect(x-w*(.015+d*.05),y,w*(.03+d*.1),1.2+d*2.4)});c.strokeStyle="#1a1030";c.lineCap="round";for(let i=0;i<4;i++){const x=(w*(i*.09+.1)+t*(14+i*2))%(w*1.2)-w*.1,y=h*(.13+i*.035)+sin(t*.6+i)*6,z=s*(.016+i%2*.006),f=sin(t*(3+i*.3)+i)*.7;c.lineWidth=2;c.beginPath();c.moveTo(x-z*1.6,y-z*f);c.quadraticCurveTo(x-z*.7,y-z*.7,x,y);c.quadraticCurveTo(x+z*.7,y-z*.7,x+z*1.6,y-z*f);c.stroke()}c.drawImage(top,0,0,w,h)}},
  juneteenth(c,w,h){const s=Math.min(w,h),x=w/2,y=h*.44;sky(c,w,h,"#04102e","#0c2a66","#123a86");stars(c,w,h,60,.7);c.fillStyle="#8a1424";c.beginPath();c.moveTo(0,h*.86);c.quadraticCurveTo(x,h*.62,w,h*.86);c.lineTo(w,h);c.lineTo(0,h);c.fill();c.strokeStyle="#ff7b7b55";c.lineWidth=3;c.beginPath();c.moveTo(0,h*.86);c.quadraticCurveTo(x,h*.62,w,h*.86);c.stroke();
   return(c,t)=>{for(let i=0;i<24;i++){const a=i/24*TAU+t*.05,far=s*(.62+.1*sin(t*1.3+i*1.7)),near=s*.44;c.strokeStyle=`rgba(255,255,255,${.16+.16*sin(t*1.3+i*1.7)})`;c.lineWidth=s*.012;c.lineCap="round";c.beginPath();c.moveTo(x+cos(a)*near,y+sin(a)*near);c.lineTo(x+cos(a)*far,y+sin(a)*far);c.stroke()}c.globalAlpha=.24+.05*sin(t*1.1);star(c,x,y,s*.42,"#ffffff");c.globalAlpha=1}},
  fall(c,w,h){fallLand(c,w,h);return leaves(w,h)},
  thanks(c,w,h){fallLand(c,w,h);const s=Math.min(w,h),x=w*.85,y=h*.95,z=s*.17;pumpkin(c,w*.1,h*.965,s*.075);pumpkin(c,w*.19,h*.975,s*.052);pumpkin(c,w*.03,h*.98,s*.05);
   const bird=(c,t)=>{const sway=sin(t*1.2)*.03;for(const[n,r,q,k]of[[11,1.25,.2,["#8a2f14","#c4641c","#e0a030"]],[9,.95,.17,["#6a2a14","#e8b85a","#a8481a"]]])for(let i=0;i<n;i++){const a=-Math.PI+(i+.5)/n*Math.PI+sway*(i-n/2)*.35;at(c,x,y-z*.42,a+Math.PI/2,z,()=>{oval(c,0,-r*.62,q,r*.5,k[i%3]);oval(c,0,-r*.98,q*.55,r*.13,"#fbe3b0aa")})}oval(c,x,y-z*.42,z*.42,z*.48,"#5a3018");oval(c,x,y-z*.34,z*.28,z*.34,"#7a4424");const nod=sin(t*1.6)*z*.03;oval(c,x,y-z*.92+nod,z*.13,z*.26,"#7a4424");disc(c,x,y-z*1.12+nod,z*.17,"#8a5030");for(const k of[-1,1]){disc(c,x+k*z*.07,y-z*1.15+nod,z*.045,"#fff");disc(c,x+k*z*.07,y-z*1.15+nod,z*.022,"#1a0d08")}shape(c,"#f2b13a",[x-z*.06,y-z*1.08+nod],[x+z*.06,y-z*1.08+nod],[x,y-z*.96+nod]);oval(c,x+z*.05,y-z*.95+nod,z*.035,z*.1,"#d03a2c");c.strokeStyle="#e09a30";c.lineWidth=z*.045;for(const k of[-1,1]){c.beginPath();c.moveTo(x+k*z*.15,y);c.lineTo(x+k*z*.15,y+z*.13);c.lineTo(x+k*z*.27,y+z*.15);c.stroke()}};
   return both(leaves(w,h,Math.round(w*h/20000)),bird)},
  halloween(c,w,h){const s=Math.min(w,h),mx=w*.76,my=h*.24;sky(c,w,h,"#0a0416","#2c1040","#7a3414");stars(c,w,h,50,.4);glow(c,mx,my,s*.55,"#ffb35a44");moon(c,mx,my,s*.15,"#f7d796");ridge(c,w,h,.84,.08,"#1c0a26",.3);
   const twig=(x,y,a,l,k)=>{const x2=x+cos(a)*l,y2=y+sin(a)*l;c.strokeStyle="#0b0510";c.lineCap="round";c.lineWidth=k;c.beginPath();c.moveTo(x,y);c.quadraticCurveTo((x+x2)/2+l*.12,(y+y2)/2,x2,y2);c.stroke();if(k>1.3)for(const q of[-.6,.1,.65])twig(x2,y2,a+q*(.8+R()*.4),l*(.58+R()*.12),k*.56)};twig(w*.06,h,-1.42,s*.27,s*.04);
   const hx=w*.84,hy=h*.93,z=s*.2;c.fillStyle="#0b0510";c.fillRect(hx,hy-z*.8,z*.62,z*.85);c.fillRect(hx+z*.5,hy-z*1.15,z*.3,z*1.2);shape(c,"#0b0510",[hx-z*.08,hy-z*.78],[hx+z*.28,hy-z*1.18],[hx+z*.64,hy-z*.78]);shape(c,"#0b0510",[hx+z*.44,hy-z*1.13],[hx+z*.65,hy-z*1.65],[hx+z*.86,hy-z*1.13]);ridge(c,w,h,.945,.04,"#0b0510",1.8);
   const windows=[[.1,-.6],[.36,-.6],[.6,-.95],[.36,-.28]],lamps=[[w*.17,h*.975,s*.085],[w*.28,h*.985,s*.055],[w*.72,h*.985,s*.06]];for(const[x,y,q]of lamps)pumpkin(c,x,y,q,true);const bats=many(9);
   return(c,t)=>{windows.forEach(([a,b],i)=>{c.fillStyle=`rgba(255,180,70,${.55+.3*sin(t*(2+i)+i)})`;c.fillRect(hx+a*z,hy+b*z,z*.12,z*.17)});lamps.forEach(([x,y,q],i)=>{const f=.72+.16*sin(t*7+i*2)+.12*sin(t*11.3+i);c.globalAlpha=f;glow(c,x,y-q*.6,q*1.9,"#ff9a2e4d");carve(c,x,y,q,"#ffcf4a");c.globalAlpha=1});bats.forEach((p,i)=>{const v=22+p[2]*30,x=(p[0]*w*1.3+t*v)%(w*1.3)-w*.15,y=h*(.08+p[1]*.55)+sin(t*(.8+p[3])+i*2)*h*.06,q=s*(.016+p[3]*.018),f=sin(t*(7+p[2]*3)+i);at(c,i%2?x:w-x,y,.15*sin(t+i),q,()=>{c.fillStyle="#120818";oval(c,0,0,.32,.5,"#120818");for(const m of[-1,1]){shape(c,"#120818",[m*.08,-.4],[m*.3,-.8],[m*.3,-.2]);c.beginPath();c.moveTo(m*.2,-.2);c.quadraticCurveTo(m*1.1,-.9*f-.4,m*2.1,-.5*f);c.quadraticCurveTo(m*1.6,.1-.3*f,m*1.35,.45-.35*f);c.quadraticCurveTo(m*1,.05,m*.75,.45);c.quadraticCurveTo(m*.4,.15,m*.2,.4);c.fill()}})})}},
  // The flag waves in thin upright strips, each a little higher or lower and lighter or darker than the one before.
  flag(c,w,h){const s=Math.min(w,h),wide=Math.max(w*1.06,h*1.75),tall=wide/1.9,f=document.createElement("canvas"),q=f.getContext("2d"),W=f.width=760,H=f.height=400;for(let i=0;i<13;i++){q.fillStyle=i%2?"#c9c4c4":"#a01c30";q.fillRect(0,i*H/13,W,H/13+1)}q.fillStyle="#1c2a5c";q.fillRect(0,0,W*.4,H*7/13);for(let r=0;r<9;r++)for(let i=0;i<(r%2?5:6);i++)star(q,W*.4*((i*2+(r%2?2:1))/12),H*7/13*((r+1)/10),H*.0308,"#e8e8ee");
   c.fillStyle="#04060e";c.fillRect(0,0,w,h);const dx=Math.max(6,Math.ceil(wide/130)),n=Math.ceil(wide/dx),x0=Math.floor((w-n*dx)/2),y0=(h-tall)/2;return(c,t)=>{for(let i=0;i<n;i++){const u=i/n,a=u*8.5-t*1.7,amp=s*.035*(.35+u),x=x0+i*dx;c.drawImage(f,u*W,0,W/n,H,x,y0+sin(a)*amp,dx,tall);c.fillStyle=`rgba(0,0,0,${.5+cos(a)*.17})`;c.fillRect(x,0,dx,h)}}}
 }})();
// The calendar page: one month, with its holidays next to it. It opens on this month.
// What each service means for your privacy. The pi-calendar command shows the same words, taken from here.
const ABOUT=/*ABOUT*/{
 "google": {
  "name": "Google",
  "how": "Google gives each calendar a private address that shows its events. You copy it from Google Calendar on a computer and paste it on this Pi. You don't sign in to Google here, and this Pi never has your Google password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every event in that one calendar, with its title, time, place and notes. It can't change anything."
    ]
   ],
   [
    "The risks",
    [
     "Anyone who gets the address can read that calendar without a password, until you reset it.",
     "The address is saved on this Pi, where only Command Center can read it. Someone who takes the SD card could still copy it.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then open that calendar's settings in Google Calendar and reset its secret address, so the old one stops working."
    ]
   ]
  ],
  "steps": [
   "On a computer, open Google Calendar, then Settings, and pick the calendar on the left.",
   "Under Integrate calendar, copy the secret address in iCal format."
  ],
  "type": "pi-calendar google",
  "steps2": "Connect to this Pi with SSH, type the command below, and paste the address.",
  "after": "Now reset the secret address in that calendar's settings in Google Calendar, so the old one stops working."
 },
 "icloud": {
  "name": "iCloud",
  "how": "Apple lets you make a separate password for one app, called an app-specific password. You make it at account.apple.com and type it here with your Apple Account's email. This Pi never has your main Apple password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every calendar in your iCloud account, with each event's title, time, place and notes. Command Center only reads them, and you choose which ones to show."
    ]
   ],
   [
    "The risks",
    [
     "Apple doesn't limit this password to calendars, or to reading. Someone who copied it might also get into your iCloud Mail and contacts, or change your calendars.",
     "Your email and this password are saved on this Pi, where only Command Center can read them. Someone who takes the SD card could still copy them.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then revoke the password at account.apple.com, under Sign-In and Security. It also stops working when you change your main Apple password."
    ]
   ]
  ],
  "steps": [
   "On your phone or computer, open account.apple.com, then Sign-In and Security, then App-Specific Passwords, and make one."
  ],
  "type": "pi-calendar icloud",
  "steps2": "On this Pi's own screen, add iCloud from the calendar and type it in. Without a screen, connect with SSH and type the command below.",
  "after": "Now revoke the password at account.apple.com, under Sign-In and Security."
 }
}/*ABOUT*/;
let month=null,paged="",picked=null,own=null,ownAt=null,mine=[],mineKey="";
// Events from your own calendars, once you add some. They stay on the Pi, and this asks for them only when they changed.
const HUES=["#4ea1ff","#ff8a4c","#5fcf80","#d98cff","#ffd24c","#ff7d9c"],hueOf=id=>HUES[Math.max(0,S.calendars.list.findIndex(c=>c.id==id))%HUES.length],tint=(tag,id,cls)=>{const e=el(tag,{className:cls||""});e.style.setProperty("--c",hueOf(id));return e};
async function fetchMine(){const key=S.calendars?.key||"";if(key==mineKey)return;mineKey=key;try{mine=key?(await (await fetch("/events")).json()).events:[]}catch{mineKey=""}paged="";if(S&&!$("view-calendar").hidden)calendar()}
const eventsOn=d=>{const k=dayStamp(d);return mine.filter(e=>e.from.slice(0,10)<=k&&e.to.slice(0,10)>=k)},dayStamp=d=>d.getFullYear()+"-"+String(d.getMonth()+1).padStart(2,"0")+"-"+String(d.getDate()).padStart(2,"0");
// Your calendars: what is added, and what each service means for your privacy before you can add it.
function ownPage(){const c=S.calendars,b=(t,f,go)=>el("button",{className:"btn"+(go?" go":""),textContent:t,onclick:f}),to=x=>()=>{own=x;paged="";calendar()},top=(t,back)=>el("div",{className:"cal-top"},el("h2",{textContent:t}),b("Back",to(back))),box=(...k)=>[el("div",{className:"tile own"},...k)],p=t=>el("p",{textContent:t}),hot=t=>el("p",{className:"hot",textContent:t}),[page,who]=own.split(":"),info=ABOUT[who];
 if(page=="risk")return box(top("Before you add "+info.name,"list"),p(info.how),...info.parts.flatMap(([h,lines])=>[el("h3",{textContent:h}),el("ul",{},...lines.map(x=>el("li",{textContent:x})))]),el("div",{className:"acts"},b("I Understand, Continue",to("how:"+who),true),b("Not Now",to("list"))));
 if(page=="how"&&who=="icloud"&&kiosk)return box(top("Add iCloud","list"),...info.steps.map((x,i)=>p(i+1+". "+x)),p(info.steps.length+1+". Type it in here. It has 16 letters. Your usual Apple password doesn't work here."),el("div",{className:"acts"},b("Type It In",icloudIn,true)));
 if(page=="how")return box(top("Add "+info.name,"list"),...[...info.steps,info.steps2].map((x,i)=>p(i+1+". "+x)),el("code",{style:"font-size:24px;font-weight:700",textContent:info.type}));
 return box(top("Your calendars",null),...(c.busy?[p(c.busy+"...")]:[]),...(c.note?[hot(c.note)]:[]),...(c.list.length?[]:[p("US holidays are always shown. Adding your own calendars is optional, and nothing connects until you do.")]),
  ...Object.entries(c.services).flatMap(([id,s])=>[el("div",{className:"row"},el("h3",{textContent:ABOUT[id].name}),...(s.on?[sureButton(id,"calendar-remove","Remove","Tap Again To Remove",0,{service:id})]:[]),...(!s.on||id=="google"?[b(s.on?"Add Another":"Add "+ABOUT[id].name,to("risk:"+id))]:[])),...(s.problem?[hot(s.problem)]:[]),
   ...c.list.filter(x=>x.service==id).map(x=>{const on=b(x.on?"Shown":"Hidden",()=>call("calendar-show",{id:x.id,on:!x.on}));on.setAttribute("aria-label",x.name+": "+on.textContent);on.setAttribute("aria-pressed",x.on);return el("div",{className:"row"},el("span",{},tint("span",x.id,"hue"),x.name),on)})]))}
function icloudIn(){openBoard({title:"Email for your Apple Account",yes:"Next",ok:v=>/^[^\s@]+@[^\s@]+$/.test(v),done:async email=>{openBoard({title:"App-specific password for "+email,secret:true,yes:"Add",ok:v=>v.length>0,done:async v=>{if(!/^[a-z]{16}$/i.test(v.replace(/[\s-]/g,""))){$("msg").textContent="That is not an app-specific password, which has 16 letters. Your usual Apple password doesn't work here. Make one at account.apple.com.";return false}const good=await call("calendar-icloud",{email,password:v,understood:true});if(good){own="list";paged="";calendar()}return good}});return true}})}
function calendar(){const now=today(),y=(month||now).getFullYear(),m=(month||now).getMonth(),key=[dayKey(now),y,m,picked&&dayKey(picked),own,S.settings.clock,Date.now()<armed.until&&armed.key,JSON.stringify(S.calendars)].join("|")+mineKey;fetchMine();if(key==paged&&$("calendar").children.length)return;paged=key;if(own){const at=$("calendar").querySelector(".own")?.scrollTop;$("calendar").replaceChildren(...ownPage());if(at&&own==ownAt)$("calendar").querySelector(".own").scrollTop=at;ownAt=own;return}
 const turn=by=>()=>{const d=midday(y,m+by,1);picked=null;month=d.getFullYear()==now.getFullYear()&&d.getMonth()==now.getMonth()?null:d;calendar()},button=(t,label,f)=>{const b=el("button",{className:"btn",textContent:t,onclick:f});b.setAttribute("aria-label",label);return b},days=holidays(y).filter(([d])=>d.getMonth()==m),start=midday(y,m,1).getDay(),count=midday(y,m+1,0).getDate(),say=(d,o)=>d.toLocaleDateString("en-US",o);
 const cells=Array.from({length:Math.ceil((start+count)/7)*7},(_,i)=>{const n=i-start+1;if(n<1||n>count)return el("span");const d=midday(y,m,n),names=days.filter(([x])=>x.getDate()==n).map(x=>x[1]),its=eventsOn(d),e=el(S.calendars?.list.length?"button":"span",{className:(names.length?"feast":"")+(dayKey(d)==dayKey(now)?" today":"")},el("b",{textContent:n}));if(S.calendars?.list.length){e.className+=" plain"+(picked&&dayKey(d)==dayKey(picked)?" picked":"");e.onclick=()=>{picked=picked&&dayKey(d)==dayKey(picked)?null:d;calendar()};e.setAttribute("aria-label",say(d,{month:"long",day:"numeric"})+(its.length?", "+its.length+(its.length==1?" event":" events"):""));if(its.length)e.append(el("i",{},...[...new Set(its.map(x=>x.cal))].slice(0,3).map(x=>tint("u",x))))}if(names.length)e.title=names.join(", ");if(dayKey(d)==dayKey(now))e.setAttribute("aria-current","date");return e});
 const next=[...holidays(now.getFullYear()),...holidays(now.getFullYear()+1)].find(([d])=>dayKey(d)>dayKey(now)),away=Math.round((next[0]-midday(now.getFullYear(),now.getMonth(),now.getDate()))/864e5),soon=away==1?"Tomorrow":"In "+away+" days";
 $("calendar").replaceChildren(el("div",{className:"tile cal"},el("div",{className:"cal-top"},el("h2",{textContent:say(midday(y,m,1),{month:"long",year:"numeric"})}),...(month?[button("Today","Go to this month",()=>{month=null;calendar()})]:[]),button("\u2039","Month before",turn(-1)),button("\u203a","Next month",turn(1))),el("div",{className:"cal-names"},...["Sun","Mon","Tue","Wed","Thu","Fri","Sat"].map(t=>el("span",{textContent:t}))),el("div",{className:"cal-days"},...cells)),
  S.calendars?.list.length?agenda(y,m,now,days,say):el("div",{className:"tile feasts"},el("b",{textContent:days.length?"US holidays":"No US holidays this month"}),el("div",{className:"list"},...days.map(([d,name,federal])=>el("div",{className:dayKey(d)==dayKey(now)?"is-now":""},el("span",{className:"when",textContent:say(d,{weekday:"short"})+" "+d.getDate()}),el("span",{},name,...(federal?[el("span",{className:"stat",textContent:"Federal holiday"})]:[])))),...(month?[]:[el("p",{className:"stat",textContent:"Next: "+next[1]+". "+soon})])),...ownButton("Add Your Calendars")))}
const ownButton=t=>S.calendars?[el("button",{className:"btn",textContent:t,onclick:()=>{own="list";calendar()}})]:[];
const SPAN={month:"long",day:"numeric",year:"numeric"},fromStamp=t=>{const[y,m,d]=t.split("-");return midday(+y,m-1,+d)};
// What is on: the day you tapped, or the days that have something, from today on in this month.
function agenda(y,m,now,days,say){const first=picked||(month?midday(y,m,1):now),last=picked||(month?midday(y,m+1,0):plus(now,30)),rows=[];for(let d=first;dayStamp(d)<=dayStamp(last);d=plus(d,1)){const its=[...days.filter(([x])=>dayKey(x)==dayKey(d)).map(([,name])=>({title:name,holiday:true})),...eventsOn(d)];its.forEach((e,i)=>rows.push(el("div",{className:dayKey(d)==dayKey(now)?"is-now":""},el("span",{className:"when",textContent:i||picked?"":say(d,{weekday:"short"})+" "+d.getDate()}),el("span",{},...(e.holiday?[]:[tint("span",e.cal,"hue")]),e.title,el("span",{className:"stat",textContent:e.holiday?"US holiday":e.all?"All day":e.from.slice(0,10)<dayStamp(d)?"Until "+hours(e.to.slice(11)):hours(e.from.slice(11))+(e.place?", "+e.place:"")})))))}
 if(picked)rows.forEach(x=>x.firstChild.remove());return el("div",{className:"tile feasts"},el("b",{textContent:picked?say(picked,{weekday:"long",month:"long",day:"numeric"}):month?"This month":"Coming up"}),el("div",{className:"list"},...(rows.length?rows.slice(0,40):[el("p",{className:"stat",textContent:"Nothing planned"})]),...((dayStamp(first)<S.calendars.first||dayStamp(last)>=S.calendars.last)?[el("p",{className:"stat",textContent:"Your own events show from "+say(fromStamp(S.calendars.first),SPAN)+" to "+say(fromStamp(S.calendars.last),SPAN)+"."})]:[])),...ownButton("Your Calendars"))}
{let at=null;const box=$("calendar");box.addEventListener("touchstart",e=>{at=e.touches.length==1?[e.touches[0].clientX,e.touches[0].clientY]:null},{passive:true});box.addEventListener("touchend",e=>{if(!at)return;const x=e.changedTouches[0].clientX-at[0],y=e.changedTouches[0].clientY-at[1];at=null;if(Math.abs(x)>70&&Math.abs(x)>2*Math.abs(y))box.querySelector(`[aria-label="${x<0?"Next month":"Month before"}"]`).click()},{passive:true})}
// The clock screen. It writes only when something on it changed, and the page under it rests meanwhile.
let faced="";
function rest(){if(!S.settings.standby&&!shownNow)return wake();const now=new Date(),clock=offline?String(now.getHours()).padStart(2,"0")+":"+String(now.getMinutes()).padStart(2,"0"):S.time,w=S.weather,r=w.place&&w.reading,u=myUnit(),d=r?.days?.[0],bad=troubles(),most=bad.length>3?2:3,key=JSON.stringify([clock,S.date,S.settings.clock,u,w,bad,S.settings.scene,dayKey(today())]);scenery();if(key==faced)return;faced=key;
 $("rest-date").textContent=S.date;$("rest-day").textContent=holidaysOn(today()).join(", ");$("rest-time").textContent=hours(clock).replace(/ [AP]M$/,"");$("rest").classList.toggle("busy",!!bad.length);
 $("rest-sky").replaceChildren(...(r?[skyIcon(r.sky),el("span",{textContent:mild(r.temp,u)+u}),el("span",{className:"stat",textContent:w.problem?"Read at "+hours(w.at):d?"High "+mild(d.high,u)+", low "+mild(d.low,u):r.sky})]:[]));
 $("rest-bad").replaceChildren(...bad.slice(0,most).map(([n,x])=>el("span",{className:"n"+n,textContent:x})),...(bad.length>most?[el("span",{className:"stat",textContent:"And "+(bad.length-most)+" more"})]:[]))}
// The scene behind the clock: one canvas for what stands still, and one for what moves, 15 times a second.
let stage={key:"",timer:0};
function scenery(){const mode=S.settings.scene||"plain",name=resting&&mode!="plain"?sceneOf(today()):"",still=mode!="moving"||document.hidden||matchMedia("(prefers-reduced-motion:reduce)").matches,look=[name,innerWidth,innerHeight].join(),key=look+still;if(key==stage.key)return;clearInterval(stage.timer);stage.key=key;
 const back=$("rest-back"),move=$("rest-move");$("rest").classList.toggle("scenic",!!name);back.hidden=move.hidden=!name;if(!name){back.width=move.width=1;stage.look="";stage.draw=null;return}
 if(look!=stage.look){const w=innerWidth,h=innerHeight,dots=Math.min(devicePixelRatio||1,2,1920/w),open=e=>{e.width=Math.round(w*dots);e.height=Math.round(h*dots);const c=e.getContext("2d");c.scale(dots,dots);c.dots=dots;return c},c=open(move),f=SCENES[name](open(back),w,h);stage.look=look;stage.draw=()=>{c.clearRect(0,0,w,h);f(c,performance.now()/1000+20)}}
 stage.draw();if(!still)stage.timer=setInterval(stage.draw,66)}
addEventListener("resize",()=>{if(resting)scenery()});document.addEventListener("visibilitychange",()=>{if(resting)scenery()});
let shownNow=false,slept=0;  // shownNow: opened with its button, so it shows even while the setting is off
function startRest(){shownNow=true;beginRest()}
function beginRest(){resting=true;$("rest").hidden=false;draw()}
function idle(){if(!kiosk||!S?.settings)return false;const quiet=Date.now()-touched,{standby,idle:after}=S.settings;
 // Live video ends by itself after a few minutes, and the clock waits for that.
 if(standby&&!resting&&quiet>=standby*60000&&!Object.values(lives).some(v=>v.on)){shownNow=false;beginRest()}
 if(!after||S.screen.asleep||quiet<after*60000||Date.now()-slept<60000)return false;slept=Date.now();call("sleep",{on:true});return true}
call("state").then(()=>{trends().then(loadChart)});setInterval(()=>{if(!busy&&!idle())call("state")},2000);
</script></body></html>
"""
PAGE_RULES = PAGE_RULES.replace("img-src", "font-src data:; img-src")  # the page carries its own font

class Looks(Handler):
    """The page's usual server, with the look from before 2.0 next to it, behind the same sign-in."""
    def do_GET(self):
        if self.path != "/previous": return super().do_GET()
        # Without its pass, this Pi's own screen gets the locked page, as at the usual address.
        if self.on_this_pi() and not self.is_screen() and self.headers.get("Authorization") is None: return self.reply(302, "text/plain", b"Locked", {"Location": "/"})
        if self.allowed(): self.reply(200, "text/html; charset=utf-8", PREVIOUS.encode())
Handler = Looks  # serve() uses this one

def main():
    load(SAVE, config)
    load(ECOFLOW_SAVE, ecoflow)
    load(INTERNET_SAVE, internet)
    load(THERMOSTAT_SAVE, thermostat)
    load(ARLO_SAVE, arlo)
    load(CALENDARS_SAVE, calendars)
    load(SPEED_SAVE, speeds)
    resume_all()
    for job in (watch_ecoflow, watch_internet, watch_newest, watch_starlink, watch_weather, watch_thermostat, watch_arlo, watch_calendars): threading.Thread(target=once_online(job), daemon=True).start()
    for job in (watch_history, restore_brightness): threading.Thread(target=job, daemon=True).start()
    for pi in config["pis"]: threading.Thread(target=watch, args=(pi,), daemon=True).start()
    unlock = Handler.unlock
    def noted(self):
        unlock(self)
        print("Start-up: the page opens", flush=True)  # pi-boot times shows when
    Handler.unlock = noted
    print("Start-up: Command center runs", flush=True)
    try: serve(PAGE, state, {"speed-test": start_speed_test, "history-erase": erase_history, "add-pi": add_pi, "edit-pi": edit_pi, "thermostat": set_thermostat, "thermostat-pick": pick_thermostat, "thermostat-dismiss": dismiss_message, "thermostat-login": login_thermostat, "thermostat-code": code_thermostat, "thermostat-logout": logout_thermostat, "arlo-login": login_arlo, "arlo-code": code_arlo, "arlo-resend": resend_arlo, "arlo-logout": logout_arlo, "arlo-picture": take_picture, "arlo-live": live_camera, "move-camera": move_camera, "show-camera": show_camera, "wifi-scan": scan_wifi, "wifi-join": join_wifi, "wifi-forget": forget_wifi, "remove-pi": remove_pi, "move-pi": move_pi, "move-tab": move_tab, "name-tab": name_tab, "set": set_value, "update": update_pi, "reboot": reboot_pi, "update-app": update_app, "update-center": update_center, "update-all": update_all, "ecoflow": set_ecoflow, "remove-ecoflow": remove_ecoflow, "brightness": set_brightness, "setting": set_setting, "zip": set_zip, "sleep": set_sleep, "boot": set_boot, "desktop": open_desktop, "calendar-google": add_google, "calendar-icloud": add_icloud, "calendar-remove": remove_calendars, "calendar-show": show_calendar}, only_here=("desktop", "ecoflow", "brightness", "sleep", "thermostat-login", "thermostat-code", "thermostat-logout", "arlo-login", "arlo-code", "arlo-resend", "arlo-logout", "wifi-scan", "wifi-join", "wifi-forget", "calendar-google", "calendar-icloud"))
    finally: history_close()

if __name__ == "__main__": main()
PYTHON
# It waits for the network by itself, so that the screen does not have to.
sed -i '/network-online.target/d' "/etc/systemd/system/pi-$id.service"
systemctl daemon-reload
remember_version

# The pass for this Pi's own screen, pi-ecoflow, pi-ecobee, pi-arlo and pi-calendar. Only your account can read it.
as_owner mkdir -p "$home/.config/pi-library"
as_owner chmod 700 "$home/.config/pi-library"
# shellcheck disable=SC2016  # the inner bash fills it in
printf '%s' "$token" | as_owner bash -c 'umask 077; cat > "$1"' - "$home/.config/pi-library/screen-token"
cat > "$keys" <<'PROGRAM'
#!/usr/bin/env python3
# Asks for your EcoFlow keys and hands them to Command center on this Pi.
import getpass, json, os, sys, urllib.error, urllib.request

try:
    with open(os.path.expanduser("~/.config/pi-library/screen-token")) as f: token = f.read().strip()
except OSError: sys.exit("Run this from the account that installed Command center, without sudo.")
print("Paste each key and press Enter. Nothing shows while you paste, so nobody can read it over your shoulder.")
try: keys = {"access": getpass.getpass("AccessKey: ").strip(), "secret": getpass.getpass("SecretKey: ").strip()}
except (EOFError, KeyboardInterrupt): sys.exit("\nNothing was changed.")
print("Checking the keys with EcoFlow...")
request = urllib.request.Request("http://localhost:8081/ecoflow", json.dumps(keys).encode(), {"Cookie": "screen=" + token, "X-Panel": "1"})
try:
    with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=60) as answer: found = json.load(answer)["ecoflow"]
except urllib.error.HTTPError as error:
    try: why = json.load(error)["error"]
    except (ValueError, KeyError): why = f"Command center answered with error {error.code}. Install it again from the menu."
    sys.exit("Not saved. " + why)
except (OSError, ValueError, KeyError): sys.exit("Not saved. Command center is not answering on this Pi.")
print(f"Saved. {found['name']} is on the EcoFlow Power Monitoring tab.")
if found["problem"]: print("EcoFlow says: " + found["problem"])
PROGRAM
cat > "$ecobee" <<'PROGRAM'
#!/usr/bin/env python3
# Signs Command center on this Pi in to your ecobee account, for a Pi without a screen.
# To sign out again:  pi-ecobee --sign-out
import getpass, json, os, sys, time, urllib.error, urllib.request

try:
    with open(os.path.expanduser("~/.config/pi-library/screen-token")) as f: token = f.read().strip()
except OSError: sys.exit("Run this from the account that installed Command center, without sudo.")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def ask(path, body=None):
    request = urllib.request.Request("http://localhost:8081/" + path, None if body is None else json.dumps(body).encode(), {"Cookie": "screen=" + token, "X-Panel": "1"})
    try:
        with opener.open(request, timeout=60) as answer: return json.load(answer)["thermostat"]
    except urllib.error.HTTPError as error:
        try: why = json.load(error)["error"]
        except (ValueError, KeyError): why = f"Command center answered with error {error.code}. Install it again from the menu."
        sys.exit(why)
    except (OSError, ValueError, KeyError): sys.exit("Command center is not answering on this Pi.")

def finished():
    """Signing in runs on its own, so this waits until it is done."""
    ends = time.monotonic() + 300
    while time.monotonic() < ends:
        now = ask("state")
        if not now or not now["busy"]: return now or {"signed": False, "code": None, "note": "The Thermostat tab was switched off"}
        time.sleep(1)
    sys.exit("This is taking too long. Look at the Thermostat tab in a few minutes.")

def main():
    if sys.argv[1:] == ["--sign-out"]:
        ask("thermostat-logout", {})
        return print("Signed out. This Pi no longer has a sign-in to ecobee.")
    if sys.argv[1:]: sys.exit("Type pi-ecobee to sign in, or pi-ecobee --sign-out to sign out.")
    now = ask("state") or ask("setting", {"name": "thermostat", "value": True})  # the tab is off until it is wanted
    if now["busy"]: sys.exit("A sign-in is already going on. Try again in a minute.")
    if now["signed"]: sys.exit("Already signed in to ecobee. To sign out, type:  pi-ecobee --sign-out")
    print("Sign in with your ecobee account. The password goes only to ecobee and is not saved.\nNothing shows while you type it.")
    email = input("Email: ").strip()
    password = getpass.getpass("Password: ")
    print("Signing in...")
    ask("thermostat-login", {"email": email, "password": password})
    del password
    now = finished()
    while now["code"]:
        if now["note"]: print(now["note"] + ".")
        code = input("Code from the text message: " if now["code"] == "text" else "Code from your authenticator app: ").replace(" ", "")
        if len(code) != 6 or not (code.isascii() and code.isdigit()): print("The code has six digits."); continue
        ask("thermostat-code", {"code": code})
        now = finished()
    if not now["signed"]: sys.exit("Not signed in. " + (now["note"] or "Try again") + ".")
    print(f"Signed in. {now['name']} is on the Thermostat tab.\nTo sign out later, type:  pi-ecobee --sign-out")

try: main()
except (EOFError, KeyboardInterrupt): sys.exit("\nStopped. You are not signed in.")
PROGRAM
cat > "$arlo" <<'PROGRAM'
#!/usr/bin/env python3
# Signs Command center on this Pi in to an Arlo account, for a Pi without a screen.
# To sign out again:  pi-arlo --sign-out
import getpass, json, os, sys, time, urllib.error, urllib.request

try:
    with open(os.path.expanduser("~/.config/pi-library/screen-token")) as f: token = f.read().strip()
except OSError: sys.exit("Run this from the account that installed Command center, without sudo.")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def ask(path, body=None):
    request = urllib.request.Request("http://localhost:8081/" + path, None if body is None else json.dumps(body).encode(), {"Cookie": "screen=" + token, "X-Panel": "1"})
    try:
        with opener.open(request, timeout=60) as answer: return json.load(answer)["arlo"]
    except urllib.error.HTTPError as error:
        try: why = json.load(error)["error"]
        except (ValueError, KeyError): why = f"Command center answered with error {error.code}. Install it again from the menu."
        sys.exit(why)
    except (OSError, ValueError, KeyError): sys.exit("Command center is not answering on this Pi.")

def finished():
    """Signing in runs on its own, so this waits until it is done."""
    ends = time.monotonic() + 300
    while time.monotonic() < ends:
        now = ask("state")
        if not now: sys.exit("The Cameras tab was switched off.")
        if not now["busy"]: return now
        time.sleep(1)
    sys.exit("This is taking too long. Look at the Cameras tab in a few minutes.")

def main():
    if sys.argv[1:] == ["--sign-out"]:
        ask("arlo-logout", {})
        return print("Signed out. This Pi no longer has your Arlo password or pictures.")
    if sys.argv[1:]: sys.exit("Type pi-arlo to sign in, or pi-arlo --sign-out to sign out.")
    now = ask("state") or ask("setting", {"name": "cameras", "value": True})  # the tab is off until it is wanted
    if now["busy"]: sys.exit("A sign-in is already going on. Try again in a minute.")
    if now["signed"] and not now["asks"]: sys.exit("Already signed in to Arlo. To sign out, type:  pi-arlo --sign-out")
    if now["code"]: pass  # stopped before the code was typed, so go on from there
    elif now["signed"]:
        print("Arlo wants a new verification code for the account on this Pi.\nAsking for one...")
        ask("arlo-resend", {}); now = finished()
    else:
        print("Sign in with a second Arlo account that you shared your cameras with.\nThe password is saved in a private file on this Pi, because Arlo has no other way to stay signed in.\nNothing shows while you type it.")
        email = input("Email: ").strip()
        password = getpass.getpass("Password: ")
        print("Signing in...")
        ask("arlo-login", {"email": email, "password": password})
        del password
        now = finished()
    while now["code"]:
        if now["note"]: print(now["note"] + ".")
        if now["code"] == "app":
            input("Approve the sign-in in the Arlo app, then press Enter here: "); code = None
        else:
            code = input("Arlo sent a code by " + ("text message" if now["code"] == "text" else "email") + ". Type it here, or type new for another one: ").replace(" ", "").lower()
        if code == "new": print("Asking for one..."); ask("arlo-resend", {})
        elif code is None or len(code) == 6 and code.isascii() and code.isdigit(): print("Checking..."); ask("arlo-code", {"code": code})
        else: print("The code has six digits."); continue
        now = finished()
    if not now["signed"] or now["asks"]: sys.exit("Not signed in. " + (now["note"] or now["problem"] or "Try again") + ".")
    print("Signed in. " + ("On the Cameras tab: " + ", ".join(c["name"] for c in now["cameras"]) if now["cameras"] else now["problem"] or "Your cameras show on the Cameras tab in a moment") + ".\nTo sign out later, type:  pi-arlo --sign-out")

try: main()
except (EOFError, KeyboardInterrupt): sys.exit("\nStopped. You are not signed in.")
PROGRAM
cat > "$calendar" <<'PROGRAM'
#!/usr/bin/env python3
# Adds a Google or iCloud calendar to Command center on this Pi, after explaining what that means.
# To remove them again:  pi-calendar google --remove   or   pi-calendar icloud --remove
import getpass, json, os, sys, textwrap, time, urllib.error, urllib.request

ABOUT = json.loads(r"""{
 "google": {
  "name": "Google",
  "how": "Google gives each calendar a private address that shows its events. You copy it from Google Calendar on a computer and paste it on this Pi. You don't sign in to Google here, and this Pi never has your Google password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every event in that one calendar, with its title, time, place and notes. It can't change anything."
    ]
   ],
   [
    "The risks",
    [
     "Anyone who gets the address can read that calendar without a password, until you reset it.",
     "The address is saved on this Pi, where only Command Center can read it. Someone who takes the SD card could still copy it.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then open that calendar's settings in Google Calendar and reset its secret address, so the old one stops working."
    ]
   ]
  ],
  "steps": [
   "On a computer, open Google Calendar, then Settings, and pick the calendar on the left.",
   "Under Integrate calendar, copy the secret address in iCal format."
  ],
  "type": "pi-calendar google",
  "steps2": "Connect to this Pi with SSH, type the command below, and paste the address.",
  "after": "Now reset the secret address in that calendar's settings in Google Calendar, so the old one stops working."
 },
 "icloud": {
  "name": "iCloud",
  "how": "Apple lets you make a separate password for one app, called an app-specific password. You make it at account.apple.com and type it here with your Apple Account's email. This Pi never has your main Apple password.",
  "parts": [
   [
    "What this Pi can see",
    [
     "Every calendar in your iCloud account, with each event's title, time, place and notes. Command Center only reads them, and you choose which ones to show."
    ]
   ],
   [
    "The risks",
    [
     "Apple doesn't limit this password to calendars, or to reading. Someone who copied it might also get into your iCloud Mail and contacts, or change your calendars.",
     "Your email and this password are saved on this Pi, where only Command Center can read them. Someone who takes the SD card could still copy them.",
     "Anyone who can see this screen, or who has Command Center's password, can read your events."
    ]
   ],
   [
    "To undo it",
    [
     "Tap Remove here. Then revoke the password at account.apple.com, under Sign-In and Security. It also stops working when you change your main Apple password."
    ]
   ]
  ],
  "steps": [
   "On your phone or computer, open account.apple.com, then Sign-In and Security, then App-Specific Passwords, and make one."
  ],
  "type": "pi-calendar icloud",
  "steps2": "On this Pi's own screen, add iCloud from the calendar and type it in. Without a screen, connect with SSH and type the command below.",
  "after": "Now revoke the password at account.apple.com, under Sign-In and Security."
 }
}""")
try:
    with open(os.path.expanduser("~/.config/pi-library/screen-token")) as f: token = f.read().strip()
except OSError: sys.exit("Run this from the account that installed Command center, without sudo.")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

def ask(path, body=None):
    request = urllib.request.Request("http://localhost:8081/" + path, None if body is None else json.dumps(body).encode(), {"Cookie": "screen=" + token, "X-Panel": "1"})
    try:
        with opener.open(request, timeout=60) as answer: return json.load(answer)["calendars"]
    except urllib.error.HTTPError as error:
        try: why = json.load(error)["error"]
        except (ValueError, KeyError): why = f"Command center answered with error {error.code}. Install it again from the menu."
        sys.exit(why)
    except (OSError, ValueError, KeyError): sys.exit("Command center is not answering on this Pi.")

def say(words, first="", rest=""): print(textwrap.fill(words, 78, initial_indent=first, subsequent_indent=rest))

def main():
    who, *more = sys.argv[1:] or [""]
    if who not in ABOUT or more not in ([], ["--remove"]): sys.exit("Type pi-calendar google or pi-calendar icloud. Add --remove to remove it again.")
    about = ABOUT[who]
    if more:
        ask("calendar-remove", {"service": who})
        return say(f"Removed. This Pi no longer has your {about['name']} calendars. {about['after']}")
    now = ask("state")
    if now["busy"]: sys.exit("Command center is adding a calendar already. Try again in a minute.")
    if who == "icloud" and now["services"][who]["on"]: sys.exit("An iCloud account is already here. To remove it, type:  pi-calendar icloud --remove")
    print(f"Before you add {about['name']}\n"); say(about["how"])
    for title, lines in about["parts"]:
        print("\n" + title)
        for line in lines: say(line, "  - ", "    ")
    if input("\nType yes if you understand and want to continue: ").strip().lower() != "yes": sys.exit("Stopped. Nothing was added.")
    print()
    for line in about["steps"]: say(line, "  - ", "    ")
    print("\nNothing shows while you type or paste.")
    if who == "google": body = {"address": getpass.getpass("Secret address in iCal format: ").strip()}
    else: body = {"email": input("Email for your Apple Account: ").strip(), "password": getpass.getpass("App-specific password: ")}
    before = {c["id"] for c in now["list"]}
    print("Checking...")
    now = ask("calendar-" + who, {**body, "understood": True})
    ends = time.monotonic() + 400
    while now["busy"] and time.monotonic() < ends: time.sleep(1); now = ask("state")
    if now["busy"]: sys.exit("This is taking too long. Look at the calendar in a few minutes.")
    added = [c["name"] for c in now["list"] if c["id"] not in before]
    if not added: sys.exit((now["note"] or "Nothing was added") + ".")
    say(f"Added: {', '.join(added)}. Tap the date on Command Center to see your events.")
    print(f"To remove it later, type:  pi-calendar {who} --remove")

try: main()
except (EOFError, KeyboardInterrupt): sys.exit("\nStopped. Nothing was added.")
PROGRAM
chmod 755 "$keys" "$ecobee" "$arlo" "$calendar"

screen=no
if command -v labwc >/dev/null; then
  screen=yes
  if ! command -v chromium >/dev/null && ! command -v chromium-browser >/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q chromium
  fi
  cat > "$opener.new" <<'PROGRAM'
#!/usr/bin/env bash
# Shows the command center full screen, once it answers. With --straight there is no desktop
# under it, so it shows that it is starting, and gives up after two minutes (exit code 3).
if [ "${1:-}" = "" ] && [ "${PI_CENTER_DESKTOP:-}" = yes ]; then exit 0; fi  # you asked for the desktop
answers() { curl -fs --noproxy '*' --max-time 5 http://localhost:8081/ >/dev/null; }
here="$HOME/.config/pi-library"
start="$here/start.html"
browser=$(command -v chromium || command -v chromium-browser)
show() {
  "$browser" --kiosk --noerrdialogs --disable-infobars --no-first-run --password-store=basic \
    --disable-extensions --disable-background-networking --disable-component-update \
    --ozone-platform=wayland --user-data-dir="$HOME/.config/pi-command-center" "file://$start"
}
# Hands in this screen's pass from a private file, because other programs can see a command's words.
page() {  # what happens once the page is open
  (umask 077; printf '<!DOCTYPE html><meta charset="utf-8"><title>Command Center</title><body style="margin:0;height:100vh;display:grid;place-content:center;background:#000;color:#cfd6e6;font:26px system-ui,sans-serif">%s<form id="f" method="post" action="http://localhost:8081/screen"><input type="hidden" name="token" value="%s"></form><script>%s</script>' \
    "$1" "$(cat "$here/screen-token")" "$2" > "$start")
}
if [ "${1:-}" != --straight ]; then
  until answers; do sleep 2; done
  page "" "f.submit()"
  show; exit
fi
rm -f "$here/ready.js"
# The browser opens while the command center is still starting. The page asks for a small file next to it until it is there.
page "Starting Command Center" 'const look=()=>{const s=document.createElement("script");s.src="ready.js?"+Date.now();s.onload=()=>f.submit();s.onerror=()=>{s.remove();setTimeout(look,400)};document.body.append(s)};look()'
logger -t pi-start "Start-up: the browser starts" || true
show &
window=$!
end=$((SECONDS + ${PI_CENTER_WAIT:-120}))
until answers; do
  if [ "$SECONDS" -ge "$end" ]; then kill "$window"; wait "$window"; exit 3; fi
  if ! kill -0 "$window" 2>/dev/null; then wait "$window"; exit; fi
  sleep .5
done
: > "$here/ready.js"
wait "$window"
PROGRAM
  chmod 755 "$opener.new"
  mv "$opener.new" "$opener"  # a new file, because the old one may be running
  as_owner mkdir -p "$(dirname "$autostart")"
  as_owner touch "$autostart"
  grep -q pi-command-center "$autostart" || echo "$opener &" >> "$autostart"
  # Only where the desktop signs in through LightDM, as on Raspberry Pi OS.
  if [ -e /etc/lightdm/lightdm.conf ] && [ -d /usr/share/wayland-sessions ]; then
    install_boot
    folder=$(as_owner xdg-user-dir DESKTOP 2>/dev/null || echo "$home/Desktop")
    if [ -d "$folder" ]; then as_owner cp /usr/share/applications/pi-command-center.desktop "$folder/"; fi
  fi
fi

cat <<DONE

The command center is running. Open it on your phone to add your Pis:

  Address     https://$(hostname).local:8081
  Or          https://$(hostname -I | awk '{print $1}'):8081
  Name        pi
  Password    $password

The first time on each device, the browser warns about the certificate, because this Pi
made its own. In Safari, tap Show Details, then visit this website. It should not ask
again on that device. If it does for no reason you know of, do not sign in.

For each Pi, install Control panel on it, then add its address and password here.
DONE
if [ "$screen" = yes ]; then
  printf '\nIt fills the screen of this Pi after the next restart:  sudo reboot\nTo leave it, press Alt+F4 on a keyboard, or uninstall it from another device.\n'
else
  printf '\nThis Pi has no desktop that can show it full screen, so use it from a web browser.\n'
fi
printf '\nTo add an EcoFlow Delta 3 Max Plus, type:  pi-ecoflow\nTo add an ecobee thermostat, type:         pi-ecobee\nTo add Arlo cameras, type:                pi-arlo\nTo add your own calendars, type:         pi-calendar google   or   pi-calendar icloud\n'
# End of command-center
