#!/bin/zsh
# Builds the Mac app and the Android app and packs them for a release: dist/PhoneCam-<version>.dmg and .apk.
set -e
cd "${0:A:h}/.."
V=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" mac/App/Info.plist)
mac/build.sh
android/build.sh
rm -rf dist && mkdir -p dist/dmg
cp -R mac/build/PhoneCam.app dist/dmg/
cp dist-files/*.command dist/dmg/
ln -s /Applications dist/dmg/Applications
cat > dist/dmg/README.txt <<TXT
PhoneCam $V - Android phone as webcam, microphone and speaker for the Mac.

1. Drag PhoneCam.app to Applications, open it, click "Kamera uzantısını kur" (install camera extension),
   then switch PhoneCam on in System Settings > General > Login Items & Extensions > Camera Extensions.
2. Double-click "Install Audio Driver.command" for the microphone and speaker.
3. Install PhoneCam-$V.apk on the phone, open it on the same Wi-Fi.

Not signed by Apple: needs a Mac with relaxed SIP / AMFI checks. Intel (x86_64) build.
Source, details and licences: https://github.com/ekremx25/phonecam
TXT
hdiutil create -quiet -volname "PhoneCam $V" -srcfolder dist/dmg -fs HFS+ -format UDZO -ov dist/PhoneCam-$V.dmg
rm -rf dist/dmg
cp android/build/PhoneCam.apk dist/PhoneCam-$V.apk
shasum -a 256 dist/PhoneCam-$V.dmg dist/PhoneCam-$V.apk | sed 's#dist/##' > dist/SHA256SUMS.txt
ls -la dist; cat dist/SHA256SUMS.txt
