// WAMsgFix 1.0.19 - ordinary messages stuck on one tick, WhatsApp Messenger 25.1.80
// 1.0.19 (receive stability): the 1.0.18 offline-resume nudge worked but each
// nudge/verify was a single count=200 request, so a backlog needing more than
// one batch could still finish with a shortfall (processed<preview), and the
// send fast path forced state 4 while the resume was incomplete. 1.0.19 adds
// a per-episode batch chain: after every batch request one one-shot verify runs
// at +1.5 s, logs progress, and requests the remaining MIN(200, preview-processed)
// up to 4 batches per preview episode. Completion with processed<preview logs
// recv-shortfall. The send fast path no longer forces state 4 immediately when
// the resume is incomplete: it requests the remaining batch, then a one-shot
// +1.5 s fallback sets state 4 only if the connection is still FetchOffline
// (state 3), otherwise logs send-offline-done. Still no restart/disconnect, no
// DB edits, counts only, one-shot timers only.
// 1.0.18 (receive stall): offline-resume episodes with a large backlog stall
// after exactly 1 stanza (preview 58-89, received 1/58..., timeout ~30 s,
// state stays FetchOffline, nothing is delivered). WAAdaptivePullModeHandler
// does not exist on this account (adaptive AB keys unset, handler nil), so the
// client never requests the next offline batch. 1.0.18 hooks the ObjC preview
// delegate (xmppStream:didReceiveOfflinePreviewMetrics:); if the episode shows
// no progress between +3 s and +5 s checks (processed<preview, no completion)
// it sends one offline batch request (factory count=200) on the connection xmppQueue,
// exactly as fetchMoreStanzasFromServerIfNeeded does in adaptive mode. No
// restart/disconnect, no DB edits, counts only. +[WAMenuTarget testRecvNudge]
// and +[WAMenuTarget testSendWhileOffline] fire the same paths for live
// verification.
// 1.0.15 (local fork): detection fix. gateStuck also counts gate==0 with
// hasPendingSendTask; enqueue checks log every skip, run at +4 s and +15 s, and
// a not-active skip arms a foreground catch-up 2 s after DidBecomeActive.
// Shared runStuckCheck(why,bypassGate) bounds the check; catch-up bypasses the
// auto cooldown. 1.0.14 replaces 1.0.13's trigger-file auto-restart with an
// in-process gate recovery ladder. When the send queue is stuck, up to four
// main-queue steps run: XMPP state 3 -> 4 via setState:, when the send gate
// reads 0 set _connectionReady to 1 and resendAllMessages, then the safe
// loaders/bumpAllSendQueues/per-chat bumps, then a final state/ready/gate/stuck
// log. Auto recovery has a 60 s throttle; menu/test bypass it. It never
// disconnects, reconnects, exits, calls enqueueSendTask: or edits the database.
// 1.0.9-1.0.11 forced disconnect/connect chains crashed with SIGSEGV ~25 s after
// a forced disconnect. Kept: token clamp, ack timeout, 7 bundles, gesture menu,
// safe loaders/bumps.
// No DB edits, no sends, no message content.
//
// WhatsApp attaches a reporting token to texts, photos, videos and voice notes.
// AB property 8860 (rt_sender_reporting_token_version, default 1) sets its version.
// On-device test, 22 Dec 2026: version 1 stays on one tick; 0 (no token), 2 and 3
// are delivered. This raises the version to at least 2.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <float.h>
#include <string.h>
#include <stdlib.h>
#include <errno.h>
// Upstream 2.0 ServiceExtension version reporting (src/Version.m, MIT, 551UK).
void WMFPrepareVersion(void);
BOOL WMFInstallVersion(void);

enum { MinimumVersion=2 };
static __weak id currentService;
static long (*original)(id,SEL,id,long);
static long integerForKey(id self,SEL _cmd,id key,long fallback) {
    long value=original(self,_cmd,key,fallback);
    if (value<MinimumVersion && [key isKindOfClass:NSString.class] && [key isEqualToString:@"8860"]) return MinimumVersion;
    return value;
}

// The optional send monitor runs only in Messenger. Never retain a task,
// read a message body or enqueue another send. All state lives on the main queue.
@protocol WMFService
- (void)connect;
- (void)bumpAllSendQueues;
- (BOOL)isConnected;
- (BOOL)hasPendingSendTask;
- (int)connectionId;
- (void)disconnect;
+ (id)sharedApplication;
- (NSInteger)applicationState;
@end

static BOOL matches(Method method, const char *types) {
    const char *actual = method ? method_getTypeEncoding(method) : NULL;
    return actual && !strcmp(actual, types);
}
// The service keeps its connection in an ivar and has no getter for it.
static id connectionOf(id service) {
    Ivar ivar = class_getInstanceVariable(object_getClass(service), "_xmppConnection");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    return type && type[0] == '@' ? object_getIvar(service, ivar) : nil;
}
static BOOL active(void) {
    Class appClass = objc_getClass("UIApplication");
    if (![appClass respondsToSelector:@selector(sharedApplication)]) return NO;
    id app = [(Class<WMFService>)appClass sharedApplication];
    return [app respondsToSelector:@selector(applicationState)] &&
           [(id<WMFService>)app applicationState] == 0;
}
static void refresh(id service, BOOL wakeQueue) {
    @try {
        // As WhatsApp does on foregrounding: checks a live connection, reopens a closed one.
        id conn = connectionOf(service);
        if (conn && matches(class_getInstanceMethod(object_getClass(conn), @selector(connect)), "v16@0:8"))
            [(id<WMFService>)conn connect];
    } @catch (NSException *exception) {}
    if (!wakeQueue) return;
    @try {
        if (matches(class_getInstanceMethod(object_getClass(service), @selector(bumpAllSendQueues)), "v16@0:8"))
            [(id<WMFService>)service bumpAllSendQueues];
    } @catch (NSException *exception) {}
}

// ---- 1.0.9+ additions (main app only) ----
// Force Send / Force Receive and the manual menu. Everything runs on the main
// queue, is guarded, reads queue counts only (never content or JIDs) and never
// touches the database, kills anything or enqueues a send.

static IMP impFor(id target, const char *name, const char *types) {
    if (!target) return NULL;
    Method m = class_getInstanceMethod(object_getClass(target), sel_registerName(name));
    if (!m || (types && !matches(m, types))) return NULL;
    return method_getImplementation(m);
}
static void callZero(id target, const char *name) {
    IMP f = impFor(target, name, "v16@0:8");
    if (!f) return;
    @try { ((void(*)(id,SEL))f)(target, sel_registerName(name)); } @catch (NSException *e) {}
}
// Logged only: never gates any action. 1 when canSendMessages returns YES.
static int gateOf(id service) {
    IMP f = impFor(service, "canSendMessages", "B16@0:8");
    if (!f) return 0;
    BOOL open = NO;
    @try { open = ((BOOL(*)(id,SEL))f)(service, sel_registerName("canSendMessages")); } @catch (NSException *e) { return 0; }
    return open ? 1 : 0;
}
static BOOL hasStuckQueue(id service);
static void recheckStuckLaterMode(id service, NSString *why, double delay, BOOL bypass);
static void recheckStuckLater(id service, NSString *why, double delay);
// 1.0.15: a stuck queue, or a closed send gate while a send task is pending.
static BOOL gateStuck(id service) {
    if (!service) return NO;
    BOOL queueStuck = NO;
    @try { queueStuck = hasStuckQueue(service); } @catch (NSException *e) {}
    if (queueStuck) return YES;
    if (gateOf(service) != 0) return NO;
    IMP f = impFor(service, "hasPendingSendTask", "B16@0:8");
    if (!f) return NO;
    BOOL pending = NO;
    @try { pending = ((BOOL(*)(id,SEL))f)(service, sel_registerName("hasPendingSendTask")); }
    @catch (NSException *e) { return NO; }
    return pending;
}

// ---- 1.0.14: in-process send-gate recovery (main queue only) ----
// Never disconnects, reconnects, exits or calls enqueueSendTask:. It only
// updates XMPP state/_connectionReady, asks for a resend and runs safe actions.
static int forcing; // main queue only: inside our own loader calls
static void processChatQueues(id service, BOOL allowKick,
                              NSUInteger *bumpedOut, NSUInteger *kickedOut, NSUInteger *queuesOut);
