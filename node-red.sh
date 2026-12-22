#!/usr/bin/env bash
# Node-RED: build automations by joining blocks in a web page.
# Run it on the Pi from your normal account:  bash node-red.sh
# Remove it:                                  bash node-red.sh --uninstall
set -euo pipefail

INSTALLER="https://raw.githubusercontent.com/node-red/linux-installers/master/deb/update-nodejs-and-nodered"

id=node-red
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

[ "$(id -u)" -ne 0 ] || fail "run this from your normal account, without sudo. It asks for your password when needed."

if [ "${1:-}" = --uninstall ]; then
  say "Removing Node-RED"
  sudo systemctl disable --now nodered 2>/dev/null || true
  sudo npm remove -g node-red >/dev/null 2>&1 || true
  sudo rm -f /lib/systemd/system/nodered.service /usr/bin/node-red-{start,stop,restart,reload,log} \
    /usr/share/applications/Node-RED.desktop /etc/logrotate.d/nodered
  sudo systemctl daemon-reload
  say "Removed. Your automations are still in $HOME/.node-red. Delete that folder if you don't want them."
  exit 0
fi

need_pi_os
command -v curl >/dev/null || { sudo apt-get update -q; sudo apt-get install -y -q curl; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL "$INSTALLER" -o "$work/install.sh" || fail "could not download Node-RED. Check the Pi's internet connection."

say "Installing Node-RED with its own installer (10 to 20 minutes on a Pi 3)"
bash "$work/install.sh" --confirm-install --skip-pi --no-init
command -v node-red >/dev/null || fail "Node-RED did not install. Its log is /var/log/nodered-install.log"

# Without a password, anyone on your Wi-Fi could change your automations.
settings="$HOME/.node-red/settings.js"
modules="$(npm root -g)/node-red"
mkdir -p "$HOME/.node-red"
[ -e "$settings" ] || cp "$modules/settings.js" "$settings"
password=""
if ! grep -qE '^[[:space:]]*(adminAuth[[:space:]]*:|module\.exports\.adminAuth)' "$settings"; then
  say "Setting a password"
  password=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
  echo "Sign in as pi, with the password $password"
  hash=$(cd "$modules" && PASSWORD="$password" node -e '
    let b; try { b = require("bcrypt") } catch { b = require("bcryptjs") }
    console.log(b.hashSync(process.env.PASSWORD, 8))')
  cat >> "$settings" <<AUTH

// Added by the Pi project library
module.exports.adminAuth = { type: "credentials", users: [{ username: "pi", password: "$hash", permissions: "*" }] };
AUTH
fi

sudo systemctl enable nodered
sudo systemctl restart nodered

say "Checking that it is running"
for _ in $(seq 30); do
  if curl -fs http://localhost:1880/ >/dev/null; then break; fi
  sleep 2
done
curl -fs http://localhost:1880/ >/dev/null || fail "Node-RED installed but is not answering. Run: node-red-log"

cat <<DONE

Node-RED is running. Open it in a web browser:

  Address     http://$(hostname -I | awk '{print $1}'):1880
  Name        pi
  Password    ${password:-the one you set before}
DONE
