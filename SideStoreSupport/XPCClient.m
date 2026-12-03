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
+ (void)appDidFinishLaunching:(NSNotification *)notification {
    NSDictionary *launchOptions = notification.userInfo;
    [handler.server finishedLaunching];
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
