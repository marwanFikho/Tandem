#!/bin/zsh
# Builds Tandem, puts it in ~/Applications and opens it.
set -e
cd "${0:A:h}"; ./build.sh
pkill -x Tandem && sleep 1 || true
mkdir -p ~/Applications; rm -rf ~/Applications/Tandem.app
ditto build/Tandem.app ~/Applications/Tandem.app
# Point the right-click service and file handling at the installed copy only.
LS=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
$LS -u "$PWD/build/Tandem.app" 2>/dev/null || true
$LS -f ~/Applications/Tandem.app
/System/Library/CoreServices/pbs -update 2>/dev/null || true
open ~/Applications/Tandem.app
