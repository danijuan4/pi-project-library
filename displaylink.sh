#!/usr/bin/env bash
# USB monitor: use a DisplayLink monitor or adapter through a USB port.
# Plug the monitor in, then run it on the Pi:  bash displaylink.sh
# Remove it:                                   bash displaylink.sh --uninstall
set -euo pipefail

# The driver's maker, Synaptics, has its own package source. This small package adds it.
KEYRING="https://www.synaptics.com/sites/default/files/Ubuntu/pool/stable/main/all/synaptics-repository-keyring.deb"
MARK=/etc/pi-library/displaylink
# Without this, Ubuntu's desktop shows no mouse cursor on a DisplayLink monitor. It has the desktop draw the cursor itself.
CURSOR=MUTTER_DEBUG_DISABLE_HW_CURSORS=1

id=displaylink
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
have() { [ "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" = installed ]; }
known() { case "$(dpkg-query -W -f='${db:Status-Status}' "$1" 2>/dev/null)" in ""|not-installed) return 1 ;; esac; }
# A driver that is only half installed would make every later system update fail, so nothing of it may stay behind.
remove_driver() {
  local p found=()
  for p in displaylink-driver evdi synaptics-repository-keyring; do if known "$p"; then found+=("$p"); fi; done
  if [ ${#found[@]} -gt 0 ]; then DEBIAN_FRONTEND=noninteractive apt-get purge -y -q "${found[@]}"; fi
  sed -i "/^$CURSOR\$/d" /etc/environment 2>/dev/null || true
  rm -f "$MARK"
}

if [ "$(id -u)" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

if [ "${1:-}" = --uninstall ]; then
  say "Removing the USB monitor driver"
  remove_driver || fail "the driver could not be removed. The lines above say why."
  apt-get update -q || true
  say "Removed. Restart the Pi to finish."
  exit 0
fi

say "Checking this Pi"
need_pi_os
# What works depends on both the Pi and its system, so name both and judge each on its own.
model=$(tr -d '\0' 2>/dev/null < "${MODEL_FILE:-/proc/device-tree/model}" || true)
release=${OS_RELEASE:-/etc/os-release}
# shellcheck disable=SC1090
system=$(. "$release"; echo "${PRETTY_NAME:-unknown}")
# shellcheck disable=SC1090
distro=$(. "$release"; echo "${ID:-}")
# shellcheck disable=SC1090
version=$(. "$release"; echo "${VERSION_ID:-}")
if [ "$distro" = debian ] && [ -e "${PI_ISSUE:-/etc/rpi-issue}" ]; then distro=pi-os; system="Raspberry Pi OS ($system)"; fi
bits=$(dpkg --print-architecture)
echo "  Pi       ${model:-not a Raspberry Pi}"
echo "  System   $system, $(case "$bits" in arm64|amd64) echo 64-bit ;; *) echo 32-bit ;; esac)"
case "$bits" in
  arm64|amd64) ;;
  *) fail "the driver needs a 64-bit system, and this one is 32-bit. Nothing was changed." ;;
esac
warnings=()
case "$model" in
  *"Pi 5"*|*"Compute Module 5"*) echo; echo "This Pi: the best choice for a USB monitor. The picture is drawn by its processor, so video can still be choppy." ;;
  *"Pi 4"*|*"Compute Module 4"*) echo; echo "This Pi: fine for a USB monitor on a blue port. Video can be choppy." ;;
  *"Pi 3"*|*"Compute Module 3"*|*"Zero 2"*)
    warnings+=("This Pi is slow for a USB monitor. A still screen may be fine, but scrolling and video will lag. Its USB ports are the older, slower kind, and it has 1 GB of memory or less."
      "Its USB ports may not have enough power for the monitor. Plan on a powered USB hub."
      "A regular monitor on its HDMI port is the better choice, and needs no driver.") ;;
  *) warnings+=("Nobody we know of has tried this on this model.") ;;
