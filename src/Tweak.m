// WAMsgFix 1.0.3 - ordinary messages stuck on one tick, WhatsApp Messenger 25.1.80
//
// Base (1.0.2): WhatsApp attaches a reporting token to texts, photos, videos and
// voice notes. AB property 8860 (rt_sender_reporting_token_version, default 1)
// sets its version. On-device test, 22 Dec 2026: version 1 stays on one tick;
// 0 (no token), 2 and 3 are delivered. This raises the version to at least 2.
//
// 1.0.3 adds a main-app watchdog for the grey-clock stall seen after a failed
// WhatsApp Web login: messages enqueue but do not complete while the XMPP socket
// is wedged. It only records send counts/timestamps (no message content), and
// after 180 s with a pending send in the foreground it calls the app's own
// send-queue bump (WAMessagingService bumpAllSendQueues) and XMPP health check
// (XMPPConnection checkConnection) once per stall episode. Log-only otherwise.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <os/lock.h>

enum { MinimumVersion=2 };
static long (*original)(id,SEL,id,long);
static long integerForKey(id self,SEL _cmd,id key,long fallback) {
    long value=original(self,_cmd,key,fallback);
    if (value<MinimumVersion && [key isKindOfClass:NSString.class] && [key isEqualToString:@"8860"]) return MinimumVersion;
    return value;
}
static BOOL supportedBundle(NSString *bundle) {
    if (![bundle isKindOfClass:NSString.class]) return NO;
    static NSArray<NSString *> *bundles;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundles = @[@"net.whatsapp.WhatsApp",
                    @"net.whatsapp.WhatsApp.ServiceExtension",
                    @"net.whatsapp.WhatsApp.NotificationExtension",
                    @"net.whatsapp.WhatsApp.Intents",
                    @"net.whatsapp.WhatsApp.ShareExtension",
                    @"net.whatsapp.WhatsApp.WidgetExtension",
                    @"net.whatsapp.WhatsApp.BroadcastUploadExtension"];
    });
    return [bundles containsObject:bundle];
}

// ---- 1.0.3 send watchdog (main app only) ------------------------------------
enum { WatchdogIntervalSeconds=30, WatchdogThresholdSeconds=180 };
static os_unfair_lock watchdogLock=OS_UNFAIR_LOCK_INIT;
static long pendingSends=0;
static CFAbsoluteTime oldestPending=0;
static BOOL watchdogEpisode=NO;
static BOOL watchdogArmed=NO;
static __weak id messagingService=nil;
static void (*originalEnqueue)(id,SEL,id);
static void (*originalComplete)(id,SEL,id,BOOL);
static void (*originalFail)(id,SEL,id,long,id);

