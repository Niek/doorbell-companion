<p align="center"><img src="app/assets/icon/app_logo.png" width="96" alt=""></p>

<h1 align="center">Doorbell Companion</h1>

<p align="center">
  From doorbell press to talking with your visitor in under a second.<br>
  Live video calls for Home Assistant doorbells on Android and iOS.
</p>

<p align="center">
  <a href="https://play.google.com/apps/testing/nl.niek.doorbellcompanion"><img src="docs/badges/google-play.svg" height="44" alt="Join the Google Play open test for Android"></a>
  <a href="https://testflight.apple.com/join/tQCjCUU6"><img src="docs/badges/testflight.svg" height="44" alt="Join the TestFlight beta for iPhone and iPad"></a>
</p>

<p align="center">
  <img src="docs/screenshots/call.jpg" width="300" alt="Call screen with live doorbell video">
</p>

Doorbell manufacturer apps are painfully slow. A quiet notification arrives late, unlocking your phone and opening the app takes 10 seconds of loading spinners, and by the time the camera connects your visitor is already walking away.

Doorbell Companion rings your phone like a real call instead: a full-screen call on Android, or the native CallKit screen on iOS. It wakes your phone immediately and starts connecting the camera while it's still ringing, so live video and audio are already ready the moment you answer.

## Features

- **Rings like a real call.** High-priority FCM and APNs VoIP pushes break through immediately, ringing your phone instead of sending a notification you miss.
- **Instant video.** Shows a snapshot right away, starts WebRTC while ringing so live video takes over at the first frame, and tries your local and remote addresses in parallel.
- **Two-way audio.** Hear visitors immediately, and talk back when your camera supports two-way audio.
- **One-tap setup.** Finds Home Assistant on your Wi-Fi, signs in through Home Assistant's own login page, and creates the shared ring automation for you.
- **Multi-doorbell & multi-phone.** Turn each doorbell on or off per phone in Settings.

## Doorbell compatibility

