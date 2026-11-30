#!/bin/zsh
# Downloads a JDK 17 and the Android command-line tools into toolchain/, then installs build-tools 35.0.1,
# platform android-35 and platform-tools (you accept the Android SDK licence). Needed only for android/build.sh.
set -e
cd "${0:A:h}/.."
T=$PWD/toolchain; mkdir -p $T/dl
[ -d $T/jdk ] || { curl -fL -o $T/dl/jdk17.tar.gz "https://api.adoptium.net/v3/binary/latest/17/ga/mac/x64/jdk/hotspot/normal/eclipse"; mkdir -p $T/jdk && tar -xzf $T/dl/jdk17.tar.gz -C $T/jdk; }
JH=$(ls -d $T/jdk/*/Contents/Home | head -1)
if [ ! -d $T/sdk/cmdline-tools/latest ]; then
  Z=commandlinetools-mac-15641748_latest.zip
  curl -fL -o $T/dl/$Z https://dl.google.com/android/repository/$Z
  mkdir -p $T/sdk/cmdline-tools && unzip -q $T/dl/$Z -d $T/sdk/cmdline-tools && mv $T/sdk/cmdline-tools/cmdline-tools $T/sdk/cmdline-tools/latest
fi
JAVA_HOME=$JH $T/sdk/cmdline-tools/latest/bin/sdkmanager --sdk_root=$T/sdk "build-tools;35.0.1" "platforms;android-35" "platform-tools"
echo "Android SDK ready in $T/sdk (JDK: $JH)"
