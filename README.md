# LightEmail for iOS

A Free Software, minimalistic and privacy friendly email app. This is the native iOS (SwiftUI) port of the Android app [LightEmail](https://github.com/ruditimmermans/LightEmail).

LightEmail is primarily made for personal use; I only want to share the tool with others if they want to use it and are able to use it.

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
* Signatures (text and optional photo signature)
* Home Screen and Lock Screen widgets (small, medium, large, circular, rectangular, inline) with optional preview hiding
* Search and "unread only" filter
* Themes: system/light/dark, optional true-black mode, optional Posteo-green accent, adjustable text sizes
* Settings and address book backup/restore (JSON, never contains the password)
* Languages: English, German, Dutch

## Secure

* Authentication required (Face ID / Touch ID / passcode) on launch and after returning from the background
* Password stored in the iOS Keychain
* No advertisements
* No analytics and no tracking

## Install

### Via BariStore / AltStore / SideStore Source

Add the following source URL in [BariStore](https://barismd.github.io/BariStore/), AltStore, or SideStore to install and receive updates automatically:

```text
https://raw.githubusercontent.com/ruditimmermans/LightEmail-IOS/main/apps.json
```

### Manual IPA Install

Install [BariStore](https://barismd.github.io/BariStore/), then download the latest release from the [Releases](https://github.com/ruditimmermans/LightEmail-IOS/releases) section and install this `.ipa` file via BariStore.

### Widgets when Sideloading

To use the Home Screen and Lock Screen widgets when installing via BariStore, AltStore, or SideStore:

* Keep app extensions enabled (**Remove extensions** must be **OFF**).
* Give the widget extension its own App ID (**Use main profile** must be **OFF** in BariStore/SideStore — this is enabled by default for free Apple IDs and prevents iOS from listing the widget; keeping it off uses 2 App IDs total for Light Mail).
* After installing or updating, open Light Mail once and reboot your device if Light Mail does not immediately appear in the iOS Widget Gallery.

## License

[![GNU General Public License version 3](https://www.gnu.org/graphics/gplv3-127x51.png)](https://github.com/ruditimmermans/LightEmail/blob/main/LICENSE)
