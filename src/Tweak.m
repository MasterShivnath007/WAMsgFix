// WAMsgFix 1.0.13 - ordinary messages stuck on one tick, WhatsApp Messenger 25.1.80
// 1.0.13 (local fork): 1.0.12 unchanged (token clamp, ack timeout, 7 bundles,
// gesture menu, safe loaders/bumps, never disconnects) plus automatic restart:
// after safe recovery, if the send queue is still stuck ~7 s later, a one-shot
// main-queue check writes a trigger file for the root LaunchDaemon
// (wamsgfix_restart_request), which kills WhatsApp+ServiceExtension, waits 2 s
// and reopens WhatsApp. Manual "Restart WhatsApp" writes the same trigger; it
// falls back to exit(0) after 1.5 s if the file cannot be written. Cooldown:
// >= 10 s between triggers and at most 3 in 180 s (menu/test bypass).
// 1.0.9-1.0.11 forced XMPP disconnect/connect chains crashed with SIGSEGV ~25 s
// after a forced disconnect. 1.0.12 never disconnects or reconnects: forced and
// automatic recovery only run the safe loaders, bumpAllSendQueues, per-chat
// bumpSendQueueWithChatJID: and a single dequeueTaskForMessageSend kick with a
// 1 s rebump. "Restart WhatsApp" is the explicit last-resort menu action.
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
static void recheckStuckLater(id service, NSString *why, double delay);

