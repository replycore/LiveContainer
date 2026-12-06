//
//  XPCServer.h
//  LiveContainer
//
//  Created by s s on 2025/7/20.
//

#import <Foundation/Foundation.h>
#import <UserNotifications/UserNotifications.h>

__attribute__((swift_attr("@Sendable")))
@protocol RefreshServer
- (void)updateProgress:(double)value;
- (void)finish:(NSString*)error;
- (void)onConnection:(NSXPCConnection*)connection;
- (void)finishedLaunching;
- (void)addNotificationRequest:(UNNotificationRequest*)request;
- (void)removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString*>*)identifiers;
// Cellular renewal workflow forwarding: the guest reports the Step fields
// (or the Bool result) of one workflow intent call back to the host.
// error is nil on success; on failure the scalar fields are meaningless.
// state / taskId / sequence (2026-12-04) are the coordinator's new Step
// fields, carried through opaquely — the host does not interpret them.
// nonce echoes the nonce the host sent with runCellularWorkflowIntent, so
// the host can route the callback to the waiter that owns the call: the
// manual single slot and the auto-refresh waiter may both be in flight,
// and the result note's continuation is empty for refresh-all, so it
// cannot tell them apart.
- (void)finishCellularWorkflowWithContinuation:(NSString*)continuation cellularEnabled:(BOOL)cellularEnabled finished:(BOOL)finished boolValue:(BOOL)boolValue state:(NSString*)state taskId:(NSString*)taskId sequence:(NSInteger)sequence error:(NSString*)error nonce:(NSString*)nonce;
@end

@protocol RefreshClient
- (void)refreshAllAppsWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName;
// Cellular renewal workflow forwarding: run one of SideStore's workflow
// intents in the guest. continuation is the session ticket (empty string
// for the parameterless intents); nonce identifies this call so the guest
// can echo it in the result note it leaves in the shared container.
- (void)runCellularWorkflowIntentWithIdentifier:(NSString*)identifier mangledTypeName:(NSString *)mangledTypeName continuation:(NSString*)continuation nonce:(NSString*)nonce;
@end

@interface LiveProcessSideStoreHandler : NSObject
@property (class, readonly, strong) LiveProcessSideStoreHandler* shared;
@property NSXPCConnection* connection;
@property NSObject<RefreshServer>* server;

@end

NSXPCListener* startAnonymousListener(NSObject<RefreshServer>* reporter);
NSData* bookmarkForURL(NSURL* url);

void installSideStoreHooks(void);
void installSideStoreNotificationHooks(void);

// Idempotent installers. Swizzles must be installed exactly once per
// process (installing twice would swap the implementations back), so
// every entry point — SideStoreClient's +load and LCBootstrap's
// guest-launch path — funnels through these dispatch_once-guarded
// wrappers and extra calls are no-ops.
void ensureSideStoreHooksInstalled(void);
void ensureSideStoreLiveProcessClientSetup(void);

@interface SideStoreClient : NSObject<RefreshClient>
@property (class, readonly) SideStoreClient* shared;
- (void) relaunchLC;
@end
