# PhoneBridge

[简体中文](README.md) · English

**Experimental iPhone and iPad testing over Wi-Fi** · On macOS, use Xcode to inspect one approved app, take screenshots, tap, swipe and type. Sessions start read-only. Pairing, Developer Mode and a development signing identity are required. [Setup guide in Chinese](docs/iphone.md)

PhoneBridge lets the AI assistant on your computer see and operate the Android apps you allow. It can inspect a screen, tap a button, swipe a list, or enter text on a real phone. You choose which apps each paired computer can access and whether it can take actions.

[Official website](https://xn--8ovp9s.xn--m8txu.com/phonebridge/en/) · [Download for Android, Windows or Mac](https://xn--8ovp9s.xn--m8txu.com/phonebridge/en/#downloads) · [Report an issue](https://github.com/JevonsCode/phonebridge/issues)

## What's new in Android 0.10.0

- **Devices** shows paired computers as cards, with connected computers first. Search by name or filter by connection status. The button to pair another computer stays at the bottom of the screen.
- **Received files** shows image thumbnails. Tap one to open the image in PhoneBridge. You can combine filters for the sending computer, its operating system, and the file type.
- **Settings** has a search button in the upper right. Select a result to jump to that setting. This release also fixes a freeze that could occur on some Xiaomi phones when opening the keyboard or typing a search.

Install the update over your existing preview to keep your pairings, app permissions, and received files. This upgrade path was verified on a Xiaomi 13 Ultra running 0.9.1. After the update, the paired Windows computer reconnected over USB and a previously received image opened in the app. [Android 0.10.0 release](https://github.com/JevonsCode/phonebridge/releases/tag/v0.10.0)

Desktop updates separately. Desktop 0.9.3 adds filters for device, action, result, and time in **Call history**. Open **Settings** to check for a desktop update. [Desktop 0.9.3 release](https://github.com/JevonsCode/phonebridge/releases/tag/desktop-v0.9.3)

## Install and pair

1. Install the desktop client on Windows 10/11 (x64) or macOS 13 or later (Apple silicon or Intel). The installers include the runtime. Open the **Connection** page on your computer.
2. Scan the Android **download** code with your phone camera, or open the download page on your phone. Install the preview APK on an ARM64 phone running Android 11 or later. Enable PhoneBridge in Android's accessibility settings. Some phones require you to allow restricted settings on the app info screen first.
3. Connect both devices to a network where the phone can reach the computer. Use **Scan** inside PhoneBridge to scan the **pairing** code shown on your computer. Review the computer and allowed apps before confirming. A new pairing starts in read-only mode. Turn on **Allow actions** on the phone when you want the assistant to tap or type.
4. To update later, open **Settings → About** on Android and check for updates. PhoneBridge verifies the download and hands it to the Android installer. The preview uses the same preview signing key for in-place upgrades.

For USB pairing, install Android platform-tools on the computer, enable USB debugging on the phone, connect the cable, and approve the computer in the Android prompt. Confirm the first pairing in PhoneBridge. Later connections can reuse that pairing. USB carries the connection. The phone's accessibility service handles screen capture and input. [Mac installation and testing](docs/macos-testing.md)

## Connect your AI client

On the desktop client, open **Connect AI** and copy the MCP configuration into a client that supports stdio tools and image results. The configuration uses a launcher for your current OS account. Reconnect MCP after an upgrade so the AI client loads the updated tools. [Agent installation guide](docs/agent-install.md)

For a first test, open an allowed app and ask your assistant to find a visible button, tap it, and describe what changed. The assistant should select a phone with `phone_list_devices`, request control once with `phone_acquire_control`, reuse the returned task handle, and release it when finished. If another task is using the phone, it can wait with `phone_wait_for_control`. A fresh observation after the tap confirms the outcome. [MCP tools and protocol](docs/protocol.md)

## Using your phone

- **Multiple devices.** A computer can connect to several phones, and several paired computers can share one phone. Each computer has its own app permissions. Tasks queue for control of each phone. Selecting a computer card lets you inspect its settings without changing the queue.
- **Taking over.** When PhoneBridge detects local interaction, the AI yields. It can resume after about ten seconds without further detected input. To stay in control yourself, tap **Block control from all devices**. All computers disconnect until you manually resume on the phone.
- **Screen and lock.** The phone must be awake and unlocked for app control. In Settings, choose to keep the screen on during control to prevent automatic sleep. Manually locking the screen takes precedence.
- **Files.** Send one file at a time, up to 50 MiB, through the desktop interface or the AI's `phone_send_file` tool. The phone can automatically accept files from trusted computers or let you accept them individually. Open an image in the inbox to inspect it, or use the system share sheet to send a received file to another app. [File transfer](docs/file-transfer.md)
- **Operation history.** Review timestamps, actions, and results on the phone or computer. The desktop log persists across restarts and omits typed text, screen contents, screenshots, and credentials. [Operation logs](docs/operation-logs.md)

## Build from source

The packaged desktop clients include their runtime. For a source build, the verified baseline is Node.js 22+, Flutter 3.41.9, Dart 3.11.5, Android SDK 36, and JDK 17+.

```sh
cd bridge
npm ci
npm test
npm run build
cd ../mobile
flutter pub get
flutter analyze
flutter test
flutter build apk --debug
```

The debug APK is written to `mobile/build/app/outputs/flutter-apk/app-debug.apk`. To run the Hub from source, set `PHONEBRIDGE_HOST` to the computer's private LAN address and run `npm start -- --allow-lan --pairing-qr --remember-pairing` in `bridge/`. Keep the pairing code private. Use plain WebSocket only on a trusted network. For TLS, point `PHONEBRIDGE_TLS_CERT` and `PHONEBRIDGE_TLS_KEY` to a certificate and private key for the Hub's hostname. The phone must trust that certificate.

## Self-hosted WebSocket relay (experimental)

When the phone and computer can both reach a trusted HTTPS site, they can use an [optional relay](docs/relay.md) on a dedicated path. Update both clients. Open **Settings → Computer network → Self-hosted relay**, save `wss://relay.example/phonebridge`, allow the room ID on the relay server and scan the new QR code. This mode is off by default. Keep the desktop app running. Each room accepts one phone. Point the hostname at a TLS gateway, issue a trusted certificate for that hostname, and route the full prefix to the relay without redirects. Preserve the WebSocket upgrade and authorization headers. A DNS record alone does not forward individual paths.

## Privacy and compatibility

The phone sends the allowed app's visible interface to your paired Hub. How your AI client processes that data depends on its settings and model provider. Password fields are redacted in the accessibility tree, but screenshots may still contain sensitive information. Lock screens, fingerprint prompts, and protected screenshots remain under Android's control.

PhoneBridge is distributed under the MIT license. The macOS preview is ad-hoc signed and has not been notarized by Apple. Device-specific behavior and the scope of physical testing are documented in the repository. [Verification matrix](docs/verification.md) · [Security policy](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [License](LICENSE)
