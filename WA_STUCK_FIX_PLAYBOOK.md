# WA Stuck Queue Fix Playbook (WhatsApp 25.1.80, WAMsgFix 1.0.12 local)

## 2026-12-25 13:07: crash cause and safe fix (1.0.12)
- **Crash cause:** 1.0.9 and 1.0.11 called `_xmppConnection disconnect` from the
  tweak (`beginForced`, frame 19 `WAMsgFix.dylib beginForced+352`) in the forced
  disconnect/connect chain used by Force Send/Receive and auto recovery. After a
  forced disconnect WhatsApp crashed with SIGSEGV in SharedModules ~25 s later and
  crash-looped. Files were isolated to /var/root/wamsgfix_isolate_20261225_130748.
- **NEVER call disconnect (or any connection manipulation) from the tweak.**
  Do not re-add the disconnect -> 1.5 s -> connect -> 6 s chain or its retry loop.
  `enqueueSendTask:` etc. remain forbidden as before (deadlock).
- **1.0.12:** Force Send, Force Receive, foreground/launch auto (>=60 s throttle)
  and the 4 s enqueue check never touch `_xmppConnection` and never retry. They
  run only the safe actions on the main queue: `asyncLoadPendingMessagesWhenConnected`,
  `loadPendingMessages`, `bumpAllSendQueues`, per-chat `bumpSendQueueWithChatJID:`,
  optional one `dequeueTaskForMessageSend` kick when pending is nil and sorted > 0,
  plus a single 1 s rebump after a kick. Upstream token clamp and ack timeout kept.
- Menu: Force Send Messages / Force Receive Messages / Restart WhatsApp / Cancel.
  **Restart WhatsApp** logs `menu-restart` then `exit(0)` after 0.5 s on an
  explicit tap only (never automatic) and is the reliable last-resort fix.
- Auto logs `[WAMsgFixMenu] auto <active|launch> stuck=1 safe-recover gate=<0|1>`
  and `still-stuck gate=<0|1>` if it remains; `enqueue-check stuck=1 safe-recover`
  / `still-stuck`; `stuck=0 gate=<0|1>` is a no-op. No disconnect, no retries.
- If a crash loop ever returns after install: immediately move
  `/usr/lib/TweakInject/WAMsgFix.dylib` and `.plist` out to a new
  `/var/root/wamsgfix_isolate_<ts>` directory and report ROLLED_BACK.

## Proven fix
On 25 Dec 2026 a stuck outgoing queue (pending task never started / grey clock)
was cleared on device by a full XMPP cycle:
`disconnect -> wait 1.5 s -> connect -> wait 6 s -> loaders (asyncLoadPendingMessagesWhenConnected,
loadPendingMessages) -> bumpAllSendQueues -> per-chat bumpSendQueueWithChatJID: (+ dequeue kick)`.
After the cycle queued messages were sent and the queue emptied (local evidence only;
no message content or JIDs logged).

## WAMsgFix 1.0.9 patch (local rebuild, version kept 1.0.9)
- Menu handlers `Force Send Messages` / `Force Receive Messages` now run that cycle
  once on the main queue: disconnect (v16@0:8) -> 1.5 s -> connect (v16@0:8) ->
  6 s -> existing loaders/bump/per-chat sequence. Connections lacking those
  selectors run the old sequence directly. One-shot chain; concurrent requests join
  the in-flight chain (no repeated disconnect/connect). `forcing` echo token,
  menu titles/gestures, token clamp and ack-timeout code unchanged.
- Auto recovery (foreground + 3 s after launch, >= 60 s throttle, no timers/polling):
  first inspects `_chatJIDToSendQueue` (cap 64). If ANY queue has `_pendingSendTask`
  nil and `_sortedSendingTasks` count > 0, it runs the full disconnect/connect cycle.
  Otherwise it only does a light connect/load/bump with NO disconnect.
  Logs: `[WAMsgFixMenu] auto <why> stuck=1 reconnect` vs `stuck=0 light`.
- No database edits, no message content/JIDs read, no sends enqueued.

