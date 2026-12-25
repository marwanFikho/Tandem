#!/bin/zsh
# Builds build/Tandem.app with the Xcode command line tools.
set -e
cd "${0:A:h}"
A=build/Tandem.app/Contents
rm -rf build/Tandem.app; mkdir -p $A/MacOS $A/Resources
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 -o $A/MacOS/Tandem Sources/*.swift
cp Info.plist $A/
[[ -f build/AppIcon.icns ]] || { swift icon.swift build/AppIcon.iconset && iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns; }
cp ../android/bridge.sh $A/Resources/
cp -R Metadata.appintents $A/Resources/ # what Spotlight, Siri and Shortcuts may ask Tandem to do
cp build/AppIcon.icns $A/Resources/
# A fixed key keeps macOS permissions (Bluetooth, microphone) valid across rebuilds. Without it, sign ad hoc.
if [[ -f signing.keychain-db ]]; then
  security unlock-keychain -p tandem "$PWD/signing.keychain-db"
  codesign --force --sign "Tandem local signing" --keychain "$PWD/signing.keychain-db" build/Tandem.app
else codesign --force --sign - build/Tandem.app; fi
echo "Built $PWD/build/Tandem.app"
