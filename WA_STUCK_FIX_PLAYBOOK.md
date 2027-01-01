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

## 2026-12-27: 1.0.14 in-process gate recovery (replaces 1.0.13 auto-restart)

- Phone IP is now **192.168.0.9** (iPhone13,1 `Hidden`); `192.168.0.4` refused port 22 on 27 Dec. A `/24` port-22 scan found `.8` (auth refused) and `.9` (root key SSH OK, frida-server on `:27042`). Verify SSH before install; if refused, rescan `192.168.0.0/24` port 22 and report the IP.
- 1.0.13's trigger-file auto-restart is removed: no `wamsgfix_restart_request`, no `Restart WhatsApp` menu item, no `restartWhatsApp`/`testRestartTrigger`, no `exit(0)`. The root daemon from 1.0.13 can stay installed; it is unused and harmless. Menu is exactly **Force Send Messages / Force Receive Messages / Cancel**.
- **Gate ladder (`gateRecover`/`gateRecoverStep`, main queue only, lines ~172-303):** auto calls from `recheckStuckLater` `still-stuck-gate gate=<n> state=<s> gate-recovering` have a 60 s cooldown; manual menu calls (`menu-send`/`menu-receive`, 1 s after force core if still stuck) and `+[WAMenuTarget testGateRecover]` (`why=test`) bypass it. In-flight guard prevents overlap. Requires `hasStuckQueue` (pending nil, sorted > 0), else logs `gate-recover-skip notstuck`.
  Each step logs `gate-recover why step state ready gate stuck`; steps 1-2 require the conn plus `isConnected`, `isSocketHealthy`, `databaseLoaded` (else `gate-recover-skip prereq`):
  1. `state==3` -> `setState:4` via IMP, logs `gate-action setstate4`, +2 s.
  2. if gate reads 0: `_connectionReady` byte 0 -> 1 (`gate-action setready`), `resendAllMessages` (`gate-action resend-all`), +2 s.
  3. `forcing++`; `asyncLoadPendingMessagesWhenConnected`, `loadPendingMessages`; `bumpAllSendQueues`; `processChatQueues(YES)`; `gate-recover-loaders`, +3 s.
  4. `gate-recover-final state ready gate stuck` then `gate-recover-done|failed`; clear in-flight. Early done if gate==1 && !stuck at steps 2-3.
  Never disconnects/reconnects, exits, edits the DB, logs content/JIDs, or calls `enqueueSendTask:`. Ack-timeout upstream `disconnect` (line ~804) and token clamp kept.
- **Runtime facts verified on 25.1.80 (iOS 14.3):** `_connectionReady:B@0xb0` is on `WAMessagingService`; `isDatabaseLoaded` is on `_chatStorage` (`WAChatStorage`); `isConnected`/`isSocketHealthy`/`state` (`Q16@0:8`)/`setState:` (`v24@0:8Q16`) are on `XMPPConnectionMain`. `_state` ivar is absent, so `xmppState` uses the `state` selector fallback.
- **Build/install (27 Dec 2026):** built with `PATH=$PWD/toolbin:$SDK=~/theos/sdks/iPhoneOS16.5.sdk` (52 lazy imports, 25 page hashes). Rootful deb `WAMsgFix_1.0.14_rootful.deb` 19364 B sha256 `4a48574ca6806471c260c7c7ee3034f4d01b4802d4b54483e3b2c215bc063383`; rootless 19392 B sha256 `8920587ca875e08a6bcab52a3a691d0747e7207ca82e73bc7395c31dd1c1a31d`. Backup `/var/root/wamsgfix_pre1014_20261227_103950` (1.0.13 dylib+plist+dpkg). `strings` shows `gate-recover`; no `wamsgfix_restart_request`/`menu-restart`.
- **Verified live (PID 97285):** launch 10:40:00 `menu-installed`, `force-receive q=0 gate=0`, `auto launch stuck=0 gate=1`; PID stable at +38 s / +97 s / +145 s, CPU 0.9-2.2%, SIGSEGV 0, no new .ips; Frida read-only menu titles `["Force Send Messages","Force Receive Messages","Cancel"]`; `+testGateRecover` on empty queue logged `gate-recover-skip notstuck why=test gate=1` at 10:41:55 and PID stayed 97285. Do not publish GitHub.
- **Pending live tick proof:** the real stuck-queue gate path (steps 1-4 incl. `setstate4`/`setready`/`resend-all`) still needs a live stuck send test by the user; confirm the message leaves the grey clock and the queue drains, and read the gate-recover step/final logs in `/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/Logs/WhatsApp_2/whatsapp-*`.
- **Rollback if crash-loop:** `mkdir /var/root/wamsgfix_rollback1014_<ts>; mv /usr/lib/TweakInject/WAMsgFix.dylib /usr/lib/TweakInject/WAMsgFix.plist /var/root/wamsgfix_rollback1014_<ts>/` (or restore `/var/root/wamsgfix_pre1014_20261227_103950/`), then `killall -9 WhatsApp; killall -9 ServiceExtension; uiopen --bundleid net.whatsapp.WhatsApp` and report ROLLED_BACK.