// ---- 1.0.13: restart trigger for the root LaunchDaemon (main queue only) ----
// The daemon watches this file: killall WhatsApp + ServiceExtension, sleep 2, uiopen.
static NSString *const kRestartTrigger = @"/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/wamsgfix_restart_request";
static NSString *const kRestartStampsKey = @"WAMsgFixRestartTriggerTimes";
static BOOL requestRestartOnMain(NSString *why) {
    int gate = currentService ? gateOf(currentService) : 0;
    BOOL bypass = [why isEqualToString:@"menu"] || [why isEqualToString:@"test"];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSArray *saved = [defaults arrayForKey:kRestartStampsKey];
    NSMutableArray *stamps = [NSMutableArray array];
    NSUInteger first = saved.count > 32 ? saved.count - 32 : 0;
    for (NSUInteger i = first; i < saved.count; i++) {
        id v = [saved objectAtIndex:i];
        if ([v isKindOfClass:NSNumber.class]) [stamps addObject:v];
    }
    double last = stamps.count ? [(NSNumber *)stamps.lastObject doubleValue] : 0;
    int recent = 0;
    for (NSNumber *v in stamps) if (now - v.doubleValue < 180.0) recent++;
    NSLog(@"[WAMsgFixMenu] restart-trigger why=%@ gate=%d", why, gate);
    if (!bypass && ((last > 0 && now - last < 10.0) || recent >= 3)) {
        NSLog(@"[WAMsgFixMenu] restart-trigger-suppressed why=%@ recent=%d", why, recent);
        return NO;
    }
    [stamps addObject:@(now)];
    while (stamps.count > 32) [stamps removeObjectAtIndex:0];
    [defaults setObject:stamps forKey:kRestartStampsKey];
    FILE *f = fopen(kRestartTrigger.fileSystemRepresentation, "w");
    if (!f) {
        NSLog(@"[WAMsgFixMenu] restart-trigger-failed errno=%d", errno);
        return NO;
    }
    fputs("restart\n", f);
    fclose(f);
    return YES;
}
static BOOL requestRestart(NSString *why) {
    if (!why) why = @"unknown";
    if (!NSThread.isMainThread) {
        __block BOOL written = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{ written = requestRestartOnMain(why); });
        return written;
    }
    return requestRestartOnMain(why);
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
static int forcing; // main queue only: we are inside our own loader calls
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
    // 1.0.13: one-shot re-check 7 s later; if still stuck, trigger the restart.
    BOOL still = NO;
    @try { still = hasStuckQueue(service); } @catch (NSException *e) {}
    if (still) recheckStuckLater(service, send ? @"force-send" : @"force-receive", 7.0);
}
// Enqueue-triggered recovery: one pending check at a time, >= 10 s between
// checks, 4 s after an ordinary send is queued. If the check finds a stuck
// queue while WhatsApp is foreground it runs the safe send + receive actions
// once (no disconnect, no reconnect, no retry chain). One-shot timers only.
static void forceSendCore(id service);
static void forceReceiveCore(id service);
static BOOL enqueueCheckPending;
static CFAbsoluteTime lastEnqueueCheck;
static void enqueueCheck(id service) {
    enqueueCheckPending = NO;
    if (!service) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastEnqueueCheck > 0 && now - lastEnqueueCheck < 10.0) return;
    lastEnqueueCheck = now;
    if (!active()) return;
    BOOL stuck = NO;
    @try { stuck = hasStuckQueue(service); } @catch (NSException *e) {}
    int gate = gateOf(service);
    if (!stuck) {
        NSLog(@"[WAMsgFixMenu] enqueue-check stuck=0 gate=%d", gate);
        return;
    }
    NSLog(@"[WAMsgFixMenu] enqueue-check stuck=1 safe-recover gate=%d", gate);
    @try { forceSendCore(service); } @catch (NSException *e) {}
    @try { forceReceiveCore(service); } @catch (NSException *e) {}
    BOOL still = NO;
    @try { still = hasStuckQueue(service); } @catch (NSException *e) {}
    if (still) {
        NSLog(@"[WAMsgFixMenu] enqueue-check still-stuck gate=%d", gateOf(service));
        recheckStuckLater(service, @"enqueue", 7.0);
    }
}
static void scheduleEnqueueCheck(id service) {
    if (!service || enqueueCheckPending) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastEnqueueCheck > 0 && now - lastEnqueueCheck < 10.0) return;
    enqueueCheckPending = YES;
    __weak id weakService = service;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        enqueueCheck(weakService);
    });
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
// One-shot main-queue re-check after safe recovery. No polling: if the queue is
// still stuck at the check, write the restart trigger and stop.
static void recheckStuckLater(id service, NSString *why, double delay) {
    if (!service) return;
    __weak id weakService = service;
    NSString *reason = [why copy];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id owner = weakService;
        if (!owner || !active()) return;
        BOOL still = NO;
        @try { still = hasStuckQueue(owner); } @catch (NSException *e) {}
        int gate = gateOf(owner);
        if (!still) { NSLog(@"[WAMsgFixMenu] recheck clear why=%@ gate=%d", reason, gate); return; }
        NSLog(@"[WAMsgFixMenu] still-stuck-gate gate=%d restarting", gate);
        requestRestart(reason);
    });
}
static CFAbsoluteTime lastAutoRecover;
static void autoRecover(NSString *why) {
    if (!NSThread.isMainThread) {
        NSString *copy = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{ autoRecover(copy); });
        return;
    }
    if (!active()) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (lastAutoRecover > 0 && now - lastAutoRecover < 60.0) return;
    id service = currentService;
    if (!service) return;
    lastAutoRecover = now;
    BOOL stuck = NO;
    @try { stuck = hasStuckQueue(service); } @catch (NSException *e) {}
    int gate = gateOf(service);
    if (stuck) {
        NSLog(@"[WAMsgFixMenu] auto %@ stuck=1 safe-recover gate=%d", why, gate);
        @try { forceSendCore(service); } @catch (NSException *e) {}
        @try { forceReceiveCore(service); } @catch (NSException *e) {}
        BOOL still = NO;
        @try { still = hasStuckQueue(service); } @catch (NSException *e) {}
        if (still) {
            NSLog(@"[WAMsgFixMenu] auto %@ still-stuck gate=%d", why, gateOf(service));
            // launch runs 3 s after install, so 7 s here = ~10 s settle before trigger.
            recheckStuckLater(service, why, 7.0);
        }
        return;
    }
    NSLog(@"[WAMsgFixMenu] auto %@ stuck=0 gate=%d", why, gate);
}
static void installAutoRecover(void) {
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification
        object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            autoRecover(@"active");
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
- (void)restartWhatsApp;
+ (void)testRestartTrigger;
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
}
- (void)forceReceiveMessages {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self forceReceiveMessages]; });
        return;
    }
    id service = currentService;
    if (!service) { NSLog(@"[WAMsgFixMenu] force-receive noservice"); return; }
    @try { forceReceiveCore(service); } @catch (NSException *e) {}
}
// Explicit tap only (bypasses cooldown): write the restart trigger for the root
// LaunchDaemon; if the trigger file cannot be written, fall back to exit(0)
// after 1.5 s. Does not touch the database or the queue.
- (void)restartWhatsApp {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self restartWhatsApp]; });
        return;
    }
    NSLog(@"[WAMsgFixMenu] menu-restart trigger");
    if (requestRestart(@"menu")) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ exit(0); });
}
// Frida test hook: same path as an automatic trigger, bypassing cooldown caps.
+ (void)testRestartTrigger {
    requestRestart(@"test");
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
        [alert addAction:[UIAlertAction actionWithTitle:@"Restart WhatsApp" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { [weakSelf restartWhatsApp]; }]];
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
    if (NSThread.isMainThread) scheduleEnqueueCheck(weakOwner);
    else dispatch_async(dispatch_get_main_queue(), ^{ scheduleEnqueueCheck(weakOwner); });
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
static void install(unsigned attempt, BOOL needToken, BOOL needMonitor, BOOL needAck) {
    if (needToken) needToken = !installToken();
    if (needMonitor) needMonitor = !installMonitor();
    if (needAck) needAck = !installAckTimeout();
    // One bounded chain, starting immediately and backing off for late loaders.
    static const int delays[] = {100, 200, 400, 800, 1500, 4000, 8000};
    if ((needToken || needMonitor || needAck) && attempt < sizeof(delays)/sizeof(delays[0])) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delays[attempt]*NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{ install(attempt+1, needToken, needMonitor, needAck); });
    }
}
__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        NSArray *supported = @[
            @"net.whatsapp.WhatsApp",
            @"net.whatsapp.WhatsApp.ServiceExtension",
            @"net.whatsapp.WhatsApp.NotificationExtension",
            @"net.whatsapp.WhatsApp.Intents",
            @"net.whatsapp.WhatsApp.ShareExtension",
            @"net.whatsapp.WhatsApp.WidgetExtension",
            @"net.whatsapp.WhatsApp.BroadcastUploadExtension"
        ];
        if (!bundle || ![supported containsObject:bundle]) return;
        BOOL messenger = [bundle isEqualToString:@"net.whatsapp.WhatsApp"];
        install(0, YES, messenger, messenger);
        if (messenger) { installMenu(); installAutoRecover(); }
    }
}