## Evidence log markers (device, 25 Dec 2026, WhatsApp 25.1.80, PID 4525)
`[WAMsgFixMenu] force-send reconnect` -> `[WAMsgFixMenu] force-send q=N bumped=N kicked=N`
`[WAMsgFixMenu] force-receive reconnect` -> `[WAMsgFixMenu] force-receive q=N`
`[WAMsgFixMenu] force-send-rebump q=N bumped=N` (1 s after a kick)
`[WAMsgFixMenu] auto <active|launch> stuck=1 reconnect` / `stuck=0 light`
Observed: menu titles ["Force Send Messages","Force Receive Messages","Cancel"],
gestures 2-finger double-tap + 3-finger single-tap OK; force-send reconnect log
then force-send log; connection id changed after cycle (reconnect happened);
queue 0, CPU idle, 0 new .ips.

## Second variant: gate closes mid-session (25 Dec 2026, 1.0.10 / 1.0.11)

Observed on device: `canSendMessages=0` and XMPP `state=3` after one forced
reconnect, while the chat queue still has `_sortedSendingTasks` count 1 and
`_pendingSendTask` nil (stuck). The XMPP reconnect alone did not reopen the
send gate. An app relaunch/relaunching eventually sent the queued message.

- **NEVER** call `enqueueSendTask:` directly on the already-queued task to kick
  it: that deadlocks WhatsApp. Only the counts/bump/per-chat dequeue kick or a
  full reconnect cycle may be used. No DB edits, no content/JIDs.
- **1.0.10:** after the 6 s finish, if a stuck queue is still present, up to two
  more full cycles run (disconnect -> 1.5 s -> connect -> 6 s -> finish),
  one-shot main-queue timers only, cap 2, retry depth reset on a clear queue or
  new force request. Logs now include `gate=<0|1>` from the
  `canSendMessages` getter (logged only, never blocks an action). When retries
  are exhausted and the queue is still stuck: `force-<send|receive> still-stuck
  gate=<n>`.
- **1.0.11:** root gap — auto recovery only ran on
  `UIApplicationDidBecomeActive` + launch, so a message sent while WhatsApp was
  already foreground and the gate closed mid-session was never auto-recovered.
  `enqueueSendTask:` now schedules a single one-shot check 4 s later (main
  queue, single pending check, >= 10 s apart). If foreground and stuck, it runs
  the full send reconnect cycle (with the same retry cap); otherwise nothing.
  Logs `[WAMsgFixMenu] enqueue-check stuck=1 reconnect gate=<n>` or
  `stuck=0 gate=<n>`.

### Extra log markers (1.0.10+)
`[WAMsgFixMenu] force-<send|receive> reconnect retry=<0..2> gate=<0|1>`
`[WAMsgFixMenu] force-<send|receive> retry=<1|2> gate=<0|1>`
`[WAMsgFixMenu] force-<send|receive> still-stuck gate=<0|1>`
`[WAMsgFixMenu] auto <active|launch> stuck=1 reconnect gate=<0|1>` / `stuck=0 light gate=<0|1>`
`[WAMsgFixMenu] enqueue-check stuck=1 reconnect gate=<0|1>` / `stuck=0 gate=<0|1>`

## 2026-12-25 later findings

### Two stuck variants
1. **Stale XMPP/queue:** `_chatJIDToSendQueue` has `_sortedSendingTasks` count > 0, `_pendingSendTask=nil`, `canSendMessages` may be 0, XMPP reports connected `state=3`. Fix: `disconnect` (`v16@0:8`) -> 2 s -> `connect` -> wait 6-10 s -> loaders (`asyncLoadPendingMessagesWhenConnected`, `loadPendingMessages`) -> `bumpAllSendQueues` -> per-chat `bumpSendQueueWithChatJID:` -> optional `dequeueTaskForMessageSend` (`@16@0:8`) sometimes cleared it (11:41 / 11:56).
2. **Deeper wedged send gate:** XMPP connected `state=3`, `canSendMessages=0`, queue sorted=1 / pending=nil persisted across reconnect cycles, loaders, bumps and dequeue. Note `canSendMessages` also reads 0 when the queue is empty, so it is not reliable alone. Reliable last resort: `killall -9 ServiceExtension; killall -9 WhatsApp; uiopen --bundleid net.whatsapp.WhatsApp`, wait 30 s — fresh extension + main process, message sends. Tweak menu gets explicit **Restart WhatsApp** (`exit(0)` after 0.5 s, manual tap only; never auto-exit). After relaunch, queue=0 may mean the old task finalized FAILED (red resend flag), NOT delivered — check the UI; tapping resend creates a new stuck grey-clock task, so repeat relaunch.

