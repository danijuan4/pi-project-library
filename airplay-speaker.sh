#!/usr/bin/env bash
# AirPlay speaker: play music from an iPhone or iPad through speakers on the Pi.
# Run it on the Pi:  bash airplay-speaker.sh "Kitchen"
# Remove it:         bash airplay-speaker.sh --uninstall
set -euo pipefail

id=airplay-speaker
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

if [ "$(id -u)" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

if [ "${1:-}" = --uninstall ]; then
  say "Removing the AirPlay speaker"
  if [ -e /etc/shairport-sync.conf.before-pi-library ]; then
    mv /etc/shairport-sync.conf.before-pi-library /etc/shairport-sync.conf
  fi
  remove_package shairport-sync
  say "Removed."
  exit 0
fi

name="${1:-Pi Speaker}"
cards="${ASOUND_CARDS:-/proc/asound/cards}"

say "Checking this Pi"
need_pi_os
case "$name" in *[\"\\]*) fail "the speaker name cannot contain quotes or backslashes." ;; esac

# Lines look like:  1 [Headphones     ]: bcm2835_headpho - bcm2835 Headphones
# Best first: a USB sound card or HAT, then the headphone jack, then HDMI.
ids=$(sed -n 's/^ *[0-9][0-9]* \[\([^] ]*\) *\]:.*/\1/p' "$cards" 2>/dev/null || true)
[ -n "$ids" ] || fail "no sound output found. Plug in a USB sound card or speaker, then run this again."
card=$(printf '%s\n' "$ids" | grep -vi -e headphones -e hdmi | head -n1 || true)
[ -n "$card" ] || card=$(printf '%s\n' "$ids" | grep -i headphones | head -n1 || true)
[ -n "$card" ] || card=$(printf '%s\n' "$ids" | head -n1)
echo "Sound will come out of: $card"

say "Installing the AirPlay receiver"
add_packages shairport-sync avahi-daemon

if [ -e /etc/shairport-sync.conf ] && [ ! -e /etc/shairport-sync.conf.before-pi-library ]; then
  cp /etc/shairport-sync.conf /etc/shairport-sync.conf.before-pi-library
fi
cat > /etc/shairport-sync.conf <<CONF
general = {
  name = "$name";
  output_backend = "alsa";
};
alsa = {
  output_device = "default:CARD=$card";
};
CONF

systemctl enable --now avahi-daemon shairport-sync
systemctl restart shairport-sync

say "Checking that it is running"
sleep 3
systemctl is-active --quiet shairport-sync ||
  fail "the receiver did not start. Run: journalctl -u shairport-sync -n 30"

cat <<DONE

Your AirPlay speaker is ready.

On your iPhone or iPad: play something, tap the AirPlay button, choose "$name".
Your phone and the Pi must be on the same Wi-Fi.
DONE
