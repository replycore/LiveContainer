//
//  XPCClient.m
//  AltStore
//
//  Created by s s on 2025/7/20.
//  Copyright © 2025 SideStore. All rights reserved.
//
#include "XPCServer.h"
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
#import <objc/runtime.h>
#import <objc/message.h>
@import UIKit;

@interface SideStoreClient(Swift)
- (void)performRefreshForRealWithIdentifier:(NSString*)identifier
                            mangledTypeName:(NSString*)mangledTypeName
                                     server:(id <RefreshServer> _Nonnull)server;
- (void)performCellularWorkflowForRealWithIdentifier:(NSString*)identifier
                                     mangledTypeName:(NSString*)mangledTypeName
                                        continuation:(NSString*)continuation
                                               nonce:(NSString*)nonce
                                              server:(id <RefreshServer> _Nonnull)server;

@end

static LiveProcessSideStoreHandler* handler = nil;

// Reads SideStore.AppBootManager.isBootCompleted via the Objective-C
// runtime (see SS AppBootManager.swift). Returns NO when the class or
// the flag is missing (older bundled SideStore), so the caller falls
// through after its timeout instead of hanging.
static BOOL SSGuestBootCompleted(void) {
    Class cls = NSClassFromString(@"SideStore.AppBootManager");
    if (cls == Nil) { cls = NSClassFromString(@"AltStore.AppBootManager"); }
    if (cls == Nil) { cls = NSClassFromString(@"AppBootManager"); }
    if (cls == Nil) { return NO; }
    SEL sel = @selector(isBootCompleted);
    if (![cls respondsToSelector:sel]) { return NO; }
    BOOL (*getter)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
    return getter((id)cls, sel);
}

static void setupSideStoreLiveProcessClient(void) {
    handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    installSideStoreNotificationHooks();
    handler.connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshClient)];
    handler.connection.exportedObject = SideStoreClient.shared;

    [[NSNotificationCenter defaultCenter] addObserver:[SideStoreClient class]
                                             selector:@selector(appDidFinishLaunching:)
                                                 name:UIApplicationDidFinishLaunchingNotification
                                               object:nil];
}

void ensureSideStoreLiveProcessClientSetup(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        setupSideStoreLiveProcessClient();
    });
}

@implementation SideStoreClient

+ (SideStoreClient*)shared {
    static SideStoreClient* sharedClient = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedClient = [SideStoreClient new];
    });

    return sharedClient;
}

+ (void)load {
    if(!NSUserDefaults.isSideStore) return;

    ensureSideStoreHooksInstalled();

    if(!NSUserDefaults.isLiveProcess) return;

    ensureSideStoreLiveProcessClientSetup();
}

// Implement the callback method
+ (void)waitForGuestBootThenFinishLaunchingUntil:(NSDate *)deadline {
    if (SSGuestBootCompleted() || [deadline timeIntervalSinceNow] <= 0) {
        [handler.server finishedLaunching];
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self waitForGuestBootThenFinishLaunchingUntil:deadline];
    });
}

+ (void)appDidFinishLaunching:(NSNotification *)notification {
    // Wait for the SideStore boot sequence to settle (at most ~5s)
    // before telling the host the guest is up, so a stuck boot cannot
    // hang the host forever.
    [self waitForGuestBootThenFinishLaunchingUntil:[NSDate dateWithTimeIntervalSinceNow:5.0]];
}

- (void) relaunchLC {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}

- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName {
    if(!handler) {
        return;
    }
    [self performRefreshForRealWithIdentifier:identifier mangledTypeName:mangledTypeName server:handler.server];
}

- (void)runCellularWorkflowIntentWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName continuation:(NSString*)continuation nonce:(NSString*)nonce {
    if(!handler) {
        return;
    }
    [self performCellularWorkflowForRealWithIdentifier:identifier mangledTypeName:mangledTypeName continuation:continuation nonce:nonce server:handler.server];
}

@end
