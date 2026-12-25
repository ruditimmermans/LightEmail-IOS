# LightEmail for iOS

A Free Software, minimalistic and privacy friendly email app. This is the native iOS (SwiftUI) port of the Android app [LightEmail](https://github.com/ruditimmermans/LightEmail).

LightEmail is primarily made for personal use; I only want to share the tool with others if they want to use it and are able to use it.

> **Status:** the code was written without access to Xcode and has **not been compiled or run yet**. Expect to fix a few compile errors and to test against a real IMAP/SMTP server on first build.

## Highlights

* Easy navigation
* No unnecessary settings
* No bells and whistles
* Privacy friendly
* Simple design

## Features

* Single IMAP/SMTP account (IMAP over TLS on port 993, SMTP on 465 with TLS or any other port with STARTTLS)
* Local address book (with optional import from iOS Contacts)
* HTML email view (scripts disabled, remote content blocked)
* Battery friendly, low data usage (only headers are synced; bodies are fetched on open)
* Folder management (list, move, delete, empty trash)
* Reply, reply all, forward, Cc/Bcc, attachments (send and view), calendar invitations (opened in iOS preview)
* Signatures
* Search and "unread only" filter
* Themes: system/light/dark, optional true-black mode, optional Posteo-green accent, adjustable text sizes
* Settings and address book backup/restore (JSON, never contains the password)
* Languages: English, German, Dutch

## Secure

* Authentication required (Face ID / Touch ID / passcode) on launch and after returning from the background
* Password stored in the iOS Keychain
* No advertisements
* No analytics and no tracking

## Differences from Android

* No always-on push service: iOS does not allow it. New mail is detected via IMAP IDLE while the app is open, and by periodic background refresh scheduled by iOS, with local notifications.
* No battery/hibernation settings, app icon style switch or GitHub update checker (not applicable on iOS).
* No Google Contacts import (iOS Contacts is used instead).

## Building

The Xcode project is generated with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (macOS):

```sh
brew install xcodegen
xcodegen generate
open LightEmail.xcodeproj
```

### Unsigned IPA from GitHub Actions

The `Build unsigned IPA` workflow (`.github/workflows/build-ipa.yml`) runs on every push to `main` and can be started manually from the Actions tab (Run workflow). It generates the project, builds for `iphoneos` with code signing disabled and uploads `PosteoMail-unsigned.ipa` as the `PosteoMail-unsigned-ipa` artifact. The IPA is unsigned: re-sign it yourself (for example with AltStore, Sideloadly or your own certificate) before installing it on a device.

Requires Xcode 15+ and iOS 17+. There are no third-party dependencies: IMAP, SMTP and MIME handling are implemented in `LightEmail/Mail`.

## License

[![GNU General Public License version 3](https://www.gnu.org/graphics/gplv3-127x51.png)](https://github.com/ruditimmermans/LightEmail/blob/main/LICENSE)
