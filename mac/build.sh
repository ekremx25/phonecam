#!/bin/zsh
# Builds build/PhoneCam.app (with the camera extension inside), ad-hoc signed.
set -e
cd "${0:A:h}"
V=${VERSION:-$(date +%Y%m%d%H%M)}
A=build/PhoneCam.app
E=$A/Contents/Library/SystemExtensions/com.phonecam.app.camera.systemextension
rm -rf build && mkdir -p $A/Contents/MacOS $E/Contents/MacOS
T=x86_64-apple-macos13.0
swiftc -O -target $T Extension/main.swift -o $E/Contents/MacOS/com.phonecam.app.camera
FF=../toolchain/ffmpeg
clang -O2 -c -mmacosx-version-min=13.0 -I$FF/include FFDec/ffdec.c -o build/ffdec.o
swiftc -O -target $T -import-objc-header FFDec/ffdec.h App/main.swift App/Audio.swift build/ffdec.o \
  $FF/lib/libavcodec.a $FF/lib/libavutil.a -Xlinker -framework -Xlinker CoreVideo -o $A/Contents/MacOS/PhoneCam
swiftc -O -target $T TestSender/main.swift -o build/testsender
sed "s/VERSION/$V/" Extension/Info.plist > $E/Contents/Info.plist
sed "s/VERSION/$V/" App/Info.plist > $A/Contents/Info.plist
codesign -f -s - --options runtime --entitlements Extension/ext.entitlements $E
codesign -f -s - --entitlements App/app.entitlements $A
D=build/PhoneCamAudio.driver
mkdir -p $D/Contents/MacOS
clang -bundle -O2 -arch x86_64 -mmacosx-version-min=13.0 -Wno-c23-extensions -framework CoreAudio -framework CoreFoundation AudioDriver/PhoneCamAudio.c -o $D/Contents/MacOS/PhoneCamAudio
sed "s/VERSION/$V/" AudioDriver/Info.plist > $D/Contents/Info.plist
codesign -f -s - $D
# The app carries a copy of the driver so it can be installed from the app.
mkdir -p $A/Contents/Resources && cp -R $D $A/Contents/Resources/
codesign -f -s - --entitlements App/app.entitlements $A
echo "built $A (version $V)"
