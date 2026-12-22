#!/usr/bin/env bash
# Pi library: fetches the newest menu and opens it. The pi-library command runs this.
base="${PI_LIBRARY_URL:-https://raw.githubusercontent.com/danijuan4/pi-project-library/main}"
library="$HOME/.local/share/pi-library"
mkdir -p "$library"
echo "Opening the Pi project library..."
if curl -fsSL --max-time 30 "$base/menu.py" -o "$library/menu.py.new" 2>/dev/null && [ -s "$library/menu.py.new" ]; then
  mv "$library/menu.py.new" "$library/menu.py"
fi
[ -s "$library/menu.py" ] || { echo "Could not download the menu. Check the Pi's internet connection."; exit 1; }
exec python3 "$library/menu.py"
