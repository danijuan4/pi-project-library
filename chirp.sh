#!/usr/bin/env bash
# CHIRP: program ham radios from the Pi, over a USB programming cable.
# Run it on the Pi from your normal account:  bash chirp.sh
# It also installs the updater, which you run later with:  chirp-update
# Remove both:  bash chirp.sh --uninstall
set -euo pipefail

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || fail "run this from your normal account, without sudo. It asks for your password when needed."

if [ "${1:-}" = --uninstall ]; then
  say "Removing CHIRP"
  pipx uninstall chirp 2>/dev/null || true
  if dpkg -s chirp >/dev/null 2>&1; then sudo apt-get purge -y -q chirp; fi
  rm -f "$HOME/.local/bin/chirp-update" "$HOME"/.local/share/applications/chirp*pi-library.desktop
  say "Removed. Radio files you saved are still where you put them."
  exit 0
fi

say "Checking this Pi"
command -v apt-get >/dev/null || fail "this needs Raspberry Pi OS, or another Debian-based system."

mkdir -p "$HOME/.local/bin" "$HOME/.local/share/applications"
updater="$HOME/.local/bin/chirp-update"
cat > "$updater" <<'UPDATER'
#!/usr/bin/env bash
# CHIRP updater: looks on the CHIRP website for a newer build and installs it.
# Run it on the Pi from your normal account:  bash chirp-updater.sh
# It also works as a first install of CHIRP itself.
set -euo pipefail

ARCHIVE="${CHIRP_ARCHIVE:-https://archive.chirpmyradio.com/chirp_next}"

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -ne 0 ] || fail "run this from your normal account, without sudo."

packages=(curl ca-certificates python3-wxgtk4.0 python3-yattag pipx)
if ! dpkg -s "${packages[@]}" >/dev/null 2>&1; then
  say "Installing what CHIRP needs"
  sudo apt-get update -q
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q "${packages[@]}"
fi

# The website keeps one folder per build, with the date at the end of its name.
say "Checking the CHIRP website"
listing=$(curl -fsSL --retry 2 --max-time 60 "$ARCHIVE/") ||
  fail "could not reach the CHIRP website. Nothing was changed."
folder=$(printf '%s' "$listing" | grep -oE 'href="[A-Za-z0-9_-]*[0-9]{8}/?"' |
  sed -E 's/^href="//; s/"$//; s#/$##' |
  sed -E 's/^(.*)([0-9]{8})$/\2 \1\2/' | sort | tail -n1 | cut -d' ' -f2 || true)
[ -n "$folder" ] || fail "the CHIRP website looks different than expected. Nothing was changed."
files=$(curl -fsSL --retry 2 --max-time 60 "$ARCHIVE/$folder/") ||
  fail "could not open the newest build. Nothing was changed."
wheel=$(printf '%s' "$files" | grep -oE 'chirp-[0-9]{8}-py3-none-any\.whl' | sort | tail -n1 || true)
[ -n "$wheel" ] || fail "the newest build has no .whl file yet. Nothing was changed. Try again later."

newest=$(printf '%s' "$wheel" | grep -oE '[0-9]{8}')
installed=$(pipx runpip chirp list --local --format=freeze 2>/dev/null |
  sed -nE 's/^chirp==([0-9]{8}).*/\1/p' || true)
echo "Installed: ${installed:-none}"
echo "Newest:    $newest"
if [ -n "$installed" ] && [ "$installed" -ge "$newest" ]; then
  say "CHIRP is already up to date."
  exit 0
fi

say "Downloading $wheel"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fL --retry 2 "$ARCHIVE/$folder/$wheel" -o "$work/$wheel" || fail "the download failed. Nothing was changed."
python3 -m zipfile -t "$work/$wheel" >/dev/null || fail "the download is damaged. Nothing was changed. Try again."

say "Installing CHIRP $newest"
pipx install --force --system-site-packages "$work/$wheel"
"$HOME/.local/bin/chirp" --help >/dev/null || fail "CHIRP $newest installed but does not start."

say "CHIRP is now version $newest. Close and reopen CHIRP if it was open."
UPDATER
chmod +x "$updater"

# The updater installs the newest CHIRP when none is there yet.
if bash "$updater"; then
  program="$HOME/.local/bin/chirp"
else
  say "Using the older copy of CHIRP that comes with your system instead"
  sudo apt-get update -q
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q chirp ||
    fail "no copy of CHIRP could be installed. Check the Pi's internet connection."
  program=$(command -v chirpw || command -v chirp) || fail "CHIRP installed but its program is missing."
  "$program" --help >/dev/null || fail "CHIRP installed but does not start. Run: $program"
fi

say "Allowing your account to use the programming cable"
sudo usermod -a -G dialout "$(id -un)"

say "Adding CHIRP and its updater to the desktop menu"
cat > "$HOME/.local/share/applications/chirp-pi-library.desktop" <<MENU
[Desktop Entry]
Type=Application
Name=CHIRP radio programmer
Exec=$program
Icon=audio-input-microphone
Categories=Utility;HamRadio;
MENU
cat > "$HOME/.local/share/applications/chirp-update-pi-library.desktop" <<MENU
[Desktop Entry]
Type=Application
Name=Update CHIRP
Exec=bash -c "$updater; read -rp 'Press Enter to close.'"
Icon=system-software-update
Terminal=true
Categories=Utility;HamRadio;
MENU

cat <<DONE

CHIRP is installed.

  1. Restart the Pi once, so it can use the cable:  sudo reboot
  2. Plug in the programming cable, then open CHIRP from the desktop menu.
  3. In CHIRP: Radio, Download from radio. Save that file before you change anything.

To update CHIRP later, open "Update CHIRP" from the menu, or run: chirp-update
CHIRP has a window, so use a screen on the Pi or a remote desktop.
DONE
