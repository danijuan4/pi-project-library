# Pi project library

Installers for Raspberry Pi projects. On the Pi, run:

    curl -fsSL https://raw.githubusercontent.com/danijuan4/pi-project-library/main/get.sh | bash

Then type `pi-library` any time to open the menu. To remove a project, use the menu or run its script with `--uninstall`.

## Pins and sensors

- **Control panel** (`control-panel.sh`): A web page for your phone with switches, fan speeds, live sensor readings and automatic rules, such as: when the garage goes above 85°F, turn the fan on.
- **Command center** (`command-center.sh`): A touch screen dashboard for all your Pis, which also works on a phone or an iPad. Home shows one large card that you choose, and a strip for the last 24 hours: drag it, and every card shows what it read then. Every page is one tap away: your Pis, with switches, fan speeds and buttons to update or reboot them; power from an EcoFlow Delta 3 Max Plus; an ecobee thermostat; Arlo cameras; and your network, with Starlink and an internet speed test that uses Cloudflare after you agree. It keeps every reading for 30 days, and a tap on a reading opens its chart. There are 14 looks, the weather, a calendar with US holidays and your own Google and iCloud calendars, and a clock screen for when nobody uses it. Settings has Wi-Fi networks, brightness and more. The Pi can also start straight into it, without the desktop. The look from before version 2 is still there, under Settings, About.
- **Command center beta** (`command-center-beta.sh`): This was the try-out of the new look, and everything in it is now in Command center 2.0. You don't need it any more, and can remove it if you have it.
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
