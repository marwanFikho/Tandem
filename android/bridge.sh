#!/bin/zsh
# Starts the helper that lets calls use the Mac's mic and speakers. Needed again after the phone restarts.
# Usage: bridge.sh [host:port | ready | fresh]. With an address it goes through wireless debugging, otherwise through the cable.
# Exit codes: 2 = couldn't connect, 3 = macOS keeps adb off the local network, 4 = the phone no longer accepts this Mac, 1 = anything else.
ADB=${ANDROID_HOME:-$HOME/Library/Android/sdk}/platform-tools/adb
if [[ -n $1 ]]; then
  # Over Wi-Fi, use an adb server of our own. macOS lets adb reach the local network only on behalf of the app that started it,
  # so a shared server is cut off ("No route to host") once that app has quit. "none": leave USB to the usual server.
  export ANDROID_ADB_SERVER_PORT=47115
  up() { $ADB --one-device none start-server; }
  [[ $1 == fresh ]] && { $ADB kill-server 2>/dev/null; up; exit; } # when Tandem opens: one left from last time is cut off
  up
  [[ $1 == ready ]] && exit
fi
T=(-d)
if [[ -n $1 ]]; then
  T=(-s $1); O=$($ADB connect $1 2>&1); echo $O
  if [[ $O == *"No route to host"* ]]; then
    $ADB kill-server; up; O=$($ADB connect $1 2>&1); echo $O
    [[ $O == *"No route to host"* ]] && exit 3
  fi
  if [[ $($ADB $T get-state 2>/dev/null) != device ]]; then
    echo "Couldn't connect to $1"; $ADB disconnect $1 >/dev/null 2>&1
    # The phone is there and answers, but turned this Mac down.
    [[ $O == *"failed to"* ]] && nc -z -G 2 ${1%:*} ${1##*:} 2>/dev/null && exit 4
    exit 2
  fi
fi
$ADB $T shell '(pkill -f "^tandem_calls" && sleep 0.3) & K=$!; CP=$(pm path dev.tandem.phone | head -1 | cut -d: -f2); [ -n "$CP" ] || exit 1; wait $K
CLASSPATH=$CP setsid nohup app_process / --nice-name=tandem_calls dev.tandem.phone.CallBridge >/dev/null 2>&1 </dev/null &
sleep 1; pgrep -f "^tandem_calls" >/dev/null && echo "Call audio helper running."'
R=$?
[[ -n $1 ]] && $ADB disconnect $1 >/dev/null 2>&1
exit $R
