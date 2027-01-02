# Pi project library

Installers for Raspberry Pi projects. On the Pi, run:

    curl -fsSL https://raw.githubusercontent.com/danijuan4/pi-project-library/main/get.sh | bash

Then type `pi-library` any time to open the menu. To remove a project, use the menu or run its script with `--uninstall`.

## Pins and sensors

- **Control panel** (`control-panel.sh`): A web page for your phone with switches, fan speeds, live sensor readings and automatic rules, such as: when the garage goes above 85°F, turn the fan on.
- **Command center** (`command-center.sh`): A touch screen dashboard for all your Pis: live readings, switches and fan speeds from every control panel, the health of each Pi, buttons to update or reboot it, and one button that brings this project up to date on every Pi. It keeps every reading for 30 days, with charts you can open and zoom into. Settings has Wi-Fi networks, the brightness, 13 color themes, a frosted glass look and more, and it can show the weather. The Pi can also start straight into it, without the desktop. When nobody uses the screen, it can show a large clock with the weather and any problems, over a moving scene for the season or US holiday. A calendar shows US holidays, and can show your own Google and iCloud calendars. Other tabs control an ecobee thermostat, and show pictures from Arlo cameras, an EcoFlow Delta 3 Max Plus, your internet and network connections, and a Starlink dish. The main screen can be tabs, or widgets that open into full pages.
- **Command center beta** (`command-center-beta.sh`): A new look for the Command center, to try next to the regular one. Home shows one large card that you choose, and every page is one tap away: power, climate, network, your Pis and cameras. It reads the regular Command center on the same Pi, so there is nothing to sign in to again, and that version stays as it is. Each section has its own color, there are 14 looks, and a tap on a reading opens its chart. Network has an internet speed test, which uses Cloudflare after you agree. Calendars and most settings are still in the regular version.
- **Cooling fan** (`cooling-fan.sh`): Speeds a fan up and down with the Pi's own temperature, or just switches it on and off.
- **Temperature alert** (`temperature-alert.sh`): Sends your phone an alert when a room, freezer or fish tank gets too hot or too cold.
- **Door alert** (`door-alert.sh`): Sends your phone an alert when a door or window opens, and again if it is left open.
- **Motion light** (`motion-light.sh`): Turns a light on when someone walks by, then off a few minutes later.
- **Plant waterer** (`plant-waterer.sh`): Checks the soil and runs a small pump when it is dry, with limits on how long and how often it waters.
- **Power button** (`power-button.sh`): Adds a button that shuts the Pi down safely, so you don't have to pull the plug.

## Home and media

- **Pi-hole** (`pi-hole.sh`): Blocks ads and trackers for every phone, tablet and computer on your Wi-Fi. It does not block YouTube ads.
- **Shared drive** (`shared-drive.sh`): A folder on the Pi that opens in the Files app on iPhone and iPad, and on Mac and Windows.
- **AirPlay speaker** (`airplay-speaker.sh`): Turns wired speakers into an AirPlay speaker, so an iPhone or iPad can play music through them.
- **USB monitor** (`displaylink.sh`): Use a monitor or adapter with DisplayLink through a USB port, for the Pi's desktop. Many ASUS USB monitors have it.

## Radio and automation

- **CHIRP** (`chirp.sh`): Programs ham radios over a USB cable. Installs the newest build from the CHIRP website, plus the updater.
- **CHIRP updater** (`chirp-updater.sh`): Checks the CHIRP website, compares it with the version you have, and installs the latest .whl file if it is newer.
- **Node-RED** (`node-red.sh`): Build bigger automations by joining blocks in a web page: schedules, weather, messages, smart home devices.

Written for Raspberry Pi OS and Ubuntu for Raspberry Pi. Most have not been run on a real Pi yet, so read a script before you run it.