static Ivar findIvar(Class cls, const char *name) {
    for (Class c = cls; c; c = class_getSuperclass(c)) {
        Ivar ivar = class_getInstanceVariable(c, name);
        if (ivar) return ivar;
    }
    return NULL;
}
// XMPP state: ivar _state (Q/q/L/l), fallback selector state.
static long long xmppState(id conn) {
    if (!conn) return -1;
    Ivar ivar = findIvar(object_getClass(conn), "_state");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (ivar && type) {
        @try {
            char *base = (char *)(__bridge void *)conn + ivar_getOffset(ivar);
            if (type[0] == 'Q') return (long long)*(unsigned long long *)base;
            if (type[0] == 'q') return (long long)*(long long *)base;
            if (type[0] == 'L') return (long long)*(unsigned long *)base;
            if (type[0] == 'l') return (long long)*(long *)base;
        } @catch (NSException *e) {}
    }
    SEL sel = sel_registerName("state");
    Method m = class_getInstanceMethod(object_getClass(conn), sel);
    const char *enc = m ? method_getTypeEncoding(m) : NULL;
    IMP f = m ? method_getImplementation(m) : NULL;
    if (f && enc && (enc[0] == 'Q' || enc[0] == 'q' || enc[0] == 'L' || enc[0] == 'l')) {
        @try {
            if (enc[0] == 'Q') return (long long)((unsigned long long(*)(id,SEL))f)(conn, sel);
            return (long long)((long long(*)(id,SEL))f)(conn, sel);
        } @catch (NSException *e) {}
    }
    return -1;
}
// _connectionReady is a single byte (B/c/C) on the service, read by offset.
static int readyByte(id service) {
    if (!service) return -1;
    Ivar ivar = findIvar(object_getClass(service), "_connectionReady");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!ivar || !type || !strchr("BcC", type[0])) return -1;
    @try { return (int)*(unsigned char *)((char *)(__bridge void *)service + ivar_getOffset(ivar)); }
    @catch (NSException *e) { return -1; }
}
static BOOL setReadyByte(id service, int value) {
    if (!service) return NO;
    Ivar ivar = findIvar(object_getClass(service), "_connectionReady");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!ivar || !type || !strchr("BcC", type[0])) return NO;
    @try {
        *(unsigned char *)((char *)(__bridge void *)service + ivar_getOffset(ivar)) = (unsigned char)value;
        return YES;
    } @catch (NSException *e) { return NO; }
}
// BOOL getter: strict B16@0:8 only.
static BOOL boolConn(id obj, const char *name) {
    IMP f = impFor(obj, name, "B16@0:8");
    if (!f) return NO;
    @try { return ((BOOL(*)(id,SEL))f)(obj, sel_registerName(name)); }
    @catch (NSException *e) { return NO; }
}
static BOOL setXmppState(id conn, long long state) {
    SEL sel = sel_registerName("setState:");
    Method m = class_getInstanceMethod(object_getClass(conn), sel);
    const char *enc = m ? method_getTypeEncoding(m) : NULL;
    IMP f = m ? method_getImplementation(m) : NULL;
    if (!f || !enc || enc[0] != 'v') return NO;
    // Encoding is v24@0:8Q16 (returns v, self @0, _cmd :8, arg Q16).
    // The argument type follows the ':' and its frame offset digits.
    const char *arg = strchr(enc, ':');
    if (!arg) return NO;
    arg++;
    while (*arg >= '0' && *arg <= '9') arg++;
    if (!strchr("qQiIlL", *arg)) return NO;
    @try { ((void(*)(id,SEL,long long))f)(conn, sel, state); return YES; }
    @catch (NSException *e) { return NO; }
}
static BOOL databaseLoaded(id service) {
    Ivar ivar = findIvar(object_getClass(service), "_chatStorage");
    const char *type = ivar ? ivar_getTypeEncoding(ivar) : NULL;
    if (!ivar || !type || type[0] != '@') return NO;
    id storage = object_getIvar(service, ivar);
    return boolConn(storage, "isDatabaseLoaded");
}
static BOOL gateRecoverInFlight;
static CFAbsoluteTime lastGateRecover;
static void gateRecoverStep(id service, NSString *why, int step);
static BOOL progressCounts(id conn, long long *prev, long long *recv, long long *proc, long long *compl);
static BOOL sendOfflineBatch(id conn, long long count, NSString *why);
static void recvVerify(id conn, NSString *why);
static void recoverOfflineOnSend(id conn, NSString *why);
static void gateRecover(id service, NSString *why, BOOL bypass) {
    if (!why) why = @"unknown";
    if (!NSThread.isMainThread) {
        __weak id weakService = service;
        NSString *copy = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{ gateRecover(weakService, copy, bypass); });
        return;
    }
    if (!service) { NSLog(@"[WAMsgFixMenu] gate-recover-skip noservice why=%@", why); return; }
    if (gateRecoverInFlight) { NSLog(@"[WAMsgFixMenu] gate-recover-skip inflight why=%@", why); return; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!bypass && lastGateRecover > 0 && now - lastGateRecover < 60.0) {
        NSLog(@"[WAMsgFixMenu] gate-recover-skip cooldown why=%@", why);
        return;
    }
    BOOL stuck = NO;
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    if (!stuck) {
        NSLog(@"[WAMsgFixMenu] gate-recover-skip notstuck why=%@ gate=%d", why, gateOf(service));
        return;
    }
    gateRecoverInFlight = YES;
    lastGateRecover = now;
    gateRecoverStep(service, why, 1);
}
static void gateRecoverStep(id service, NSString *why, int step) {
    if (!why) why = @"unknown";
    if (!NSThread.isMainThread) {
        __weak id weakService = service;
        NSString *copy = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{ gateRecoverStep(weakService, copy, step); });
        return;
    }
    if (!service) { gateRecoverInFlight = NO; return; }
    id conn = connectionOf(service);
    long long state = conn ? xmppState(conn) : -1;
    int ready = readyByte(service);
    int gate = gateOf(service);
    BOOL stuck = NO;
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    NSLog(@"[WAMsgFixMenu] gate-recover why=%@ step=%d state=%lld ready=%d gate=%d stuck=%d",
          why, step, state, ready, gate, stuck ? 1 : 0);
    if (step < 4 && gate == 1 && !stuck) {
        NSLog(@"[WAMsgFixMenu] gate-recover-done why=%@ step=%d", why, step);
        gateRecoverInFlight = NO;
        return;
    }
    if (step <= 2) {
        BOOL prereq = conn && boolConn(conn, "isConnected") &&
                      boolConn(conn, "isSocketHealthy") && databaseLoaded(service);
        if (!prereq) {
            NSLog(@"[WAMsgFixMenu] gate-recover-skip prereq why=%@ step=%d", why, step);
            gateRecoverInFlight = NO;
            return;
        }
    }
    __weak id weakService = service;
    if (step == 1) {
        double delay = 0;
        if (state == 3 && conn) {
            // 1.0.18: if the offline resume still has missing stanzas, request
            // the rest before opening the gate; otherwise incoming messages
            // stay on the server after the local state is forced to Connected.
            @try { recoverOfflineOnSend(conn, why); } @catch (NSException *e) {}
            delay = [why isEqualToString:@"fast"] ? 0.3 : 2.0;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ gateRecoverStep(weakService, why, 2); });
        return;
    }
    if (step == 2) {
        if (!stuck) {
            NSLog(@"[WAMsgFixMenu] gate-recover-done why=%@ step=%d", why, step);
            gateRecoverInFlight = NO;
            return;
        }
        double delay = 0;
        if (gate == 0) {
            if (ready == 0 && setReadyByte(service, 1))
                NSLog(@"[WAMsgFixMenu] gate-action setready why=%@", why);
            else if (ready == 0)
                NSLog(@"[WAMsgFixMenu] gate-action setready-failed why=%@", why);
            callZero(service, "resendAllMessages");
            NSLog(@"[WAMsgFixMenu] gate-action resend-all why=%@", why);
            delay = [why isEqualToString:@"fast"] ? 0.3 : 2.0;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ gateRecoverStep(weakService, why, 3); });
        return;
    }
    if (step == 3) {
        forcing++;
        @try {
            callZero(service, "asyncLoadPendingMessagesWhenConnected");
            callZero(service, "loadPendingMessages");
        } @catch (NSException *e) {} @finally { forcing--; }
        @try { callZero(service, "bumpAllSendQueues"); } @catch (NSException *e) {}
        NSUInteger bumped = 0, kicked = 0, queues = 0;
        @try { processChatQueues(service, YES, &bumped, &kicked, &queues); } @catch (NSException *e) {}
        NSLog(@"[WAMsgFixMenu] gate-recover-loaders q=%lu bumped=%lu kicked=%lu why=%@",
              (unsigned long)queues, (unsigned long)bumped, (unsigned long)kicked, why);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ((int64_t)(([why isEqualToString:@"fast"] ? 0.5 : 3.0) * NSEC_PER_SEC))),
                       dispatch_get_main_queue(), ^{ gateRecoverStep(weakService, why, 4); });
        return;
    }
    // Step 4: final snapshot, then done/failed and clear in-flight.
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    conn = connectionOf(service);
    state = conn ? xmppState(conn) : -1;
    ready = readyByte(service);
    gate = gateOf(service);
    NSLog(@"[WAMsgFixMenu] gate-recover-final why=%@ state=%lld ready=%d gate=%d stuck=%d",
          why, state, ready, gate, stuck ? 1 : 0);
    NSLog(@"[WAMsgFixMenu] gate-recover-%s why=%@", stuck ? "failed" : "done", why);
    gateRecoverInFlight = NO;
}
// (a) 1.0.12: forced and automatic recovery never disconnect, reconnect or
// otherwise manipulate the XMPP connection. They run only the safe sequence
// below (loaders, bumpAllSendQueues, per-chat bump, optional dequeue kick and
// a single 1 s rebump). This replaced the 1.0.9-1.0.11 disconnect/connect chain
// (and its bounded retry loop) that crashed with SIGSEGV in beginForced.
// (d) Every chat queue: bumpSendQueueWithChatJID: for each key (cap 64). When
// allowKick, a queue with no pending task but sorted sending tasks gets one
// dequeueTaskForMessageSend (25.1.80 encoding @16@0:8; v16@0:8 also allowed).
static void processChatQueues(id service, BOOL allowKick,
                              NSUInteger *bumpedOut, NSUInteger *kickedOut, NSUInteger *queuesOut) {
    NSUInteger bumped = 0, kicked = 0, queues = 0;
    @try {
        Class cls = object_getClass(service);
        Ivar chosen = class_getInstanceVariable(cls, "_chatJIDToSendQueue");
        if (chosen && ivar_getTypeEncoding(chosen)[0] != '@') chosen = NULL;
        if (!chosen) {
            // Bounded fallback: find the queue dictionary ivar by name.
            unsigned count = 0, limit = 128;
            Ivar *ivars = class_copyIvarList(cls, &count);
            if (ivars) {
                for (unsigned i = 0; i < count && i < limit && !chosen; i++) {
                    const char *name = ivar_getName(ivars[i]);
                    const char *type = ivar_getTypeEncoding(ivars[i]);
                    if (name && type && type[0] == '@' &&
                        (strcasestr(name, "ChatJIDToSendQueue") || strstr(name, "sendQueue")))
                        chosen = ivars[i];
                }
                free(ivars);
            }
        }
        if (!chosen) return;
        SEL bumpSel = sel_registerName("bumpSendQueueWithChatJID:");
        Method bumpMethod = class_getInstanceMethod(cls, bumpSel);
        if (!bumpMethod || !matches(bumpMethod, "v24@0:8@16")) return;
        IMP bump = method_getImplementation(bumpMethod);
        if (!bump) return;
        id dict = object_getIvar(service, chosen);
        if (!dict || ![dict respondsToSelector:@selector(allKeys)]) return;
        NSArray *keys = [(NSDictionary *)dict allKeys];
        if (!keys || ![keys respondsToSelector:@selector(count)]) return;
        NSUInteger keyCount = keys.count;
        if (keyCount > 64) keyCount = 64;
        queues = keyCount;
        for (NSUInteger i = 0; i < keyCount; i++) {
            id key = [keys objectAtIndex:i];
            if (!key) continue;
            @try { ((void(*)(id,SEL,id))bump)(service, bumpSel, key); bumped++; }
            @catch (NSException *e) {}
            if (!allowKick) continue;
            @try {
                id queue = [(NSDictionary *)dict objectForKey:key];
                if (!queue) continue;
                Class qcls = object_getClass(queue);
                Ivar pendingIvar = class_getInstanceVariable(qcls, "_pendingSendTask");
                Ivar sortedIvar = class_getInstanceVariable(qcls, "_sortedSendingTasks");
                if (!pendingIvar || !sortedIvar) continue;
                const char *pt = ivar_getTypeEncoding(pendingIvar), *st = ivar_getTypeEncoding(sortedIvar);
                if (!pt || pt[0] != '@' || !st || st[0] != '@') continue;
                if (object_getIvar(queue, pendingIvar) != nil) continue;
                id sorted = object_getIvar(queue, sortedIvar);
                if (!sorted || ![sorted respondsToSelector:@selector(count)]) continue;
                if ([(NSArray *)sorted count] == 0) continue;
                SEL deqSel = sel_registerName("dequeueTaskForMessageSend");
                Method deq = class_getInstanceMethod(qcls, deqSel);
                if (!deq) continue;
                const char *de = method_getTypeEncoding(deq);
                if (!de || (strcmp(de, "@16@0:8") && strcmp(de, "v16@0:8"))) continue;
                IMP deqImp = method_getImplementation(deq);
                if (!deqImp) continue;
                // The returned task is intentionally ignored (void ABI cast).
                ((void(*)(id,SEL))deqImp)(queue, deqSel);
                kicked++;
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    if (bumpedOut) *bumpedOut = bumped;
    if (kickedOut) *kickedOut = kicked;
    if (queuesOut) *queuesOut = queues;
}
// One second after a kick, bump every chat queue once more (single shot).
static void bumpChatQueuesLater(id service) {
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner) return;
        NSUInteger bumped = 0, queues = 0;
        @try { processChatQueues(owner, NO, &bumped, NULL, &queues); } @catch (NSException *e) {}
        NSLog(@"[WAMsgFixMenu] force-send-rebump q=%lu bumped=%lu",
              (unsigned long)queues, (unsigned long)bumped);
    });
}
// Existing loaders + bump + per-chat (+ optional dequeue kick), main queue only.
// This is the ONLY recovery action in 1.0.12; it touches no connection.
static void forceFinish(id service, BOOL send) {
    if (!service) { NSLog(@"[WAMsgFixMenu] force-%@ noservice", send ? @"send" : @"receive"); return; }
    forcing++;
    @try {
        callZero(service, "asyncLoadPendingMessagesWhenConnected");
        callZero(service, "loadPendingMessages");
    } @catch (NSException *e) {} @finally { forcing--; }
    @try { callZero(service, "bumpAllSendQueues"); } @catch (NSException *e) {}
    NSUInteger bumped = 0, kicked = 0, queues = 0;
    @try { processChatQueues(service, send, &bumped, &kicked, &queues); } @catch (NSException *e) {}
    if (send) {
        NSLog(@"[WAMsgFixMenu] force-send q=%lu bumped=%lu kicked=%lu gate=%d",
              (unsigned long)queues, (unsigned long)bumped, (unsigned long)kicked, gateOf(service));
        if (kicked > 0) { @try { bumpChatQueuesLater(service); } @catch (NSException *e) {} }
    } else {
        NSLog(@"[WAMsgFixMenu] force-receive q=%lu gate=%d", (unsigned long)queues, gateOf(service));
    }
    // 1.0.14: one-shot re-check 7 s later; if still stuck, run the gate ladder.
    BOOL still = NO;
    @try { still = gateStuck(service); } @catch (NSException *e) {}
    if (still) recheckStuckLater(service, send ? @"force-send" : @"force-receive", 7.0);
}
// Enqueue-triggered recovery: one pending check at a time, >= 10 s between
// checks, 4 s after an ordinary send is queued. If the check finds a stuck
// queue while WhatsApp is foreground it runs the safe send + receive actions
// once (no disconnect, no reconnect, no retry chain). One-shot timers only.
static void forceSendCore(id service);
static void forceReceiveCore(id service);
static BOOL enqueueCheckPending4, enqueueCheckPending15, pendingForegroundCheck;
static CFAbsoluteTime lastEnqueueCheck;
static void runStuckCheck(id service, NSString *why, BOOL bypassGate) {
    if (!why) why = @"unknown";
    if (!NSThread.isMainThread) {
        __weak id weakService = service;
        NSString *copy = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{ runStuckCheck(weakService, copy, bypassGate); });
        return;
    }
    if (!service) { NSLog(@"[WAMsgFixMenu] check-skip noservice why=%@", why); return; }
    int gate = gateOf(service);
    if (!active()) {
        pendingForegroundCheck = YES;
        NSLog(@"[WAMsgFixMenu] check-skip notactive why=%@ gate=%d", why, gate);
        return;
    }
    BOOL stuck = NO;
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    if (!stuck) {
        NSLog(@"[WAMsgFixMenu] check stuck=0 why=%@ gate=%d", why, gate);
        return;
    }
    NSLog(@"[WAMsgFixMenu] check stuck=1 why=%@ gate=%d safe-recover", why, gate);
    @try { forceSendCore(service); } @catch (NSException *e) {}
    @try { forceReceiveCore(service); } @catch (NSException *e) {}
    BOOL still = NO;
    @try { still = gateStuck(service); } @catch (NSException *e) {}
    if (still) {
        NSLog(@"[WAMsgFixMenu] check still-stuck why=%@ gate=%d", why, gateOf(service));
        recheckStuckLaterMode(service, why, 7.0, bypassGate);
    }
}
static void enqueueCheck(id service) {
    if (!service) { NSLog(@"[WAMsgFixMenu] enqueue-check-skip noservice"); return; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double elapsed = lastEnqueueCheck > 0 ? now - lastEnqueueCheck : 9999.0;
    if (lastEnqueueCheck > 0 && elapsed < 10.0) {
        NSLog(@"[WAMsgFixMenu] enqueue-check-skip throttled elapsed=%.2f gate=%d", elapsed, gateOf(service));
        return;
    }
    lastEnqueueCheck = now;
    int gate = gateOf(service);
    if (!active()) {
        pendingForegroundCheck = YES;
        NSLog(@"[WAMsgFixMenu] enqueue-check-skip notactive gate=%d", gate);
        return;
    }
    BOOL stuck = NO;
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    if (!stuck) {
        NSLog(@"[WAMsgFixMenu] enqueue-check stuck=0 gate=%d", gateOf(service));
        return;
    }
    NSLog(@"[WAMsgFixMenu] enqueue-check stuck=1 safe-recover gate=%d", gateOf(service));
    runStuckCheck(service, @"enqueue-check", NO);
}
static NSUInteger pendingSendCount(id service) {
    if (!service) return 0;
    @try {
        Ivar iv = class_getInstanceVariable(object_getClass(service), "_pendingMessagesToSend");
        if (!iv || ivar_getTypeEncoding(iv)[0] != '@') return 0;
        id arr = object_getIvar(service, iv);
        if (arr && [arr respondsToSelector:@selector(count)]) return [(NSArray *)arr count];
    } @catch (NSException *e) {}
    return 0;
}
static BOOL fastCheckPending;
static CFAbsoluteTime lastFastCheck;
static void scheduleFastCheck(id service) {
    if (!service || fastCheckPending) return;
    fastCheckPending = YES;
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        fastCheckPending = NO;
        id owner = weakService;
        if (!owner) return;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (lastFastCheck > 0 && now - lastFastCheck < 1.0) { NSLog(@"[WAMsgFixMenu] fast-check-throttled gate=%d", gateOf(owner)); return; }
        lastFastCheck = now;
        int gate = gateOf(owner);
        long long state = xmppState(connectionOf(owner));
        int ready = readyByte(owner);
        if (gate == 1) { NSLog(@"[WAMsgFixMenu] fast-ok gate=1 state=%lld ready=%d", state, ready); return; }
        if (!active()) { NSLog(@"[WAMsgFixMenu] fast-skip-notactive gate=0 state=%lld ready=%d", state, ready); return; }
        BOOL anySend = NO;
        @try { anySend = gateStuck(owner) || pendingSendCount(owner) > 0; } @catch (NSException *e) {}
        NSLog(@"[WAMsgFixMenu] fast-check gate=0 state=%lld ready=%d anySend=%d pendingMsgs=%lu", state, ready, anySend ? 1 : 0, (unsigned long)pendingSendCount(owner));
        if (anySend) gateRecover(owner, @"fast", YES);
        else NSLog(@"[WAMsgFixMenu] fast-notready gate=0 state=%lld ready=%d", state, ready);
    });
}
// ---- 1.0.18/1.0.19: stalled offline-resume (receive) nudge ----
// After the preview delegate fires, two one-shot main-queue checks (+3 s, +5 s)
// compare offline-resume progress counters (processed, not received: received
// counts every stanza and can exceed the preview). If the processed count did
// not move and processed<preview with no completion stanza, request the
// remaining offline batches (MIN(200, preview-processed)) on the connection
// xmppQueue via the outgoing stanza factory. 1.0.19: each preview is an
// episode; every batch send schedules one one-shot +1.5 s verify, capped at 4
// batches per episode. Never disconnects/restarts, never reads content/JIDs,
// never touches the database.
static BOOL recvClassNameHas(id obj, const char *needle) {
    if (!obj) return NO;
    const char *name = class_getName(object_getClass(obj));
    return name && strstr(name, needle) != NULL;
}
static id mgrOfConn(id conn) {
    IMP f = impFor(conn, "xmppOfflineResumeManager", "@16@0:8");
    if (!f) return nil;
    id mgr = nil;
    @try { mgr = ((id(*)(id,SEL))f)(conn, sel_registerName("xmppOfflineResumeManager")); } @catch (NSException *e) {}
    return recvClassNameHas(mgr, "OfflineResumeManager") ? mgr : nil;
}
static id progressOfMgr(id mgr) {
    IMP f = impFor(mgr, "progress", "@16@0:8");
    if (!f) return nil;
    id prog = nil;
    @try { prog = ((id(*)(id,SEL))f)(mgr, sel_registerName("progress")); } @catch (NSException *e) {}
    return recvClassNameHas(prog, "OfflineResumeProgress") ? prog : nil;
}
static long long ivarInt(id obj, const char *name, BOOL *ok) {
    *ok = NO;
    if (!obj) return 0;
    Ivar iv = findIvar(object_getClass(obj), name);
    const char *type = iv ? ivar_getTypeEncoding(iv) : NULL;
    if (!iv) return 0;
    char *base = (char *)(__bridge void *)obj + ivar_getOffset(iv);
    @try {
        // WAOfflineResumeProgress is a Swift class: its ivar type encodings are
        // empty strings but each count is an 8-byte Int (offset 8/16/24/32).
        if (!type || type[0] == '\0' || type[0] == 'q' || type[0] == 'Q') {
            *ok = YES; return (long long)*(long long *)base;
        }
        if (type[0] == 'l' || type[0] == 'L') { *ok = YES; return (long long)*(long *)base; }
        if (type[0] == 'i' || type[0] == 'I') { *ok = YES; return (long long)*(int *)base; }
    } @catch (NSException *e) {}
    return 0;
}
static BOOL progressCounts(id conn, long long *prev, long long *recv, long long *proc, long long *compl) {
    id mgr = mgrOfConn(conn);
    if (!mgr) { NSLog(@"[WAMsgFixMenu] recv-pc nomgr"); return NO; }
    id prog = progressOfMgr(mgr);
    if (!prog) { NSLog(@"[WAMsgFixMenu] recv-pc noprog mgr=%s", class_getName(object_getClass(mgr))); return NO; }
    BOOL ok1 = NO, ok2 = NO, ok3 = NO, ok4 = NO;
    long long a = ivarInt(prog, "offlinePreviewStanzaCount", &ok1);
    long long b = ivarInt(prog, "receivedStanzaCount", &ok2);
    long long c = ivarInt(prog, "processedStanzaCount", &ok3);
    long long d = ivarInt(prog, "offlineCompletionStanzaCount", &ok4);
    if (!(ok1 && ok2 && ok3 && ok4)) {
        NSLog(@"[WAMsgFixMenu] recv-pc ivar-miss ok=%d%d%d%d prog=%s", ok1, ok2, ok3, ok4, class_getName(object_getClass(prog)));
        return NO;
    }
    if (prev) *prev = a;
    if (recv) *recv = b;
    if (proc) *proc = c;
    if (compl) *compl = d;
    return YES;
}
// 1.0.19: per-episode batch chain. recvEpisode increments on every preview
// (new offline-resume episode). Max 4 batch requests per episode; a verify
// scheduled by a previous episode sees the mismatch and returns.
static unsigned long recvEpisode;
static int recvNudgesThisEpisode;
static int recvNudgePending;
static long long recvLastProc;
static int recvVerifyWaits;
static int recvShortfallChecked;
static void scheduleRecvVerify(id conn, NSString *why) {
    if (recvNudgePending) return;
    recvNudgePending = YES;
    unsigned long ep = recvEpisode;
    __weak id weakConn = conn;
    NSString *copy = why ? [why copy] : @"unknown";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id owner = weakConn;
        if (!owner) {
            if (ep == recvEpisode) recvNudgePending = 0;
            return;
        }
        if (ep != recvEpisode) return;
        recvNudgePending = 0;
        recvVerify(owner, copy);
    });
}
static void scheduleShortfallRecheck(id conn, NSString *why) {
    if (!conn) return;
    if (recvShortfallChecked) return;
    recvShortfallChecked = 1;
    unsigned long ep = recvEpisode;
    __weak id weakConn = conn;
    NSString *copy = why ? [why copy] : @"unknown";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id owner = weakConn;
        if (!owner) return;
        if (ep != recvEpisode) return;
        long long prev = 0, recv = 0, proc = 0, compl = 0;
        BOOL have = progressCounts(owner, &prev, &recv, &proc, &compl);
        NSLog(@"[WAMsgFixMenu] recv-shortfall-check proc=%lld prev=%lld compl=%lld", proc, prev, compl);
        if (!have) return;
        if (compl == 0 && proc < prev && recvNudgesThisEpisode < 4) {
            long long remaining = prev - proc;
            if (remaining > 0) sendOfflineBatch(owner, remaining, copy);
        }
    });
}
static BOOL sendOfflineBatch(id conn, long long count, NSString *why) {
    if (!conn) return NO;
    if (!why) why = @"unknown";
    if (count < 1) count = 1;
    if (count > 200) count = 200;
    if (recvNudgesThisEpisode >= 4) {
        long long prev = 0, recv = 0, proc = 0, compl = 0;
        progressCounts(conn, &prev, &recv, &proc, &compl);
        NSLog(@"[WAMsgFixMenu] recv-nudge-stop attempts=%d proc=%lld prev=%lld compl=%lld",
              recvNudgesThisEpisode, proc, prev, compl);
        return NO;
    }
    Class factory = objc_getClass("WAXOfflineOutgoingStanzaFactory");
    IMP make = impFor((id)factory, "batchRequestWithOffline_batchCount:error:", "@32@0:8q16o^@24");
    if (!make) { NSLog(@"[WAMsgFixMenu] recv-nudge-skip nofactory why=%@", why); return NO; }
    id err = nil;
    id req = nil;
    @try { req = ((id(*)(id,SEL,long long,id*))make)((id)factory, sel_registerName("batchRequestWithOffline_batchCount:error:"), count, &err); } @catch (NSException *e) {}
    if (!req) { NSLog(@"[WAMsgFixMenu] recv-nudge-skip noreq why=%@ err=%@", why, err); return NO; }
    IMP stanzaImp = impFor(req, "xmppStanza", "@16@0:8");
    IMP sendImp = impFor(conn, "sendStreamElement:", "B24@0:8@16");
    if (!stanzaImp || !sendImp) {
        NSLog(@"[WAMsgFixMenu] recv-nudge-skip noimp why=%@ stanza=%d send=%d", why, stanzaImp != NULL, sendImp != NULL);
        return NO;
    }
    id stanza = nil;
    @try { stanza = ((id(*)(id,SEL))stanzaImp)(req, sel_registerName("xmppStanza")); } @catch (NSException *e) {}
    if (!stanza) { NSLog(@"[WAMsgFixMenu] recv-nudge-skip nostanza why=%@", why); return NO; }
    long long sprev = 0, srecv = 0, sproc = 0, scompl = 0;
    if (progressCounts(conn, &sprev, &srecv, &sproc, &scompl)) recvLastProc = sproc;
    recvNudgesThisEpisode++;
    IMP queueImp = impFor(conn, "xmppQueue", "@16@0:8");
    id queueId = nil;
    @try { if (queueImp) queueId = ((id(*)(id,SEL))queueImp)(conn, sel_registerName("xmppQueue")); } @catch (NSException *e) {}
    id strongConn = conn, strongStanza = stanza;
    SEL sendSel = sel_registerName("sendStreamElement:");
    dispatch_block_t sendBlock = ^{
        @try { ((BOOL(*)(id,SEL,id))sendImp)(strongConn, sendSel, strongStanza); } @catch (NSException *e) {}
    };
    // Values come from IMPs already captured above; the block reuses sendImp.
    if (queueId) {
        void *queuePtr = (__bridge void *)queueId;
        dispatch_queue_t queue = (__bridge dispatch_queue_t)queuePtr;
        dispatch_async(queue, sendBlock);
        NSLog(@"[WAMsgFixMenu] recv-nudge sent count=%lld why=%@ queue=1", count, why);
    } else {
        dispatch_async(dispatch_get_main_queue(), sendBlock);
        NSLog(@"[WAMsgFixMenu] recv-nudge sent count=%lld why=%@ queue=0", count, why);
    }
    scheduleRecvVerify(conn, why);
    return YES;
}
// 1.0.19: when a queued send trips the gate while an offline resume is still
// incomplete, do NOT force state 4 while the server still holds stanzas.
// Request the remaining batch and schedule one one-shot +1.5 s fallback that
// opens the gate only if the connection is still FetchOffline (state 3).
// 1.0.19 fix: sendOfflineGen invalidates older fallbacks and bounds the state-4
// retry to 2 one-shot attempts.
static unsigned long sendOfflineGen;
static void scheduleSendOfflineGate(id conn, NSString *why, unsigned long gen, int attempt) {
    __weak id weakConn = conn;
    NSString *copy = why ? [why copy] : @"unknown";
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id owner = weakConn;
        if (!owner) return;
        if (gen != sendOfflineGen) return;
        long long state = xmppState(owner);
        if (state != 3) {
            NSLog(@"[WAMsgFixMenu] send-offline-done why=%@ state=%lld", copy, state);
            return;
        }
        BOOL ok = setXmppState(owner, 4);
        if (ok) ok = xmppState(owner) != 3;
        if (ok) {
            NSLog(@"[WAMsgFixMenu] gate-action setstate4 why=%@", copy);
            return;
        }
        NSLog(@"[WAMsgFixMenu] gate-action setstate4-failed why=%@", copy);
        if (attempt < 2) scheduleSendOfflineGate(owner, copy, gen, attempt + 1);
        else NSLog(@"[WAMsgFixMenu] send-offline-done why=%@ state=%lld", copy, xmppState(owner));
    });
}
static void recoverOfflineOnSend(id conn, NSString *why) {
    if (!conn) return;
    if (!why) why = @"unknown";
    unsigned long gen = ++sendOfflineGen;
    long long prev = 0, recv = 0, proc = 0, compl = 0;
    BOOL have = progressCounts(conn, &prev, &recv, &proc, &compl);
    if (have && prev > 0 && proc < prev && compl == 0) {
        long long remaining = prev - proc;
        NSLog(@"[WAMsgFixMenu] send-offline-fetch why=%@ prev=%lld recv=%lld proc=%lld compl=%lld remaining=%lld",
              why, prev, recv, proc, compl, remaining);
        if (!recvNudgePending && recvNudgesThisEpisode < 4) {
            sendOfflineBatch(conn, remaining, why);
        } else if (recvNudgesThisEpisode >= 4) {
            NSLog(@"[WAMsgFixMenu] recv-nudge-stop attempts=%d proc=%lld prev=%lld compl=%lld",
                  recvNudgesThisEpisode, proc, prev, compl);
        }
        scheduleSendOfflineGate(conn, why, gen, 1);
        return;
    }
    if (setXmppState(conn, 4)) NSLog(@"[WAMsgFixMenu] gate-action setstate4 why=%@", why);
    else NSLog(@"[WAMsgFixMenu] gate-action setstate4-failed why=%@", why);
}
static void recvNudgeFire(id conn, NSString *why) {
    if (!conn) return;
    if (!why) why = @"unknown";
    long long prev = 0, recv = 0, proc = 0, compl = 0;
    BOOL have = progressCounts(conn, &prev, &recv, &proc, &compl);
    long long state = xmppState(conn);
    NSLog(@"[WAMsgFixMenu] recv-nudge-fire why=%@ state=%lld have=%d prev=%lld recv=%lld proc=%lld compl=%lld",
          why, state, have ? 1 : 0, prev, recv, proc, compl);
    if (!have) { NSLog(@"[WAMsgFixMenu] recv-nudge-skip noprogress why=%@", why); return; }
    long long remaining = prev - proc;
    if (compl != 0) {
        if (proc < prev) {
            NSLog(@"[WAMsgFixMenu] recv-shortfall prev=%lld proc=%lld compl=%lld remaining=%lld",
                  prev, proc, compl, remaining);
            scheduleShortfallRecheck(conn, why);
        } else
            NSLog(@"[WAMsgFixMenu] recv-nudge-skip complete why=%@ proc=%lld prev=%lld compl=%lld",
                  why, proc, prev, compl);
        return;
    }
    if (prev <= 0 || remaining <= 0) {
        NSLog(@"[WAMsgFixMenu] recv-nudge-skip complete why=%@ proc=%lld prev=%lld compl=%lld",
              why, proc, prev, compl);
        return;
    }
    if (recvNudgesThisEpisode >= 4) {
        NSLog(@"[WAMsgFixMenu] recv-nudge-stop attempts=%d proc=%lld prev=%lld compl=%lld",
              recvNudgesThisEpisode, proc, prev, compl);
        return;
    }
    if (recvNudgePending) {
        NSLog(@"[WAMsgFixMenu] recv-nudge-skip pending why=%@", why);
        return;
    }
    // Do not require state==3 here: the send fast path may already have set
    // state 4 locally while the server still holds the rest of the offline
    // batch. Progress counters are the truth for receive.
    sendOfflineBatch(conn, remaining, why);
}
static void recvVerify(id conn, NSString *why) {
    if (!conn) return;
    if (!why) why = @"unknown";
    long long prev = 0, recv = 0, proc = 0, compl = 0;
    BOOL have = progressCounts(conn, &prev, &recv, &proc, &compl);
    long long remaining = have ? prev - proc : 0;
    NSLog(@"[WAMsgFixMenu] recv-verify why=%@ proc=%lld prev=%lld recv=%lld compl=%lld n=%d",
          why, proc, prev, recv, compl, recvNudgesThisEpisode);
    if (!have) return;
    if (compl != 0) {
        NSLog(@"[WAMsgFixMenu] recv-complete proc=%lld prev=%lld", proc, prev);
        if (proc < prev) {
            NSLog(@"[WAMsgFixMenu] recv-shortfall prev=%lld proc=%lld compl=%lld remaining=%lld",
                  prev, proc, compl, remaining);
            scheduleShortfallRecheck(conn, why);
        }
        return;
    }
    if (proc < prev && remaining > 0) {
        if (proc > recvLastProc) {
            // Processing is still advancing: wait instead of piling on batches.
            if (recvVerifyWaits < 8) {
                recvVerifyWaits++;
                NSLog(@"[WAMsgFixMenu] recv-verify-wait n=%d", recvVerifyWaits);
                scheduleRecvVerify(conn, why);
            }
            return;
        }
        if (recvNudgesThisEpisode >= 4) {
            NSLog(@"[WAMsgFixMenu] recv-nudge-stop attempts=%d proc=%lld prev=%lld compl=%lld",
                  recvNudgesThisEpisode, proc, prev, compl);
            return;
        }
        NSLog(@"[WAMsgFixMenu] recv-next why=%@ remaining=%lld attempt=%d",
              why, remaining, recvNudgesThisEpisode + 1);
        sendOfflineBatch(conn, remaining, why);
    }
}
static void armRecvNudge(id conn) {
    if (!conn) return;
    if (!NSThread.isMainThread) {
        __weak id weakConn = conn;
        dispatch_async(dispatch_get_main_queue(), ^{ armRecvNudge(weakConn); });
        return;
    }
    unsigned long ep = ++recvEpisode;
    recvNudgesThisEpisode = 0;
    recvNudgePending = 0;
    recvLastProc = 0;
    recvVerifyWaits = 0;
    recvShortfallChecked = 0;
    __weak id weakConn = conn;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        id owner = weakConn;
        if (!owner) return;
        if (ep != recvEpisode) return;
        long long prev = 0, recv = 0, proc = 0, compl = 0;
        BOOL have = progressCounts(owner, &prev, &recv, &proc, &compl);
        long long state = xmppState(owner);
        NSLog(@"[WAMsgFixMenu] recv-check1 state=%lld have=%d prev=%lld recv=%lld proc=%lld compl=%lld",
              state, have ? 1 : 0, prev, recv, proc, compl);
        __weak id weakOwner = owner;
        long long snapProc = proc;
        BOOL snapHave = have;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            id o2 = weakOwner;
            if (!o2) return;
            if (ep != recvEpisode) return;
            long long p2 = 0, r2 = 0, pr2 = 0, c2 = 0;
            BOOL have2 = progressCounts(o2, &p2, &r2, &pr2, &c2);
            long long st2 = xmppState(o2);
            NSLog(@"[WAMsgFixMenu] recv-check2 state=%lld have=%d prev=%lld recv=%lld proc=%lld compl=%lld",
                  st2, have2 ? 1 : 0, p2, r2, pr2, c2);
            if (have2 && p2 > 0 && pr2 < p2 && c2 == 0 && snapHave && pr2 == snapProc)
                recvNudgeFire(o2, @"stall");
        });
    });
}
static void (*previewOrig)(id,SEL,id,id);
static void onPreviewMetrics(id obj, SEL cmd, id stream, id metrics) {
    previewOrig(obj, cmd, stream, metrics);
    @try { armRecvNudge(obj); } @catch (NSException *e) {}
}
static BOOL recvHookInstalled;
static void installRecvNudge(void) {
    if (recvHookInstalled) return;
    Class cls = objc_getClass("XMPPConnectionMain");
    if (!cls) cls = objc_getClass("XMPPConnection");
    if (!cls) return;
    SEL sel = sel_registerName("xmppStream:didReceiveOfflinePreviewMetrics:");
    Method m = class_getInstanceMethod(cls, sel);
    if (!m || !matches(m, "v32@0:8@16@24")) {
        NSLog(@"[WAMsgFixMenu] recvhook-skip %s", class_getName(cls));
        return;
    }
    IMP current = method_getImplementation(m);
    if (!current || current == (IMP)onPreviewMetrics) return;
    previewOrig = (__typeof__(previewOrig))current;
    class_replaceMethod(cls, sel, (IMP)onPreviewMetrics, "v32@0:8@16@24");
    recvHookInstalled = YES;
    NSLog(@"[WAMsgFixMenu] recvhook-installed %s", class_getName(cls));
}
static void scheduleEnqueueCheck(id service) {
    if (!service) { NSLog(@"[WAMsgFixMenu] enqueue-check-skip noschedule noservice"); return; }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double elapsed = lastEnqueueCheck > 0 ? now - lastEnqueueCheck : 9999.0;
    if (lastEnqueueCheck > 0 && elapsed < 10.0) {
        NSLog(@"[WAMsgFixMenu] enqueue-check-skip schedule-throttled elapsed=%.2f gate=%d", elapsed, gateOf(service));
        return;
    }
    __weak id weakService = service;
    if (!enqueueCheckPending4) {
        enqueueCheckPending4 = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            enqueueCheckPending4 = NO;
            enqueueCheck(weakService);
        });
    }
    if (!enqueueCheckPending15) {
        enqueueCheckPending15 = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            enqueueCheckPending15 = NO;
            enqueueCheck(weakService);
        });
    }
}
static void forceSendCore(id service) {
    if (!NSThread.isMainThread) {
        __weak id weakService = service;
        dispatch_async(dispatch_get_main_queue(), ^{ forceSendCore(weakService); });
        return;
    }
    @try { forceFinish(service, YES); } @catch (NSException *e) {}
}
static void forceReceiveCore(id service) {
    if (!NSThread.isMainThread) {
        __weak id weakService = service;
        dispatch_async(dispatch_get_main_queue(), ^{ forceReceiveCore(weakService); });
        return;
    }
    @try { forceFinish(service, NO); } @catch (NSException *e) {}
}

