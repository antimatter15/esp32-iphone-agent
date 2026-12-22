# Uni Manina on iPhone

This is a local adaptation of [ESP32 iPhone Agent](https://github.com/onehumanbeing/esp32-iphone-agent) by Henry Yuan. The upstream [license](../LICENSE) and [credits](../NOTICE) remain in place. The Unibrows codecs come from AgentRelay at e78213c. Keep the combined source private unless you have permission to publish that code.

## Choose your hardware

On the second welcome screen, tap **Unibrows** or **ESP32 Agent** to preview the device. Confirm your selection with **Get Started**. If you skip the intro, use **Change hardware** on the final screen. You can switch later from the connection screen or **Settings → Board → Hardware**. Switching drops the app’s remembered connection and scans for the selected type. It leaves iOS Bluetooth bonds intact.

New installs start with Unibrows. Choose by the firmware and Bluetooth profile. An AgentRelay device using an ESP32-S3 chip still belongs under Unibrows.

| Hardware in Uni Manina | Bluetooth identity | Screen sharing | Firmware |
| --- | --- | --- | --- |
| Unibrows | AgentRelay, including AgentRelay2 and AgentRelay2KB | ReplayKit broadcast from this iPhone | Bundled Nordic update on supported nRF52 relays |
| ESP32 Agent | Manina board service, sometimes advertised under a custom name | AirPlay or Screen Recording on supported builds | ESP32 updater on compatible boards |

The app remembers the ESP32 screen source separately. Demo simulates an ESP32 Agent and keeps the real hardware choice for when you leave Demo.

## Leaving Demo mode

Demo mode simulates both the hardware and task runs. Saving a model keeps your choice but does not leave Demo. Earlier builds could show a successful connection test in Demo without contacting the provider.

In **Settings**, tap **Leave Demo and Choose Hardware**, select **Unibrows**, then tap **Leave Demo and Use Unibrows**. Swipe Uni Manina away in the app switcher and reopen it to start Bluetooth setup. Your model settings stay saved. Use **Settings → Model → Test Connection** after leaving Demo to check your provider.

## First run with Unibrows

1. Stop any active task in the original Unibrows app. On older firmware, choose **Do nothing** under **Device → On power up** in Unibrows and close it before waking the relay. This prevents a background connection from switching to the keyboard and opening Spotlight before Manina can connect.
2. Turn on the relay and allow Bluetooth in Uni Manina. Tap **Connect** next to the relay you recognize. **AgentRelay2** moves the pointer. **AgentRelay2KB** also types. Either works for setup. Tap **Pair** if iOS asks. Use **Cancel and scan again** to leave a pending connection without removing the iOS pairing. After a timeout, select the active profile from the new scan.
3. Install the relay update if offered. For typing, expand **Keyboard and shortcuts** and tap **Enable Keyboard**. Select **AgentRelay2KB** when it appears. The two profiles have separate Bluetooth addresses, so iOS may ask you to pair again. You can also enable typing later in **Settings → Board**.
4. Tap **Check the Pointer**. Turn on AssistiveTouch under iPhone Settings → Accessibility → Touch, return to Uni Manina and confirm that you see the moving gray dot. Review how to share your screen and configure your own vision model. Sharing starts when you approve it for a task. The upstream store’s trial service and your original Unibrows credentials are not included.
5. Try a harmless task such as opening Calculator. Choose **Uni Manina** in the iOS broadcast sheet and tap **Start Broadcast**. Keep private information off screen. The app sends the task and screenshots to the configured model and may save task history locally.
6. To stop sharing, use the system recording indicator. ReplayKit can display an end-of-broadcast alert when the run finishes. Check the recording indicator before returning to sensitive screens.

## Relay firmware and launch shortcut

Connect an nRF52 Unibrows relay. In setup or **Settings → Board**, tap **Update Firmware** if a newer version is offered. The app includes a signed Nordic application package, currently 1.1.112. It does not change the bootloader. Keep the relay powered, the original Unibrows app closed and Uni Manina open. After transfer, choose **AgentRelay2** to verify the version and enable the keyboard profile again if needed. Earlier 1.0 identities may require new Bluetooth pairings. An interrupted update may require reconnecting after the bootloader times out.

The Manina firmware starts in pointer mode with **Automatic AssistiveTouch shortcuts** off from the first boot, even when the original app connects first. The update preserves your shortcut name. If you previously opted into automation on 1.1.111, enable it again after the update. Turn AssistiveTouch on once in iPhone Settings → Accessibility → Touch. When a relay with firmware 1.1.111 or later connects, Manina reads its setting before enabling input. It only writes if automation is still enabled, then verifies the result. Older firmware needs **Update Firmware** for this behavior.

With automatic shortcuts off, the relay skips startup and shutdown typing and the middle clicks used for Fast Stop. The physical stop button still ends a session. This setting lives on the relay, so it also affects the original Unibrows app. It does not change the iPhone’s AssistiveTouch setting.

To opt back in, enable **Automatic AssistiveTouch shortcuts** during setup or in **Settings → Board**. After confirming the change on the relay, Manina remembers that choice across the two Bluetooth profiles. It then respects the relay’s own setting on reconnect. Switch it off again to restore Manina’s default.

Under **Launch shortcut**, enter an exact Shortcuts name and tap **Save**. This stores the name on the relay and reads it back. **Read** discards unsaved edits. **Default** fills in Toggle AssistiveTouch, then **Save** restores it. Use 1–48 printable US keyboard characters with no outer spaces. With AgentRelay2KB connected, **Run Saved Shortcut** requests a Spotlight launch. Test with a unique, harmless shortcut on an unlocked phone. Spotlight may choose another search result.

This name also applies to the original Unibrows app’s power-up launch. With **Automatic AssistiveTouch shortcuts** enabled, normal accessibility and shutdown commands still use Toggle AssistiveTouch. The manual **Run Saved Shortcut** button works in either mode. Uni Manina does not launch a shortcut automatically on connection. ESP32 Agent keeps its existing updater. ESP32-S3 relay firmware updates use USB.

For releases, copy the signed ZIP from AgentRelay’s NRF52-Firmware directory into IPhoneAgent/Unibrows, regenerate the project and run UnibrowsTests. Use the firmware repository’s tests/verify_package.py to verify the copy in the built app as well.

## Implementation

The app selects ReplayKit when you choose Unibrows. Original Manina boards retain their upstream capture paths. The Unibrows broadcast extension writes one protected JPEG at a time to a per-run App Group directory. The app removes this directory at cleanup. On iOS 26 the app requests continued processing for the run. Availability depends on the OS. The extension stops if the app stops renewing its lease.

The Unibrows driver uses the FD40 service, FD41 binary commands and FD42 v3 receipts. The nRF52 FD43 encrypted read verifies pairing and identifies keyboard mode. Firmware 1.1.109 and later can send packed US keyboard text. A matching receipt confirms HID emission. The agent still needs screen evidence to verify an action.

Use portrait orientation. Drags use absolute placement followed by relative movement with the button down. Their endpoints depend on the phone's pointer speed. Home and previous-app gestures have dedicated movement profiles. The relay stores a shortcut name only. Create and edit the shortcut itself in Apple Shortcuts.

## Build

Use Xcode 27.2 and the checked-in IPhoneAgent scheme. In this directory, set Config/Local.xcconfig to your own development team and a unique bundle ID. Enable App Groups on the four targets. The development configuration here uses the following settings.

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM
IA_BUNDLE_ID = com.example.UniManina
IA_APP_NAME = Uni Manina
IA_CAPTURE_BACKGROUND_MODE = processing
IA_SPEECH_BACKGROUND_MODE = audio
IA_ENTITLEMENTS = IPhoneAgent/IPhoneAgent.entitlements
IA_WIDGET_ENTITLEMENTS = AgentActivity/AgentActivity.entitlements
IA_KEYBOARD_ENTITLEMENTS = ManinaKeyboard/ManinaKeyboard.entitlements
```

After adding or removing source files, regenerate the Xcode project with XcodeGen 2.49.1. Run IPhoneAgentTests/UnibrowsTests and IPhoneAgentTests/DeviceTests in the simulator. Before relying on the app, check pairing, the broadcast picker, taps, typing, Home, cancellation during a drag, hardware stop and disconnection on a real relay.
