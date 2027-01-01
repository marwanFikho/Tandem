# Tandem

Links an Android phone to a Mac: notifications, calls, files and clipboard. The two talk directly over Bluetooth, or over Wi-Fi when both are on the same network, which is faster for files. Everything is encrypted, with no account and no server. Over Wi-Fi, calls can use the Mac's mic and speakers; over Bluetooth the Mac controls calls and you talk on the phone.

Make and answer your phone's normal calls from the Mac, talking through the Mac's own mic and speakers, and start them from Spotlight, a right-click or a phone number on a web page.

## Before you try it

This is a personal project, shared in case it's useful to someone else. It comes with no support or guarantee.

- **Tested on one pair only:** a Samsung Galaxy A36 (Android 17, One UI 9) and a MacBook Pro M1 Max (macOS 27). Other phones may handle call sound differently, and any Android or macOS update may break it.
- **There is no ready-made download.** You build both apps yourself with the scripts here.
- **Talking on the Mac uses Android's debugging.** Android gives ordinary apps no access to call sound, so during such a call Tandem turns wireless debugging on, and off again a few seconds later. Setup gives the app a permission (`WRITE_SECURE_SETTINGS`) that lets it do this. Banking apps may refuse to open during these calls, or while Developer options are on.
- **It sees private things:** notifications, contacts, calls and the clipboard. All of it goes straight between your two devices, encrypted, and nowhere else.
- **Don't use it for emergency calls.**

You need:

- A Mac with Apple silicon, macOS 15 or later, and the Xcode command line tools (`xcode-select --install`)
- A phone with Android 12 or later
- A Java development kit, version 17 or later
- The Android SDK in `~/Library/Android/sdk` (or set `ANDROID_HOME`), with `platform-tools`, `platforms;android-36` and `build-tools;36.0.0`

## Set up

1. **Mac:** run `mac/install.sh`. Allow notifications when asked.
2. **Phone, developer mode:** Settings > About phone > Software information, tap *Build number* seven times. Then Settings > Developer options > turn on *USB debugging*. If it is greyed out, Samsung's Auto Blocker is on (Settings > Security and privacy). Turn it off for the install and back on afterwards.
3. **Install:** plug the phone in, unlock it, tap *Allow*, and run `android/install.sh` (add `--update` to update without pairing again). It installs the app and turns on the access it needs: calls and call controls, call log, contacts, notifications and background use. Then tap *Link* on the phone.
4. **Bluetooth:** pair the phone with the Mac in Bluetooth settings, then in Tandem choose *Set up Bluetooth* > *Use this phone* and allow Bluetooth. macOS may ask for permissions such as Bluetooth and the microphone again after each rebuild, because the app is then signed without a fixed key. To avoid that, make a self-signed code signing certificate named `Tandem local signing` in a keychain at `mac/signing.keychain-db` with the password `tandem`; `mac/build.sh` uses it if it's there.

When the phone asks, tick *Always allow from this computer*. The first time it asks about wireless debugging on your home Wi-Fi, tick *Always allow on this network*. Afterwards turn Developer options off again.

## Use

Tandem lives in the menu bar, with no Dock icon. Its icon is a phone with waves on Wi-Fi (with or without Bluetooth in reserve), a phone with the Bluetooth mark on Bluetooth only, and a crossed-out phone when not connected. Closing its window leaves it running. *Open at login* in its menu starts it with the Mac.

