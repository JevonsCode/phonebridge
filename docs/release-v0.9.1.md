# PhoneBridge 0.9.1 developer preview

Android 0.9.1 and desktop 0.9.1. Bridge stays 0.9.0.

## Changes

- Mac: opening a newly installed App replaces the background service even while a phone is connected, as long as no AI task is controlling, queued or running. Connected phones reconnect by themselves. During an AI task the App explains that it will finish updating when the phone is idle, and retries every 15 seconds ([#20](https://github.com/JevonsCode/phonebridge/issues/20)).
- Android: when the same computer is saved more than once (re-paired after its address changed), USB quick connect uses and reports the connected or resumable entry, not an older paused one.

## Verification

See the end of this document for the results recorded after publication.