## 2026-12-28: 1.0.15 analysis + 1.0.16 fast gate + upstream 2.0 ports

- Phone IP **192.168.0.4** (root SSH OK, frida-server :27042 OK). Installed 1.0.15 had WASendFix 0.0.4 alongside; stale `wamsgfix_restart_request` existed and was removed.
- **1.0.15 live log finding (28 Dec 08:57, PID 30226):** `auto active stuck=1 gate=0` -> force-send bumped/kicked did not clear; ladder step 1 logged **`gate-action setstate4-failed`** because `setXmppState` checked the last encoding char (`v24@0:8Q16` ends in `16`). Real `setState:` is inherited from `XMPPConnection` in **SharedModules.bin** (imp `0x171cfe0`, `v24@0:8Q16`, sets `_state` at `+0x88`); `XMPPConnectionMain` in WhatsApp.bin does not list it. Step 2 `setready` + `resend-all` ran 0.13 s later; the user force-quit the app at 08:57:06.5 (WhatsApp log `app//force-quit`) before step 3 (+2 s) ran, so 1.0.15 never had its full ladder tested.
- Note: enqueue hook + `enqueue-check` work (seen 27 Dec 14:46 `enqueue-check stuck=0 gate=1`), but in the 08:57 episode auto active recovery started before the +4 s enqueue check.
- **1.0.16 source changes:** (a) `setXmppState` parses arg type after `:` (`v24@0:8Q16` -> `Q`) so `setState:` is actually called; (b) `scheduleFastCheck()` 250 ms after every enqueue: if gate=1 logs `fast-ok`; else if active and `gateStuck || pending>0` runs `gateRecover(why=fast, bypass)` with step delays 0.3/0.3/0.5 s instead of 2/2/3 s (total ~1.35 s worst case); logs `fast-check`, `fast-notready`, `fast-skip-notactive`, `fast-check-throttled`; (c) upstream 2.0 ports: `Version.m/.h` ServiceExtension version spoof, `memory/Memory.m` + plist `WAMsgFixMemory.dylib` filtering `runningboardd`, WhatsAppSMB bundle support, `postinst`; **no** WASendFix Conflicts/Replaces. Build with `PATH=$PWD/toolbin:$SDK` (toolbin now has `ld64.lld-18` and `llvm-lipo-18` symlinks to `/opt/homebrew/opt/llvm@18/bin`).
- **1.0.16 build:** rootful deb 28040 B sha256 `52598e880ad85882300789123b2e0910c9f6113e8e5d4f7d4f2c10193219e513`; rootless 27912 B sha256 `6cfb2c584ff2f7ddebc2481617587b504cd948a6ec3ed4a5a2ef798c4d673152`. MemoryRootful.dylib fat arm64+arm64e; arm64e slice sha256 equals upstream `memory/rootful-arm64e.dylib` (`f8df306f...`).
- **Installed 28 Dec 10:18 IST:** backup `/var/root/wamsgfix_pre1016_20261228_101835` (1.0.15 dylib/plist/dpkg). `uk.551.wamsgfix 1.0.16` installed, `com.mhsternice.wasendfix 0.0.4` still installed; `WAMsgFix.dylib` (107152 B), `WAMsgFix.plist`, `WAMsgFixMemory.dylib` (149696 B), `WAMsgFixMemory.plist` in `/usr/lib/TweakInject/`. Stale trigger removed. WhatsApp PID 42739 launched 10:18:24, `menu-installed`, `auto launch stuck=0 gate=0`; runningboardd PID 1424 unchanged; no new WhatsApp crash .ips. Frida read (background APP_STATE 2): `_connectionReady=0`, canSendMessages=0, XMPP state=3 isConnected=true isSocketHealthy=true, queue 0.
- **Pending live fast test:** phone was locked/WhatsApp background at 10:20 so Frida attach hung. Need user to unlock and foreground WhatsApp, then: Frida flip `_connectionReady` 1->0 when state=4/ready=1; user sends one text and stays in app; verify `fast-check` -> `gate-action setstate4` (not failed) -> `setready`/`resend-all` -> `gate-recover-loaders` -> `gate-recover-done`, queue drains, and message gets tick within 1-2 s. Do not claim success without this.
- **Rollback:** `/var/root/wamsgfix_pre1016_20261228_101835/` or local `/Users/Shared/WASendfix/backups/wamsgfix_ours_pre_upstream20_20261227_105127`; restore WAMsgFix.dylib/plist, remove WAMsgFixMemory.*, relaunch once.

