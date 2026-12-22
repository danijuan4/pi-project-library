#!/usr/bin/env bash
# Plant waterer: checks the soil and runs a small pump when it is dry.
# Run it on the Pi:  bash plant-waterer.sh  [soil pin] [pump pin] [seconds] [hours between] [high|low]
# Remove it:         bash plant-waterer.sh --uninstall
set -euo pipefail
id=plant-waterer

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

# Reads the program from standard input and runs it as a background service.
# Settings come from /etc/pi-library/<project>.env.
install_service() {
  local user_lines="DynamicUser=yes"
  if [ "${2:-}" = root ]; then
    user_lines="User=root"
  elif [ "${2:-}" != no-pins ]; then
    getent group gpio >/dev/null || fail "this system has no GPIO access group. Use Raspberry Pi OS."
    user_lines="$user_lines
SupplementaryGroups=gpio"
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

[ "$(id -u)" -eq 0 ] || exec sudo bash "$0" "$@"
if [ "${1:-}" = --uninstall ]; then
  say "Removing it"
  remove_service
  say "Removed. The pins are free for something else."
  exit 0
fi

soil=$(gpio "${1:-22}")
pump=$(gpio "${2:-23}")
seconds=$(number "${3:-5}")
hours=$(number "${4:-6}")
relay=$(high_or_low "${5:-high}")
[ "$soil" != "$pump" ] || fail "the soil sensor and the pump need different pins."
awk "BEGIN { exit !($seconds > 0 && $seconds <= 60) }" || fail "choose 1 to 60 seconds of watering."
awk "BEGIN { exit !($hours >= 1) }" || fail "leave at least 1 hour between waterings."

say "Installing the plant waterer"
need_pi_os
add_packages python3-gpiozero python3-lgpio
printf 'SOIL=%s\nPUMP=%s\nSECONDS_ON=%s\nHOURS=%s\nRELAY=%s\n' "$soil" "$pump" "$seconds" "$hours" "$relay" > "/etc/pi-library/$id.env"

install_service "Plant waterer" <<'PYTHON'
import os, signal, sys, time, urllib.request

def setting(name): return os.environ[name]

def stop(*_): sys.exit(0)  # a clean exit lets gpiozero switch the pins off
signal.signal(signal.SIGTERM, stop)

def alert(title, text):
    """Send a phone alert. Returns False if it could not be sent."""
    url = os.environ.get("NTFY_URL", "https://ntfy.sh") + "/" + setting("TOPIC")
    try:
        urllib.request.urlopen(urllib.request.Request(url, text.encode(), {"Title": title}), timeout=15).close()
        print("alert sent:", title, flush=True)
        return True
    except OSError as error:
        print("alert not sent:", error, flush=True)
        return False
from gpiozero import DigitalInputDevice, OutputDevice

WAIT = float(os.environ.get("WAIT", "60"))
STAMP = os.path.join(os.environ.get("STATE_DIRECTORY", "."), "last-watering")

def last_watering():
    try: return float(open(STAMP).read())
    except (OSError, ValueError): return 0

def main():
    soil = DigitalInputDevice(int(setting("SOIL")))  # these sensors read high when dry
    pump = OutputDevice(int(setting("PUMP")), active_high=setting("RELAY") == "high")
    dry = 0
    while True:
        dry = dry + 1 if soil.value else 0
        # Saved on disk, so a restart cannot water twice.
        if dry >= 3 and time.time() - last_watering() >= float(setting("HOURS")) * 3600:
            with open(STAMP, "w") as f: f.write(str(time.time()))
            print("watering", flush=True)
            try:
                pump.on()
                time.sleep(float(setting("SECONDS_ON")))
            finally:
                pump.off()
            dry = 0
        time.sleep(WAIT)

if __name__ == "__main__": main()
PYTHON

cat <<DONE

The plant waterer is running. Soil sensor on GPIO $soil, pump on GPIO $pump.

When the soil stays dry it waters for $seconds seconds, at most every $hours hours.
Test with the pump in a cup of water first, and stay nearby for the first few days.
DONE
