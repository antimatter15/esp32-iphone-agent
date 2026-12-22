# Uni Manina on iPhone

This is a local adaptation of [ESP32 iPhone Agent](https://github.com/onehumanbeing/esp32-iphone-agent) by Henry Yuan. The upstream [license](../LICENSE) and [credits](../NOTICE) remain in place. The Unibrows codecs come from AgentRelay at e78213c. Keep the combined source private unless you have permission to publish that code.

## Choose your hardware

On the second welcome screen, tap **Unibrows** or **ESP32 Agent** to preview the device. Confirm your selection with **Get Started**. If you skip the intro, use **Change hardware** on the final screen. You can switch later from the connection screen or **Settings → Board → Hardware**. Switching drops the app’s remembered connection and scans for the selected type. It leaves iOS Bluetooth bonds intact.

New installs start with Unibrows. For an ESP32 Agent, select that board and follow the USB and Screen Mirroring instructions. The ESP32 Agent keeps its own screen source preference on supported builds.

## First run with Unibrows

1. Stop any active task in the original Unibrows app. Both apps can observe the same BLE connection. Use one controller at a time.
2. Wake the Unibrows nRF52 relay running 1.1 firmware. Turn on Bluetooth and AssistiveTouch on the phone. In Uni Manina allow Bluetooth access and follow setup.
3. Pick AgentRelay2KB for pointer and keyboard access. If AgentRelay2 is connected, use **Enable Keyboard** during setup or in Settings → Board. Accept the second iOS pairing prompt if it appears. The two profiles have different Bluetooth addresses. If the profile changes outside the app, use Forget in This App and scan again.
4. Check that the pointer moves on this phone. Configure your own supported vision model in Settings → Model. The upstream store's trial service and your original Unibrows credentials are not included.
5. Try a harmless task such as opening Calculator. Choose **Uni Manina** in the iOS broadcast sheet and tap **Start Broadcast**. Keep private information off screen. The app sends the task and screenshots to the configured model and may save task history locally.
6. To stop sharing, use the system recording indicator. ReplayKit can display an end-of-broadcast alert when the run finishes. Check the recording indicator before returning to sensitive screens.

## Implementation

The app selects ReplayKit when you choose Unibrows. Original Manina boards retain their upstream capture paths. The Unibrows broadcast extension writes one protected JPEG at a time to a per-run App Group directory. The app removes this directory at cleanup. On iOS 26 the app requests continued processing for the run. Availability depends on the OS. The extension stops if the app stops renewing its lease.

The Unibrows driver uses the FD40 service, FD41 binary commands and FD42 v3 receipts. The nRF52 FD43 encrypted read verifies pairing and identifies keyboard mode. Firmware 1.1.109 and later can send packed US keyboard text. A matching receipt confirms HID emission. The agent still needs screen evidence to verify an action.

Use portrait orientation. Drags use absolute placement followed by relative movement with the button down. Their endpoints depend on the phone's pointer speed. Home and previous-app gestures have dedicated movement profiles. This fork does not install relay firmware or manage the original app's AssistiveTouch shortcut. Use Unibrows for those settings.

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