// Automatic recovery: one-shot on foreground return and once 3 s after install.
// Foreground only, >= 60 s throttle, no polling, no repeating timers.
// Detection first (queues only, capped): a queue with no pending task but
// sorted sending tasks is stuck. If stuck, run the safe send + receive actions
// once and log still-stuck if it remains; no disconnect/connect, no retries.
static BOOL hasStuckQueue(id service) {
    if (!service) return NO;
    @try {
        Class cls = object_getClass(service);
        Ivar chosen = class_getInstanceVariable(cls, "_chatJIDToSendQueue");
        if (!chosen || ivar_getTypeEncoding(chosen)[0] != '@') return NO;
        id dict = object_getIvar(service, chosen);
        if (!dict || ![dict respondsToSelector:@selector(allKeys)]) return NO;
        NSArray *keys = [(NSDictionary *)dict allKeys];
        NSUInteger n = keys ? keys.count : 0;
        if (n > 64) n = 64;
        for (NSUInteger i = 0; i < n; i++) {
            @try {
                id queue = [(NSDictionary *)dict objectForKey:[keys objectAtIndex:i]];
                if (!queue) continue;
                Class qcls = object_getClass(queue);
                Ivar pendingIvar = class_getInstanceVariable(qcls, "_pendingSendTask");
                Ivar sortedIvar = class_getInstanceVariable(qcls, "_sortedSendingTasks");
                if (!pendingIvar || !sortedIvar) continue;
                const char *pt = ivar_getTypeEncoding(pendingIvar), *st = ivar_getTypeEncoding(sortedIvar);
                if (!pt || pt[0] != '@' || !st || st[0] != '@') continue;
                if (object_getIvar(queue, pendingIvar) != nil) continue;
                id sorted = object_getIvar(queue, sortedIvar);
                if (!sorted || ![sorted respondsToSelector:@selector(count)]) continue;
                if ([(NSArray *)sorted count] > 0) return YES;
            } @catch (NSException *e) {}
        }
    } @catch (NSException *e) {}
    return NO;
}
// One-shot main-queue re-check after safe recovery. No polling: if still
// stuck (gateStuck), start the in-process gate recovery ladder.
static void recheckStuckLaterMode(id service, NSString *why, double delay, BOOL bypass) {
    if (!service) return;
    __weak id weakService = service;
    NSString *reason = [why copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner || !active()) return;
        BOOL still = NO;
        @try { still = gateStuck(owner); } @catch (NSException *e) {}
        int gate = gateOf(owner);
        if (!still) { NSLog(@"[WAMsgFixMenu] recheck clear why=%@ gate=%d", reason, gate); return; }
        id conn = connectionOf(owner);
        long long state = conn ? xmppState(conn) : -1;
        NSLog(@"[WAMsgFixMenu] still-stuck-gate gate=%d state=%lld gate-recovering why=%@",
              gate, state, reason);
        gateRecover(owner, reason, bypass);
    });
}
static void recheckStuckLater(id service, NSString *why, double delay) {
    recheckStuckLaterMode(service, why, delay, NO);
}
static CFAbsoluteTime lastAutoRecover;
static void autoRecover(NSString *why) {
    if (!NSThread.isMainThread) {
        NSString *copy = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{ autoRecover(copy); });
        return;
    }
    id service = currentService;
    int gate = service ? gateOf(service) : -1;
    if (!active()) {
        NSLog(@"[WAMsgFixMenu] auto %@ skip notactive gate=%d", why, gate);
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastAutoRecover > 0 && now - lastAutoRecover < 60.0) {
        NSLog(@"[WAMsgFixMenu] auto %@ skip throttled elapsed=%.1f gate=%d", why, now - lastAutoRecover, gate);
        return;
    }
    if (!service) { NSLog(@"[WAMsgFixMenu] auto %@ skip noservice gate=-1", why); return; }
    lastAutoRecover = now;
    BOOL stuck = NO;
    @try { stuck = gateStuck(service); } @catch (NSException *e) {}
    if (stuck) {
        NSLog(@"[WAMsgFixMenu] auto %@ stuck=1 safe-recover gate=%d", why, gateOf(service));
        @try { forceSendCore(service); } @catch (NSException *e) {}
        @try { forceReceiveCore(service); } @catch (NSException *e) {}
        BOOL still = NO;
        @try { still = gateStuck(service); } @catch (NSException *e) {}
        if (still) {
            NSLog(@"[WAMsgFixMenu] auto %@ still-stuck gate=%d", why, gateOf(service));
            recheckStuckLater(service, why, 7.0);
        }
        return;
    }
    NSLog(@"[WAMsgFixMenu] auto %@ stuck=0 gate=%d", why, gateOf(service));
}
static void installAutoRecover(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                if (pendingForegroundCheck) {
                    pendingForegroundCheck = NO;
                    id service = currentService;
                    NSLog(@"[WAMsgFixMenu] catchup-start gate=%d", service ? gateOf(service) : -1);
                    runStuckCheck(service, @"catchup", YES);
                } else {
                    autoRecover(@"active");
                }
            });
        }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ autoRecover(@"launch"); });
}

