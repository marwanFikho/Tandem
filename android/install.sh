#!/bin/zsh
# Installs Tandem on a phone connected by USB, turns on the access it needs, and starts pairing with this Mac.
set -e
cd "${0:A:h}"
ADB=${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb; P=dev.tandem.phone
./build.sh
N=$($ADB devices | grep -c $'\tdevice$' || true)
if [[ $N != 1 ]]; then
  $ADB devices
  echo "Need exactly one authorised phone. Turn on USB debugging, plug in the phone, unlock it and tap Allow."; exit 1
fi
$ADB install -r build/Tandem.apk
echo "Allowing: call state, call log, answering, dialling, controlling calls, contacts, Bluetooth, nearby devices, notifications, background use"
for p in POST_NOTIFICATIONS READ_PHONE_STATE READ_CALL_LOG ANSWER_PHONE_CALLS CALL_PHONE READ_CONTACTS BLUETOOTH_CONNECT NEARBY_WIFI_DEVICES; do
  $ADB shell pm grant $P android.permission.$p || echo "  $p: allow it in the app instead"
done
$ADB shell appops set $P MANAGE_ONGOING_CALLS allow || echo "  Call controls (mute, speaker, keypad) won't be available"
# Lets Tandem switch wireless debugging on for a call and off after it, so talking on the Mac needs no cable.
$ADB shell pm grant $P android.permission.WRITE_SECURE_SETTINGS || echo "  Talking on the Mac will need USB debugging left on"
$ADB shell cmd notification allow_listener $P/$P.NotifListener || echo "  Notification access: allow it in the app instead"
$ADB shell dumpsys deviceidle whitelist +$P >/dev/null || true
[[ $1 == --update ]] && { ./bridge.sh || true; $ADB shell am start -n $P/.MainActivity >/dev/null; echo "Updated; still paired."; exit 0; }
./bridge.sh || true
CODE=$(cat ~/Library/Application\ Support/Tandem/pairing-code 2>/dev/null || true)
IP=$(ipconfig getifaddr en0 || true)
if [[ -n $CODE ]]; then
  $ADB shell "am start -a android.intent.action.VIEW -d 'tandem://pair?code=$CODE&host=$IP' $P" >/dev/null
  echo "Now tap Link on the phone. You can unplug it once it says Connected."
else echo "Open Tandem on the Mac first, then run this again to pair."; fi