## 2026-12-29: 1.0.17 send fast path + 1.0.18 receive stall nudge (live-proven)

- Phone IP **192.168.29.163** (hostname Hidden, iOS 14.3, frida-server :27042). Root SSH key works; `uiopen --bundleid net.whatsapp.WhatsApp` relaunches. Phone log dir `/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/Logs/WhatsApp_2/`; files rotate, always pick current PID. `WASendFix 0.0.4` (`com.mhsternice.wasendfix`) remains installed, untouched; no `Conflicts`/`Replaces` added.
- **Combined root cause (two sides of the same stall):**
  1. **Receive:** large offline-resume previews (totals 35-89) stall after exactly 1 stanza (`recv=1 proc=1`). `WAAdaptivePullModeHandler` does not exist on this account (adaptive AB keys unset), so the client never asks for the next batch. State stays `FetchOffline` (3), `_connectionReady=0`, `canSendMessages=0`; the episode ends only via ~30 s timeout / broken connection. Logs earlier showed `offline-imcomplete/received 1/89`.
  2. **Send:** while state=3 the gate is closed, so sends sit on the grey clock. 1.0.17's fast path flips state to 4, resends and acks; without a batch request that local flip leaves the remaining incoming offline stanzas stranded on the server.
- **1.0.17 send code:** `sendpath` observers (sendMessage/sendMessageGroupMedia/insertAndStartQueueForTask/enqueueSendTaskUploadItem/addTasksForSending/addTasksForUploading) call the original then schedule one-shot `fast-check` at +250 ms; when gate=0 and `gateStuck || pendingSendCount>0`, `gateRecover(why=fast,bypass)` runs the existing ladder with short delays (0.3/0.3/0.5 s). Never disconnects, never exits, never injects into the send queue.
- **1.0.18 receive code (`WAMsgFix-menu110/src/Tweak.m`):**
  - Hook `-[XMPPConnectionMain xmppStream:didReceiveOfflinePreviewMetrics:]` (`v32@0:8@16@24`); original called once, then one-shot main-queue checks at **+3 s and +5 s** compare `WAOfflineResumeProgress` counters.
  - `WAOfflineResumeProgress` is a Swift class with empty ivar type encodings; counts are 8-byte Ints: `receivedStanzaCount` offset 8, `processedStanzaCount` offset 16, `offlinePreviewStanzaCount` offset 24, `offlineCompletionStanzaCount` offset 32. `receivedStanzaCount` is unreliable (can exceed preview: e.g. 126 vs 60); stall test uses `prev>0 && proc<prev && compl==0` and no movement between checks.
  - On stall, send ONE offline batch request (`WAXOfflineOutgoingStanzaFactory batchRequestWithOffline_batchCount:error:` count 200 → `xmppStanza` → `sendStreamElement:` on `conn.xmppQueue`); 30 s cooldown; logs `recv-check1/2`, `recv-nudge-fire`, `recv-nudge sent200`, `recv-nudge-skip ...`.
  - State-independent nudge: `recvNudgeFire` does NOT require state==3, because the 1.0.17 send fast path can locally set state=4 while the server still holds the offline batch. Progress counters are the source of truth.
  - **1.0.18 send+receive edge fix:** when `gateRecoverStep` step 1 sees state==3, `recoverOfflineOnSend()` checks the same progress counters; if incomplete it sends the `<ib>` batch request BEFORE `setState:4` (`send-offline-fetch why=... prev=... recv=... proc=... compl=...`), so a send during the stall cannot strand incoming stanzas.
  - Test selectors: `+[WAMenuTarget testRecvNudge]`, `+[WAMenuTarget testSendWhileOffline]` (Frida `/tmp/call_sel.py`). No DB edits, no message content/JID reads, no polling/repeating timers, no disconnect from tweak, token clamp (AB 8860 >= 2) and 20 s/40 s ack timeout kept. Manual menu stays Force Send Messages / Force Receive Messages / Cancel (no Restart).
