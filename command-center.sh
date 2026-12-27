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

[ "$(id -u)" -eq 0 ] || exec sudo bash "$0" "$@"
owner="${SUDO_USER:-root}"
[ "$owner" != root ] || fail "run this from your normal account, not as root."
home=$(getent passwd "$owner" | cut -d: -f6)
autostart="$home/.config/labwc/autostart"
opener=/usr/local/bin/pi-command-center
keys=/usr/local/bin/pi-ecoflow
ecobee=/usr/local/bin/pi-ecobee
arlo=/usr/local/bin/pi-arlo
as_owner() { sudo -u "$owner" -H "$@"; }

if [ "${1:-}" = --uninstall ]; then
  say "Removing it, with its list of Pis"
  remove_service
  remove_brightness
  remove_gps
  remove_wifi
  remove_updater
  rm -f "$opener" "$keys" "$ecobee" "$arlo" /opt/pi-library/dash.min.js
  as_owner rm -rf "$home/.config/pi-library"
  if [ -e "$autostart" ]; then sed -i '/pi-command-center/d' "$autostart"; fi
  as_owner rm -rf "$home/.config/pi-command-center"
  say "Removed. The normal desktop is back after the next restart. The control panels on your other Pis are unchanged."
  exit 0
fi

say "Installing the command center"
need_pi_os
add_packages python3 curl openssl avahi-daemon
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
VERSION = "1.32"  # goes up with every release of this project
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
        look(pi)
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
SETTINGS = {"power": (True, False), "network": (True, False), "starlink": (False, True), "thermostat": (False, True), "cameras": (False, True), "unit": (None, "F", "C"), "clock": (24, 12), "idle": (0, 5, 15, 30), "standby": (0, 1, 5, 15),
            "theme": ("red", "midnight", "daylight", "blue", "green", "purple", "orange", "gray", "matrix", "space", "aurora", "ocean", "campfire"), "motion": (True, False), "glass": (False, True), "detail": (False, True), "gps": (False, True), "live": ("full", "all"), "layout": ("tabs", "widgets")}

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
    """Moves a tab one place left (-1) or right (1)."""
    by = q.get("by")
    if type(by) is not int or by not in (-1, 1): raise Bad("A tab moves one place at a time.")
    with lock:
        tabs = tab_order()
        if q.get("tab") not in tabs: raise Bad("That tab is not here.")
        at = tabs.index(q["tab"])
        if not 0 <= at + by < len(tabs): return  # already first or last
        tabs[at], tabs[at + by] = tabs[at + by], tabs[at]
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
    return {"battery": None if level is None else round(level), "way": way, "minutes": left, "in": watts("powInSumW"), "out": watts("powOutSumW"),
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
    alert = next((a for a in t.get("alerts") or [] if a.get("text") and a.get("acknowledgement", "unacknowledged") == "unacknowledged"), None)
    limit = lambda key, other: number(own, key) or other
    return {"id": str(t["identifier"]), "name": str(t.get("name") or "ecobee")[:40], "connected": now.get("connected") is not False, "mode": mode, "modes": modes, "inside": number(now, "actualTemperature"),
            "humidity": now["actualHumidity"] if type(now.get("actualHumidity")) is int and 0 <= now["actualHumidity"] <= 100 else None, "heat": number(now, "desiredHeat"), "cool": number(now, "desiredCool"),
            "doing": doing, "comfort": comfort, "comforts": [{"ref": str(c["climateRef"])[:40], "name": str(c["name"])[:20], "heat": number(c, "heatTemp"), "cool": number(c, "coolTemp")} for c in climates[:5]],
            "hold": None if not event else "vacation" if kind == "vacation" else "hold", "until": until_words(event, t.get("thermostatTime")) if event else None, "fan": now["desiredFanMode"] if now.get("desiredFanMode") in ("on", "auto") else None,
            "alert": str(alert["text"])[:140] if alert else None, "gap": number(own, "heatCoolMinDelta") or 0, "limits": {"heat": (limit("heatRangeLow", 45), limit("heatRangeHigh", 79)), "cool": (limit("coolRangeLow", 65), limit("coolRangeHigh", 92))},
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
        reading = now and {**{k: now[k] for k in ("connected", "mode", "modes", "humidity", "doing", "comfort", "hold", "until", "fan", "alert")}, "comforts": [{k: c[k] for k in ("ref", "name")} for c in now["comforts"]], **{k: celsius(now[k]) for k in ("inside", "heat", "cool")},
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

def state():
    own = system()
    remember(0, own)
    def shown(p):
        now = seen.get(p["id"], {"state": None, "error": "Connecting..."})
        if still_rebooting(p["id"], now): return {"state": None, "error": "Rebooting. This takes a minute or two."}
        # It goes quiet for a moment when the new version starts.
        if not now["state"] and time.monotonic() - updating.get(p["id"], -1e9) < 180: return {"state": None, "error": "Updating Control panel. This takes a minute or two."}
        return now if not now["state"] else {**now, "state": {**now["state"], "system": with_last_update(p["id"], now["state"]["system"])}}
    with lock: return {"settings": {name: setting(name) for name in SETTINGS}, "tabs": tab_order(), "names": dict(config.get("names", {})), "screen": screen_state(), "newest": dict(newest), "all": all_state(), "ecoflow": ecoflow_state(), "internet": internet_state(), "starlink": starlink_state(), "weather": weather_state(), "wifi": wifi_state(), "thermostat": thermostat_state(), "arlo": arlo_state(), "system": with_last_update(0, own), "time": time.strftime("%H:%M"), "date": time.strftime("%A, %B ") + str(time.localtime().tm_mday),
        "pis": [{"id": p["id"], "name": p["name"], "address": p["address"], "encrypted": bool(p.get("key")), **shown(p)} for p in config["pis"]]}

PAGE = r"""<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="theme-color" content="#a80f38"><title>Command center</title><style>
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
.steps .big{font-size:22px;white-space:nowrap}.steps.heat .big{font-size:32px}@media(max-width:600px){.fit .steps.heat .big{font-size:22px}}.steps{display:grid;grid-template-columns:48px 1fr 48px;align-items:center;text-align:center;gap:6px}.btn{font:inherit;font-weight:600;min-height:46px;border:0;border-radius:13px;background:var(--off);color:var(--ink);cursor:pointer;padding:8px 14px}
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
/* The clock while nobody uses the screen. It is always dark, whatever the theme, and nothing on it moves. */
#rest{position:fixed;inset:0;z-index:9;background:#000;color:#fff;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:min(2.6vh,3.4vw);padding:3vh 4vw;text-align:center;overflow:hidden;cursor:none;--soft:#b4b4bd;--warm:#ffd166;--bad:#ff7b7b}#rest[hidden]{display:none}
[data-theme]:not([data-theme=midnight],[data-theme=daylight]) #rest{--face:var(--link)}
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
#home{display:none}.widgets #tabs,.widgets header #weather{display:none}.widgets.inside #home{display:block}.widgets.inside #date{font-size:min(24px,5.2vw);font-weight:700;letter-spacing:-.022em;color:var(--ink)}.fit.widgets header{padding-bottom:6px}.fit.widgets #date{display:block}@media(max-width:600px){.widgets #date{font-size:14px;line-height:1.2}.widgets.inside #date{font-size:18px}html.widgets:not(.fit) header{padding:10px 12px;gap:10px}html.widgets:not(.fit) #time{font-size:30px}.widgets header .btn{padding:4px 10px;font-size:16px}}
#cards{display:grid;grid-auto-flow:dense;grid-template-columns:repeat(2,1fr);grid-auto-rows:minmax(168px,1fr);gap:12px;margin-top:12px}#cards.odd>.first{grid-column:span 2}
@media(min-width:601px),(orientation:landscape){#cards{grid-template-columns:repeat(3,1fr)}#cards.n1{grid-template-columns:1fr}#cards:is(.n2,.n4){grid-template-columns:1fr 1fr}#cards.odd:is(.n1,.n3)>.first{grid-column:auto}html:not(.fit) #cards{min-height:calc(100dvh - 110px)}}
@media(orientation:portrait){#cards,#cards:is(.n2,.n4){grid-template-columns:1fr 1fr}#cards.odd:is(.n1,.n3)>.first{grid-column:span 2}}
@media(orientation:landscape){.fit #cards.n7{grid-template-columns:repeat(4,1fr)}}
.fit #cards{gap:8px;margin-top:8px;grid-auto-rows:minmax(0,1fr)}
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
.ic-pis{--c:#ff4f74}.ic-power{--c:#34c759}.ic-network,.ic-wifi{--c:#2f8fff}.ic-starlink,.ic-main{--c:#7471ff}.ic-thermostat,.ic-screen{--c:#ff9500}.ic-weather{--c:#35aee8}.ic-theme{--c:#bf5af2}.ic-units{--c:#ff5147}
.card .name .ic{width:1.25em;height:1.25em;margin-right:.4em;vertical-align:-.24em;color:var(--c)}.over-film .name .ic{color:#fff}
.item .ic{width:30px;height:30px;padding:5px;border-radius:8px;background:var(--c);color:#fff}.item b{font-weight:600}.fit .item{gap:8px;padding:6px 10px}.fit .item b{font-size:16px;letter-spacing:-.02em}.fit .item .stat{font-size:14px}.three:has(>:nth-child(2):last-child){grid-template-columns:1fr 1fr}.always.always{width:62px!important;font-size:14px;line-height:1.15}@media(orientation:landscape) and (min-width:601px){html:not(.fit) #cards.n7>#card-cameras{grid-column:span 2}}
.sky-ic{position:absolute;right:min(14px,6cqw);top:min(12px,7cqh);width:min(40cqh,26cqw,84px);height:min(40cqh,26cqw,84px)}.card .sky-ic svg,.days .sky-ic svg{width:100%;height:100%}.sun{fill:#ffc21a;stroke:#ffc21a}.puff{fill:#b9cbe0;stroke:#b9cbe0}.drops{stroke:#4aa8ff}.flakes{stroke:#8fd0ff}.zap{fill:#ffc21a;stroke:none}.moon{fill:#c9cdf2;stroke:none}[data-theme=daylight] .puff{fill:#93a7be;stroke:#93a7be}
.part{font-size:15px;font-weight:600;color:var(--soft);letter-spacing:0;margin:18px 6px 4px}.fit .part{margin:8px 4px 3px;font-size:14px}.fit .menu+.part{margin-top:10px}
[role=switch]{position:relative;background:none!important;color:transparent!important;font-size:0!important;width:62px!important;min-width:62px!important;padding:0!important}[role=switch]::before{content:"";position:absolute;left:5px;top:50%;width:52px;height:32px;margin-top:-16px;border-radius:16px;background:var(--off);transition:background-color .2s}[role=switch]::after{content:"";position:absolute;left:7px;top:50%;width:28px;height:28px;margin-top:-14px;border-radius:50%;background:#fff;box-shadow:0 2px 5px #0005;transition:transform .2s}[role=switch][aria-checked=true]::before{background:#2fb552}[role=switch][aria-checked=true]::after{transform:translateX(20px)}[role=switch]:active{transform:none!important}
.seg{background:var(--fill);border-radius:14px;gap:2px!important;padding:2px}.seg .btn{background:none;border-radius:12px}.seg .btn[aria-pressed=true]{box-shadow:0 1px 4px #0003}
.box{background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);padding:14px 16px;margin:14px 0 12px;gap:6px 14px;align-items:center}.fit .box{margin:8px 0;padding:10px 14px}.box .stat,.box .hot{font-size:15px}.box .acts{gap:8px}.fit .box .acts{flex:0 1 auto;margin-left:auto}@media(min-width:601px){.fit .box{padding:7px 14px;gap:4px 14px}.fit .box:not(:first-child){margin-top:7px}}
.meters{display:grid;grid-template-columns:repeat(4,1fr);gap:8px 18px;flex-basis:100%}@media(max-width:600px){html:not(.fit) .meters{grid-template-columns:1fr 1fr}}.meters .stat{display:flex;flex-wrap:wrap;justify-content:space-between;gap:1px 6px;align-content:end}.meters .stat::after{content:"";flex-basis:100%;height:6px;border-radius:3px;background:linear-gradient(var(--m,var(--ok)),var(--m,var(--ok))) 0/var(--v,0%) 100% no-repeat,var(--fill)}
@media(max-height:400px),(max-width:500px){.fit .tile{padding:12px 11px}.fit button.card{padding:0}.fit .box{padding:8px 11px;margin:6px 0}.fit .steps.heat .big,.fit .steps .big{font-size:18px;letter-spacing:-.04em}.fit .steps{gap:2px}}@media(max-width:500px){.fit .three:has(>:nth-child(3) .steps){grid-template-columns:3fr 5fr 5fr;gap:8px}.fit .tile:has(.heat){padding-left:7px;padding-right:7px}}@media(max-height:340px){.fit .tile{min-height:calc(42px/var(--z,1));gap:4px;padding:8px 11px}.fit .box{padding:6px 10px;gap:3px 12px}.fit .box .acts{gap:5px}}#everyone{align-items:center;background:var(--tile);border-radius:var(--round);box-shadow:inset 0 0 0 1px var(--edge);padding:10px 16px;margin:14px 0 12px}#everyone .stat,#everyone .hot{font-size:15px}#everyone .acts{flex:0 1 auto;margin-left:auto}#everyone:has(>.acts:only-child){background:none;box-shadow:none;padding:0;margin:10px 0}.fit #everyone{margin:6px 0;padding:6px 14px}.fit #everyone:has(>.acts:only-child){margin:6px 0;padding:0}.net{gap:4px}.mid{font-size:26px}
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
.glass .btn:not(.go,.sure,[aria-pressed=true],#home,#up,.item,.seg .btn,.on .btn,.done){background:#ffffff26}.glass[data-theme=daylight] .btn:not(.go,.sure,[aria-pressed=true],#home,#up,.item,.seg .btn,.on .btn,.done){background:#ffffffa6}.glass[data-theme=space]{--glass:#14143699}.glass header{background:none}.glass:not(.fit) header{background:var(--glass);-webkit-backdrop-filter:blur(24px) saturate(1.6);backdrop-filter:blur(24px) saturate(1.6)}.glass :is(#sheet form,#pad>div){background:var(--tile)}
</style><script>
// The last theme goes on before anything shows, because Safari picks the color of its own bar from the top of the page as it opens.
const wear=(t,glass)=>{document.documentElement.dataset.theme=t;document.documentElement.classList.toggle("glass",!!glass);document.querySelector("meta[name=theme-color]").content=(e=>(e.getPropertyValue("--bar")||e.getPropertyValue("--bg")).trim())(getComputedStyle(document.documentElement))};
let opened="red",glassy=false;try{opened=localStorage.theme||"red";glassy=localStorage.glass=="on"}catch{}wear(opened,glassy);
</script></head><body><div id="paper"></div><canvas id="sky" hidden></canvas><canvas id="front" hidden></canvas><header><div><div id="host"></div><div id="time"></div></div><div id="date"></div><button class="btn" id="weather" hidden></button><button class="btn" id="home">‹ Home</button><button class="btn" id="settings"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M19.2 10.2L22.1 10.5L22.1 13.5L19.2 13.8L18.3 15.8L20.2 18.1L18.1 20.2L15.8 18.3L13.8 19.2L13.5 22.1L10.5 22.1L10.2 19.2L8.2 18.3L5.9 20.2L3.8 18.1L5.7 15.8L4.8 13.8L1.9 13.5L1.9 10.5L4.8 10.2L5.7 8.2L3.8 5.9L5.9 3.8L8.2 5.7L10.2 4.8L10.5 1.9L13.5 1.9L13.8 4.8L15.8 5.7L18.1 3.8L20.2 5.9L18.3 8.2z"/><circle cx="12" cy="12" r="3"/></svg><span>Settings</span></button><div id="tabs" role="tablist"><button role="tab" id="tab-pis" aria-controls="view-pis">Pi Monitoring</button><button role="tab" id="tab-power" aria-controls="view-power">EcoFlow Power Monitoring</button><button role="tab" id="tab-network" aria-controls="view-network">Network Monitoring</button><button role="tab" id="tab-starlink" aria-controls="view-starlink" hidden>Starlink Monitoring</button><button role="tab" id="tab-thermostat" aria-controls="view-thermostat" hidden>Thermostat</button><button role="tab" id="tab-cameras" aria-controls="view-cameras" hidden>Cameras</button></div></header><main><p id="msg" role="status"></p>
<div id="view-home" class="view" role="region" aria-label="Home" hidden><div id="cards"></div></div>
<div id="view-pis" class="view" role="tabpanel" aria-labelledby="tab-pis"><div id="pis"></div></div>
<div id="view-network" class="view" role="tabpanel" aria-labelledby="tab-network" hidden><div id="network"></div></div>
<div id="view-starlink" class="view" role="tabpanel" aria-labelledby="tab-starlink" hidden><div id="starlink"></div></div>
<div id="view-thermostat" class="view" role="tabpanel" aria-labelledby="tab-thermostat" hidden><div id="thermostat"></div></div>
<div id="view-cameras" class="view" role="tabpanel" aria-labelledby="tab-cameras" hidden><div id="cameras"></div></div>
<div id="view-weather" class="view" role="region" aria-label="Weather" hidden><div id="forecast"></div></div>
<nav id="crumb" aria-label="Settings" hidden><button class="btn" id="up"></button><h2 id="topic"></h2></nav>
<div id="view-settings" class="view" role="region" aria-label="Settings" hidden><div class="area" id="area-menu"></div><div class="area" id="area-pis" hidden><div id="list"></div><div class="acts" style="margin:14px 4px"><button class="btn" id="add">Add A Pi</button><button class="btn" id="name-pis">Rename Tab</button></div></div><div class="area" id="area-wifi" hidden></div><div class="area" id="area-screen" hidden><div class="grid opts" id="opts"><label class="opt" id="dim" hidden><span>Brightness</span><input type="range" id="level" min="10" max="100" step="5" aria-label="Screen brightness"></label></div></div><div class="area" id="area-page" hidden></div></div>
<div id="view-power" class="view" role="tabpanel" aria-labelledby="tab-power" hidden><div id="power"></div><section id="keys" hidden><h2 style="margin:20px 4px 8px">Add your EcoFlow keys</h2><p style="margin:8px 4px">On this screen's Pi, open a terminal or connect with SSH, then type:</p><p style="margin:8px 4px"><code style="font-size:24px;font-weight:700">pi-ecoflow</code></p><p class="stat" style="margin:8px 4px;max-width:640px">It asks for both keys. They stay on that Pi and are never sent over your Wi-Fi unencrypted.</p></section></div></main><nav id="pages" aria-label="Pages"><button class="btn" id="back">Previous Page</button><span id="page" class="stat"></span><button class="btn" id="next">Next Page</button></nav><div id="grow" hidden></div><div id="full" role="dialog" hidden></div><div id="rest" role="button" aria-label="Clock. Touch to go back" hidden><div id="rest-date"></div><div id="rest-time"></div><div id="rest-sky"></div><div id="rest-bad"></div></div><div id="shade"></div><div id="pad" role="dialog" aria-label="ZIP code" hidden><div><p id="pad-say"></p><output id="pad-code"></output><div id="keys-0-9"></div><div class="acts"><button class="btn" id="pad-no">Cancel</button><button class="btn" id="pad-yes">Save</button></div></div></div><div id="sheet" class="over" role="dialog" aria-labelledby="sheet-title" hidden><form id="f"><h2 id="sheet-title"></h2><label>Name<input name="name" id="name" maxlength="40" autocapitalize="none" autocomplete="off" placeholder="garage" required></label><label>Address<input name="address" id="address" placeholder="garage.local" autocapitalize="off" autocorrect="off" autocomplete="off" required></label><label>Control panel password<input name="password" id="password" type="password" autocomplete="off"></label><p id="sheet-say" class="stat" role="status"></p><div class="acts"><button type="button" class="btn" id="sheet-remove">Remove</button><button type="button" class="btn" id="sheet-no">Cancel</button><button class="btn go" id="sheet-yes">Save</button></div></form></div>
<div id="board" class="over" role="dialog" aria-labelledby="board-title" hidden><div><p id="board-title"></p><div id="board-top"><button class="btn" id="board-no">Cancel</button><output id="board-text"></output><button class="btn" id="board-see">Show</button><button class="btn go" id="board-yes">Done</button></div><div id="board-keys"></div></div></div><div id="asleep" hidden></div><script>
"use strict";
// Our own icons, all on a 24 by 24 grid. They are drawn here, so a Pi needs no icon font.
const ICONS={pis:'<rect x="6" y="6" width="12" height="12" rx="2.5"/><path d="M9.5 2.5V6m5-3.5V6m-5 12v3.5m5-3.5v3.5M2.5 9.5H6m-3.5 5H6m12-5h3.5m-3.5 5h3.5"/>',power:'<path class="f" d="M13 2.5 5.5 13.5h5L10 21.5l8-11.5h-5.5z"/>',network:'<circle cx="12" cy="12" r="9"/><ellipse cx="12" cy="12" rx="4" ry="9"/><path d="M3 12h18"/>',starlink:'<path class="f" d="M4 10a8 8 0 0 0 10 10z"/><path d="m9 15 4-4m1-5a5 5 0 0 1 4 4M14 2.5a8.5 8.5 0 0 1 7.5 7.5"/>',thermostat:'<path d="M9.5 5a2.5 2.5 0 0 1 5 0v8.6a4.3 4.3 0 1 1-5 0z"/><path d="M12 9v8"/>',cameras:'<rect class="f" x="2.5" y="6.5" width="13" height="11" rx="3"/><path class="f" d="m18 11 3.5-2.5v7L18 13z"/>',
 weather:'<path class="f" d="M7 18.5a4 4 0 0 1-.5-8A5.5 5.5 0 0 1 17 9.6a4.5 4.5 0 0 1-.5 8.9z"/>',main:'<rect x="3.5" y="3.5" width="7" height="7" rx="2"/><rect x="13.5" y="3.5" width="7" height="7" rx="2"/><rect x="3.5" y="13.5" width="7" height="7" rx="2"/><rect x="13.5" y="13.5" width="7" height="7" rx="2"/>',wifi:'<path d="M2.5 9.5a13.5 13.5 0 0 1 19 0M6 13.2a8.5 8.5 0 0 1 12 0M9.3 16.6a3.9 3.9 0 0 1 5.4 0"/><path d="M12 19.8v.01"/>',screen:'<circle class="f" cx="12" cy="12" r="4"/><path d="M12 2.5v2m0 15v2M2.5 12h2m15 0h2M5.3 5.3l1.4 1.4m10.6 10.6 1.4 1.4m0-13.4-1.4 1.4M6.7 17.3l-1.4 1.4"/>',theme:'<path class="f" d="M12 3.5s6 6.3 6 10.3a6 6 0 0 1-12 0c0-4 6-10.3 6-10.3z"/>',clock:'<circle cx="12" cy="12" r="9"/><path d="M12 7v5l3.5 2"/>',units:'<circle cx="6.5" cy="7" r="2.5"/><path d="M20 9.5a5 5 0 1 0 0 6.5"/>'};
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
function tile(pi,d,u){const v=d.value,set=value=>call("set",{pi:pi.id,id:d.id,value}),name=el("span",{textContent:d.name});
 if(d.kind=="switch"){const b=el("button",{className:"tile",onclick:()=>set(v?0:100)},name,el("span",{className:"big",textContent:v==null?"--":v?"On":"Off"}));b.setAttribute("aria-pressed",!!v);return b}
 if(d.kind=="speed"){const step=n=>{const b=el("button",{className:"btn",textContent:n>0?"+":"\u2212",onclick:()=>set(Math.max(0,Math.min(100,(v||0)+n)))});b.setAttribute("aria-label",d.name+(n>0?" faster":" slower"));return b};return el("div",{className:"tile"+(v?" on":"")},name,el("div",{className:"steps"},step(-25),el("span",{className:"big",textContent:v==null?"--":v?v+"%":"Off"}),step(25)))}
 const words=v==null?"--":d.kind=="temperature"?temp(v,u):d.kind=="motion"?(v?"Moving":"Quiet"):(v?"Open":"Closed");return el("div",{className:"tile"+(d.kind=="contact"&&v?" alert":"")},name,el("span",{className:"big",textContent:words}))}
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
const NAMES={pis:"Pi Monitoring",power:"EcoFlow Power Monitoring",network:"Network Monitoring",starlink:"Starlink Monitoring",thermostat:"Thermostat",cameras:"Cameras",weather:"Weather",settings:"Settings"},SHORT={pis:"Raspberry Pis",power:"EcoFlow",network:"Network",starlink:"Starlink"};
// A name you gave a tab counts everywhere. Without one, widgets and Settings use the short name.
const nameOf=(t,short)=>S?.names?.[t]||short&&SHORT[t]||NAMES[t];
const rename=t=>openBoard({title:"New name, up to 20 letters. Leave it empty for "+(widgets&&SHORT[t]||NAMES[t])+".",text:S.names?.[t]||"",max:20,yes:"Save",ok:()=>true,done:v=>call("name-tab",{tab:t,name:v})});
// Settings: a list of topics, and each opens its own small page.
const MINE=["pis","weather","power","network","starlink","thermostat","cameras"],PAGES=["power","network","starlink","thermostat","cameras"];
const topics=()=>[["pis",nameOf("pis",true),()=>{const n=S.pis.length,on=S.pis.filter(p=>p.state).length;return n?on==n?"All online":on+" of "+n:"Add one"}],["main","Main Screen",()=>widgets?"Widgets":"Tabs"],["weather","Weather",()=>S.weather.zip_name?.split(",")[0]||S.weather.zip||(S.weather.gps?"GPS":"Not set up")],...(kiosk?[["wifi","Wi-Fi",()=>S.wifi?.networks?.find(n=>n.on)?.ssid||""]]:[]),
 ...S.tabs.filter(t=>PAGES.includes(t)).map(t=>[t,nameOf(t,true),()=>S.settings[t]?"On":"Off"]),...(kiosk?[["screen","Brightness",()=>S.screen?S.screen.level+"%":""]]:[]),["theme","Theme",()=>THEMES.find(([k])=>k==S.settings.theme)?.[1]||""],["clock","Clock",()=>S.settings.clock+" Hour"],["units","Temperatures",()=>"\u00b0"+unit("F")]];
function options(u){const set=(name,value)=>()=>call("setting",{name,value}),opt=(words,...k)=>{const seg=k.at(-1)=="seg"&&!!k.pop();return el("div",{className:"opt"},el("span",{textContent:words}),el("div",{className:seg?"seg":""},...k))},named=(b,label)=>{b.setAttribute("aria-label",label);return b},grid=(...k)=>[el("div",{className:"grid opts"},...k)],line=t=>el("p",{className:"stat",style:"margin:8px 4px;max-width:640px",textContent:t});
 const show=(name,words,label=words)=>{const on=S.settings[name],b=named(el("button",{className:"btn",textContent:on?"On":"Off",onclick:set(name,!on)}),label);b.setAttribute("role","switch");b.setAttribute("aria-checked",on);return opt(words,b)};
 const pick=(name,words,now,...choices)=>opt(words,...choices.map(([value,t])=>{const b=named(el("button",{className:"btn",textContent:t,onclick:set(name,value)}),words+": "+t);b.setAttribute("aria-pressed",value===now);return b}),"seg");
 const item=(k,t,now,id="go-"+k)=>el("button",{className:"btn item",id,onclick:()=>openArea(k,[...trail,area])},icon(k),el("b",{textContent:t}),el("span",{className:"stat",textContent:now}),el("i",{textContent:"\u203a"}));
 const nameButton=t=>named(el("button",{className:"btn",textContent:"Rename",onclick:()=>rename(t)}),"Rename "+nameOf(t,widgets)),degrees=()=>pick("unit","Temperatures",u,["F","\u00b0F"],["C","\u00b0C"]);
 {const all=topics(),group=(t,mine)=>[el("h2",{className:"part",textContent:t}),el("div",{className:"menu"},...all.filter(([k])=>MINE.includes(k)==mine).map(([k,t,now])=>item(k,t,now())))];$("area-menu").replaceChildren(...group("Pages",true),...group("This Command Center",false))}$("name-pis").onclick=()=>rename("pis");$("name-pis").textContent=widgets?"Rename Widget":"Rename Tab";
 for(const e of[...$("opts").children])if(e!=$("dim"))e.remove();  // the slider may be under a finger, so it stays
 if(kiosk){$("opts").append(pick("idle","Dim after (min)",S.settings.idle,[0,"Off"],[5,"5"],[15,"15"],[30,"30"]));$("area-wifi").replaceChildren(...wireless(opt))}
 const PAGE={
  main(){return grid(pick("layout","Layout",S.settings.layout||"tabs",["tabs","Tabs"],["widgets","Widgets"]),...S.tabs.map((t,i)=>{const name=nameOf(t,widgets),row=t in S.settings?show(t,name):opt(name),move=(by,sign,way)=>named(el("button",{className:"btn move",textContent:sign,disabled:!S.tabs[i+by],onclick:()=>call("move-tab",{tab:t,by})}),"Move "+name+" "+way);row.classList.add("wide");row.lastChild.prepend(move(-1,"\u2191","left"),move(1,"\u2193","right"),nameButton(t));if(!(t in S.settings))row.lastChild.append(el("span",{className:"stat always",textContent:"Always on"}));return row}))},
  weather(){const gps=show("gps","GPS receiver");if(gpsWords())gps.firstChild.append(el("br"),el("span",{className:"stat",textContent:gpsWords()}));return grid(opt("ZIP code"+(S.weather.zip_name?", "+S.weather.zip_name:""),el("button",{className:"btn",textContent:S.weather.zip||"Add ZIP Code",onclick:openPad})),gps,degrees())},
  theme(){const all=el("div",{className:"grid themes"},...THEMES.map(([k,t])=>{const dot=el("span",{className:"dot"}),b=named(el("button",{className:"btn",onclick:set("theme",k)},dot,t),"Colors: "+t);dot.dataset.theme=k;b.setAttribute("aria-pressed",k==S.settings.theme);return b}));return[all,...grid(...(SKIES[S.settings.theme]?[show("motion","Moving background"),show("detail","Extra detail")]:[]),show("glass","Frosted glass")),line((SKIES[S.settings.theme]?"Glass and extra detail look":"Glass looks")+" best on an iPad or a Pi 5. On the screen of a Pi 3 "+(SKIES[S.settings.theme]?"they":"it")+" can feel slow.")]},
  clock:()=>[...grid(pick("clock","Clock",S.settings.clock,[12,"12 Hour"],[24,"24 Hour"]),...(kiosk?[pick("standby","Clock screen after (min)",S.settings.standby,[0,"Off"],[1,"1"],[5,"5"],[15,"15"]),opt("See the clock screen",el("button",{className:"btn",textContent:"Show Now",onclick:startRest}))]:[])),...(kiosk?[line("When nobody has touched this screen for a while, it shows a large clock, the weather and any problems. A touch brings the page back.")]:[])],
  units:()=>[...grid(degrees()),line("Wind speed follows this too, in mph or km/h.")]};
 const page=t=>[...grid(show(t,widgets?"Show this widget":"Show this tab",nameOf(t,widgets)),opt("Name: "+nameOf(t,widgets),nameButton(t)),...(t=="thermostat"?[degrees()]:[]),...(t=="cameras"?[pick("live","Live video",S.settings.live||"full",["full","Full Screen"],["all","All"]),...(kiosk&&S.arlo?.signed?[opt("Arlo account",sureButton(0,"arlo-logout","Sign Out Of Arlo","Tap Again To Sign Out"))]:[])]:[])),
  ...(t=="network"&&kiosk?[el("div",{className:"menu"},item("wifi","Wi-Fi",S.wifi?.networks?.find(n=>n.on)?.ssid||"","to-wifi"))]:[]),
  ...(t=="power"?[S.ecoflow?el("div",{className:"acts",style:"margin:14px 4px"},sureButton(0,"remove-ecoflow","Remove EcoFlow Keys","Tap Again To Remove")):line("No EcoFlow keys yet. Its page says how to add them.")]:[]),
  ...(t=="thermostat"&&kiosk&&S.thermostat?.signed?[el("div",{className:"acts",style:"margin:14px 4px"},sureButton(0,"thermostat-logout","Sign Out Of Ecobee","Tap Again To Sign Out"))]:[]),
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
function health(id,name,s,u){const down=s.projects.filter(p=>!p.running).map(p=>p.name),use=(label,v)=>reading(label,v+"%",[0,1,3][level(v,[75,90])],["High","","Very High"],v),meters=[
  s.chip==null?el("span",{className:"stat",textContent:"Chip --"}):chipSteps(s.model)?reading("Chip",temp(s.chip,u),level(s.chip,chipSteps(s.model)),["Warm","Hot, Slowed","Too Hot"],s.chip/.85):el("span",{className:"stat",textContent:"Chip "+temp(s.chip,u)}),
  use("Memory",s.memory),use("Busy",s.load),use("Storage",s.disk)],bits=[el("span",{className:"stat",textContent:"On for "+up(s.up)})];
 if(down.length)bits.push(el("span",{className:"hot",textContent:"Stopped: "+down.join(", ")}));return el("div",{className:"pi box"},el("h2",{textContent:name}),...(s.model?[el("span",{className:"stat",textContent:shortModel(s.model)})]:[]),...bits,...(id?[version("Control panel","control-panel",s.version)]:[]),...(!id||S.system.id&&s.id==S.system.id?[version("Command center","command-center",S.system.version)]:s.center?[version("Command center","command-center",s.center.version)]:[]),el("div",{className:"meters"},...meters),...updater(id,s))}
const lasts=m=>m>=2880?Math.round(m/1440)+" days":m>=60?Math.floor(m/60)+"h"+(m%60?" "+Math.round(m%60)+"m":""):Math.round(m)+" min";
function power(){const e=S.ecoflow;$("keys").hidden=!!e;if(!e)return[];const r=e.reading,box=(name,big,small,cls)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),...(small?[el("span",{className:"stat",textContent:small})]:[])),w=v=>v==null?"--":v+" W";
 const out=[el("div",{className:"pi"},el("h2",{textContent:e.name}),...(e.at?[el("span",{className:"stat",textContent:(r?"Read at ":"Last read at ")+hours(e.at)})]:[]),...(e.problem?[el("span",{className:"hot",textContent:e.problem})]:r?[]:[el("span",{className:"stat",textContent:"Waiting for the first reading"})]))];
 if(r){const low=r.battery==null?0:r.battery<=10?3:r.battery<=20?1:0,way={charging:"Charging",discharging:"In use",idle:"Idle"}[r.way]||"";
  out.push(el("div",{className:"grid three"},box("Battery",r.battery==null?"--":r.battery+"%",(low?(low==3?"Very Low. ":"Low. "):"")+way,r.battery==null?"":"lv lv"+low),box(r.way=="charging"?"Full in":"Time left",r.minutes?lasts(r.minutes):"--"),box("Power in",w(r.in)),box("Power out",w(r.out)),box("From the wall",w(r.wall)),box("From solar",w(r.solar))))}
 return out}
const rate=b=>b==null?"--":b>=1e6?(b/1e6).toFixed(b>=1e7?0:1)+" Mbps":b>=1000?Math.round(b/1000)+" kbps":b?"Under 1 kbps":"0 kbps";
// How strong Wi-Fi has to be is our own choice: -60 dBm and up is good, below -70 is weak.
function online(name,s,error){const n=s?.network,off=!s&&/^Not answering/.test(error||""),row=(...k)=>el("span",{className:"stat"},...k),t=el("div",{className:"tile net"},el("div",{className:"both"},el("b",{textContent:name}),el("span",{className:"lv lv"+(s?0:off?3:1),textContent:s?"Online":off?"Offline":"Check"})));
 if(!s)t.append(row(error||""));else if(!n)t.append(row("Update Control Panel on this Pi to see its network"));else{const g=n.signal,l=g>=-60?0:g>=-70?1:3;t.append(row(n.address||"No address"),n.kind=="wifi"?row("Wi-Fi ",g==null?"":el("span",{className:"lv lv"+l,textContent:["Strong","Fair","","Weak"][l]+", "+g+" dBm"})):row(n.kind=="cable"?"Cable":"No connection"),row("Receiving "+rate(n.down)),row("Sending "+rate(n.up)))}return t}
function net(){const i=S.internet,box=(name,big,small,cls)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),el("span",{className:"stat",textContent:small})),own=S.system,listed=own.id&&S.pis.some(p=>p.state?.system.id==own.id);
 const why={up:"Your router still answers, so the problem is beyond it",down:"Your router does not answer either",none:"This screen's Pi has no network connection"}[i.router]||"",lasted=i.minutes==null?"":i.minutes<1?"less than a minute":lasts(i.minutes);
 return[el("div",{className:"grid three",style:"margin-top:14px"},box("Internet",i.up==null?"--":i.up?"Up":"Down",i.up==null?"Checking":i.up?"Checked every 10 seconds":why,i.up==null?"":"lv lv"+(i.up?0:3)),box("Response time",i.ms==null?"--":i.ms+" ms","Lower is better"),
  i.drop?box("Last dropped",hours(i.drop),i.over?"For "+lasted:"Still down, "+lasted+" so far","mid"):box("Last dropped","Never",i.since?"Since watching began, "+hours(i.since):"","mid")),
  el("div",{className:"grid three",style:"margin-top:12px"},...S.pis.map(p=>online(p.name,p.state?.system,p.error)),...(listed?[]:[online("This screen",own)]))]}
const mild=(c,u)=>c==null?"--":Math.round(u=="F"?c*9/5+32:c)+"\u00b0",speed=(k,u)=>k==null?"--":Math.round(u=="F"?k*.621371:k)+(u=="F"?" mph":" km/h"),myUnit=()=>unit(S.pis.find(p=>p.state)?.state.unit||"F");
function sayWeather(){const w=S.weather,r=w.reading,u=myUnit(),on=!!w.place;$("weather").hidden=!on;document.documentElement.classList.toggle("wx",on);if(on)$("weather").textContent=r?mild(r.temp,u)+u+" "+r.sky:"Weather"}
function forecast(u){const w=S.weather,r=w.reading;u=myUnit();const head=el("div",{className:"pi"},el("h2",{textContent:w.place||"No place set"}),el("span",{className:"stat",textContent:r?"Read at "+hours(w.at):w.place?(w.problem?"":"Getting the weather"):"Add a ZIP code in Settings"}),...(w.problem?[el("span",{className:"hot",textContent:w.problem})]:[]),...(gpsWords()&&!w.gps.found?[el("span",{className:"stat",textContent:"GPS: "+gpsWords()})]:[]),el("span",{className:"stat",textContent:"Weather data by Open-Meteo.com"}));
 if(!r)return[head];const box=(name,big,small)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big mid",textContent:big}),el("span",{className:"stat sky",textContent:small}));
 return[head,el("div",{className:"grid three"},box("Now",mild(r.temp,u)+u,(r.sky?r.sky+", ":"")+"feels like "+mild(r.feels,u)),box("Wind",speed(r.wind,u),"Gusts to "+speed(r.gusts,u)),box("Humidity",r.humidity==null?"--":Math.round(r.humidity)+"%",r.sunrise&&r.sunset?"Sun "+hours(r.sunrise)+" to "+hours(r.sunset):"")),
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
 const send=(what,value)=>call("thermostat",{what,value}),deg=c=>mild(c,u)+(c==null?"":u),box=(name,big,small)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big",textContent:big}),...(small?[el("span",{className:"stat",textContent:small})]:[]));
 const turn=(what,name,cls)=>{const now=aim?.what==what?aim.value:r[what],step=n=>{const b=btn(n>0?"+":"\u2212",()=>{const c=aim?.what==what?aim.value:r[what],v=u=="F"?(Math.round(c*9/5+32)+n-32)*5/9:Math.round(c*2)/2+n*.5;if(aim&&aim.what!=what)flushAim();clearTimeout(aim?.timer);aim={what,value:Math.round(Math.max(7,Math.min(33.4,v))*100)/100,timer:setTimeout(flushAim,900)};shown="";draw()},name+(n>0?" warmer":" cooler"));if(now==null)b.disabled=true;return b};
  return el("div",{className:"tile"},el("span",{textContent:name}),el("div",{className:"steps heat"},step(-1),el("span",{className:"big",textContent:now==null?"--":u=="C"?now.toFixed(1)+"\u00b0C":deg(now)}),step(1)))};
 const T=s=>s[0].toUpperCase()+s.slice(1),row=(words,...k)=>el("div",{className:"opt wide"},el("span",{textContent:words}),el("div",{},...k)),choice=(what,value,on,label,name=T(value))=>{const b=btn(name,()=>send(what,value),label+": "+name);b.setAttribute("aria-pressed",on);return b};
 return[head(t.name,...said,note(status),...(how?[note(how)]:[]),...(r.alert?[note(r.alert,true)]:[])),...pick,el("div",{className:"grid three"},box("Inside",u=="C"&&r.inside!=null?r.inside.toFixed(1)+"\u00b0C":deg(r.inside),r.humidity==null?"":"Humidity "+Math.round(r.humidity)+"%"),...(r.mode=="auto"?[turn("heat","Heat to"),turn("cool","Cool to")]:r.mode=="off"?[box("Set to","Off","No heating or cooling")]:[turn("target",r.mode=="cool"?"Cool to":"Heat to")])),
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
 const [name,say]=$("full-bar").firstChild.children;name.textContent=c.name;const battery=c.battery==null?"":" \u00b7 Battery "+c.battery+"%";say.className=v?(v.on?(v.shown?"live":"stat"):"hot"):hot?"hot":"stat";say.textContent=v?v.say+(v.shown&&v.on?battery:""):words||(c.picture?"":"No picture yet");$("full-live").hidden=!!v?.on||!able(c);$("full-live").onclick=()=>{goLive(c.id);full()};
 const loud=$("full-sound");loud.hidden=!(v?.on&&v.shown);loud.disabled=!!v?.quiet;loud.textContent=v?.quiet?"No Sound":v?.video.muted?"Turn Sound On":"Turn Sound Off";loud.onclick=()=>{sound=v.video.muted;try{localStorage.sound=sound?"on":"off"}catch{}v.video.muted=!sound;full()};
 const take=$("full-take");take.textContent=c.taking?"Taking...":"New Picture";take.hidden=!!v?.on;take.disabled=c.taking||!able(c);take.onclick=()=>{if(S.settings.live!="all")delete lives[c.id];call("arlo-picture",{id:c.id})}}
addEventListener("visibilitychange",()=>{full()});
addEventListener("keydown",e=>{if(e.key=="Escape"&&!$("full").hidden)$("full-shut").click()});
async function flushAim(){const a=aim;if(!a)return;clearTimeout(a.timer);await call("thermostat",{what:a.what,value:a.value});if(aim===a){aim=null;shown="";draw();fit()}}
function dish(){const d=S.starlink;if(!d)return[];const r=d.reading,note=(t,hot)=>el("span",{className:hot?"hot":"stat",textContent:t}),head=(...k)=>el("div",{className:"pi"},el("h2",{textContent:"Starlink"}),...k);
 if(!r)return[head(!d.problem?note("Looking for the dish"):d.problem=="away"?note("The dish can't be reached",true):note("The dish answered in a way this version doesn't understand. Its software may have changed.",true)),
  ...(d.problem=="away"?[el("p",{style:"margin:8px 4px;max-width:640px",textContent:"Connect "+(S.system.host||"this Pi")+" to the dish's own Wi-Fi or router. The readings then show up here by themselves."})]:[])];
 const box=(name,big,small,cls)=>el("div",{className:"tile"},el("span",{textContent:name}),el("span",{className:"big "+(cls||""),textContent:big}),...(small?[el("span",{className:"stat",textContent:small})]:[])),share=v=>v==null?"--":v+"%";
 return[head(note("On for "+up(r.uptime)),...(r.software?[note("Software "+r.software)]:[]),...r.notes.map(t=>note(t)),...r.alerts.map(t=>note(t,true))),
  el("div",{className:"grid three"},box("Starlink",r.online?"Online":"Offline",r.why||"","lv lv"+(r.online?0:3)),box("Receiving",rate(r.down),"In use right now","mid"),box("Sending",rate(r.up),"In use right now","mid"),
   box("Response time",r.ms==null?"--":r.ms+" ms","Lower is better"),box("Lost right now",share(r.lost),"Test signals without an answer"),box("Blocked view",share(r.blocked),r.blocked_now?"Something is in the way now":"Of the sky the dish looks at",r.blocked_now?"lv lv3":""))]}
// The Pi's own screen never scrolls. Everything shrinks a little until it fits, but buttons keep their size.
// If that is not enough, the rest goes on another page. Phones and tablets scroll as usual.
const SMALLEST=innerHeight<400?.6:.7,kiosk=location.hostname=="localhost",fitted={};document.documentElement.classList.toggle("fit",kiosk);
function blocks(box){return[...box.children].flatMap(e=>e.hidden||!e.getClientRects().length?[]:e.matches(".grid,.menu,.area,section,#pis,#power,#network,#starlink,#thermostat,#cameras,#forecast,#list")?blocks(e):[e])}
let measured="";
function tabs(){const key=[$("tabs").textContent,$("tabs").className.replace("long","").trim(),$("tabs").offsetWidth,document.documentElement.dataset.theme].join("|");if(key==measured)return;measured=key;const all=[...$("tabs").children].filter(b=>b.offsetWidth),l=$("tabs").classList;l.remove("long");l.toggle("long",all.some(b=>b.scrollWidth>b.clientWidth+1||b.getBoundingClientRect().right>innerWidth||innerWidth>700&&parseFloat(getComputedStyle(b).fontSize)<12))}
function fit(){if(!kiosk||resting)return;tabs();const main=document.querySelector("main"),v=document.querySelector(".view:not([hidden])");if(v.id=="view-home"){$("pages").classList.remove("on");$("cards").style.height=main.getBoundingClientRect().bottom-8-$("cards").getBoundingClientRect().top+"px";return}if(v.id=="view-cameras"){v.style.setProperty("--z",1);if(spread()){$("pages").classList.remove("on");v.querySelectorAll(".away").forEach(e=>e.classList.remove("away"));return}}const f=fitted[v.id+(v.id=="view-settings"?area:"")]??={z:1,page:0,since:0};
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
function openArea(a,from=a=="menu"?[]:["menu"]){if(!kiosk&&(a=="wifi"||a=="screen"))a="menu";area=a;trail=from;shown="";if(S)options(myUnit());for(const k of AREAS)$("area-"+k).hidden=k!=(AREAS.includes(a)?a:"page");crumb();first();if(a=="wifi"&&S?.wifi&&!S.wifi.busy&&Date.now()-searched>20000){searched=Date.now();call("wifi-scan",{})}else fit()}
function crumb(){$("crumb").classList.toggle("top",area=="menu");const say=k=>k=="menu"?"Settings":S&&topics().find(([t])=>t==k)?.[1]||"",back=trail.at(-1);$("topic").textContent=say(area);$("up").hidden=!back;$("up").textContent="\u2039 "+(back=="menu"?"All Settings":back?say(back):"")}
$("up").onclick=()=>{openArea(trail.at(-1),trail.slice(0,-1));scrollTo(0,0)};
const VIEWS=["home","pis","power","network","starlink","thermostat","cameras","weather","settings"];
// With widgets, the home page takes the place of the row of tabs.
let tab="pis",before="pis",widgets=false;try{widgets=localStorage.layout=="widgets"}catch{}
const shows=v=>!$("tab-"+v)?.hidden&&(v!="home"||widgets);
function view(){const on=VIEWS.find(v=>location.hash=="#"+v&&shows(v))||(widgets?"home":S?.tabs?.find(shows)||"pis"),extra=on=="settings";if(!extra)tab=on;if(!extra&&on!="weather")before=on;for(const v of VIEWS){$("view-"+v).hidden=v!=on;$("tab-"+v)?.setAttribute("aria-selected",v==on)}
 document.documentElement.classList.toggle("widgets",widgets);document.documentElement.classList.toggle("inside",widgets&&on!="home");full();$("settings").lastChild.textContent=extra?"Done":"Settings";$("settings").classList.toggle("done",extra);$("home").hidden=extra&&tab=="home";$("tab-"+on)?.scrollIntoView({inline:"center",block:"nearest"});$("crumb").hidden=!extra;title();fit()}
function title(){const on=VIEWS.find(v=>!$("view-"+v).hidden);$("date").textContent=widgets&&on!="home"?nameOf(on,true):S?.date||""}
const go=v=>{history.pushState(null,"","#"+v);first();view();scrollTo(0,0)};
for(const v of VIEWS)if($("tab-"+v))$("tab-"+v).onclick=()=>go(v);
$("settings").onclick=()=>{if($("settings").classList.contains("done"))return go(tab);openArea(tab=="home"?"menu":tab);go("settings")};$("weather").onclick=()=>go($("view-weather").hidden?"weather":before);
// A widget grows into its page, and the page shrinks back into it. One plain box moves, so a Pi 3 can keep up.
function grow(v,open){const c=$("card-"+v),from=open&&c?.getBoundingClientRect();go(open?v:"home");
 const small=from||c?.getBoundingClientRect();if(!small?.width||matchMedia("(prefers-reduced-motion:reduce)").matches||!$("grow").animate)return;
 const top=document.querySelector("header").getBoundingClientRect().bottom,w=innerWidth,h=innerHeight-top,g=$("grow");Object.assign(g.style,{left:0,top:top+"px",width:w+"px",height:h+"px"});g.hidden=false;
 const at={transform:`translate(${small.left}px,${small.top-top}px) scale(${small.width/w},${small.height/h})`,opacity:1},full={transform:"none",opacity:1};
 g.getAnimations().forEach(x=>x.cancel());g.animate(open?[at,{...full,offset:.65},{transform:"none",opacity:0}]:[{...full,opacity:.9},{...at,offset:.75},{...at,opacity:0}],{duration:open?300:260,easing:"ease-out"}).onfinish=()=>{g.hidden=true}}
$("home").onclick=()=>grow(VIEWS.find(v=>!$("view-"+v).hidden),false);
// What each widget says: one main thing, then a few lines. Trouble comes first.
const CARDS={
 weather(){const w=S.weather,r=w.reading,u=myUnit(),d=r?.days?.[0];if(!w.place)return null;if(!r)return{main:"--",lines:[[w.problem||"Getting the weather",w.problem?"hot":""]]};
  return{name:w.place.split(",")[0],main:mild(r.temp,u)+u,sky:r.sky,lines:[[r.sky?r.sky[0].toUpperCase()+r.sky.slice(1):""],...(d?[["High "+mild(d.high,u)+", low "+mild(d.low,u)]]:[]),w.problem?["Read at "+hours(w.at),"hot"]:d?.rain==null?[""]:[Math.round(d.rain)+"% chance of rain","","less"]]}},
 pis(){const all=S.pis,own=!all.length,list=(own?[{name:here(),state:{system:S.system,devices:[],unit:"F"}}]:all).map(p=>{const s=p.state?.system;if(!s)return{n:3,name:p.name,say:/^Not answering/.test(p.error||"")?"Offline":/^(Reboot|Updat|Connect)/.test(p.error||"")?p.error.split(/[. ]/)[0]:"Check"};
   const hot=chipSteps(s.model)&&s.chip!=null?level(s.chip,chipSteps(s.model)):0,full=[["Storage",s.disk],["Memory",s.memory],["Busy",s.load]].map(([k,v])=>[k,v,[0,1,3][level(v,[75,90])]]).sort((a,b)=>b[2]-a[2])[0],down=s.projects.filter(x=>!x.running)[0],open=p.state.devices.find(d=>d.kind=="contact"&&d.value);
   return down?{n:3,name:p.name,say:down.name+" stopped"}:hot>1||hot&&hot>=full[2]?{n:hot,name:p.name,say:temp(s.chip,unit(p.state.unit))}:full[2]?{n:full[2],name:p.name,say:full[0]+" "+full[1]+"%"}:open?{n:1,name:p.name,say:open.name+" open"}:{n:0,name:p.name,say:s.chip==null?"Online":temp(s.chip,unit(p.state.unit))}});
  const up=all.filter(p=>p.state).length,rows=list.map((x,i)=>({...x,i})).sort((a,b)=>b.n-a.n||a.i-b.i),most=rows.length>3?2:3;
  return{name:"Raspberry Pis",main:own?"1 online":up==all.length?(up==1?"1 online":"All "+up+" online"):up+" of "+all.length+" online",long:true,lv:own||up==all.length?0:3,lines:[...rows.slice(0,most).map((x,i)=>[[x.name,x.say],"lv lv"+x.n,i>1?"less":""]),...(rows.length>most?[["And "+(rows.length-most)+" more","","less"]]:[])]}},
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
// The widgets stay in place and only what they say changes, so a tap is never lost.
function cards(){const list=["weather",...S.tabs].filter(v=>shows(v)&&(v!="weather"||S.weather.place)),box=$("cards");if([...box.children].map(c=>c.dataset.v).join()!=list.join())box.replaceChildren(...list.map(v=>{const b=el("button",{className:"tile card",id:"card-"+v,onclick:()=>grow(v,true)});b.dataset.v=v;return b}));
 box.className="n"+list.length+(list.length%2?" odd":"");
 for(const v of list){const c=CARDS[v](),b=$("card-"+v),key=JSON.stringify([c,S.names?.[v]]);b.classList.toggle("first",v=="pis");if(b.dataset.key==key)continue;b.dataset.key=key;
  if(c.films){b.replaceChildren(el("span",{className:"films f"+c.films.length},...c.films.map(x=>film(x,"card"))),el("span",{className:"over-film"},el("span",{className:"name"},icon(v),S.names?.[v]||c.name),el("span",{className:"lines"},el("span",{className:c.lines[0][1]||"stat",textContent:c.lines[0][0]}))));continue}
  b.replaceChildren(el("span",{},...(c.sky?[skyIcon(c.sky)]:[]),el("span",{className:"name"},icon(v),S.names?.[v]||c.name||NAMES[v]),el("span",{className:"main"+(c.long?" long":"")+(c.lv==null?"":" lv lv"+c.lv),textContent:c.main}),...(c.bar==null?[]:[el("span",{className:"bar lv"+c.lv},el("i",{style:"width:"+Math.max(2,Math.min(100,c.bar))+"%"}))]),
   el("span",{className:"lines"},...c.lines.filter(l=>l[0]).map(([x,cls,less])=>Array.isArray(x)?el("span",{className:"pair "+(less||"")},el("span",{textContent:x[0]}),el("span",{className:cls,textContent:x[1]})):el("span",{className:(cls||"stat")+" "+(less||""),textContent:x})))))}}
onhashchange=view;view();let again=null;try{again=JSON.parse(sessionStorage.area);sessionStorage.removeItem("area")}catch{}openArea(...(again?.[0]||["menu"]));if(again)tab=again[1];
function draw(){if(S.locked)return location.reload();if(S.version!=(window.V??=S.version))return location.reload();$("host").textContent=S.system.host||"";$("time").textContent=hours(S.time);title();dimmer();paint();if(reopen())return;if(resting)return rest();sayWeather();const key=JSON.stringify([S.newest,S.all,S.pis,S.system.chip,S.system.memory,S.system.load,S.system.disk,S.system.update,S.system.app,S.settings,S.ecoflow,S.internet,S.starlink,S.weather,S.wifi,S.thermostat,S.arlo,S.system.network,S.tabs,S.names,S.screen?.level]);if(key==shown)return;shown=key;const flip=widgets!=(S.settings.layout=="widgets");if(flip){widgets=!widgets;tab=widgets?"home":S.tabs.find(shows)||"pis";try{localStorage.layout=widgets?"widgets":"tabs"}catch{}}const kids=everyone();let u=unit("F");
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
const wake=()=>{touched=Date.now();slept=0;if(resting){resting=false;$("rest").hidden=true;draw();fit()}if(S.screen?.asleep)call("sleep",{on:false})};for(const i of["asleep","rest"]){$(i).onclick=wake;$(i).onpointerup=()=>setTimeout(wake,80)}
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
// The clock screen. It writes only when something on it changed, and the page under it rests meanwhile.
let faced="";
function rest(){if(!S.settings.standby&&!shownNow)return wake();const now=new Date(),clock=offline?String(now.getHours()).padStart(2,"0")+":"+String(now.getMinutes()).padStart(2,"0"):S.time,w=S.weather,r=w.place&&w.reading,u=myUnit(),d=r?.days?.[0],bad=troubles(),most=bad.length>3?2:3,key=JSON.stringify([clock,S.date,S.settings.clock,u,w,bad]);if(key==faced)return;faced=key;
 $("rest-date").textContent=S.date;$("rest-time").textContent=hours(clock).replace(/ [AP]M$/,"");$("rest").classList.toggle("busy",!!bad.length);
 $("rest-sky").replaceChildren(...(r?[skyIcon(r.sky),el("span",{textContent:mild(r.temp,u)+u}),el("span",{className:"stat",textContent:w.problem?"Read at "+hours(w.at):d?"High "+mild(d.high,u)+", low "+mild(d.low,u):r.sky})]:[]));
 $("rest-bad").replaceChildren(...bad.slice(0,most).map(([n,x])=>el("span",{className:"n"+n,textContent:x})),...(bad.length>most?[el("span",{className:"stat",textContent:"And "+(bad.length-most)+" more"})]:[]))}
let shownNow=false,slept=0;  // shownNow: opened with its button, so it shows even while the setting is off
function startRest(){shownNow=true;beginRest()}
function beginRest(){resting=true;$("rest").hidden=false;draw()}
function idle(){if(!kiosk||!S?.settings)return false;const quiet=Date.now()-touched,{standby,idle:after}=S.settings;
 // Live video ends by itself after a few minutes, and the clock waits for that.
 if(standby&&!resting&&quiet>=standby*60000&&!Object.values(lives).some(v=>v.on)){shownNow=false;beginRest()}
 if(!after||S.screen.asleep||quiet<after*60000||Date.now()-slept<60000)return false;slept=Date.now();call("sleep",{on:true});return true}
call("state");setInterval(()=>{if(!busy&&!idle())call("state")},2000);
</script></body></html>
"""

def main():
    load(SAVE, config)
    load(ECOFLOW_SAVE, ecoflow)
    load(INTERNET_SAVE, internet)
    load(THERMOSTAT_SAVE, thermostat)
    load(ARLO_SAVE, arlo)
    resume_all()
    for job in (watch_ecoflow, watch_internet, watch_newest, watch_starlink, watch_weather, watch_thermostat, watch_arlo, restore_brightness): threading.Thread(target=job, daemon=True).start()
    for pi in config["pis"]: threading.Thread(target=watch, args=(pi,), daemon=True).start()
    serve(PAGE, state, {"add-pi": add_pi, "edit-pi": edit_pi, "thermostat": set_thermostat, "thermostat-pick": pick_thermostat, "thermostat-login": login_thermostat, "thermostat-code": code_thermostat, "thermostat-logout": logout_thermostat, "arlo-login": login_arlo, "arlo-code": code_arlo, "arlo-resend": resend_arlo, "arlo-logout": logout_arlo, "arlo-picture": take_picture, "arlo-live": live_camera, "move-camera": move_camera, "show-camera": show_camera, "wifi-scan": scan_wifi, "wifi-join": join_wifi, "wifi-forget": forget_wifi, "remove-pi": remove_pi, "move-pi": move_pi, "move-tab": move_tab, "name-tab": name_tab, "set": set_value, "update": update_pi, "reboot": reboot_pi, "update-app": update_app, "update-center": update_center, "update-all": update_all, "ecoflow": set_ecoflow, "remove-ecoflow": remove_ecoflow, "brightness": set_brightness, "setting": set_setting, "zip": set_zip, "sleep": set_sleep}, only_here=("ecoflow", "brightness", "sleep", "thermostat-login", "thermostat-code", "thermostat-logout", "arlo-login", "arlo-code", "arlo-resend", "arlo-logout", "wifi-scan", "wifi-join", "wifi-forget"))

if __name__ == "__main__": main()
PYTHON
remember_version

# The pass for this Pi's own screen, pi-ecoflow, pi-ecobee and pi-arlo. Only your account can read it.
as_owner mkdir -p "$home/.config/pi-library"
as_owner chmod 700 "$home/.config/pi-library"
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
chmod 755 "$keys" "$ecobee" "$arlo"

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
# Hands in this screen's pass from a private file, because other programs can see a command's words.
start="$HOME/.config/pi-library/start.html"
(umask 077; printf '<form id="f" method="post" action="http://localhost:8081/screen"><input type="hidden" name="token" value="%s"></form><script>f.submit()</script>' \
  "$(cat "$HOME/.config/pi-library/screen-token")" > "$start")
browser=$(command -v chromium || command -v chromium-browser)
exec "$browser" --kiosk --noerrdialogs --disable-infobars --no-first-run --password-store=basic \
  --ozone-platform=wayland --user-data-dir="$HOME/.config/pi-command-center" "file://$start"
PROGRAM
  chmod 755 "$opener"
  as_owner mkdir -p "$(dirname "$autostart")"
  as_owner touch "$autostart"
  grep -q pi-command-center "$autostart" || echo "$opener &" >> "$autostart"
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
printf '\nTo add an EcoFlow Delta 3 Max Plus, type:  pi-ecoflow\nTo add an ecobee thermostat, type:         pi-ecobee\nTo add Arlo cameras, type:                pi-arlo\n'
# End of command-center
