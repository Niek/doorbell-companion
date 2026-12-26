<h1 align="center">
  <img src="docs/screenshots/banner.jpg" width="100%" alt="Doorbell Companion">
</h1>

<p align="center">
  From doorbell press to talking with your visitor in under a second.<br>
  Live video calls for Home Assistant doorbells on Android and iOS.
</p>

<p align="center">
  <a href="https://play.google.com/store/apps/details?id=nl.niek.doorbellcompanion"><img src="docs/badges/google-play.svg" height="44" alt="Get Doorbell Companion on Google Play"></a>
  <a href="https://apps.apple.com/app/id6839501329"><img src="docs/badges/app-store.svg" height="44" alt="Download Doorbell Companion on the App Store"></a>
  <a href="https://github.com/Niek/doorbell-companion/releases/latest/download/Doorbell-Companion.apk"><img src="docs/badges/download-apk.svg" height="44" alt="Download the latest Doorbell Companion APK"></a>
</p>

Doorbell manufacturer apps are painfully slow. A quiet notification arrives late, unlocking your phone and opening the app takes 10 seconds of loading spinners, and by the time the camera connects your visitor is already walking away.

Doorbell Companion rings your phone like a real call instead—a full-screen call on Android, or the native CallKit screen on iOS. It wakes your phone immediately and starts connecting the camera while it's still ringing, so live video and audio are ready the moment you answer.

## Features