static void noteEnqueued(void) {
    os_unfair_lock_lock(&watchdogLock);
    CFAbsoluteTime now=CFAbsoluteTimeGetCurrent();
    if (pendingSends<=0) oldestPending=now;
    pendingSends++;
    os_unfair_lock_unlock(&watchdogLock);
}
static void noteFinished(void) {
    os_unfair_lock_lock(&watchdogLock);
    if (pendingSends>0) pendingSends--;
    if (pendingSends<=0) { pendingSends=0; oldestPending=0; }
    os_unfair_lock_unlock(&watchdogLock);
}
static void enqueueHook(id self,SEL _cmd,id task) {
    @try { noteEnqueued(); if (!messagingService) messagingService=self; } @catch (NSException *e) {}
    if (originalEnqueue) originalEnqueue(self,_cmd,task);
}
static void completeHook(id self,SEL _cmd,id task,BOOL success) {
    @try { noteFinished(); } @catch (NSException *e) {}
    if (originalComplete) originalComplete(self,_cmd,task,success);
}
static void failHook(id self,SEL _cmd,id task,long reason,id e2e) {
    @try { noteFinished(); } @catch (NSException *e) {}
    if (originalFail) originalFail(self,_cmd,task,reason,e2e);
}
static BOOL appInForeground(void) {
    @try {
        Class ui=objc_getClass("UIApplication");
        if (!ui) return YES;
        id app=((id(*)(id,SEL))objc_msgSend)((id)ui,sel_registerName("sharedApplication"));
        if (!app) return YES;
        long state=((long(*)(id,SEL))objc_msgSend)(app,sel_registerName("applicationState"));
        return state==0; // UIApplicationStateActive
    } @catch (NSException *e) { return YES; }
}
static void watchdogTick(void);
static void watchdogSchedule(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)WatchdogIntervalSeconds*NSEC_PER_SEC),
                   dispatch_get_main_queue(),^{ watchdogTick(); });
}
static void performRecovery(long pending,double age) {
    NSString *used=@"none";
    id service=messagingService;
    @try {
        if (service && [service respondsToSelector:sel_registerName("bumpAllSendQueues")]) {
            ((void(*)(id,SEL))objc_msgSend)(service,sel_registerName("bumpAllSendQueues"));
            used=@"bumpAllSendQueues";
        }
    } @catch (NSException *e) {}
    @try {
        id conn=nil;
        if (service) conn=[service valueForKey:@"xmppConnection"];
        if (conn && [conn respondsToSelector:sel_registerName("checkConnection")]) {
            ((void(*)(id,SEL))objc_msgSend)(conn,sel_registerName("checkConnection"));
            used=[used isEqualToString:@"none"]?@"checkConnection":[used stringByAppendingString:@"+checkConnection"];
        }
    } @catch (NSException *e) {}
    NSLog(@"[WAMsgFix] watchdog: stuck send detected (pending=%ld oldest=%.0fs) -> recovery %@",pending,age,used);
}
static void watchdogTick(void) {
    @try {
        os_unfair_lock_lock(&watchdogLock);
        long pending=pendingSends;
        CFAbsoluteTime oldest=oldestPending;
        os_unfair_lock_unlock(&watchdogLock);
        double age=(pending>0 && oldest>0)?(CFAbsoluteTimeGetCurrent()-oldest):0;
        if (pending<=0) {
            if (watchdogEpisode) { watchdogEpisode=NO; NSLog(@"[WAMsgFix] watchdog: send queue clear"); }
        } else if (!watchdogEpisode && age>=WatchdogThresholdSeconds && appInForeground()) {
            watchdogEpisode=YES;
            performRecovery(pending,age);
        }
    } @catch (NSException *e) {}
    watchdogSchedule();
}
static void installWatchdogHooks(unsigned attempt) {
    if (watchdogArmed) return;
    Class cls=objc_getClass("WAMessagingService");
    SEL selEnqueue=sel_registerName("enqueueSendTask:");
    SEL selComplete=sel_registerName("completeSendTask:sendSuccess:");
    SEL selFail=sel_registerName("failSendTask:reason:e2eFailureReason:");
    Method mEnqueue=cls?class_getInstanceMethod(cls,selEnqueue):NULL;
    Method mComplete=cls?class_getInstanceMethod(cls,selComplete):NULL;
    Method mFail=cls?class_getInstanceMethod(cls,selFail):NULL;
    if (!mEnqueue || !mComplete || !mFail) {
        if (attempt+1<30) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{ installWatchdogHooks(attempt+1); });
        } else {
            NSLog(@"[WAMsgFix] watchdog not armed: send-task methods unavailable");
        }
        return;
    }
    const char *te=method_getTypeEncoding(mEnqueue),*tc=method_getTypeEncoding(mComplete),*tf=method_getTypeEncoding(mFail);
    if (!te || !tc || !tf || strcmp(te,"v24@0:8@16") || strcmp(tc,"v28@0:8@16B24") || strcmp(tf,"v40@0:8@16q24@32")) {
        NSLog(@"[WAMsgFix] watchdog not armed: this WhatsApp version is not compatible");
        return;
    }
    IMP ie=method_getImplementation(mEnqueue),ic=method_getImplementation(mComplete),ifail=method_getImplementation(mFail);
    if (ie && ie!=(IMP)enqueueHook) { originalEnqueue=(void(*)(id,SEL,id))ie; method_setImplementation(mEnqueue,(IMP)enqueueHook); }
    if (ic && ic!=(IMP)completeHook) { originalComplete=(void(*)(id,SEL,id,BOOL))ic; method_setImplementation(mComplete,(IMP)completeHook); }
    if (ifail && ifail!=(IMP)failHook) { originalFail=(void(*)(id,SEL,id,long,id))ifail; method_setImplementation(mFail,(IMP)failHook); }
    if (!originalEnqueue || !originalComplete || !originalFail) {
        NSLog(@"[WAMsgFix] watchdog not armed: hook install failed");
        return;
    }
    watchdogArmed=YES;
    NSLog(@"[WAMsgFix] watchdog armed (hook-based, interval %ds, threshold %ds)",WatchdogIntervalSeconds,WatchdogThresholdSeconds);
    NSLog(@"[WAMsgFix] watchdog: dry-run pending=0 oldest=0s");
    watchdogSchedule();
}

// Runs only on the main queue. Schedule one retry at a time.
static void install(unsigned attempt) {
    if (original) return;
    static const char *types="q32@0:8@16q24";
    Class cls=objc_getClass("WAABProperties");
    SEL sel=sel_registerName("integerForKey:defaultValue:");
    Method method=cls?class_getInstanceMethod(cls,sel):NULL;
    if (!method) {
        // Retry every 500 ms from construction, up to 15 seconds (30 attempts).
        if (attempt + 1 < 30) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ install(attempt + 1); });
        } else {
            NSLog(@"[WAMsgFix] not installed: method unavailable after 30 attempts");
        }
        return;
    }
    const char *found=method_getTypeEncoding(method);
    if (!found || strcmp(found,types)) {
        NSLog(@"[WAMsgFix] not installed: this WhatsApp version is not compatible");
        return;
    }
    IMP current=method_getImplementation(method);
    if (!current || current==(IMP)integerForKey) return;
    original=(long(*)(id,SEL,id,long))current;
    class_replaceMethod(cls,sel,(IMP)integerForKey,types);
    NSLog(@"[WAMsgFix] installed");
    if ([NSBundle.mainBundle.bundleIdentifier isEqualToString:@"net.whatsapp.WhatsApp"]) {
        installWatchdogHooks(0);
    }
}
__attribute__((constructor)) static void start(void) {
    @autoreleasepool {
        if (!supportedBundle(NSBundle.mainBundle.bundleIdentifier)) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC),dispatch_get_main_queue(),^{ install(0); });
    }
}