// Two-finger double-tap (three-finger single-tap fallback) on the key window.
// No shake, no sendEvent swizzle, cancelsTouchesInView = NO.
@interface WAMenuTarget : NSObject
+ (instancetype)shared;
- (void)handleGesture:(id)gesture;
- (void)forceSendMessages;
- (void)forceReceiveMessages;
+ (void)testGateRecover;
+ (void)testRecvNudge;
+ (void)testSendWhileOffline;
- (BOOL)gestureRecognizer:(id)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(id)other;
@end
@implementation WAMenuTarget
+ (instancetype)shared {
    static WAMenuTarget *target;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ target = [WAMenuTarget new]; });
    return target;
}
- (BOOL)gestureRecognizer:(id)gesture shouldRecognizeSimultaneouslyWithGestureRecognizer:(id)other {
    return YES;
}
- (void)handleGesture:(id)gesture {
    if (NSThread.isMainThread) [self presentMenu];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self presentMenu]; });
}
- (void)forceSendMessages {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self forceSendMessages]; });
        return;
    }
    id service = currentService;
    if (!service) { NSLog(@"[WAMsgFixMenu] force-send noservice"); return; }
    @try { forceSendCore(service); } @catch (NSException *e) {}
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner) return;
        BOOL stuck = NO;
        @try { stuck = gateStuck(owner); } @catch (NSException *e) {}
        if (stuck) gateRecover(owner, @"menu-send", YES);
    });
}
- (void)forceReceiveMessages {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self forceReceiveMessages]; });
        return;
    }
    id service = currentService;
    if (!service) { NSLog(@"[WAMsgFixMenu] force-receive noservice"); return; }
    @try { forceReceiveCore(service); } @catch (NSException *e) {}
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner) return;
        BOOL stuck = NO;
        @try { stuck = gateStuck(owner); } @catch (NSException *e) {}
        if (stuck) gateRecover(owner, @"menu-receive", YES);
    });
}
// Frida test hook: bypasses the auto cooldown; on an empty queue it logs
// gate-recover-skip notstuck and changes nothing. Never exits or disconnects.
+ (void)testGateRecover {
    gateRecover(currentService, @"test", YES);
}
// Frida test hook: fires the same stall nudge as the automatic checks when the
// connection is FetchOffline with an incomplete preview. Never exits/disconnects.
+ (void)testRecvNudge {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self testRecvNudge]; });
        return;
    }
    id conn = currentService ? connectionOf(currentService) : nil;
    if (!conn) { NSLog(@"[WAMsgFixMenu] recv-nudge-test noconn"); return; }
    recvNudgeFire(conn, @"test");
}
// Frida test hook: same batch request + state-4 gate path as a queued send
// hitting the send gate during an incomplete FetchOffline episode.
+ (void)testSendWhileOffline {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self testSendWhileOffline]; });
        return;
    }
    id conn = currentService ? connectionOf(currentService) : nil;
    if (!conn) { NSLog(@"[WAMsgFixMenu] send-offline-test noconn"); return; }
    long long st = xmppState(conn);
    NSLog(@"[WAMsgFixMenu] send-offline-test state=%lld", st);
    if (st != 3) return;
    recoverOfflineOnSend(conn, @"testsend");
}
- (void)presentMenu {
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        if (!app) return;
        id window = ((id(*)(id,SEL))objc_msgSend)(app, sel_registerName("keyWindow"));
        if (!window) window = app.windows.firstObject;
        if (!window) { NSLog(@"[WAMsgFixMenu] menu-no-window"); return; }
        UIViewController *controller = ((UIWindow *)window).rootViewController;
        while (controller.presentedViewController) controller = controller.presentedViewController;
        if (!controller) { NSLog(@"[WAMsgFixMenu] menu-no-presenter"); return; }
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"WAMsgFix"
            message:nil preferredStyle:UIAlertControllerStyleAlert];
        if (!alert) return;
        __weak WAMenuTarget *weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:@"Force Send Messages" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { [weakSelf forceSendMessages]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Force Receive Messages" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { [weakSelf forceReceiveMessages]; }]];
        [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [controller presentViewController:alert animated:YES completion:nil];
    } @catch (NSException *e) {}
}
@end

