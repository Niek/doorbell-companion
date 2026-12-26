# Translating Doorbell Companion

The phone chooses the language, with English as the fallback. Home Assistant names, entity IDs and shared automations stay unchanged. Calls and notifications use native resources so they work before Flutter starts.

## Correct a translation

Edit the relevant [`app_*.arb` file](../app/lib/l10n/) and run these commands from the repository root with Node.js 22 or newer.

```sh
node tool/translate.mjs
node tool/translate.mjs --check
```

Correcting existing wording and running the check work offline. Keep the keys and named placeholders intact. You can move a placeholder within a sentence. Review the diff and include the updated ARB and any generated files in your PR.

## Add or change a message

1. Edit [app_en.arb](../app/lib/l10n/app_en.arb). Use a stable key and a complete sentence. Add an `@key` description for ambiguous text or short buttons. For dynamic values use simple named placeholders such as `{name}` and declare their types in the English metadata. The script rejects unsupported ICU expressions to protect the message format.
2. Reference the key in the UI. Reuse an existing message when the meaning matches. Keep protocol values, server responses and technical details out of the catalogue. Use the shared recovery messages for failures.
3. Set `GEMINI_API_KEY` in your shell using a secret manager or hidden prompt. Run `node tool/translate.mjs` to translate the changes. Set `GEMINI_MODEL` to override the default Gemini Flash-Lite model. Only the relevant English messages, keys and descriptions go to Gemini. No key is required to build or run the app.
4. Review the translations, particularly call controls, microphone state and lock-screen permissions. Run `flutter gen-l10n` and `flutter test` from `app/` to refresh Dart accessors and exercise all supported locales.

| Key example | Where it is used |
| --- | --- |
| `viewLive` | Flutter via `AppLocalizations.of(context).viewLive` |
| `nativeJoinCall` | Android via `getString(R.string.nativeJoinCall)` and iOS via `localized("nativeJoinCall")`. Flutter can use any key, including `nativeDoorbell`. |
| `androidAnswer` | Android only |
| `iosEndCall` | iOS only |
| `iosNSMicrophoneUsageDescription` | iOS InfoPlist permission prompt |

Native placeholders take arguments in the order they first occur in English. Format numbers on the device. If a permission explanation changes, update the English fallback in [Info.plist](../app/ios/Runner/Info.plist) too. Run `node --test tool/translate.test.mjs` to check the fallback text and Swift argument counts.

The lockfile tracks English wording and the last machine translation. Editing descriptions or placeholder examples alone leaves translations untouched. If English changes after a manual correction, the script stops for review. Edit the translation as needed and run `node tool/translate.mjs --keep nl:viewLive` to accept that entry, or delete the target entry to have Gemini translate it again. Repeat `--keep` for multiple corrections.

To retire a message, remove its English entry and metadata. The script removes matching machine translations and flags unknown or manually edited entries for you to review and remove.

## Add a language

With the key set, run `node tool/translate.mjs --add pl` for Polish, for example. Use a two-letter language code supported by Flutter. Add the code to `knownRegions` in the [Xcode project](../app/ios/Runner.xcodeproj/project.pbxproj). Check the app on a small phone and have a speaker review the wording.

Commit the ARBs, `translations.lock.json`, Android string resources and locale configuration, the Xcode project and both string catalogues. Flutter generates Dart files locally. CI and the release tool run `--check` offline.
