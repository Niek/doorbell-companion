# Hearing the visitor before answering on iOS

**Deferred idea.** No prototype or device test yet. The goal is to hear the visitor while the iPhone rings, including on the lock screen. The phone must never capture or transmit microphone audio before the user answers.

## Current behaviour

[DoorbellCalls.swift](../app/ios/Runner/DoorbellCalls.swift) reports the incoming call to CallKit and starts connecting to the camera while ringing. [CameraCall.swift](../app/ios/Runner/CameraCall.swift) waits for both pickup and [CallKit audio activation](https://developer.apple.com/documentation/callkit/cxproviderdelegate/provider%28_%3Adidactivate%3A%29) before enabling WebRTC's shared input and output audio unit. Enabling that unit early could open the microphone even without a talkback track.

## Possible approach

Keep the WebRTC audio unit off while ringing. Try attaching an `RTCAudioRenderer` to the remote audio track and playing its decoded samples through `AVAudioEngine` with the app's audio session configured for [playback only](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/playback).

Two questions determine whether this can work. Does the renderer receive samples while WebRTC's audio unit is off? Will iOS allow playback alongside CallKit's ringtone while the phone is locked? If either fails, keep the current ringing behaviour and let the user answer normally.

On pickup, detach the renderer, stop playback and discard queued samples before switching to normal CallKit audio. Also stop the preview on decline, timeout, cancellation or pickup on another phone.

## If revisited

Use a signed build on a physical iPhone and a doorbell with an audible source. Test locked and unlocked. Confirm the visitor is audible over the ringtone and the microphone indicator stays off until pickup. A running playback device alone does not prove that sound is audible. Check that answering produces no echo or duplicate audio, muting preserves incoming sound, and dismissing the call stops playback. Check Silent mode and Focus before deciding when a preview is appropriate.
