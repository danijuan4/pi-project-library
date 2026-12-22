#!/usr/bin/env bash
# Pi library: a menu for browsing and installing Pi projects from the terminal.
# Open it with:  pi-library
set -uo pipefail

base="${PI_LIBRARY_URL:-https://raw.githubusercontent.com/danijuan4/pi-project-library/main}"
library="$HOME/.local/share/pi-library"
title="Pi project library"

# Get one file from the library. A failed download leaves the saved copy alone.
fetch() {
  curl -fsSL --max-time 30 "$base/$1" -o "$library/$1.new" 2>/dev/null &&
    [ -s "$library/$1.new" ] && mv "$library/$1.new" "$library/$1"
}

# Scrolling lists need a size that fits the window, including a phone's.
size() {
  rows=$(tput lines 2>/dev/null || echo 24)
  cols=$(tput cols 2>/dev/null || echo 80)
  height=$((rows > 26 ? 24 : rows - 2))
  width=$((cols > 82 ? 78 : cols - 2))
}

installed() {
  case "$1" in
    pi-hole) command -v pihole ;;
    chirp) [ -x "$HOME/.local/bin/chirp" ] || command -v chirpw ;;
    shared-drive) [ -e /etc/samba/pi-library.conf ] ;;
    airplay-speaker) command -v shairport-sync ;;
    *) false ;;
  esac >/dev/null 2>&1
}

# Each line of the catalog reads "id|Name|What it does."
name_of()  { awk -F'|' -v id="$1" '$1 == id { print $2 }' "$library/catalog"; }
about_of() { awk -F'|' -v id="$1" '$1 == id { print $3 }' "$library/catalog"; }

run_project() {
  local id="$1" answer args=()
  case "$id" in
    airplay-speaker)
      answer=$(whiptail --title "$(name_of "$id")" --inputbox "What should the speaker be called?" 9 "$width" "Pi Speaker" 3>&1 1>&2 2>&3) || return 0
      [ -z "$answer" ] || args=("$answer") ;;
    shared-drive)
      answer=$(whiptail --title "$(name_of "$id")" --inputbox "Folder to share. Leave it empty for a new folder, or type a USB disk's folder such as /media/pi/MyDisk." 11 "$width" "" 3>&1 1>&2 2>&3) || return 0
      [ -z "$answer" ] || args=("$answer") ;;
  esac
  clear
  if bash "$library/$id.sh" ${args[@]+"${args[@]}"}; then
    printf '\nFinished. '
  else
    printf '\nIt did not finish. The reason is in the lines above. '
  fi
  read -rp "Press Enter to go back to the menu. "
}

project_menu() {
  local id="$1" choice verb state
  if ! fetch "$id.sh"; then
    size
    if [ ! -s "$library/$id.sh" ]; then
      whiptail --title "$(name_of "$id")" --msgbox "Could not download this installer. Check the Pi's internet connection and try again." 9 "$width"
      return 0
    fi
    whiptail --title "$(name_of "$id")" --msgbox "Could not download the newest installer. The copy saved on this Pi will be used." 9 "$width"
  fi
  while true; do
    size
    if installed "$id"; then verb="Run the installer again"; state="Installed on this Pi."
    else verb="Install it"; state="Not installed on this Pi."; fi
    choice=$(whiptail --title "$(name_of "$id")" --ok-button "Select" --cancel-button "Back" \
      --menu "$(about_of "$id")\n\n$state" "$height" "$width" 2 \
      install "$verb" read "Read the script first" 3>&1 1>&2 2>&3) || return 0
    case "$choice" in
      install) run_project "$id" ;;
      read) clear; LESS='' less -P 'Arrow keys to scroll, q to go back' "$library/$id.sh" || cat "$library/$id.sh" ;;
    esac
  done
}

mkdir -p "$library"
echo "Getting the project list..."
fetch catalog || [ -s "$library/catalog" ] || { echo "Could not download the project list. Check the Pi's internet connection."; exit 1; }
command -v whiptail >/dev/null || { echo "The menu needs whiptail. Run: sudo apt install whiptail"; exit 1; }

while true; do
  size
  items=()
  while IFS="|" read -r id _; do
    mark=""
    if installed "$id"; then mark=" (installed)"; fi
    items+=("$id" "$(name_of "$id")$mark")
  done < "$library/catalog"
  pick=$(whiptail --title "$title" --notags --ok-button "Open" --cancel-button "Quit" \
    --menu "Choose a project. Use the arrow keys, then Enter." "$height" "$width" "$((height - 8))" \
    "${items[@]}" 3>&1 1>&2 2>&3) || { clear; exit 0; }
  project_menu "$pick"
done