esac
case "$distro" in
  ubuntu)
    case "$version" in
      20.04|22.04|24.04|26.04|26.10) echo "This system: Ubuntu $version is on the driver maker's list." ;;
      *) warnings+=("Ubuntu $version is not on the driver maker's list, so the driver may not install.") ;;
    esac ;;
  pi-os) warnings+=("The driver is made for Ubuntu. Others have it working on Raspberry Pi OS with a Pi 4 or 5, but the monitor can stay black until you do more setup by hand.") ;;
  *) warnings+=("The driver is made for Ubuntu, and this system is something else.") ;;
esac
compgen -G '/usr/share/wayland-sessions/*.desktop' >/dev/null || compgen -G '/usr/share/xsessions/*.desktop' >/dev/null ||
  fail "this system has no desktop, so a USB monitor would stay black. Nothing was changed."

# DisplayLink devices all have the maker number 17e9. Other USB monitors can't use this driver.
usb=${USB_DEVICES:-/sys/bus/usb/devices}
# One that gets too little power keeps restarting, and is there for only a moment each time. So watch for a few
# seconds, and count how often it comes and goes. Each time it comes back, it has a new number.
echo "Looking for the monitor (a few seconds)"
monitor="" speed="" others="" number="" restarts=0 there=no
stop_at=$((SECONDS + ${WATCH:-6}))
while :; do
  now=no
  for d in "$usb"/*/; do
    vendor=""; read -r vendor 2>/dev/null < "$d/idVendor" || true
    [ "$vendor" = 17e9 ] || continue
    now=yes; n=""; read -r n 2>/dev/null < "$d/devnum" || true
    if [ "$there" = yes ] && [ -n "$n" ] && [ "$n" != "$number" ]; then restarts=$((restarts + 1)); fi
    number=${n:-$number}
    name=$(cat "$d/manufacturer" "$d/product" 2>/dev/null | tr '\n' ' ' | tr -cd '[:print:]' || true)
    if [ -n "$name" ] || [ -z "$monitor" ]; then monitor=${name:-DisplayLink device}; fi
    speed=$(cat "$d/speed" 2>/dev/null || echo "$speed")
    break
  done
  if [ "$there" = yes ] && [ $now = no ]; then restarts=$((restarts + 1)); fi
  there=$now
  [ "$SECONDS" -lt "$stop_at" ] || break
  sleep 0.05
done
for d in "$usb"/*/; do
  [ -e "$d/idVendor" ] || continue
  [ "$(cat "$d/bDeviceClass" 2>/dev/null)" != 09 ] || continue
  others+="  $(cat "$d/idVendor" 2>/dev/null):$(cat "$d/idProduct" 2>/dev/null) $(cat "$d/manufacturer" "$d/product" 2>/dev/null | tr '\n' ' ' | tr -cd '[:print:]' || true)"$'\n'
done
if [ -z "$monitor" ]; then
  echo "Other USB devices that are plugged in:"; printf '%s' "${others:-  none
}"
  fail "no DisplayLink monitor was found, so nothing was changed. Plug it into this Pi and run this again. If it is plugged in, it either needs more power, such as from a powered USB hub, or it is not a DisplayLink monitor."
fi
echo "Found: $monitor"
# Once can be a monitor that was only just plugged in.
if [ "$restarts" -gt 1 ] || [ "$there" = no ]; then
  warnings+=("The monitor keeps turning off and on again. It is most likely not getting enough power from this Pi, and it will not work until that is fixed. Use a USB 3 hub that has its own power adapter, or try another USB 3 cable.")
fi
case "$model" in *"Pi 4"*|*"Pi 5"*)
  if [ "${speed:-0}" -lt 5000 ] 2>/dev/null; then echo "It is on a slow USB 2 connection. Move it to a blue port."; fi ;;
