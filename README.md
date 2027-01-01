# WAMsgFix

WAMsgFix fixes the issue where outgoing messages on older builds of WhatsApp Messenger stay on one grey tick and never reach the other person. It works on both rootful and rootless jailbreaks.

I traced the problem to the reporting token WhatsApp attaches to outgoing messages. WhatsApp can set the token version remotely through `rt_sender_reporting_token_version` (key `8860`). The older build I tested defaults to version 1 when it doesn’t receive a value.

I sent four texts to the same chat, changing only that setting and checking the receiving phone each time. **Version 1 stayed on one tick. Versions 2 and 3 both arrived, as did the text sent without a token.**

In a newer WhatsApp build, I found that `shouldValidateReportTokenWithMessageType:version:` takes the token version into account alongside the message type. I also found two flags, `drop_invalid_reporting_token` and `drop_missing_reporting_token`. I couldn’t confirm whether WhatsApp had enabled either one, but the tests showed I could restore delivery and keep the token in place.

WAMsgFix hooks `integerForKey:defaultValue:` on `WAABProperties`. It only changes the result for key `8860` when the value is below 2. I chose 2 because it was the lowest token version that worked in my tests. If WhatsApp supplies a higher value, the tweak leaves it alone.

The same fix runs in WhatsApp’s share extension when you send photos or files from another app. It leaves message content and delivery receipts untouched.

A grey clock means the message is still waiting to send. While WhatsApp is open, WAMsgFix tracks each pending send separately and asks WhatsApp to wake the send queue after roughly 5, 20, 60 and 180 seconds. Checks stop as soon as the task finishes or fails. The tweak never resends the message itself.

WAMsgFix adds a gesture menu (two-finger double-tap or three-finger single-tap on WhatsApp): Force Send Messages, Force Receive Messages and Cancel. Forced and automatic recovery only run safe actions (pending-message loaders, queue bumps, a bounded offline batch request and a bounded dequeue kick); the tweak never disconnects or reconnects the XMPP connection, never restarts WhatsApp and never edits the database.

1.0.14-1.0.19 fix messages that stay on a grey clock and messages that never arrive. When an offline-resume episode makes no progress after the first batch (preview total > processed stanzas, no completion), WAMsgFix sends one extra offline batch request (factory count 200) on the connection's XMPP queue; the send fast path requests the same batch before forcing the connection state, so a send during a receive stall cannot strand pending incoming stanzas. A 250 ms enqueue check recovers the connection gate quickly. 1.0.16 ports the upstream 2.0 memory fix (`WAMsgFixMemory.dylib`, raises the jetsam limit for WhatsApp's notification extension via runningboardd) and the notification-extension version spoof. The package installs everything it needs: no LaunchDaemon, no manual files and no extra setup are required. It is designed to be used alongside Axolotl and WASendFix 0.0.4, which it does not conflict with or replace. 1.0.19 makes the offline batch request exact (MIN(200, preview-processed)) with a per-episode chain: one one-shot +1.5 s verify after every batch, at most 4 batches and at most 8 no-send waits per resume, shortfall logging/recheck, and the send fast path no longer forces the connection state while an offline resume is incomplete (requests the remaining batch first, with a bounded 1.5 s state fallback).

After installing WAMsgFix, fully close and reopen WhatsApp. There’s nothing to configure. You’ll need to resend any messages already stuck on one tick.
