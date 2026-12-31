# PhoneBridge

[简体中文](README.md) · English

PhoneBridge lets your AI assistant inspect a screen, take screenshots, tap, swipe and type in the apps you allow. Android works with Windows and Mac. Experimental iPhone and iPad testing requires a Mac with Xcode.

[Official website](https://jevonscode.github.io/phonebridge/en/) · [Download for Android, Windows or Mac](https://jevonscode.github.io/phonebridge/en/#downloads) · [Report an issue](https://github.com/JevonsCode/phonebridge/issues)

## Android 0.13.1

If Accessibility is enabled but has not bound after 8 seconds, PhoneBridge shows recovery instructions. With the phone unlocked and the app in the foreground, an enabled relay can reconnect in standby. Reading, control and file transfers remain blocked until Accessibility is ready. LAN-only pairings need a separate relay pairing. Desktop 0.13.0 remains compatible.

## Desktop and Android 0.13.0

Update both the desktop and Android apps to 0.13.0 to send files up to 1 GiB each to your phone over LAN or relay. Transfers are encrypted and respect your phone’s approval settings. Track progress or cancel before saving.

If the network drops, keep both apps running and reconnect within 10 minutes using the same pairing and connection type to resume.

## Desktop 0.12.4

Fixes a Windows upgrade and launch error where scheduled tasks wrapped with conhost.exe --headless failed task ownership validation. Android stays on 0.12.2.

## Desktop 0.12.3

Choose **Pause relay** to disconnect all relay rooms. **Enable relay** restores them without another scan, even after restarting the desktop app. **Delete relay** asks for confirmation and clears only this computer’s relay settings and pairings. The hosted Worker and invitations stay active.

This release fixes a missing component that could stop [Cloudflare setup](docs/relay.md) before the browser opened. Android stays on 0.12.2.

## What's new in 0.12.2

Desktop supports [guest invitations](docs/relay.md) on a dedicated path on an existing relay host. Guests pair their own devices. Existing rooms stay paired. Android settings now show switches with their saved values on first display.

## Android 0.12.1

Carousels, automatic scrolling and text updates no longer keep pausing control. Update the Android app only. Desktop stays at 0.12.0.

## What's new in 0.12.0

- **Switch between Android phones.** Pair each phone in its own relay room. Switching the selected phone keeps the others online. Commands already sent stay with their original device.
- **Host a relay or join by invitation.** Under **Settings → Computer network → Relay**, choose **Deploy to Cloudflare** and authorize your account. The app uses a `workers.dev` address. No domain purchase is required. An invitation is valid for 24 hours and gives the guest a separate room. The owner can revoke access. [Relay setup and usage limits](docs/relay.md)
- **Pair more easily.** The QR code stays still until it changes. Timed codes show the time left. Android shows local and relay connections on equal-height cards.
- **Use the connection you need.** Local connections remain the default. The experimental relay requires both devices to reach the same endpoint. [iPhone and iPad testing](docs/iphone.md) still requires a Mac, Xcode and a reachable device.

[Desktop 0.13.0](https://github.com/JevonsCode/phonebridge/releases/tag/desktop-v0.13.0) · [Android 0.13.1](https://github.com/JevonsCode/phonebridge/releases/tag/v0.13.1)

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
- **Taking over.** Detected local touches pause control. The interrupted task resumes first after about ten quiet seconds and must observe the screen again. Some devices report only touch-down, so the timer starts at the last press. To keep control while reading or holding a finger still, tap **Block control from all devices**.
- **Screen and lock.** The phone must be awake and unlocked for app control. In Settings, choose to keep the screen on during control to prevent automatic sleep. Manually locking the screen takes precedence.
- **Files.** Send one non-empty regular file of any type, up to 1 GiB, over LAN or encrypted relay. Cancel a transfer or reconnect within 10 minutes to resume. Use the Mac file chooser or the AI's `phone_send_file` tool. The phone can automatically accept files from trusted computers or let you accept them individually. Open an image in the inbox to inspect it, or use the system share sheet to send a received file to another app. [File transfer](docs/file-transfer.md)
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

In desktop builds with **Deploy to Cloudflare**, sign in to deploy a private relay with a `workers.dev` address. Choose **Use invite code** to join an existing relay without a Cloudflare account. Pair your own phone with the QR on your own computer. [Setup and access management](docs/relay.md)

When the phone and computer can both reach a trusted HTTPS site, they can use an [optional relay](docs/relay.md) on a dedicated path. Update both clients. Open **Settings → Computer network → Self-hosted relay**, save `wss://relay.example/phonebridge`, allow the room ID on the relay server and scan the new QR code. This mode is off by default. Keep the desktop app running. Each room accepts one phone. Open **Connection → Show pairing QR**, add a room per phone, allow each ID and scan the matching code. Select a phone under **Phones** for new tasks. Running tasks stay on their original device. Point the hostname at a TLS gateway, issue a trusted certificate for that hostname, and route the full prefix to the relay without redirects. Preserve the WebSocket upgrade and authorization headers. A DNS record alone does not forward individual paths.

## Privacy and compatibility

The phone sends the allowed app's visible interface to your paired Hub. How your AI client processes that data depends on its settings and model provider. Password fields are redacted in the accessibility tree, but screenshots may still contain sensitive information. Lock screens, fingerprint prompts, and protected screenshots remain under Android's control.

PhoneBridge is distributed under the MIT license. The macOS preview is ad-hoc signed and has not been notarized by Apple. Device-specific behavior and the scope of physical testing are documented in the repository. [Verification matrix](docs/verification.md) · [Security policy](SECURITY.md) · [Contributing](CONTRIBUTING.md) · [License](LICENSE)
