# WAMsgFix

WAMsgFix fixes the issue where outgoing messages on older builds of WhatsApp Messenger stay on one grey tick and never reach the other person. It works on both rootful and rootless jailbreaks.

I traced the problem to the reporting token WhatsApp attaches to outgoing messages. WhatsApp can set the token version remotely through `rt_sender_reporting_token_version` (key `8860`). The older build I tested defaults to version 1 when it doesn’t receive a value.

I sent four texts to the same chat, changing only that setting and checking the receiving phone each time. **Version 1 stayed on one tick. Versions 2 and 3 both arrived, as did the text sent without a token.**

In a newer WhatsApp build, I found that `shouldValidateReportTokenWithMessageType:version:` takes the token version into account alongside the message type. I also found two flags, `drop_invalid_reporting_token` and `drop_missing_reporting_token`. I couldn’t confirm whether WhatsApp had enabled either one, but the tests showed I could restore delivery and keep the token in place.

WAMsgFix hooks `integerForKey:defaultValue:` on `WAABProperties`. It only changes the result for key `8860` when the value is below 2. I chose 2 because it was the lowest token version that worked in my tests. If WhatsApp supplies a higher value, the tweak leaves it alone.

The same fix runs in WhatsApp’s share extension when you send photos or files from another app. It leaves message content and delivery receipts untouched.

A grey clock means the message is still waiting to send. While WhatsApp is open, WAMsgFix tracks each pending send separately and asks WhatsApp to wake the send queue after roughly 5, 20, 60 and 180 seconds. Checks stop as soon as the task finishes or fails. The tweak never resends the message itself.

The local 1.0.13 fork adds a gesture menu (two-finger double-tap or three-finger single-tap on WhatsApp): Force Send Messages, Force Receive Messages, Restart WhatsApp and Cancel. Forced and automatic recovery only run safe queue actions (pending-message loaders, queue bumps and a bounded dequeue kick); the tweak never disconnects or reconnects the XMPP connection and never edits the database.

1.0.13 adds an automatic restart. After safe recovery (foreground, launch, enqueue check, Force Send/Receive), if the send queue is still stuck about 7 seconds later, a one-shot main-queue check writes `/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/wamsgfix_restart_request`. A root LaunchDaemon watching that file kills WhatsApp and its ServiceExtension, waits 2 seconds and reopens WhatsApp. On launch the check waits ~10 seconds so fresh loaders can send first. Triggers are rate-limited to one per 10 seconds and at most three per 180 seconds (logged as `restart-trigger-suppressed`). "Restart WhatsApp" writes the same trigger immediately, bypassing the caps, and falls back to `exit(0)` after 1.5 seconds if the file cannot be written. A Frida-callable `+[WAMenuTarget testRestartTrigger]` exercises the same path. Resend any message still on a grey clock afterwards.

**Auto-restart daemon requirement:** the trigger alone does nothing — install the root LaunchDaemon from `autorestart/` (`com.wamsgfix.autorestart.plist` to `/Library/LaunchDaemons/`, `wamsgfix-restart.sh` mode 755 to `/usr/libexec/`, then `launchctl load /Library/LaunchDaemons/com.wamsgfix.autorestart.plist`). Reinstall both daemon files after a re-jailbreak or restore; the tweak package does not install them.

After installing WAMsgFix, fully close and reopen WhatsApp. There’s nothing to configure. You’ll need to resend any messages already stuck on one tick.
