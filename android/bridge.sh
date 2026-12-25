#!/bin/zsh
# Starts the helper that lets calls use the Mac's mic and speakers. Needed again after the phone restarts.
# Usage: bridge.sh [host:port | ready]. With an address it goes through wireless debugging, otherwise through the cable.
ADB=${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb
[[ $1 == ready ]] && { $ADB start-server; exit; }
T=(-d)
if [[ -n $1 ]]; then
  T=(-s $1); $ADB connect $1
  [[ $($ADB $T get-state 2>/dev/null) == device ]] || { echo "Couldn't connect to $1"; $ADB disconnect $1 >/dev/null 2>&1; exit 1; }
fi
$ADB $T shell '(pkill -f "^tandem_calls" && sleep 0.3) & K=$!; CP=$(pm path dev.tandem.phone | head -1 | cut -d: -f2); [ -n "$CP" ] || exit 1; wait $K
CLASSPATH=$CP setsid nohup app_process / --nice-name=tandem_calls dev.tandem.phone.CallBridge >/dev/null 2>&1 </dev/null &
sleep 1; pgrep -f "^tandem_calls" >/dev/null && echo "Call audio helper running."'
R=$?
[[ -n $1 ]] && $ADB disconnect $1 >/dev/null 2>&1
exit $R
