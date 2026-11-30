#!/bin/sh
# Removes the PhoneCam camera extension, audio driver and app. macOS asks for your password.
systemextensionsctl uninstall - com.phonecam.app.camera 2>/dev/null || echo "If the camera extension stays: System Settings > General > Login Items & Extensions > Camera Extensions."
osascript -e 'do shell script "rm -rf /Library/Audio/Plug-Ins/HAL/PhoneCamAudio.driver /Applications/PhoneCam.app && launchctl kickstart -k system/com.apple.audio.coreaudiod" with administrator privileges with prompt "PhoneCam: uninstall"' && echo "PhoneCam removed."
