#!/usr/bin/env bash
# Pi-hole: blocks ads and trackers for every device on your Wi-Fi.
# Run it on the Pi:  bash pi-hole.sh
set -euo pipefail

BLOCKLIST="https://raw.githubusercontent.com/StevenBlack/hosts/master/hosts"
INSTALLER="https://raw.githubusercontent.com/pi-hole/pi-hole/master/automated%20install/basic-install.sh"

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

say "Checking this Pi"
command -v apt-get >/dev/null || fail "this needs Raspberry Pi OS, or another Debian-based system."
if command -v pihole >/dev/null; then
  say "Pi-hole is already installed. To update it, run: sudo pihole -up"
  exit 0
fi
if [ -e /etc/pihole/pihole.toml ]; then
  # Ours, from a run that was interrupted, is safe to reuse. Anyone else's is not.
  grep -q '^# pi-library' /etc/pihole/pihole.toml ||
    fail "/etc/pihole holds settings from an earlier Pi-hole. Move that folder away, then run this again."
fi
for port in 53 80; do
  # 127.0.0.53 and .54 are the system's own resolver; Pi-hole's installer handles it.
  users=$(ss -Hltn "sport = :$port" | grep -v '127\.0\.0\.5[34]' || true)
  if [ -n "$users" ]; then
    fail "another program already uses port $port, which Pi-hole needs. Use a fresh Pi or remove that program."
  fi
done

say "Installing what the setup needs"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q curl ca-certificates

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL "$INSTALLER" -o "$work/install.sh" || fail "could not download Pi-hole. Check the Pi's internet connection."

# Pi-hole's own installer skips its questions only when a settings file exists.
install -d -m 755 /etc/pihole
cat > /etc/pihole/pihole.toml <<'TOML'
# pi-library
[dns]
  upstreams = ["9.9.9.9", "149.112.112.112"]
TOML

say "Installing Pi-hole (5 to 15 minutes on most Pis)"
bash "$work/install.sh" --unattended

say "Adding the blocklist"
/opt/pihole/gravity.sh --newdb
/opt/pihole/gravity.sh --addadlist "$BLOCKLIST"
pihole -g

password=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
pihole setpassword "$password" >/dev/null

say "Checking that it blocks ads"
answer=""
for _ in 1 2 3 4 5 6 7 8 9 10; do
  answer=$(dig +short +time=2 +tries=1 @127.0.0.1 doubleclick.net 2>/dev/null || true)
  [ "$answer" = "0.0.0.0" ] && break
  sleep 2
done
[ "$answer" = "0.0.0.0" ] || fail "Pi-hole installed, but it is not blocking yet. Run: pihole status"

ip=$(hostname -I | awk '{print $1}')
cat <<DONE

Pi-hole is running and blocking ads.

  Dashboard   http://$ip/admin
  Password    $password

Two steps left, in your router's settings:
  1. Reserve the address $ip for this Pi, so it never changes.
  2. Set the DNS server to $ip.
Then turn Wi-Fi off and on again on your phone or tablet.
DONE
