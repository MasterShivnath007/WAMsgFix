# WA Stuck Queue Fix Playbook (WhatsApp 25.1.80, WAMsgFix 1.0.9 local)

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