- **Build/install (final 1.0.18, 29 Dec 14:36 IST):** `cd WAMsgFix-menu110 && export PATH="$PWD/toolbin:$PATH" SDK="$HOME/theos/sdks/iPhoneOS16.5.sdk" sh build.sh`. Final artifacts:
  - `WAMsgFix_1.0.18_rootful.deb` sha256 `b523bb34ad04a5bf23a0133dd3bc7fc61f5422b5aa6d81e144adec3a8c601b1d`
  - `WAMsgFix_1.0.18_rootless.deb` sha256 `a45d7a29bbb3766f580451ed2ebccce091d038f1d6e80d746a0526d98998a585`
  - `WAMsgFix.dylib` sha256 `dfe707832180fc099f1d5e1fa0652a8c70317e883e266c76cf3d50244fa77640` (on phone `/Library/MobileSubstrate/DynamicLibraries/WAMsgFix.dylib` matches)
  - Backup of 1.0.17 on phone `/var/root/wamsgfix_pre1018_20261229_141901`; earlier 1.0.17 backup `/var/root/wamsgfix_pre1017_20261228_102750`; local `/Users/Shared/WASendfix/backups/wamsgfix_ours_pre_upstream20_20261227_105127`.
- **Live receive proof (final dylib):**
  - PID 11083 (14:37:23.708 `recv-check2 state=3 prev=37 recv=1 proc=1 compl=0` → `recv-nudge sent200` 23.709 → `stream//> send > [ib]` → `offline-complete/count/37 (37/37)` 24.097 → `FetchOffline -> Connected` + `Offline Resume finished` 24.099; **0.390 s** from nudge to complete).
  - PID 11083 (14:39:12.489 check/nudge → `<ib>` 12.490 → `offline-complete/count/35 (35/35)` 12.828 → state Connected; **0.339 s**). This episode followed an automatic server close (`xmpp//broken/108.38s`, `ack-kicked` on a status stanza) and still recovered.
  - Earlier 1.0.18: PID 8718 14:24:44.098 → complete 44.473 (0.374 s); PID 9836 14:33:52.440 → complete 52.745 (0.305 s).