- **Rings like a real call.** High-priority FCM and APNs VoIP pushes break through immediately instead of landing as a quiet notification.
- **Doorbell previews.** See a snapshot from each enabled doorbell when you open or return to the app. Tap refresh for new snapshots or tap a preview to watch live. The time shows when the phone fetched the image from Home Assistant.
- **Instant video.** Displays a snapshot right away, pre-warms WebRTC while ringing so live video takes over at the first frame, and races your local and external Home Assistant addresses in parallel.
- **Follow motion.** Turn on **Settings → Video → Follow motion** to pan toward nearby movement without changing the zoom. Processing stays on your phone. Tap the video to see the full frame and pause tracking.
- **Two-way audio.** Hear visitors and talk back on [supported cameras](#doorbell-compatibility).
- **Call actions.** In **Settings → Doorbells**, add shortcuts for one or all doorbells. Open locks and covers, toggle lights, switches or automations, press buttons or run scripts. Scripts receive `camera_entity_id` and `doorbell_name`. Android requires unlocking unless you enable **Allow on lock screen** for that action.
- **Zero-config onboarding.** Finds Home Assistant on your Wi-Fi, signs in via Home Assistant's own login page, and creates one shared ring automation for every phone in your household.
- **Per-phone doorbell toggles.** Choose which doorbells ring each phone independently in **Settings**.
- **Languages.** The app follows your phone’s language in English, Dutch, German, French, Spanish, Italian and Portuguese. [Help improve translations](docs/translations.md).
- **Shared calls.** Answer on one phone to silence the others. Tap **Join call** on the **Answered elsewhere** notification to join. Declining silences only your phone.
- **Private by design.** Video, audio, snapshots, and Home Assistant credentials stay strictly between your phone and your Home Assistant. The stateless push relay only forwards ring notifications and stores no user data ([Privacy Policy](PRIVACY.md)).

## Setup

### Requirements

- **Phone:** Android 8.1+ with Google Play Services, or iOS 15+.
- **Home Assistant:** A camera and a doorbell press entity on the same device. Live video requires a WebRTC-compatible stream. See [doorbell compatibility](#doorbell-compatibility).
- **Away from home:** An external Home Assistant URL configured for remote calls.

### Quick start

1. Open the app on your home Wi-Fi and tap your Home Assistant instance (or enter its URL).
2. Sign in. Doorbell Companion discovers your doorbells and sets up one shared Home Assistant automation.
3. Allow **Notifications** (plus **Full-screen calls** on Android) and **Microphone** for talkback.
4. Tap a doorbell preview or **View live** to verify video and audio. Your microphone starts muted. Tap **Unmute** to talk if your doorbell supports it.
5. Tap **Test ring** and lock your phone during the 3-second countdown.

**Android ringing options:**

- **Custom ringtone:** Open **Settings → Ringing → Ringtone** and pick a **Sound** (choose **Silent** or **None** to vibrate only).
- **Ring through Do Not Disturb:** Open the app's Android notification settings → **Doorbell calls** → turn on **Override Do Not Disturb**. Calls then ring at alarm volume during Do Not Disturb while still respecting **Total silence** and **Alarms only**.

> [!TIP]
> **UniFi Protect:** Enable the medium-resolution camera entity for faster video startup on cellular, then tap refresh in **Settings** to rescan doorbells and update the shared automation.

### Disconnecting and uninstalling

Before uninstalling, use **Settings → Home Assistant → Disconnect** and wait for it to finish. This removes the phone's doorbell subscriptions and Mobile App registration and revokes its Home Assistant session, while leaving the shared automation active for other phones.

**Lost or reset phone:** Deactivating or deleting the Home Assistant user doesn't stop the rings. The phone's Mobile App registration keeps its own webhook. An administrator should remove the phone under **Settings → Devices & services → Mobile App**, which stops notifications straight away. If the app says the phone may still get doorbell notifications after Disconnect, do the same.

## Doorbell compatibility

Checked against Home Assistant Core [2026.12.2](https://github.com/home-assistant/core/tree/2026.12.2/homeassistant/components). Support varies by model. We haven't tested every doorbell on hardware.

| Home Assistant integration | Audio | Setup and notes |
| --- | --- | --- |
| [Reolink](https://www.home-assistant.io/integrations/reolink/) | Two-way | Use a live stream such as **Fluent** and set **Protocol** to **RTSP** for talkback. The **Visitor** sensor detects rings. |
| [Ring](https://www.home-assistant.io/integrations/ring/) | Two-way | Use **Live view** and leave **Last recording** disabled. Talkback requires a model that supports it in the Ring app. |
| [Tapo (Marketplace)](https://my.home-assistant.io/redirect/marketplace_repository/?owner=JurajNyiri&repository=HomeAssistant-Tapo-Control&category=integration) | Two-way (preview) | Set **Live view mode** to **Native WebRTC (experimental)** and configure the **Cloud Password** for [talkback](https://github.com/JurajNyiri/HomeAssistant-Tapo-Control#two-way-audio-preview). Press the doorbell once to discover its sensor. |
| [Matter](https://www.home-assistant.io/integrations/matter/) | Two-way | Requires Matter 1.5+ and Matter Server app 9.3.0+ (container 1.5.0+). [Automatic ring detection](https://github.com/home-assistant/core/pull/197906) is expected in Home Assistant Core 2027.1. On older versions, change the button's `event.*` ID on the same device to end in `_doorbell` and tap refresh. If there's no button event, pair a [separate button](#camera-and-a-separate-button). |
| [UniFi Protect](https://www.home-assistant.io/integrations/unifiprotect/) | Listen only | Choose **API key and local user** for ring detection. Enable an RTSPS stream in Protect. [Talkback has merged into go2rtc](https://github.com/AlexxIT/go2rtc/pull/2798) and still needs Home Assistant support. |
| [Google Nest](https://www.home-assistant.io/integrations/nest/) | Listen only | WebRTC models such as the battery doorbell are untested in Doorbell Companion. Home Assistant shows a [placeholder](https://github.com/home-assistant/core/pull/194637) until video starts. |
| [Axis I8116-E](https://www.home-assistant.io/integrations/axis/) | Listen only | Enable audio in the selected stream profile. |
| [DoorBird](https://www.home-assistant.io/integrations/doorbird/) | None | Use the **Live** camera. DoorBird provides [audio separately](https://github.com/home-assistant/architecture/discussions/1573) from its video stream. |
| [HomeKit Device](https://www.home-assistant.io/integrations/homekit_controller/) | None | **Snapshot only.** Ring events are supported. [Live video and talkback proposal](https://github.com/home-assistant/core/pull/194068). |
| [August](https://www.home-assistant.io/integrations/august/) and [Yale Home](https://www.home-assistant.io/integrations/yale/) | None | **Snapshot only.** Video doorbells report rings, but the latest saved image may predate the ring. |

> [!NOTE]
> For [two-way audio](https://www.home-assistant.io/integrations/camera/#two-way-audio), enable **Settings → System → Labs → Two-way audio** in Home Assistant. Tap **View live** in Doorbell Companion to check for talkback automatically.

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

## Only ring when nobody is home

Create a **separate automation** in Home Assistant to turn **Doorbell Companion: Doorbell Call** off when someone arrives and back on when the last person leaves. This affects **all doorbells and phones**. Live View and **Test ring** still work at home.

<details>
<summary>Show the Home Assistant automation (YAML)</summary>

Check that [`zone.home`](https://www.home-assistant.io/integrations/zone/#state) counts everyone you want to include. Paste this into the new automation's YAML editor and replace the shared automation's entity ID if yours differs.

```yaml
alias: Ring doorbells only when nobody is home
triggers:
  - trigger: homeassistant
    event: start
  - trigger: state
    entity_id: zone.home
    to: null
actions:
  - if:
      - condition: numeric_state
        entity_id: zone.home
        above: 0
    then:
      - action: automation.turn_off
        target:
          entity_id: automation.doorbell_companion_doorbell_call
        data:
          stop_actions: false
    else:
      - action: automation.turn_on
        target:
          entity_id: automation.doorbell_companion_doorbell_call
```

After saving, **Run actions** once to apply the current occupancy. Use a real doorbell press to test it. With `stop_actions: false`, arriving home leaves calls already in progress alone.

</details>

## Home Assistant call events

Trigger automations on `doorbell_companion_call` with `action` set to `answered`, `declined` or `ended`. For physical rings, `answered` fires on the first pickup and `ended` on the last hang-up. Both carry the same `camera_entity_id`, `ring_id` and `call_id`.

Phones answer, join, leave and decline through `script.doorbell_companion_call`, which the app installs next to the shared automation when an administrator signs in. The automation only accepts these requests from the Home Assistant users of the phones a ring was sent to, and a decline only stops that phone ringing. If you already have your own script with that ID, the app leaves it alone and only administrators' phones can answer.

**Update the app on every phone and open it once.** Older versions still ring, but they can't answer for the others, and each phone needs to open the updated app to add its Home Assistant user to its subscription.

Open the updated app on a phone signed in with a Home Assistant admin account. The app updates the shared automation automatically. If you self-host, update the [push relay](worker/README.md) too.

## Household members

Sign in once with a Home Assistant administrator account. The app installs the shared automation that rings every phone and the script phones use to answer. Everyone else can sign in with their own standard account. Their phones register for calls without changing your Home Assistant setup.

When you add a doorbell, open the app as an administrator and tap refresh so the automation includes it. Signing out with a standard account stops calls to that phone. An administrator can then remove it under **Settings → Devices & services → Mobile App**.

## Troubleshooting

### The snapshot loads, but live video times out away from home

Tap **View live** on your home Wi-Fi, then try again on mobile data. If video only works at home, the network may be blocking the direct WebRTC connection. A Cloudflare Tunnel can carry the snapshot, but live audio and video use a separate connection.

A TURN relay gives WebRTC a fallback when a direct connection fails. To use Cloudflare, [create a TURN key](https://developers.cloudflare.com/realtime/turn/generate-credentials/) and install [Cloudflare TURN](https://github.com/luiscast84/ha-cloudflare-turn) from the Home Assistant Marketplace. Add the integration under **Settings → Devices & services** and enter the key ID and secret. The integration renews credentials automatically.

Tap **View live** again on the network where it failed. No changes are needed in Doorbell Companion.

### I can't talk back

Check the **Audio** column and setup notes in the [doorbell compatibility table](#doorbell-compatibility). If your model supports talkback, enable **Settings → System → Labs → Two-way audio** in Home Assistant. In Doorbell Companion, open **View live**, allow microphone access and tap **Unmute**. The stream may reconnect briefly if talkback support has changed.

## How it works

```mermaid
flowchart LR
    Doorbell["Doorbell press"] --> HA["Home Assistant automation"]
    HA -->|"mobile_app notification"| Relay["Stateless push relay"]
    Relay -->|"FCM"| Android["Android full-screen call"]
    Relay -->|"APNs VoIP"| iOS["iOS CallKit"]
    Android --> Stream["Snapshot + WebRTC directly from Home Assistant"]
    iOS --> Stream
```

Architecture notes for Android and iOS live in [`app/README.md`](app/README.md).

## Build from source & self-hosting

Requires Flutter 3.50.2 or newer for `gen-l10n` with `material_ui` (CI uses Flutter `3.50.3`).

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

### Self-hosting the push relay

By default the app uses the hosted Cloudflare Worker relay. To run your own relay (on Cloudflare Workers or Docker), follow [Relay setup](worker/README.md) for deployment and environment variables, then point your build at it:

- **Android:** Replace [`google-services.json`](app/android/app/google-services.json) with your Firebase project's file and pass `RELAY_BASE_URL` at build time (environment variable or Gradle property `RELAY_BASE_URL` / `relayBaseUrl`):

  ```sh
  cd app
  RELAY_BASE_URL=https://relay.example.com flutter build apk --release --split-per-abi
  ```

- **iOS:** Set `DoorbellCompanionRelayURL` in [`Info.plist`](app/ios/Runner/Info.plist) to your relay URL and build with your own Apple Developer team and APNs VoIP key.

### Debugging timings

- **Android:** `adb logcat -s DoorbellTiming:I DoorbellCompanion:I`
- **iOS:** Filter the Xcode console for `Doorbell Companion`.

## License

[MIT](LICENSE)