- **Call from anywhere:** select a number in any app, right-click > Services > *Call via Tandem*. It dials straight away.
- **Mirror the phone:** *Mirror phone* in the window or menu bar, then tap the notification on the phone. Android asks every time. It starts view only; choose *Control* in the window to use the Mac's mouse and keyboard. That turns on accessibility access until you switch back or stop, because banking apps won't open beside it. Right-click or Esc is Back.
- **No router:** *Connect by direct Wi-Fi* in the phone menu joins a private network that the phone creates. A Mac that gets its internet over Wi-Fi is offline meanwhile. Mirroring offers this when only Bluetooth is available.
- **During a call:** the panel has mute, keypad, speaker and end. Calls you make or answer on the Mac use its mic and speakers; *To phone* on the Mac, or *Continue on phone* in the phone's notification (also on the lock screen), hands the call over midway and *This Mac* takes it back. Turn this off with *Talk on this Mac by default* in the phone menu. The phone's speaker comes on by itself only when the Mac can't be used to talk, which is over Bluetooth or with the MacBook's lid closed, and not if the phone has a headset connected.
- **Phone to Mac files:** Share > Tandem. They land in `Downloads/Tandem`.
- **Mac to phone files:** drop them on the Tandem window, or use *Send files* in the menu bar. Images land in the Gallery, the rest in `Download/Tandem`.
- **Clipboard:** text and pictures copied on either device reach the other by themselves (*Share what I copy with my phone* in the Mac's menu turns it off). Mac to phone is sent at once, except files and what password managers mark as private. Phone to Mac needs *Appear on top* for Tandem on the phone: Android tells apps nothing about copies and shows the clipboard only to the app in focus, so the Mac asks at the first key press or mouse movement after a short pause and at clicks, and the phone takes the focus with an invisible window for a moment (`ClipReader`, `PhoneClipboard`). Not while the phone is locked, and not for copies older than 10 minutes; the *Clipboard to Mac* tile still works.
- **Fewer notifications:** *Choose apps* above the list turns off single apps or everything. Right-clicking a notification turns off its app. Calls are never affected.

## Limits

- Without shared Wi-Fi the phone must be within Bluetooth range, roughly the same room. Large files are slow over Bluetooth.
- When the phone is out of range the Mac retries every 3 to 15 seconds. *Connect now* in the phone menu retries at once.
- Android hides one-time passcodes from notification apps, so those may arrive as "Sensitive content hidden".
- WhatsApp and similar calls appear as notifications. Their audio stays on the phone.
- Call audio needs a helper on the phone (`android/bridge.sh`), which runs as the USB debugging user because Android allows nobody else to touch call sound. When a call starts, the phone app turns wireless debugging on, the Mac starts the helper, and debugging goes off again a few seconds after the call. This needs both on the same approved Wi-Fi. If the Mac isn't used for a call for 7 days, the phone forgets it and it must be approved by USB again. A MacBook switches its own mic off while the lid is closed, so with an external screen and no headset, calls stay on the phone, on its speaker. With a Bluetooth headset on the Mac, its sound stops for a moment when a call starts and ends: such headsets switch between music and calls. It passes sound on and stores nothing.
- Typing in Tandem's call box, being asked whether to call a number from a link, or typing a name into Spotlight's *Call with Tandem* action already starts the helper (not the mic), so sound is there sooner. Without a call, the phone turns it off again after 30 seconds. Choosing a contact among Spotlight's ordinary results tells Tandem nothing until Return is pressed.
- To save time, the Mac opens its mic while the call is still being placed and throws away what it hears until the phone's helper is ready; if the call never arrives, the mic closes again. Most of the wait that is left is Android announcing its wireless debugging port (about a second), which can't be skipped.
- Standard Bluetooth hands-free is not used: macOS 27 refuses the hands-free audio channel in both directions (`connectSCO` returns `kIOReturnUnsupported`, and `bluetoothd` rejects the phone's request).
- After Tandem restarts on the phone (also after the nightly reboot), Bluetooth can need 15 to 20 seconds or more: Android 17 no longer tells the app its Bluetooth channel, so the Mac may have to look it up.
- *Hide* only hides the call banner. *Show call* in the menu bar icon's menu brings it back.
- With both links up, Bluetooth waits in reserve and takes over when Wi-Fi drops. This needs version 0.6 or later of the phone app.
- Mirroring has no sound, stops when the phone locks, and shows black for apps that block screen capture, such as banking apps.

## Layout

- `mac/Sources`: `Secure` (pairing, encryption), `Server` (connection), `Transport` (Wi-Fi and Bluetooth), `Files`, `PhoneNumber` (right-click calling), `Mirror` and `Video` (screen mirroring), `DirectWiFi`, `CallAudio` (calls on the Mac), `Model` (state), `UI`
- `android/src`: `Link` (same protocol as `Secure`), `TandemService` (connection, calls, files), `Mirror` (screen capture), `RemoteTouch`, `Hotspot`, `CallBridge` (call audio helper) and `Bridge` (the app's end of it), `CallControl` (mute, speaker, keypad), `NotifListener`, `MainActivity`
- `tests/run.sh <temp folder>`: runs the Mac app against a simulated phone that uses the real `Link.java`

The first `android/build.sh` makes your own `android/signing.keystore`. Keep it: without it, updates won't install over the existing app. Never publish it or `mac/signing.keychain-db`; `.gitignore` leaves both out. Call logs from the Mac side: `log stream --predicate 'process == "Tandem"'`.

## Calling from Spotlight and Siri

- Contacts from the phone are listed in Spotlight as "Call <name>". They are kept on this Mac in `~/Library/Application Support/Tandem/contacts.json` and removed when you unpair.
- The "Call with Tandem" action takes a name or a number. It is meant for Spotlight, Siri and Shortcuts.
- `mac/Metadata.appintents` describes that action to macOS. It is written by hand because Apple's generator comes only with Xcode; keep it in step with `mac/Sources/Calling.swift`.
- Tandem has no Apple team ID, so macOS refuses its request to teach Siri the contact names.
- `defaults write dev.tandem.desktop testDial -bool true` logs calls from these places instead of dialing. Delete the key afterwards.

## Hiding the permanent notification on the phone

Android shows a notification for any app that keeps running, and turns it back on if the app hides it itself. Switch it off once in Settings > Notifications > App notifications > Tandem > Notification categories > **Connection**. If categories are missing, first turn on Settings > Notifications > Advanced settings > "Manage notification categories for each app". Leave the other categories on: they are for calls on the Mac, screen mirroring and received files.

## Phone links in Brave and other apps

Tandem can open `tel:` links: clicking a number slides in a small banner with a Call button. It asks first because any web page can open such a link. macOS sends these links to its own app until you make Tandem the default, for example from a small Swift script with `NSWorkspace.shared.setDefaultApplication(at:toOpenURLsWithScheme:)` and the scheme `tel`.

## License

[MIT](LICENSE). Tandem is not connected with Samsung, Google or Apple, or with other apps called Tandem.