- **Live send+receive edge proof (same final dylib, PID 10619):** 14:35:54.085 `send-offline-test state=3` → `send-offline-fetch prev=39 recv=1 proc=1 compl=0` → `<ib>` + `FetchOffline -> Connected` + `gate-action setstate4` 54.086 → `offline-complete/count/39 (39/39)` 54.368 → `Offline Resume finished` 54.371 (**0.285 s**); 38 remaining offline stanzas arrived even after local state was forced to Connected.
- **Live send proof (1.0.17 + earlier 1.0.18 build):**
  - PID 2766 (1.0.17) 13:08:16.943 `sendpath addTasksForSending` → 17.213 `fast-check gate=0 state=3 ready=0 anySend=1` → `setstate4` 17.214 → 17.337 `send > [text id=3AF70E35B639BE5E2CEF]` → 17.566 `ack/message/text` → 17.593 complete (**0.65 s** enqueue→ack).
  - PID 8718 (1.0.18 before only-comments change) 14:26:19.968 `sendpath addTasksForSending` → 19.976 enqueued → 20.027 send text → 20.238 `fast-ok gate=1 state=4 ready=1` → 20.261 ack → 20.277 complete (**0.303 s** enqueue→ack). The current dylib differs only by the state==3 `recoverOfflineOnSend` path + test selector; normal connected send path is unchanged.
- **Remaining send-gap analysis:** 07:06:08 PID 87593 logged only `addTasksForUploading` + `insertAndStartQueueForTask` for a media message whose file was already missing (`chatstore/abort` 07:06:03, `message_send_event result=11`), fast-check 09.006 found `gate=0 state=3 ready=0 anySend=0 pendingMsgs=0`; no `addTasksForSending` ever followed (WhatsApp upload failed), so there was no pending task to recover. This predates 1.0.18's receive nudge; with 1.0.18 the stalled FetchOffline episode completes ~5.3 s after preview so the connection is Connected before/while later uploads finish. Normal post-upload sends hit `addTasksForSending` and get a fresh fast-check. No extra timer added (keeps one-shot/no-polling policy).
- **Publishing:** repo `WAMsgFix-repo` is still at v1.0.13 (not pushed). Do not publish/release until the user confirms the tick on the installed build; final dylib still needs one real user send observed (only receive + test paths exercised on PID 11083 so far). Ask user to send a WhatsApp message once and check logs for `sendpath`/`fast-ok`/`ack/message`, plus a real incoming message test when a sender is available.

## 2027-01-01: 1.0.19 receive robustness (Bad MAC findings)

- Jan 1 stuck-receive logs showed Signal Bad MAC / -1005 decrypt failures on incoming stanzas from some peers (82 Bad MAC in 1082, 4/6 in 1083/1084). First at 00:40:24 in offline decrypt before any tweak action; WhatsApp retried via retry receipts and recovered. This is a peer Signal session mismatch, not a WAMsgFix regression.
- Offline nudge completed exact counts 34/34, 47/47, 45/45, 26/26, but some completions logged a shortfall (50/51, 47/48, 54/55), and the send fast path could force `setState:4` mid-resume, stranding remaining incoming offline stanzas.
- **1.0.19 changes:** exact offline batch request count `MIN(200, preview-processed)`; a per-episode chain with one one-shot +1.5 s verify after every batch, at most 4 batches and at most 8 no-send waits per resume; shortfall logging/recheck; and the send fast path no longer forces the connection state while an offline resume is incomplete (requests the remaining batch first, with a bounded 1.5 s state fallback).
- **Build hashes:** `WAMsgFix.dylib` sha256 `1120c949e3a1bc6756d600d991f3899da862ccd3708aaa1c8e1351b23750ccac`; `WAMsgFix_1.0.19_rootful.deb` sha256 `c84f56c5d711f5c193e0ac735ef350710ed5e9ac1423f68736933459dbf80233`; `WAMsgFix_1.0.19_rootless.deb` sha256 `64d8d8153fd33052e11de6d83a6e257bd318c9c2903cc57ff21a292b7524c82b`.
- **Install/proof:** installed on phone 10:10 IST; backup `/var/root/wamsgfix_pre1019_20270101_101039`; first launch PID 4754 resumed 26/26 offline complete, nudge count=25. No daemon, self-contained package, works alongside Axolotl + WASendFix 0.0.4.