static void attachMenu(unsigned attempt) {
    BOOL installed = NO;
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        id window = app ? ((id(*)(id,SEL))objc_msgSend)(app, sel_registerName("keyWindow")) : nil;
        if (!window && app) window = app.windows.firstObject;
        if (window) {
            static char gestureKey;
            if (objc_getAssociatedObject(window, &gestureKey)) {
                installed = YES;
            } else {
                WAMenuTarget *target = [WAMenuTarget shared];
                unsigned long touches[] = {2, 3}, taps[] = {2, 1};
                id last = nil;
                BOOL ok = YES;
                for (int i = 0; i < 2 && ok; i++) {
                    UITapGestureRecognizer *g = [[UITapGestureRecognizer alloc] initWithTarget:target
                        action:@selector(handleGesture:)];
                    if (!g) { ok = NO; break; }
                    g.numberOfTouchesRequired = touches[i];
                    g.numberOfTapsRequired = taps[i];
                    g.cancelsTouchesInView = NO;
                    g.delegate = (id<UIGestureRecognizerDelegate>)target;
                    [(UIWindow *)window addGestureRecognizer:g];
                    last = g;
                }
                if (ok) {
                    objc_setAssociatedObject(window, &gestureKey, last, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    NSLog(@"[WAMsgFixMenu] menu-installed");
                    installed = YES;
                }
            }
        }
    } @catch (NSException *e) {}
    if (!installed && attempt < 40) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{ attachMenu(attempt + 1); });
    }
}
static void installMenu(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidFinishLaunchingNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) { attachMenu(0); }];
    attachMenu(0);
}

