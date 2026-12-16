# Doorbell Companion Push Relay

Stateless push relay that forwards Home Assistant doorbell notifications for Doorbell Companion. Android uses FCM through `/push`, and iOS uses APNs VoIP through `/push/ios`. Runs either as a Cloudflare Worker or as a Docker container using the same [`src/index.js`](src/index.js).

The `/android` and `/ios` pages declare the direct app callback (`doorbell-companion://auth-callback`) for Home Assistant sign-in. Push responses include `Server-Timing` measurements for auth token acquisition and delivery, marking cache hits/misses on `fcm_auth` (`/push`) and `apns_auth` (`/push/ios`).

Home Assistant passes each device's `push_token` (an FCM registration token on `POST /push` or an environment-prefixed APNs VoIP token on `POST /push/ios`) directly in the request body, so a single relay instance serves any number of Home Assistant installations with zero database or stored user state.

For [shared calls](../README.md#home-assistant-call-events), update the relay first so it forwards `data.ring_id` to each phone.

> [!NOTE]
> Before deploying to your own Cloudflare account, remove or replace `account_id` in [`wrangler.jsonc`](wrangler.jsonc).

## Android setup

1. Register the Android app `nl.niek.doorbellcompanion` (or your custom `applicationId`) in your Firebase project and replace `app/android/app/google-services.json` with your project's file. Enable the Firebase Cloud Messaging API and create a service account key with permission to send FCM messages.
2. Deploy the relay with `FIREBASE_SERVICE_ACCOUNT` (see Cloudflare Workers below or [Docker](#docker)):

   ```sh
   npx wrangler secret put FIREBASE_SERVICE_ACCOUNT < /path/to/service-account.json
   npx wrangler deploy
   ```

   If you changed the Android `applicationId`, also set `APP_ID` to match.

3. Build the Android app with `RELAY_BASE_URL` set to your relay's origin (via environment variable or Gradle property `RELAY_BASE_URL` / `relayBaseUrl`):

   ```sh
   cd app
   RELAY_BASE_URL=https://YOUR-WORKER.workers.dev flutter build apk --release --split-per-abi
   ```

   Signing in to Home Assistant in Doorbell Companion sets up automatic ring notifications.

## iOS VoIP pushes

Create an APNs signing key for the Doorbell Companion VoIP topic. Store a JSON secret named `APNS_SANDBOX_AUTH` for Debug builds and `APNS_PRODUCTION_AUTH` for Release builds. The JSON fields are `team_id`, `key_id`, and `private_key`. The last field is the full PEM contents of the `.p8` key. An existing key that supports both environments can be stored as `APNS_AUTH`.

```sh
npx wrangler secret put APNS_SANDBOX_AUTH < /path/to/apns-sandbox-auth.json
npx wrangler deploy
```

The iOS app registers with Home Assistant against `/push/ios`. The relay sends the PushKit token to Apple using the `<bundle-id>.voip` topic. Keep `APNS_BUNDLE_ID` (or `APP_ID`) aligned with the iOS bundle ID if you override the default `nl.niek.doorbellcompanion`. For a self-hosted relay, also point `DoorbellCompanionRelayURL` in the iOS `Info.plist` at the HTTPS origin of your relay.

Use a deployed Worker (or the Docker container) when testing APNs delivery. Apple requires HTTP/2, which the local Wrangler runtime may not negotiate with APNs.

## Docker

You can build and run the relay yourself using [`Dockerfile`](Dockerfile), which serves [`src/index.js`](src/index.js) directly on Deno (with native HTTP/2 support for APNs as well as FCM):

```sh
cd worker
docker build -t doorbell-companion-relay .
docker run -d --name doorbell-companion-relay \
  -p 8787:8787 \
  -e FIREBASE_SERVICE_ACCOUNT="$(cat /path/to/service-account.json)" \
  -e APP_ID="nl.niek.doorbellcompanion" \
  doorbell-companion-relay
```

## Environment variables

| Variable | Required for | Description |
| --- | --- | --- |
| `FIREBASE_SERVICE_ACCOUNT` | Android | JSON of a Firebase service account with permission to send FCM messages. |
| `APP_ID` | Optional | Expected `app_id` (defaults to `nl.niek.doorbellcompanion`). Used for Android, and as fallback for iOS when `APNS_BUNDLE_ID` is unset. |
| `APNS_AUTH` | iOS | JSON (`team_id`, `key_id`, `private_key`) for an APNs signing key. Alternatively set `APNS_SANDBOX_AUTH` and `APNS_PRODUCTION_AUTH` separately. |
| `APNS_BUNDLE_ID` | Optional (iOS) | iOS bundle ID for the `<bundle-id>.voip` APNs topic (defaults to `APP_ID` or `nl.niek.doorbellcompanion`). |
| `PORT` | Optional (Docker) | Port the Docker container listens on (defaults to `8787`). |

Home Assistant must be able to reach the relay URL during sign-in (`GET /android` or `/ios`) and when sending rings (`POST /push` or `/push/ios`). The phone itself does not connect to the relay directly.
