# WAMsgFix

WAMsgFix fixes outgoing messages getting stuck on one grey tick in WhatsApp Messenger 25.1.80 (build 686433971).

This started for me around 9 December 2026. I could still receive messages and send them through WhatsApp Web. Updating WhatsApp fixed it straight away, but as soon as I downgraded to 25.1.80, I was back to one tick. I tested that exact build on rootless too and got the same result. In my tests, changing the WhatsApp version made all the difference. The iOS version didn’t matter.

I traced it back to the reporting token WhatsApp attaches to outgoing messages. Both 25.1.80 and 26.46.74 get the token version from a setting WhatsApp can update remotely, `rt_sender_reporting_token_version` (key `8860`). If WhatsApp doesn’t supply a value, 25.1.80 defaults to version 1.

On 22 December, I sent four texts to the same chat on 25.1.80, changing only that setting. I checked the other phone each time. **Version 1 stayed on one tick. Versions 2 and 3 went through, as did the message with the token disabled.**

In 26.46.74, `shouldValidateReportTokenWithMessageType:version:` checks both the message type and token version. I also found `drop_invalid_reporting_token` and `drop_missing_reporting_token`. WhatsApp may have tightened those checks, but I can’t confirm what changed on their end.

I went with version 2 because it was the lowest version that worked without removing the token. WAMsgFix hooks `integerForKey:defaultValue:` on `WAABProperties` and only changes the result for key `8860` if it’s below 2. In that case it returns 2. It leaves higher values, message content and delivery receipts alone.

**After installing WAMsgFix, fully close and reopen WhatsApp. You’ll need to resend any messages already stuck on one tick.**

---

## Fork changes (MasterShivnath007 1.0.9)

Fork of [551UK/WAMsgFix](https://github.com/551UK/WAMsgFix) (upstream 1.0.8,
MIT). The 8860 (`rt_sender_reporting_token_version`) clamp to `>= 2` is
unchanged. `LICENSE` keeps the upstream MIT notice. Fork release:
https://github.com/MasterShivnath007/WAMsgFix/releases/tag/v1.0.9

- **Two-finger double-tap menu** (three-finger single-tap fallback) on the
  WhatsApp key window: **Force Send Messages** / **Force Receive Messages** /
  **Cancel**. Each action runs on the main queue, is guarded, and runs a full
  XMPP cycle once: `disconnect` → wait 1.5 s → `connect` → wait 6 s →
  `asyncLoadPendingMessagesWhenConnected` / `loadPendingMessages` →
  `bumpAllSendQueues` → per-chat `bumpSendQueueWithChatJID:` (+ dequeue kick,
  then one 1 s rebump). Connections lacking those selectors run the existing
  load/bump sequence directly. Concurrent requests join the in-flight chain.
- **Automatic foreground recovery:** runs on foreground return and once 3 s
  after launch (foreground only, ≥ 60 s throttle, no polling, no repeating
  timers). It inspects `_chatJIDToSendQueue` counts only (capped at 64). If any
  queue has `_pendingSendTask == nil` with `_sortedSendingTasks.count > 0`, it
  runs the full disconnect/connect cycle; otherwise it does a light
  connect/load/bump with no disconnect. Logs
  `[WAMsgFixMenu] auto <active|launch> stuck=1 reconnect` or `stuck=0 light`.
- **Safety:** no database edits, no message content or JIDs are read, and no
  sends are enqueued. Logs contain counts and timestamps only.
- **Playbook:** see [WA_STUCK_FIX_PLAYBOOK.md](WA_STUCK_FIX_PLAYBOOK.md) for the
  proven stuck-queue recovery sequence and log markers.

### Install (1.0.9)

Download `WAMsgFix_1.0.9_rootful.deb` (rootful) or `WAMsgFix_1.0.9_rootless.deb`
(rootless) from the
[releases page](https://github.com/MasterShivnath007/WAMsgFix/releases/tag/v1.0.9),
install with Sileo, Zebra or Filza, then fully close and reopen WhatsApp.

### Use

- Two-finger double-tap anywhere in WhatsApp (or three-finger single-tap) to
  open the WAMsgFix menu.
- **Force Send Messages:** reconnects XMPP and bumps all send queues.
- **Force Receive Messages:** reconnects XMPP and reloads pending messages.
- Automatic recovery runs on foreground return; there is nothing to configure.
- Messages already stuck before install still need a resend, or use Force Send.

### Tested config

WhatsApp 25.1.80 (686433971) on Taurine, iOS 14.3 (rootful, arm64), 8860 = 2
live. Rootless deb is built but was not tested on device.

### Limits (honest)

- WhatsApp Web companion login stays ~1/10 intermittent. It is NOT fixed in this
  tweak. After any failed scan, force-quit and relaunch WhatsApp before
  rescanning; scan once, keep the app foregrounded and unlocked.
- Recovery only fires in the foreground. No `[WAMsgFixMenu] auto` log line
  means no auto-recovery ran.
- Messages already stuck on one tick before install are not auto-retried; use
  Force Send or resend them.