esac
if [ ${#warnings[@]} -gt 0 ]; then
  say "Before you go on"
  printf '  - %s\n' "${warnings[@]}"
  echo; echo "Nothing has been changed yet."
  if [ "${1:-}" != --yes ]; then
    answer=""
    if [ -t 0 ]; then read -r -p "Install it anyway? Type yes, or press Enter to stop: " answer || true; fi
    case "$answer" in [yY]|[yY][eE][sS]) ;; *) fail "nothing was changed. To install it without this question, add --yes to the command." ;; esac
  fi
fi

if have displaylink-driver; then
  say "The driver is already installed. Checking for a newer one"
fi

say "Installing what the driver needs"
kernel=$(uname -r)
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q curl ca-certificates dkms
if [ ! -e "/lib/modules/$kernel/build/Makefile" ]; then
  apt-get install -y -q "linux-headers-$kernel" ||
    fail "the parts to build a driver for this system's version ($kernel) are no longer offered. Update the system, restart the Pi, then run this again."
fi
# With this one, a later system update also brings what is needed to rebuild the driver.
case "$kernel" in
  *-raspi) headers=linux-headers-raspi ;;
  *-rpi-v8) headers=linux-headers-rpi-v8 ;;
  *-rpi-2712) headers=linux-headers-rpi-2712 ;;
  *) headers="" ;;
esac
if [ -n "$headers" ] && ! have "$headers"; then
  apt-get install -y -q "$headers" || echo "Could not add $headers. After a system update, you may have to run this again."
fi

if ! have synaptics-repository-keyring; then
  work=$(mktemp -d)
  trap 'rm -rf "$work"' EXIT
  chmod 755 "$work"
  curl -fsSL "$KEYRING" -o "$work/keyring.deb" || fail "could not download from synaptics.com. Check the Pi's internet connection."
  [ "$(dpkg-deb -f "$work/keyring.deb" Package 2>/dev/null)" = synaptics-repository-keyring ] ||
    fail "synaptics.com did not send the file it should have. Try again later."
  apt-get install -y -q "$work/keyring.deb"
  apt-get update -q
fi

undo() {
  echo; tail -n 15 /var/lib/dkms/evdi/*/build/make.log 2>/dev/null || true
  say "Taking the driver out again"
  remove_driver || true
  fail "$1 The driver is gone from this Pi again."
}
say "Installing the driver (5 to 15 minutes, because part of it is built on the Pi)"
# evdi is named here because on a PC the driver would otherwise bring in a different kernel to get it.
apt-get install -y -q evdi displaylink-driver || undo "the driver did not install. The lines above say why."
built() { modinfo -k "$kernel" evdi >/dev/null 2>&1 || [ -n "$(find "/lib/modules/$kernel/" -name 'evdi.ko*' -print -quit 2>/dev/null)" ]; }
built || undo "the driver does not work with this system's version ($kernel) yet."

install -d -m 755 /etc/pi-library
echo "$monitor" > "$MARK"
if [ "$distro" = ubuntu ] && ! grep -q "^${CURSOR%=*}=" /etc/environment 2>/dev/null; then
  if [ -s /etc/environment ] && [ -n "$(tail -c 1 /etc/environment)" ]; then echo >> /etc/environment; fi
  echo "$CURSOR" >> /etc/environment
fi

cat <<DONE

The driver is installed. Two steps left:

  1. Restart this Pi:  sudo reboot
  2. Log in to the desktop on the Pi. The monitor should come on by itself.
     To arrange it, open Settings, then Displays.

If the desktop warns of low voltage, or the monitor keeps turning off and on, it
needs more power than this Pi can give. Use a USB 3 hub with its own power adapter.

DONE
if [ "$distro" = pi-os ]; then
  cat <<DONE
On Raspberry Pi OS, if it stays black: run  sudo raspi-config  and choose
Advanced Options, Wayland, X11. Restart, then open Screen Configuration.
This guide has the rest: https://github.com/jonkpirateboy/DisplayLink-on-Raspberry-Pi
DONE
else
  cat <<DONE
If it stays black, unplug it, wait ten seconds and plug it in again. If that
does not help, this shows what the driver says:  systemctl status displaylink-driver
DONE
fi
