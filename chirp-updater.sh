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