### Calls that must NOT be used
- NEVER call `enqueueSendTask:` / `insertAndStartQueueForTask:` / `encryptAndSendMessageTask:` directly on an already-queued task; `enqueueSendTask:` deadlocked/crashed WhatsApp when gate=0.
- `removeSendTask:` is memory-only (tasks reload on restart); `failSendTask:reason:e2eFailureReason:` clears persisted tasks but turns them red flags and does not unblock new sends; `bumpAll` alone is a no-op. Token values 2/3/0 tested — keep the official clamp 2.

### Foreground / background
Logs show `xmpp//check/denied: insufficient background time`; unlock the device and foreground WhatsApp. `uiopen --bundleid` brings it to foreground; Frida attach times out on a suspended process.

### Incoming "Waiting for this message"
Signal session `Bad MAC -1005`; no retry-decrypt API on `WAMessagingService`. Fix = fresh connection + loaders/bump + sender session renegotiation (send the sender a text / have them reply); restart the extension.

### Logging gaps
iOS 14.3 device has no `/usr/bin/log`; WhatsApp AppGroup log files cap at 1 MB. Use `idevicesyslog` or a live NSLog Frida hook. WA logs path: `/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/Logs/{WhatsApp_2,ServiceExtension_2}`.

### Tweak history & repo
- Official upstream 1.0.8: token clamp + ack timeout.
- Our fork 1.0.9: menu two-finger double-tap (3-finger single-tap) Force Send / Force Receive / Cancel with reconnect; auto only on foreground/launch (gap: mid-session send not caught).
- 1.0.10: enqueue-triggered 4 s auto-check, 2 reconnect retries (both crashed, superseded).
- 1.0.11: mid-session enqueue check + retries; crashed same way (`beginForced+352`).
- 1.0.12: **safe recovery only** — no disconnect/connect anywhere in forced/auto paths, no retries; loaders/bump/per-chat/kick + 1 s rebump; auto `stuck=1 safe-recover`; explicit Restart WhatsApp menu (exit(0) after 0.5 s); upstream token clamp + ack timeout kept.
- Repo: https://github.com/MasterShivnath007/WAMsgFix (v1.0.12 release: rootful + rootless).

## 2026-12-26: 1.0.13 auto-restart via root daemon

- Phone IP now **192.168.0.4** (changes; verify reachability with ping before ssh, e.g. `ping -c 2 192.168.0.4`, then `ssh root@192.168.0.4`).
- Root LaunchDaemon `/Library/LaunchDaemons/com.wamsgfix.autorestart.plist` + `/usr/libexec/wamsgfix-restart.sh` (755): `WatchPaths` triggers on `/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/wamsgfix_restart_request`; on trigger removes the file, kills WhatsApp + ServiceExtension (`killall -9`), `sleep 2`, then `/usr/bin/uiopen --bundleid net.whatsapp.WhatsApp`; logs `/var/log/wamsgfix-restart.log`.
- Tweak 1.0.13 writes the trigger after safe recovery leaves the queue stuck (one-shot 7 s recheck), with 10 s / 3-in-180 s cooldown; menu **Restart WhatsApp** uses the trigger (`exit(0)` after 1.5 s fallback), Force Send/Receive fall back to the trigger when still stuck. Test selector `+[WAMenuTarget testRestartTrigger]`.
- Verified: trigger `10:03:21` -> daemon relaunched `10:03:24` -> WhatsApp PID 56117 -> 56445 stable, no crash (`/var/log/wamsgfix-restart.log`: `trigger-start` / `relaunched rc=0`).
- Daemon files must be reinstalled on re-jailbreak/reinstall; keep copies in repo `autorestart/` (`com.wamsgfix.autorestart.plist`, `wamsgfix-restart.sh` 755) and note the auto-restart daemon requirement in README.
