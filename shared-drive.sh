#!/usr/bin/env bash
# Shared drive: a folder on the Pi that opens in the Files app on iPhone and iPad.
# Run it on the Pi:  bash shared-drive.sh
# To share a USB disk instead:  bash shared-drive.sh /media/pi/MyDisk
set -euo pipefail

say()  { printf '\n==> %s\n' "$*"; }
fail() { printf '\nStopped: %s\n' "$*" >&2; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  exec sudo bash "$0" "$@"
fi

folder="${1:-/srv/pi-drive}"
owner="${SUDO_USER:-root}"

say "Checking this Pi"
command -v apt-get >/dev/null || fail "this needs Raspberry Pi OS, or another Debian-based system."
[ "$owner" != root ] || fail "run this from your normal account, not as root."
case "$folder" in /*) ;; *) fail "give the folder as a full path, such as /media/$owner/MyDisk." ;; esac
[ "$#" -eq 0 ] || [ -d "$folder" ] || fail "$folder does not exist. Is the disk plugged in?"

say "Installing the file server"
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y -q samba avahi-daemon

say "Setting up the folder"
if [ ! -d "$folder" ]; then
  install -d -m 750 -o "$owner" -g "$(id -gn "$owner")" "$folder"
fi
sudo -u "$owner" test -w "$folder" || fail "$owner cannot write to $folder."

cat > /etc/samba/pi-library.conf <<CONF
[Pi Drive]
   path = $folder
   valid users = $owner
   read only = no
   create mask = 0640
   directory mask = 0750
   vfs objects = catia fruit streams_xattr
   fruit:metadata = stream
CONF
if ! grep -q '^include = /etc/samba/pi-library.conf' /etc/samba/smb.conf; then
  cp /etc/samba/smb.conf /etc/samba/smb.conf.before-pi-library
  printf '\ninclude = /etc/samba/pi-library.conf\n' >> /etc/samba/smb.conf
fi
testparm -s >/dev/null 2>&1 || fail "the file server rejected its settings. Run: testparm"

password=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
printf '%s\n%s\n' "$password" "$password" | smbpasswd -s -a "$owner" >/dev/null
systemctl enable --now smbd avahi-daemon
systemctl restart smbd

say "Checking that the drive opens"
sleep 2
apt-get install -y -q smbclient
printf 'username = %s\npassword = %s\n' "$owner" "$password" |
  smbclient "//127.0.0.1/Pi Drive" -A /dev/stdin -c 'ls' >/dev/null ||
  fail "the drive is set up but did not open. Run: systemctl status smbd"

cat <<DONE

Your shared drive is ready.

On your iPhone or iPad: Files app, Browse, the ... button, Connect to Server.

  Server      smb://$(hostname).local
  Or          smb://$(hostname -I | awk '{print $1}')
  Name        $owner
  Password    $password

Files are kept in $folder on the Pi.
DONE
