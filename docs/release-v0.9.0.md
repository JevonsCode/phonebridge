# PhoneBridge 0.9.0 developer preview

Android 0.9.0, desktop (macOS / Windows) 0.9.0 and Bridge 0.9.0. Upgrade both ends to use USB quick connect; each end keeps working with the previous release of the other, without the new USB features.

## Changes

- **USB quick connect.** After the owner turns on USB debugging and allows the computer in Android's own dialog, the desktop service uses `adb reverse` and two intents that only the ADB shell can send. An unpaired computer opens the phone's normal pairing form, pre-filled; the owner confirms it. A paired computer reconnects over the cable automatically. Unplugging, or a failed loopback route, falls back to the saved wireless address at once. Plugging in moves an idle wireless connection to USB; a connection with an active or queued AI task is never switched. QR pairing is unchanged. adb is not bundled; the desktop explains how to get Android platform-tools.
- **The phone shows when AI is operating it.** While an AI task holds control, a glow runs around the screen edge: cyber glow (default), blue edge, or hidden, in Settings → AI control indicator. It hides while the owner uses the phone, never intercepts touches and is hidden while a screenshot is taken.
- **Live Updates.** Controlling, queued and paused-for-local-use states request Android's promoted ongoing notification with a short status and a control timer. Idle connections keep an ordinary notification. Identical notifications are no longer re-posted every second.
- **Share flows.** The system share sheet can be allowed for a computer. New computers allow every eligible installed app by default (protected system settings, permission and installer screens are never included); re-pairing keeps earlier grants. Actions stay off until enabled on the phone.
- **Computer without PhoneBridge.** When the phone has a USB data connection to a computer but no PhoneBridge desktop announces itself within 20 seconds, the home screen links to the website download page. The website recommends the Mac or Windows package and states that other systems have no desktop package.
- **Fixes.** #16 "waiting for unlock" shown next to "connected". Reconnect immediately on unlock. Scrolling in an app opened by an AI tap no longer pauses AI as local use. A reconnect that races the Hub's old socket (`1008 Device already connected`) is retried instead of pausing the computer. With connection protection on, AI may resume, but not pause or delete, a trusted computer. A paused selected computer shows Resume while another computer stays online.

## Verification (2026-11-28)

Automated: Bridge 154 tests (one platform skip), release-distribution scripts 56, desktop Node suites, desktop Flutter 55, website 20, Android Flutter and 255 Kotlin JVM tests. Pull request CI (Bridge, Android, macOS arm64/x64 packaging, Windows packaging and packaged-client regression) passed.

One physical phone (Android 16, HyperOS 3, SDK 36.0) and one Apple Silicon Mac:

- The 0.9.0 preview-signed APK upgraded the installed 0.7.3 in place. The first-install date, saved computers, grants and enabled actions remained; the phone reconnected about two seconds after installation.
- USB first pairing with a fresh desktop identity: plugging in opened the pre-filled form ("computer recognized over USB"). Consent was given in the form and the computer was saved; the next plug-in connected over USB.
- A real unplug dropped the USB connection and the phone continued over Wi-Fi. A host-side adb reset fell back to Wi-Fi within 2.6 s. After the five-minute retry window, the idle wireless connection moved back to USB. After a replug with the desktop restarted, the phone connected over USB within 20 s.
- Lock and unlock kept the existing connections. Operations while locked returned `DEVICE_LOCKED`.
- Four independent MCP processes on one phone: queue positions 1, 2, 3; a queued task could not observe (`CONTROL_QUEUED`); another process could not use or release a foreign handle; cancelling moved the last task up; release handed control to the next waiter in 140 ms; a killed client's control was reclaimed after 60.5 s.
- The control notification received `PROMOTED_ONGOING` from the system and HyperOS showed it in Super Island ("AI 控制") with a running timer. Android 16 QPR1 status-bar chips were not tested on this SDK 36.0 phone.
- The cyber glow was visible on the phone while a screenshot captured at the same time through PhoneBridge contained no glow. The style switch to blue edge completed through the settings sheet; its on-screen appearance was not captured because another test session started using the phone.
- With the desktop stopped, the home screen showed the "computer without PhoneBridge" hint; it disappeared once the desktop started.
- Share flows used the repository's PhoneBridge logo as test content: PhoneBridge Files → system share sheet → Xiaohongshu publish screen → Save draft (confirmed). X's share entry opened its composer with pre-filled text; closing offered Save/Delete and both were exercised. Nothing was published.

## Publication (2026-11-29)

- Release [v0.9.0](https://github.com/JevonsCode/phonebridge/releases/tag/v0.9.0) at `f246486`. The APK was built locally with the existing preview signer (certificate `8ce72b7e…dbc0`, `apksigner verify` passed, versionCode 4033, ARM64 only, 38,806,928 bytes, SHA-256 `8e7c4727894176e42476d741320f56858517bdc4067b0a121abf4da9be8f21eb`). The six desktop packages came from the pull-request CI run on the same commit; every sidecar checksum and GitHub asset digest matched the downloaded bytes.
- [Distribute verified release](https://github.com/JevonsCode/phonebridge/actions/runs/46165320960) passed Windows validation and distribution, committed `chore: distribute v0.9.0` and deployed Pages. The live `update.json` reports 0.9.0 / 4033 with the same hash and size; both website languages link all v0.9.0 packages; a fresh public download of the APK and the Apple Silicon DMG matched their published hashes.
- Mac upgrade: the downloaded DMG passed `codesign --verify --strict` and `--diagnose`, and replaced the installed App (a 0.7.2 development build). With a phone online, the background service kept running the old version ([#20](https://github.com/JevonsCode/phonebridge/issues/20)). After disconnecting the phone on the computer, starting the service replaced it with 0.9.0, which listens on the LAN address and on `127.0.0.1` for USB and reports the attached phone over adb. The phone reconnected to the new service by itself after the computer resumed it. The desktop's USB status showed it as paused because an older, paused saved entry of the same computer was reported instead of the live one; 0.9.1 fixes that report.

## Known issue

On Mac, upgrade with no phone online, or disconnect the phone in the desktop App first and then choose Start desktop service ([#20](https://github.com/JevonsCode/phonebridge/issues/20)).

## Limits

Windows ran only in CI; no physical Windows computer was used. Phone reboot, revoking USB debugging, a second physical computer and long unattended sessions were not tested. Super Island promotion depends on the system honouring Android's promoted notifications; Xiaomi's own focus-notification API requires vendor approval and is not used. During testing another session ran `set-debug-app` on the phone, which force-stopped PhoneBridge and left the accessibility service marked crashed; re-applying the owner's existing setting restored it. APKs keep the development preview signer; Mac packages are ad-hoc signed and not notarized.
