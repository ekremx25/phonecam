#!/bin/sh
# Installs the PhoneCam audio driver ("PhoneCam Mikrofon" / "PhoneCam Hoparlör") from /Applications/PhoneCam.app.
# macOS asks for your password; Core Audio restarts (all sound pauses for a second).
D=/Applications/PhoneCam.app/Contents/Resources/PhoneCamAudio.driver
[ -d "$D" ] || { echo "Copy PhoneCam.app to /Applications first."; exit 1; }
osascript -e "do shell script \"rm -rf /Library/Audio/Plug-Ins/HAL/PhoneCamAudio.driver && cp -R '$D' /Library/Audio/Plug-Ins/HAL/ && chown -R root:wheel /Library/Audio/Plug-Ins/HAL/PhoneCamAudio.driver && launchctl kickstart -k system/com.apple.audio.coreaudiod\" with administrator privileges with prompt \"PhoneCam: install the audio driver\"" && echo "Audio driver installed."
