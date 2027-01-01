#!/bin/zsh
# Usage: run.sh <temp folder> [video.h264 to mirror]. Runs the Mac app in a throwaway folder against a simulated phone. Leaves both running; pids are in $1/pid and $1/jpid.
# TANDEM_TEST_PORT (default 47999) lets several runs go at once; give each its own copy of the app with TANDEM_TEST_APP.
cd "${0:A:h}"; T=$1; PORT=${TANDEM_TEST_PORT:-47999}; APP=${TANDEM_TEST_APP:-$PWD/../mac/build/Tandem.app}
[[ -x $APP/Contents/MacOS/Tandem ]] || { echo "FAIL app not built"; exit 1; }
rm -rf "${T:?}"/{home,dl,cls}; mkdir -p $T/{home,dl,cls}
javac -d $T/cls ../android/src/dev/tandem/phone/Link.java FakePhone.java || exit 1
export TANDEM_HOME=$T/home TANDEM_DOWNLOADS=$T/dl TANDEM_PORT=$PORT
X=(); [[ -n $TANDEM_TEST_CALL ]] && X=(--env TANDEM_TEST_CALL=$TANDEM_TEST_CALL) # "dial": the Mac makes a call; anything else: it answers one
[[ -n $TANDEM_TEST_VIA ]] && X+=(--env TANDEM_TEST_VIA=$TANDEM_TEST_VIA)
[[ -n $TANDEM_TEST_MIRROR ]] && X+=(--env TANDEM_TEST_MIRROR=1)
[[ -n $TANDEM_TEST_CLIP ]] && X+=(--env TANDEM_TEST_CLIP=1)
[[ -n $TANDEM_TEST_LID ]] && X+=(--env TANDEM_TEST_LID=$TANDEM_TEST_LID) # a file; while it exists, the lid counts as closed
open -n $X --env TANDEM_HOME=$T/home --env TANDEM_DOWNLOADS=$T/dl --env TANDEM_PORT=$PORT --stderr $T/mac.log $APP
for i in {1..50}; do nc -z 127.0.0.1 $PORT 2>/dev/null && break; sleep 0.2; done
lsof -nP -tiTCP:$PORT -sTCP:LISTEN > $T/pid
nohup java -cp $T/cls FakePhone $PORT $(cat $T/home/pairing-code) 600 $2 > $T/phone.log 2>&1 & echo $! > $T/jpid
for i in {1..50}; do grep -q "damaged file" $T/phone.log && break; sleep 0.2; done
head -c 3000000 /dev/urandom > "$T/from mac.bin"; open -a "$APP" "$T/from mac.bin"
for i in {1..50}; do grep -q "Mac to phone" $T/phone.log && break; sleep 0.2; done
cat $T/phone.log; kill -0 $(cat $T/pid) && echo "PASS app still running during a call" || { echo "FAIL app exited"; head -20 $T/mac.log; }