Based on Home Assistant Core [2026.11.3](https://github.com/home-assistant/core/tree/2026.11.3/homeassistant/components) and [2026.12.0b2](https://github.com/home-assistant/core/tree/2026.12.0b2/homeassistant/components) (not every model has been hardware-tested):

| Home Assistant integration | Audio | Setup and notes |
| --- | --- | --- |
| [Reolink](https://www.home-assistant.io/integrations/reolink/) | Two-way (supported models) | Keep the default RTSP protocol. |
| [Tapo (Marketplace)](https://my.home-assistant.io/redirect/marketplace_repository/?owner=JurajNyiri&repository=HomeAssistant-Tapo-Control&category=integration) | Two-way (preview) | Enable **Native WebRTC (experimental)**. [Setup guide](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control#two-way-audio-preview). |
| [Matter](https://www.home-assistant.io/integrations/matter/) | Two-way (supported models) | Requires Matter 1.5 and Matter Server 9.3.0+. Snapshots, WebRTC, and talkback work, but doorbell rings aren't auto-detected yet ([Core #175875](https://github.com/home-assistant/core/pull/175875)): rename the doorbell's `event.*` button entity to end in `_doorbell`, or pair a [separate button](#camera-and-a-separate-button). |
| [UniFi Protect](https://www.home-assistant.io/integrations/unifiprotect/) | Listen only | Set up with a local user (not API key only), or rings won't be detected. Talkback tracked in go2rtc [#2712](https://github.com/AlexxIT/go2rtc/pull/2712) and [#2340](https://github.com/AlexxIT/go2rtc/pull/2340). |
| [Ring](https://www.home-assistant.io/integrations/ring/) | Listen only / Two-way (beta) | Keep **Last recording** disabled. Two-way audio added in [Core #190763](https://github.com/home-assistant/core/pull/190763). |
| [Google Nest](https://www.home-assistant.io/integrations/nest/) | Listen only | Newer WebRTC models (such as the battery doorbell) are untested and show a placeholder until video starts ([snapshots proposed](https://github.com/home-assistant/core/pull/194637)). |
| [Axis I8116-E](https://www.home-assistant.io/integrations/axis/) | Listen only | Enable audio in the stream profile. |
| [DoorBird](https://www.home-assistant.io/integrations/doorbird/) | None | Ring and live video; DoorBird's video stream has no audio. Audio and talkback proposed in [Architecture #1573](https://github.com/home-assistant/architecture/discussions/1573). |
| [HomeKit Device](https://www.home-assistant.io/integrations/homekit_controller/) | None | Ring and snapshots. Live video and talkback proposed in [Core #194068](https://github.com/home-assistant/core/pull/194068). |

> [!NOTE]
> For two-way audio, enable **Settings → System → Labs → Two-way audio** in Home Assistant.

## Requirements

- **Phone:** Android 8.1+ with Google Play Services, or iOS 15+.
- **Home Assistant:** A WebRTC-compatible camera stream and a doorbell press that Home Assistant can detect.
- **Away from home:** An external Home Assistant URL configured for remote calls.

<details>
<summary>Custom or unlisted doorbells: how auto-discovery matches entities</summary>

Doorbell press detection needs a `camera.*` entity and a press `binary_sensor.*` or `event.*` entity on the same Home Assistant device. The press entity must either:

- have the `doorbell` device class or translation key,
- have an entity ID ending in `_doorbell`, or
- be a Reolink **Visitor** sensor.

</details>

### Camera and a separate button?

Doorbell Companion pairs a camera with a button on the same Home Assistant device. If your camera and button are separate devices, attach a virtual doorbell sensor to your camera:

1. In Home Assistant, go to **Settings → Devices & services → Helpers** and create a [Template Binary Sensor](https://www.home-assistant.io/integrations/template/#binary-sensor):
   - **Name:** End with `Doorbell` (for example, `Front Door Doorbell`) so its entity ID ends in `_doorbell`.
   - **State:** `{{ is_state('binary_sensor.your_button', 'on') }}`, replacing `binary_sensor.your_button` with your button's entity ID.
   - **Device:** Select your camera's Home Assistant device.
2. In Doorbell Companion, open **Settings** and tap refresh.

**Button only fires events (no on/off sensor)?** Create a [Toggle helper](https://www.home-assistant.io/integrations/input_boolean/), add an automation that turns it on and back off when the button is pressed, and use that `input_boolean.*` entity in **State** above.

## Setup

1. Open the app on your home Wi-Fi and select your Home Assistant instance, or enter its URL.
2. Sign in. The app discovers your doorbells and sets up one shared Home Assistant automation. Each phone can independently choose which doorbells call it.
3. Allow **Notifications** (and **Full-screen calls** on Android). Allow **Microphone** access for talkback.
4. Under a doorbell, tap **View** to check the camera, then tap **Test ring** and lock your phone during the 3-second countdown to test an incoming call.
5. Optional on Android: to change the ringtone, go to **Settings → Ringing → Ringtone** and change **Sound**. Choose **Silent** or **None** to only vibrate.
6. Optional on Android: to ring during Do Not Disturb, open the app's notification settings, then **Doorbell calls**, and turn on **Override Do Not Disturb**. Doorbell calls then ring at alarm volume while Do Not Disturb is on. They still respect **Total silence** and **Alarms only**.

> [!TIP]
> **UniFi Protect:** Enable the medium-resolution camera entity for faster video startup on cellular, then tap refresh in the app's **Settings** to rescan doorbells and update the shared automation.

### Disconnecting and uninstalling

Before uninstalling, use **Settings → Home Assistant → Disconnect** and wait for it to finish. This removes the phone's doorbell subscriptions and Mobile App registration and revokes its Home Assistant session, while leaving the shared automation active for remaining phones.

## How it works

```mermaid
flowchart LR
    Doorbell["Doorbell press"] --> HA["Home Assistant automation"]
    HA -->|"mobile_app notification"| Relay["Cloudflare Worker"]
    Relay -->|"FCM"| Android["Android full-screen call"]
    Relay -->|"APNs VoIP"| iOS["iOS CallKit"]
    Android --> Stream["Snapshot + WebRTC from Home Assistant"]
    iOS --> Stream
```

## Build from source

Requires Flutter (Dart `^3.13`).

### Android

```sh
cd app
flutter build apk --release --split-per-abi
adb install -r build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
```

### iOS

1. Open `app/ios/Runner.xcworkspace` in Xcode, pick your team, and enable **Push Notifications** for `nl.niek.doorbellcompanion`.
2. Set `DOORBELL_COMPANION_APNS_ENVIRONMENT` to match your provisioning profile (`development` for Debug/sandbox, `production` for Release).
3. Run `flutter run` from `app/`.

For APNs VoIP relay configuration, see [Relay setup for iOS](worker/README.md#ios-voip-pushes).

## Self-hosting

The app uses a hosted Cloudflare Worker relay by default. To self-host the relay (on Cloudflare Workers or with Docker), follow [Relay setup](worker/README.md) and build the app pointing at your relay:

- **Android:**
  1. Replace [google-services.json](app/android/app/google-services.json) with the one from your own Firebase project (registered for `nl.niek.doorbellcompanion`, or your custom `applicationId`).
  2. Pass `RELAY_BASE_URL` at build time via an environment variable or a Gradle property (`RELAY_BASE_URL` / `relayBaseUrl`):

     ```sh
     cd app
     RELAY_BASE_URL=https://relay.example.com flutter build apk --release --split-per-abi
     ```

- **iOS:** Set `DoorbellCompanionRelayURL` in [Info.plist](app/ios/Runner/Info.plist) to your relay URL and build with your own Apple Developer team and APNs VoIP key.

### Relay environment variables

| Variable | Required for | Description |
| --- | --- | --- |
| `FIREBASE_SERVICE_ACCOUNT` | Android | JSON of a Firebase service account with permission to send FCM messages. |
| `APP_ID` | Optional | Expected `app_id` (defaults to `nl.niek.doorbellcompanion`). Used for Android, and as fallback for iOS when `APNS_BUNDLE_ID` is unset. |
| `APNS_AUTH` | iOS | JSON (`team_id`, `key_id`, `private_key`) for an APNs signing key. Alternatively set `APNS_SANDBOX_AUTH` and `APNS_PRODUCTION_AUTH` separately. |
| `APNS_BUNDLE_ID` | Optional (iOS) | iOS bundle ID for the `<bundle-id>.voip` APNs topic (defaults to `APP_ID` or `nl.niek.doorbellcompanion`). |
| `PORT` | Optional (Docker) | Port the Docker container listens on (defaults to `8787`). |

## Debugging timings

- **Android:** `adb logcat -s DoorbellTiming:I DoorbellCompanion:I`
- **iOS:** Filter the Xcode console for `Doorbell Companion`.

## License

[MIT](LICENSE)
