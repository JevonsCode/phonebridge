# PhoneBridge 0.9.1 developer preview

Android 0.9.1 and desktop 0.9.1. Bridge stays 0.9.0.

## Changes

- Mac: opening a newly installed App replaces the background service even while a phone is connected, as long as no AI task is controlling, queued or running. Connected phones reconnect by themselves. During an AI task the App explains that it will finish updating when the phone is idle, and retries every 15 seconds ([#20](https://github.com/JevonsCode/phonebridge/issues/20)).
- Android: when the same computer is saved more than once (re-paired after its address changed), USB quick connect uses and reports the connected or resumable entry, not an older paused one.

## Verification (2026-11-29)

- Local: Bridge 154 (one skip), desktop Node 36 (seven platform skips, including the new upgrade-policy tests), desktop Flutter 55, Android Flutter 144, Kotlin 256. Pull-request CI (Bridge, Android, macOS arm64/x64, Windows) passed.
- Mac upgrade with a phone online and idle: the CI-built 0.9.1 Apple Silicon DMG passed `codesign --verify --strict` and replaced 0.9.0 in /Applications. Opening the App replaced the background service within seconds (new process, new runtime revision) without disconnecting the phone first; the phone reconnected on its own.
- Android: the 0.9.1 APK upgraded 0.9.0 in place (first-install date retained, accessibility binding restored). With the upgraded Mac service, the desktop reported the phone as `connected_usb` instead of the earlier `paused` duplicate entry.
- Publication: release [v0.9.1](https://github.com/JevonsCode/phonebridge/releases/tag/v0.9.1); the APK on the phone, the release asset and a fresh public download share SHA-256 `57c4b9b6eecae73a538634aa3a8f5f2747eee9ad62702ca7a4ee1ee6f6024b84` (preview signer `8ce72b7e…dbc0`, versionCode 4034). All six desktop digests matched the CI sidecars. Distribution passed; the live `update.json` reports 0.9.1 / 4034 and both website languages link the v0.9.1 packages.

## Limits

The busy case (an AI task running during the upgrade, then the automatic retry) is covered by unit tests only. Windows upgrades use the existing installer path and were not run on a physical PC.
