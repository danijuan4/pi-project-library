#!/usr/bin/env bash
# Installs the pi-library command, then opens the menu.
set -euo pipefail

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/pi-library" <<'COMMAND'
#!/usr/bin/env bash
# Opens the Pi project library, using its newest menu when the Pi is online.
base="${PI_LIBRARY_URL:-https://raw.githubusercontent.com/danijuan4/pi-project-library/main}"
library="$HOME/.local/share/pi-library"
mkdir -p "$library"
if curl -fsSL --max-time 30 "$base/menu.sh" -o "$library/menu.new" && [ -s "$library/menu.new" ]; then
  mv "$library/menu.new" "$library/menu.sh"
fi
[ -s "$library/menu.sh" ] || { echo "Could not download the library. Check the Pi's internet connection."; exit 1; }
exec bash "$library/menu.sh"
COMMAND

if ! command -v whiptail >/dev/null || ! command -v curl >/dev/null; then
  sudo apt-get update -q
  sudo apt-get install -y -q whiptail curl
fi
sudo install -m 755 "$work/pi-library" /usr/local/bin/pi-library
echo "Installed. Open the library any time by typing: pi-library"
# Piped from curl, this script's input is not the keyboard, so point the menu at it.
if [ -t 1 ] && [ -r /dev/tty ]; then pi-library < /dev/tty; fi
