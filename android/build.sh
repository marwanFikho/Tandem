#!/bin/zsh
# Builds build/Tandem.apk straight from the Android SDK tools. No Gradle, no downloads.
set -e
cd "${0:A:h}"
SDK=${ANDROID_HOME:-$HOME/Library/Android/sdk}; BT=$SDK/build-tools/36.0.0; JAR=$SDK/platforms/android-36/android.jar
export JAVA_HOME=${JAVA_HOME:-$(/usr/libexec/java_home)}
rm -rf build/tmp; mkdir -p build/tmp/{classes,gen,dex}
$BT/aapt2 compile --dir res -o build/tmp/res.zip
$BT/aapt2 link -I $JAR --manifest AndroidManifest.xml --java build/tmp/gen -o build/tmp/app.apk build/tmp/res.zip
javac -nowarn -Xlint:-options --release 17 -cp $JAR -d build/tmp/classes $(find src build/tmp/gen -name '*.java')
$BT/d8 --release --min-api 31 --lib $JAR --output build/tmp/dex $(find build/tmp/classes -name '*.class')
(cd build/tmp/dex && zip -q ../app.apk classes.dex)
$BT/zipalign -f 4 build/tmp/app.apk build/tmp/aligned.apk
# The same key must sign every update, or Android refuses to install over the old version.
[[ -f signing.keystore ]] || keytool -genkeypair -keystore signing.keystore -storepass android -alias tandem -keyalg RSA -keysize 2048 -validity 10000 -dname CN=Tandem 2>/dev/null
$BT/apksigner sign --ks signing.keystore --ks-pass pass:android --out build/Tandem.apk build/tmp/aligned.apk
rm -rf build/tmp
echo "Built $PWD/build/Tandem.apk"
