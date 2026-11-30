#!/bin/zsh
# Builds build/PhoneCam.apk without Gradle: javac -> d8 -> aapt2 -> zipalign -> apksigner.
set -e
HERE=${0:A:h}
cd "$HERE"
TC=$HERE/../toolchain
export JAVA_HOME=$(ls -d $TC/jdk/*/Contents/Home | head -1)
export PATH=$JAVA_HOME/bin:$PATH
BT=$TC/sdk/build-tools/35.0.1
JAR=$TC/sdk/platforms/android-35/android.jar
rm -rf build && mkdir -p build/classes build/dex
$BT/aapt2 link -I $JAR --manifest AndroidManifest.xml -o build/base.apk
javac -nowarn --release 11 -classpath $JAR -d build/classes $(find src -name '*.java') 2>&1 | grep -v "^warning: \[options\]" || true
test -f build/classes/com/phonecam/MainActivity.class
$BT/d8 --min-api 26 --lib $JAR --output build/dex $(find build/classes -name '*.class')
cp build/base.apk build/unsigned.apk
(cd build/dex && zip -q ../unsigned.apk classes.dex)
$BT/zipalign -f 4 build/unsigned.apk build/aligned.apk
KS=$TC/phonecam-debug.keystore
[ -f $KS ] || keytool -genkeypair -keystore $KS -storepass android -keypass android -alias pc -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=PhoneCam" >/dev/null 2>&1
$BT/apksigner sign --ks $KS --ks-pass pass:android --key-pass pass:android --out build/PhoneCam.apk build/aligned.apk
echo "built $(pwd)/build/PhoneCam.apk"