// Seconds before each nudge: 5, 20, 60 and 180 s after a send is first queued.
static const NSTimeInterval nudgeGaps[] = {5, 15, 40, 120};
enum { NudgeCount = sizeof(nudgeGaps) / sizeof(nudgeGaps[0]) };

@interface WMFPending : NSObject {
    @public
    NSTimeInterval due;
    unsigned nudges;
    NSTimeInterval recheck;
}
@end
@implementation WMFPending
@end

@interface WMFSendMonitor : NSObject {
    __weak id _service;
    NSMapTable<id, WMFPending *> *_pending;
    NSTimer *_timer;
    NSTimeInterval _nextResume, _nextQueueCheck;
    BOOL _resume;
}
- (instancetype)initWithService:(id)service;
- (void)evaluate;
- (void)update:(id)task queued:(BOOL)queued;
@end
// Only a real background transition qualifies. Temporary interruptions
// (Control Centre, permission sheets) still resume normal timer processing.
static BOOL backgrounded;
static NSTimeInterval recentReturn = -DBL_MAX;
static NSHashTable<WMFSendMonitor *> *monitors;
@implementation WMFSendMonitor
+ (void)observeLifecycle {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        monitors = [NSHashTable weakObjectsHashTable];
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(background:)
                       name:@"UIApplicationDidEnterBackgroundNotification" object:nil];
        [center addObserver:self selector:@selector(wake:)
                       name:@"UIApplicationDidBecomeActiveNotification" object:nil];
    });
}
+ (void)background:(NSNotification *)note {
    backgrounded = YES;
    for (WMFSendMonitor *m in monitors.allObjects) {
        [m->_timer invalidate];
        m->_timer = nil;
    }
}
+ (void)wake:(NSNotification *)note {
    BOOL returned = backgrounded;
    backgrounded = NO;
    if (returned) recentReturn = NSProcessInfo.processInfo.systemUptime;
    for (WMFSendMonitor *m in monitors.allObjects) {
        m->_resume = returned;
        [m evaluate];
    }
}
- (instancetype)initWithService:(id)service {
    if ((self = [super init])) {
        _service = service;
        _pending = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory |
                    NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
        [monitors addObject:self];
        // A first send may be the first time we see the service after returning.
        _resume = NSProcessInfo.processInfo.systemUptime - recentReturn <= 5;
    }
    return self;
}
- (void)evaluate {
    [_timer invalidate];
    _timer = nil;
    id service = _service;
    if (!service || backgrounded || !active()) return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime, next = DBL_MAX;
    BOOL resume = _resume && now >= _nextResume;
    _resume = NO;
    if (resume) _nextResume = now + 10;
    BOOL nudge = NO;
    for (id item in _pending) {
        WMFPending *state = [_pending objectForKey:item];
        if (!state) continue;
        if (resume) {
            nudge = YES;
            state->recheck = now + 2;
        }
        if (state->recheck > 0) {
            if (state->recheck <= now) {
                state->recheck = 0;
                nudge = YES;
            } else {
                next = MIN(next, state->recheck);
            }
        }
        if (state->nudges >= NudgeCount) continue;
        if (state->due <= now) {
            if (now < _nextQueueCheck && !nudge) {
                next = MIN(next, _nextQueueCheck);
                continue;
            }
            nudge = YES;
            if (++state->nudges >= NudgeCount) continue;
            state->due = now + nudgeGaps[state->nudges];
        }
        if (state->due < next) next = state->due;
    }
    if (next != DBL_MAX) {
        __weak WMFSendMonitor *weakSelf = self;
        _timer = [NSTimer timerWithTimeInterval:next - now repeats:NO block:^(NSTimer *timer) {
            [weakSelf evaluate];
        }];
        [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
    }
    // One refresh covers every message that is due.
    if (nudge) _nextQueueCheck = now + 2;
    if (resume || nudge) refresh(service, nudge);
}
- (void)update:(id)task queued:(BOOL)queued {
    if (queued) {
        if ([_pending objectForKey:task]) return;
        WMFPending *state = [WMFPending new];
        state->due = NSProcessInfo.processInfo.systemUptime + nudgeGaps[0];
        [_pending setObject:state forKey:task];
    } else {
        [_pending removeObjectForKey:task];
    }
    [self evaluate];
}
@end

static void record(id service, id task, BOOL queued) {
    if (!task) return;
    static char monitorKey;
    __weak id weakService = service, weakTask = task;
    dispatch_async(dispatch_get_main_queue(), ^{
        id owner = weakService, item = weakTask;
        if (!owner || (!item && queued)) return;
        WMFSendMonitor *monitor = objc_getAssociatedObject(owner, &monitorKey);
        if (!monitor && queued) {
            monitor = [[WMFSendMonitor alloc] initWithService:owner];
            objc_setAssociatedObject(owner, &monitorKey, monitor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (item) [monitor update:item queued:queued];
        else [monitor evaluate];
    });
}
static void (*enqueue)(id,SEL,id);
static void (*complete)(id,SEL,id,BOOL);
static void (*fail)(id,SEL,id,long,id);
static void (*loadOriginal)(id,SEL);
// Persisted tasks reloaded at launch or after a restart are not seen by the
// enqueue hooks. Calls made by our own Force Send/Receive are not echoed; other
// reloads wake the receive path, throttled to once per 60 s.
static void onLoadPending(id obj, SEL cmd) {
    currentService = obj;
    loadOriginal(obj, cmd);
    if (forcing > 0) return;
    __weak id weakOwner = obj;
    dispatch_async(dispatch_get_main_queue(), ^{
        id owner = weakOwner;
        if (!owner) return;
        static CFAbsoluteTime lastLoadReceive;
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (lastLoadReceive > 0 && now - lastLoadReceive < 60.0) return;
        lastLoadReceive = now;
        @try { forceReceiveCore(owner); } @catch (NSException *e) {}
    });
}
static void onEnqueue(id obj, SEL cmd, id task) {
    currentService = obj;
    record(obj, task, YES);
    enqueue(obj, cmd, task);
    // Upstream record() unchanged; our one-shot check runs 4 s later (main queue).
    __weak id weakOwner = obj;
    if (NSThread.isMainThread) { scheduleEnqueueCheck(weakOwner); scheduleFastCheck(weakOwner); }
    else dispatch_async(dispatch_get_main_queue(), ^{ scheduleEnqueueCheck(weakOwner); scheduleFastCheck(weakOwner); });
}
static void onComplete(id obj, SEL cmd, id task, BOOL ok) {
    currentService = obj;
    record(obj, task, NO);
    complete(obj, cmd, task, ok);
}
static void onFail(id obj, SEL cmd, id task, long reason, id detail) {
    currentService = obj;
    record(obj, task, NO);
    fail(obj, cmd, task, reason, detail);
}

// 1.0.17: 1.0.16 was installed and manually verified (testGateRecover: state 3
// -> 4, ready 1, message acked in 0.3 s), but a real user send did not pass
// through enqueueSendTask: on WhatsApp 25.1.80, so the 250 ms fast check never
// ran. These optional observers sit on the actual send/queue entry points. They
// only call the original and schedule the same one-shot fast check; they never
// change arguments, call insert/enqueue themselves, or touch tasks or queues.
static void (*sendMessageOrig)(id,SEL,id);
static void (*sendMessageUploadOrig)(id,SEL,id);
static void (*sendMessageGroupOrig)(id,SEL,id);
static void (*sendMessageGroupMediaOrig)(id,SEL,id,BOOL);
static void (*insertQueueOrig)(id,SEL,id);
static void (*enqueueUploadOrig)(id,SEL,id,id);
static void (*queueAddTasksOrig)(id,SEL,id);
static void (*queueAddUploadsOrig)(id,SEL,id);
static void sendPathHit(id service, const char *tag, int *seen) {
    if (seen && !*seen) { *seen = 1; NSLog(@"[WAMsgFixMenu] sendpath %s", tag); }
    if (!service) return;
    __weak id weakOwner = service;
    if (NSThread.isMainThread) { scheduleFastCheck(weakOwner); }
    else dispatch_async(dispatch_get_main_queue(), ^{ scheduleFastCheck(weakOwner); });
}
static void onSendMessage(id obj, SEL cmd, id message) {
    currentService = obj;
    sendMessageOrig(obj, cmd, message);
    static int seen; sendPathHit(obj, "sendMessage", &seen);
}
static void onSendMessageUpload(id obj, SEL cmd, id message) {
    currentService = obj;
    sendMessageUploadOrig(obj, cmd, message);
    static int seen; sendPathHit(obj, "sendMessageWithInProgressUpload", &seen);
}
static void onSendMessageGroup(id obj, SEL cmd, id message) {
    currentService = obj;
    sendMessageGroupOrig(obj, cmd, message);
    static int seen; sendPathHit(obj, "sendMessageGroup", &seen);
}
static void onSendMessageGroupMedia(id obj, SEL cmd, id message, BOOL started) {
    currentService = obj;
    sendMessageGroupMediaOrig(obj, cmd, message, started);
    static int seen; sendPathHit(obj, "sendMessageGroupMedia", &seen);
}
static void onInsertQueue(id obj, SEL cmd, id task) {
    currentService = obj;
    insertQueueOrig(obj, cmd, task);
    static int seen; sendPathHit(obj, "insertAndStartQueueForTask", &seen);
}
static void onEnqueueUpload(id obj, SEL cmd, id task, id item) {
    currentService = obj;
    enqueueUploadOrig(obj, cmd, task, item);
    static int seen; sendPathHit(obj, "enqueueSendTaskUploadItem", &seen);
}
static void onQueueAddTasks(id obj, SEL cmd, id tasks) {
    queueAddTasksOrig(obj, cmd, tasks);
    id service = currentService;
    static int seen; sendPathHit(service, "addTasksForSending", &seen);
}
static void onQueueAddUploads(id obj, SEL cmd, id tasks) {
    queueAddUploadsOrig(obj, cmd, tasks);
    id service = currentService;
    static int seen; sendPathHit(service, "addTasksForUploading", &seen);
}

// WhatsApp 25.1.80 drops its connection whenever a sent message goes 20 seconds
// without a server ack, then reconnects and sends it again. If acks are slow this
// repeats and the clock never clears. Allow 40 seconds
// after a timeout, no more, so a dead connection is still replaced quickly.
// Any ack resets it to 20 s.
enum { AckTimeout = 20, MaxDoublings = 1 };
@interface WMFAckWait : NSObject {
    @public
    BOOL armed;
    int connection;
    unsigned generation, timeouts;
    unsigned long acks;
}
@end
@implementation WMFAckWait
@end

// Main queue only.
static WMFAckWait *ackWait(id service) {
    static char key;
    WMFAckWait *wait = objc_getAssociatedObject(service, &key);
    if (!wait) {
        wait = [WMFAckWait new];
        objc_setAssociatedObject(service, &key, wait, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return wait;
}
static void onMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block();
    else dispatch_async(dispatch_get_main_queue(), block);
}
static void armAckTimeout(id service) {
    id<WMFService> conn = connectionOf(service);
    if (![conn isConnected] || ![(id<WMFService>)service hasPendingSendTask]) return;
    WMFAckWait *wait = ackWait(service);
    int connection = [conn connectionId];
    // A timer left over from an earlier connection is replaced.
    if (wait->armed && wait->connection == connection) return;
    wait->armed = YES;
    wait->connection = connection;
    unsigned generation = ++wait->generation;
    unsigned long acks = wait->acks;
    int64_t delay = (int64_t)AckTimeout << MIN(wait->timeouts, (unsigned)MaxDoublings);
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * (int64_t)NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner) return;
        WMFAckWait *current = ackWait(owner);
        if (current->generation != generation) return;
        current->armed = NO;
        id<WMFService> live = connectionOf(owner);
        // Sending again after a reconnect arms a new timer.
        if (![live isConnected]) return;
        if (![(id<WMFService>)owner hasPendingSendTask]) {
            current->timeouts = 0;
            return;
        }
        if ([live connectionId] != connection || current->acks != acks) {
            armAckTimeout(owner);
            return;
        }
        if (current->timeouts < MaxDoublings) current->timeouts++;
        [live disconnect];
    });
}
static void (*startTimeout)(id,SEL);
static void (*serverAck)(id,SEL,id,id,id,long);
static void onStartTimeout(id obj, SEL cmd) {
    id conn = connectionOf(obj);
    Class cls = conn ? object_getClass(conn) : Nil;
    // Anything unfamiliar keeps WhatsApp's own timer.
    if (!cls || !matches(class_getInstanceMethod(cls, @selector(isConnected)), "B16@0:8") ||
        !matches(class_getInstanceMethod(cls, @selector(connectionId)), "i16@0:8") ||
        !matches(class_getInstanceMethod(cls, @selector(disconnect)), "v16@0:8")) {
        startTimeout(obj, cmd);
        return;
    }
    onMain(^{ armAckTimeout(obj); });
}
static void onServerAck(id obj, SEL cmd, id message, id device, id date, long error) {
    onMain(^{
        WMFAckWait *wait = ackWait(obj);
        wait->acks++;
        if (!wait->timeouts) return;
        // Do not leave a lengthened timer running for the next message.
        wait->timeouts = 0;
        wait->armed = NO;
        wait->generation++;
    });
    serverAck(obj, cmd, message, device, date, error);
    onMain(^{ armAckTimeout(obj); });
}

// A missing method may appear later. Incompatible signatures are left untouched.
static BOOL installToken(void) {
    Class cls = objc_getClass("WAABProperties");
    SEL sel = sel_registerName("integerForKey:defaultValue:");
    Method m = cls ? class_getInstanceMethod(cls, sel) : NULL;
    if (!m) return NO;
    if (!matches(m,"q32@0:8@16q24")) return YES;
    IMP current = method_getImplementation(m);
    if (!current || current == (IMP)integerForKey) return YES;
    original = (__typeof__(original))current;
    class_replaceMethod(cls, sel, (IMP)integerForKey, method_getTypeEncoding(m));
    return YES;
}
static BOOL installMonitor(void) {
    [WMFSendMonitor observeLifecycle];
    Class cls = objc_getClass("WAMessagingService");
    if (!cls) return NO;
    SEL selectors[] = {sel_registerName("enqueueSendTask:"), sel_registerName("completeSendTask:sendSuccess:"),
                       sel_registerName("failSendTask:reason:e2eFailureReason:")};
    const char *types[] = {"v24@0:8@16", "v28@0:8@16B24", "v40@0:8@16q24@32"};
    IMP hooks[] = {(IMP)onEnqueue, (IMP)onComplete, (IMP)onFail}, prior[3];
    for (int i=0; i<3; i++) {
        Method m = class_getInstanceMethod(cls, selectors[i]);
        if (!m) return NO;
        if (!matches(m, types[i])) return YES;
        prior[i] = method_getImplementation(m);
        if (!prior[i] || prior[i] == hooks[i]) return YES;
    }
    enqueue = (__typeof__(enqueue))prior[0];
    complete = (__typeof__(complete))prior[1];
    fail = (__typeof__(fail))prior[2];
    for (int i=2; i>=0; i--) class_replaceMethod(cls, selectors[i], hooks[i], types[i]);
    // 1.0.17 optional send/queue observers (only installed when signature matches).
    // The send path on 25.1.80 does not call enqueueSendTask:, so observe the
    // public send and queue-insertion methods to arm the fast check.
#define WMF_OBSERVER(targetCls, selName, sig, hookFn, priorVar, label) do { \
        Class _c = (targetCls); \
        SEL _s = sel_registerName(selName); \
        Method _m = _c ? class_getInstanceMethod(_c, _s) : NULL; \
        if (!_m) NSLog(@"[WAMsgFixMenu] sendhook-missing %s", label); \
        else if (!matches(_m, sig)) NSLog(@"[WAMsgFixMenu] sendhook-types %s", label); \
        else { \
            IMP _cur = method_getImplementation(_m); \
            if (_cur && _cur != (IMP)(hookFn)) { \
                priorVar = (__typeof__(priorVar))_cur; \
                class_replaceMethod(_c, _s, (IMP)(hookFn), sig); \
                NSLog(@"[WAMsgFixMenu] sendhook-installed %s", label); \
            } \
        } \
    } while (0)
    WMF_OBSERVER(cls, "sendMessage:", "v24@0:8@16", onSendMessage, sendMessageOrig, "sendMessage");
    WMF_OBSERVER(cls, "sendMessageWithInProgressUpload:", "v24@0:8@16", onSendMessageUpload, sendMessageUploadOrig, "sendMessageWithInProgressUpload");
    WMF_OBSERVER(cls, "sendMessageGroup:", "v24@0:8@16", onSendMessageGroup, sendMessageGroupOrig, "sendMessageGroup");
    WMF_OBSERVER(cls, "sendMessageGroup:mediaItemUploadStarted:", "v28@0:8@16B24", onSendMessageGroupMedia, sendMessageGroupMediaOrig, "sendMessageGroupMedia");
    WMF_OBSERVER(cls, "insertAndStartQueueForTask:", "v24@0:8@16", onInsertQueue, insertQueueOrig, "insertAndStartQueueForTask");
    WMF_OBSERVER(cls, "enqueueSendTask:uploadItem:", "v32@0:8@16@24", onEnqueueUpload, enqueueUploadOrig, "enqueueSendTaskUploadItem");
    Class queueCls = objc_getClass("WAMessageSendQueue");
    if (queueCls) {
        WMF_OBSERVER(queueCls, "addTasksForSending:", "v24@0:8@16", onQueueAddTasks, queueAddTasksOrig, "addTasksForSending");
        WMF_OBSERVER(queueCls, "addTasksForUploading:", "v24@0:8@16", onQueueAddUploads, queueAddUploadsOrig, "addTasksForUploading");
    } else {
        NSLog(@"[WAMsgFixMenu] sendhook-missing WAMessageSendQueue");
    }
#undef WMF_OBSERVER
    // Optional: asyncLoadPendingMessages (v16@0:8) wakes the receive path.
    SEL loadSel = sel_registerName("asyncLoadPendingMessages");
    Method loadMethod = class_getInstanceMethod(cls, loadSel);
    if (loadMethod && matches(loadMethod, "v16@0:8")) {
        IMP current = method_getImplementation(loadMethod);
        if (current && current != (IMP)onLoadPending) {
            loadOriginal = (__typeof__(loadOriginal))current;
            class_replaceMethod(cls, loadSel, (IMP)onLoadPending, "v16@0:8");
        }
    }
    installRecvNudge();
    return YES;
}
static BOOL installAckTimeout(void) {
    Class cls = objc_getClass("WAMessagingService");
    if (!cls) return NO;
    // Newer builds already lengthen the wait themselves.
    Class props = objc_getClass("WAABProperties");
    if (props && class_getInstanceMethod(props, sel_registerName("ios_message_ack_timeout_max_doublings"))) return YES;
    SEL start = sel_registerName("startMessageTimeoutTimerIfNeeded");
    SEL ack = sel_registerName("didReceiveServerAckForMessageID:deviceJID:onDate:serverErrorCode:");
    Method startMethod = class_getInstanceMethod(cls, start), ackMethod = class_getInstanceMethod(cls, ack);
    if (!startMethod || !ackMethod) return NO;
    if (!matches(startMethod, "v16@0:8") || !matches(ackMethod, "v48@0:8@16@24@32q40") ||
        !class_getInstanceVariable(cls, "_xmppConnection") ||
        !matches(class_getInstanceMethod(cls, @selector(hasPendingSendTask)), "B16@0:8")) return YES;
    if (method_getImplementation(startMethod) == (IMP)onStartTimeout) return YES;
    startTimeout = (__typeof__(startTimeout))method_getImplementation(startMethod);
    serverAck = (__typeof__(serverAck))method_getImplementation(ackMethod);
    class_replaceMethod(cls, ack, (IMP)onServerAck, "v48@0:8@16@24@32q40");
    class_replaceMethod(cls, start, (IMP)onStartTimeout, "v16@0:8");
    return YES;
}
static void install(unsigned attempt, BOOL needToken, BOOL needMonitor, BOOL needAck, BOOL needVersion) {
    if (needToken) needToken = !installToken();
    if (needMonitor) needMonitor = !installMonitor();
    if (needAck) needAck = !installAckTimeout();
    if (needVersion) needVersion = !WMFInstallVersion();
    // One bounded chain, starting immediately and backing off for late loaders.
    static const int delays[] = {100, 200, 400, 800, 1500, 4000, 8000};
    if ((needToken || needMonitor || needAck || needVersion) && attempt < sizeof(delays)/sizeof(delays[0])) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays[attempt]*NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ install(attempt+1, needToken, needMonitor, needAck, needVersion); });
    }
}
__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        NSArray *supported = @[
            @"net.whatsapp.WhatsApp",
            @"net.whatsapp.WhatsAppSMB",
            @"net.whatsapp.WhatsApp.ServiceExtension",
            @"net.whatsapp.WhatsApp.NotificationExtension",
            @"net.whatsapp.WhatsApp.Intents",
            @"net.whatsapp.WhatsApp.ShareExtension",
            @"net.whatsapp.WhatsApp.WidgetExtension",
            @"net.whatsapp.WhatsApp.BroadcastUploadExtension",
            @"net.whatsapp.WhatsAppSMB.ServiceExtension",
            @"net.whatsapp.WhatsAppSMB.NotificationExtension",
            @"net.whatsapp.WhatsAppSMB.Intents",
            @"net.whatsapp.WhatsAppSMB.ShareExtension",
            @"net.whatsapp.WhatsAppSMB.WidgetExtension",
            @"net.whatsapp.WhatsAppSMB.BroadcastUploadExtension"
        ];
        if (!bundle || ![supported containsObject:bundle]) return;
        BOOL messenger = [bundle isEqualToString:@"net.whatsapp.WhatsApp"] || [bundle isEqualToString:@"net.whatsapp.WhatsAppSMB"];
        BOOL extension = [bundle hasSuffix:@".ServiceExtension"];
        if (extension) WMFPrepareVersion();
        install(0, YES, messenger, messenger, extension);
        if (messenger) { installMenu(); installAutoRecover(); }
    }
}
