# WAMsgFix

WAMsgFix fixes outgoing messages getting stuck on one grey tick in WhatsApp Messenger 25.1.80 (build 686433971).

This started for me around 9 December 2026. I could still receive messages and send them through WhatsApp Web. Updating WhatsApp fixed it straight away, but as soon as I downgraded to 25.1.80, I was back to one tick. I tested that exact build on rootless too and got the same result. In my tests, changing the WhatsApp version made all the difference. The iOS version didn’t matter.

I traced it back to the reporting token WhatsApp attaches to outgoing messages. Both 25.1.80 and 26.46.74 get the token version from a setting WhatsApp can update remotely, `rt_sender_reporting_token_version` (key `8860`). If WhatsApp doesn’t supply a value, 25.1.80 defaults to version 1.

On 22 December, I sent four texts to the same chat on 25.1.80, changing only that setting. I checked the other phone each time. **Version 1 stayed on one tick. Versions 2 and 3 went through, as did the message with the token disabled.**

In 26.46.74, `shouldValidateReportTokenWithMessageType:version:` checks both the message type and token version. I also found `drop_invalid_reporting_token` and `drop_missing_reporting_token`. WhatsApp may have tightened those checks, but I can’t confirm what changed on their end.

I went with version 2 because it was the lowest version that worked without removing the token. WAMsgFix hooks `integerForKey:defaultValue:` on `WAABProperties` and only changes the result for key `8860` if it’s below 2. In that case it returns 2. It leaves higher values, message content and delivery receipts alone.

**After installing WAMsgFix, fully close and reopen WhatsApp. You’ll need to resend any messages already stuck on one tick.**

---

## Fork changes (MasterShivnath007 1.0.3)

Fork of [551UK/WAMsgFix](https://github.com/551UK/WAMsgFix) (upstream 1.0.1). The
8860 (`rt_sender_reporting_token_version`) clamp to `>= 2` is unchanged. Fork
release: https://github.com/MasterShivnath007/WAMsgFix/releases/tag/v1.0.3

- **Bundle coverage:** the filter and constructor check now cover the main app
  plus the app extensions — `net.whatsapp.WhatsApp.ServiceExtension`,
  `NotificationExtension`, `Intents`, `ShareExtension`, `WidgetExtension`,
  `BroadcastUploadExtension`. This is what lets files, images and videos send
  in 25.1.80.
- **Install retries:** retry every 500 ms for up to 15 s (30 attempts) instead
  of the upstream four attempts.
- **1.0.3 watchdog:** main app only. Tracks `WAMessagingService`
  `enqueueSendTask:`, `completeSendTask:sendSuccess:` and
  `failSendTask:reason:e2eFailureReason:` (counts and timestamps only, no
  message content). After 180 s with a pending send in the foreground it calls
  the app's own `bumpAllSendQueues` and `XMPPConnection checkConnection` once per
  stall episode (30 s tick). Logs `[WAMsgFix] watchdog: stuck send detected ...`
  and `send queue clear`; no kill/DB/C hooks.
- **Version:** 1.0.3.

### Tested config

WhatsApp 25.1.80 (686433971) on Taurine, iOS 14.3 (rootful, arm64), 8860 = 2
live. Tested text, links, screenshots, small files and videos; watchdog armed
and recovery logged. Rootless deb is built but was not tested on device.

### Limits (honest)

- WhatsApp Web companion login stays ~1/10 intermittent. It is NOT fixed in this
  tweak (the companion-hello cache is Swift-only). After any failed scan,
  force-quit and relaunch WhatsApp before rescanning; scan once, keep the app in
  the foreground and unlocked.
- The 1.0.3 watchdog tracks only live enqueues seen while the hook is armed.
  Messages already sitting in a persisted queue from before launch are not
  counted, so a stall caused by persisted queue state is not covered by the
  watchdog's pending count.
- Recovery only fires while the app is in the foreground; absence of the
  `stuck send detected` log line means no auto-recovery occurred.
- Messages already stuck on one tick before install are not auto-retried —
  resend them.

### Install

Add the Sileo source or download `WAMsgFix_1.0.3_rootful.deb` (rootful) or
`WAMsgFix_1.0.3_rootless.deb` (rootless) from the
[releases page](https://github.com/MasterShivnath007/WAMsgFix/releases/tag/v1.0.3),
install, then respring or fully close and reopen WhatsApp.
