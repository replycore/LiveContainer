//
//  SideStoreHooks.m
//  LiveContainer
//
//  Created by s s on 2026/8/6.
//
#include "../LiveContainer/utils.h"
#include "../LiveContainer/LCSharedUtils.h"
#include "XPCServer.h"
#import <sys/sysctl.h>
#import <sys/utsname.h>
@import UserNotifications;
@import UIKit;

@interface LCAuthorizedNotificationSettings : UNNotificationSettings
@end

@implementation LCAuthorizedNotificationSettings

- (UNAuthorizationStatus)authorizationStatus {
    return UNAuthorizationStatusAuthorized;
}

@end

@implementation UNUserNotificationCenter(SideStoreHooks)

- (void)lc_addNotificationRequest:(UNNotificationRequest*)request
            withCompletionHandler:(void (^)(NSError* error))completionHandler {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server addNotificationRequest:request];
    if (completionHandler) {
        completionHandler(nil);
    }
}

- (void)lc_removePendingNotificationRequestsWithIdentifiers:(NSArray<NSString*>*)identifiers {
    LiveProcessSideStoreHandler* handler = [PrivClass(LiveProcessSideStoreHandler) shared];
    [handler.server removePendingNotificationRequestsWithIdentifiers:identifiers];
}

- (void)lc_getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings* settings))completionHandler {
    if (!completionHandler) {
        return;
    }

    UNNotificationSettings* settings = class_createInstance(LCAuthorizedNotificationSettings.class, 0);
    completionHandler(settings);
}

@end

@implementation NSBundle(SideStoreHooks)

+ (NSString*)hook_appbundleIdentifier {
    return @"com.kdt.livecontainer";
}

+ (NSString*)hook_storeAppBundleIdentifier {
    return @"com.kdt.livecontainer";
}

- (NSString*)hook_altstoreAppGroup {
    return LCSharedUtils.appGroupID;
}

+ (NSString*)hook_baseAltStoreAppGroupID {
    return @"group.com.SideStore.SideStore";
}

+ (NSBundle*)hook_activeBundle {
    if (!NSUserDefaults.isLiveProcess) return NSUserDefaults.lcMainBundle;
    
    static NSBundle* lcAppBundle = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        lcAppBundle = [NSBundle bundleWithURL: NSUserDefaults.lcMainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent];
    });
    return lcAppBundle;
}

@end

NSURL* SideStoreSource_hook_altStoreSourceURL(id self, SEL cmd) {
    static NSURL* sourceURL = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // This fork: the bundled SideStore's built-in source is our
        // own combined-build feed (replycore/LiveContainer, release 1.0),
        // so its update button installs our builds, not vaeann's.
        sourceURL = [NSURL URLWithString:@"https://github.com/replycore/LiveContainer/releases/download/1.0/apps_ss_lc.json"];
    });
    return sourceURL;
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
void (*SideStoreMyAppsViewController_orig_viewDidload)(UICollectionViewController* self, SEL cmd) = nil;
void SideStoreMyAppsViewController_hook_viewDidload(UICollectionViewController* self, SEL cmd) {
    if(!SideStoreMyAppsViewController_orig_viewDidload) return;
    SideStoreMyAppsViewController_orig_viewDidload(self, cmd);
    
    UIImage *escapeImage = [UIImage systemImageNamed:@"escape"];
    UIBarButtonItem *escapeItem = [[UIBarButtonItem alloc] initWithImage:escapeImage
                                                                   style:UIBarButtonItemStylePlain
                                                                  target:self
                                                                  action:@selector(escapeButtonTapped:)];
        
    NSMutableArray* oldToolBarItems = [self.navigationItem.leftBarButtonItems mutableCopy];
    [oldToolBarItems addObject:escapeItem];
    self.navigationItem.leftBarButtonItems = oldToolBarItems;
}

void SideStoreMyAppsViewController_hook_escapeButtonTapped(UICollectionViewController* self, SEL cmd, id target) {
    [LCSharedUtils launchToGuestAppWithClassicMode:0];
}





/// Both builds and the iOS build, as one plain
/// string: the text the settings page's version
/// label shows (styled below) and copies.
static NSString* SSCombinedVersionPlainString(void)
{
    NSString* LCVersion = [NSString stringWithFormat:@"%@-%@",
                         NSUserDefaults.lcMainBundle.infoDictionary[@"CFBundleShortVersionString"],
                         NSUserDefaults.lcMainBundle.infoDictionary[@"LCVersionInfo"]];
    NSString* SSVersion = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    // SideStore stamps its own LCVersionInfo-style provenance
    // (SSVersionInfo, e.g. "Release (LiveContainerSupport/xxxxxxx)")
    // into its Info.plist at build time; mirror the LC line's
    // format when it is there.
    NSString* SSVersionInfo = [NSBundle.mainBundle objectForInfoDictionaryKey:@"SSVersionInfo"];
    if (SSVersionInfo.length) {
        SSVersion = [NSString stringWithFormat:@"%@-%@", SSVersion, SSVersionInfo];
    }
    NSString* osVersion = UIDevice.currentDevice.systemVersion;
    size_t size = 32;
    char iosBuild[32];
    sysctlbyname("kern.osversion", iosBuild, &size, NULL, 0);

    struct utsname systemInfo;
    uname(&systemInfo);

    return [NSString stringWithFormat:@"LC %@\nSS %@\niOS %@ (%s), %s", LCVersion, SSVersion, osVersion, iosBuild, systemInfo.machine];
}

/// The combined version string in the settings
/// version label's own styles (Ann 2026-11-30):
/// upstream floated these versions over every page
/// in a passthrough window pinned above the tab
/// bar; she ordered the window out and the versions
/// merged into the one label at the bottom of the
/// settings page instead — one line per app, plus
/// the iOS line, all centred. The colours follow
/// the light/dark mode: the first cut used fixed
/// white (inherited from the purple-page design),
/// which vanished on the de-purpled light
/// background — the text was there, just invisible.
static NSAttributedString* SSCombinedVersionString(void)
{
    NSArray<NSString*>* lines = [SSCombinedVersionPlainString() componentsSeparatedByString:@"\n"];
    NSMutableParagraphStyle* paragraphStyle = [NSMutableParagraphStyle new];
    paragraphStyle.alignment = NSTextAlignmentCenter;
    paragraphStyle.lineSpacing = 4;
    NSMutableAttributedString* fullString = [NSMutableAttributedString new];
    for (NSUInteger i = 0; i < lines.count; i++) {
        NSString* piece = i == 0 ? lines[i] : [@"\n" stringByAppendingString:lines[i]];
        BOOL isOSLine = i + 1 == lines.count;
        [fullString appendAttributedString:[[NSAttributedString alloc] initWithString:piece
            attributes:@{
                NSFontAttributeName: [UIFont systemFontOfSize:isOSLine ? 12 : 14],
                NSForegroundColorAttributeName: isOSLine ? UIColor.secondaryLabelColor
                    : [UIColor.labelColor colorWithAlphaComponent:0.85],
                NSParagraphStyleAttributeName: paragraphStyle
            }]];
    }
    return fullString;
}

static UILabel* SSSettingsVersionLabel(id settingsController)
{
    if (![settingsController respondsToSelector:@selector(versionLabel)]) {
        return nil;
    }
    return [settingsController valueForKey:@"versionLabel"];
}

/// The settings storyboard sizes the table footer for a
/// one-line version label, so the third line of the combined
/// string is clipped (the text copies fine, it just isn't
/// visible). Grow the footer to the height its content asks
/// for, mirroring the same fix inside SideStore for its own
/// two-line string; this runs after it and grows it once more.
static void SSGrowSettingsFooterToFitVersionLabel(id settingsController)
{
    if (![settingsController isKindOfClass:UITableViewController.class]) {
        return;
    }
    UITableView* tableView = ((UITableViewController*)settingsController).tableView;
    UIView* footerView = tableView.tableFooterView;
    if (!footerView) {
        return;
    }
    // Lay out once at the current width so the multi-line label
    // settles on the width it will actually get.
    [footerView layoutIfNeeded];
    CGSize fittingSize = [footerView systemLayoutSizeFittingSize:CGSizeMake(CGRectGetWidth(footerView.bounds), 0)
        withHorizontalFittingPriority:UILayoutPriorityRequired
        verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    if (fittingSize.height > CGRectGetHeight(footerView.frame) + 0.5) {
        CGRect frame = footerView.frame;
        frame.size.height = fittingSize.height;
        footerView.frame = frame;
        // Reassigning the footer makes the table pick up the new height.
        tableView.tableFooterView = footerView;
    }
}

void (*SideStoreSettingsViewController_orig_viewDidload)(id self, SEL cmd) = nil;
void SideStoreSettingsViewController_hook_viewDidload(id self, SEL cmd) {
    if (SideStoreSettingsViewController_orig_viewDidload) {
        SideStoreSettingsViewController_orig_viewDidload(self, cmd);
    }
    SSSettingsVersionLabel(self).attributedText = SSCombinedVersionString();
    SSGrowSettingsFooterToFitVersionLabel(self);
}

/// The label's tap-to-copy, re-pointed at the
/// combined text: the original copied only the
/// SideStore and iOS builds and restored the label
/// from its own (now unhooked) string builder, so
/// the feedback and the restore are mirrored here
/// with the merged text.
void SideStoreSettingsViewController_hook_copyVersionLabelTapped(id self, SEL cmd) {
    UIPasteboard.generalPasteboard.string = SSCombinedVersionPlainString();
    UILabel* versionLabel = SSSettingsVersionLabel(self);
    NSMutableParagraphStyle* paragraphStyle = [NSMutableParagraphStyle new];
    paragraphStyle.alignment = NSTextAlignmentCenter;
    NSMutableAttributedString* attributed = [[NSMutableAttributedString alloc]
        initWithString:@"Copied! "
        attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:14],
            NSForegroundColorAttributeName: [UIColor.labelColor colorWithAlphaComponent:0.85],
            NSParagraphStyleAttributeName: paragraphStyle
        }];
    [attributed appendAttributedString:[[NSAttributedString alloc]
        initWithString:@"✓"
        attributes:@{
            NSFontAttributeName: [UIFont systemFontOfSize:14],
            NSForegroundColorAttributeName: UIColor.systemGreenColor
        }]];
    versionLabel.attributedText = attributed;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        versionLabel.attributedText = SSCombinedVersionString();
    });
}


void installSideStoreHooks(void) {

    swizzleClassMethod(NSBundle.class, @selector(appbundleIdentifier), @selector(hook_appbundleIdentifier));
    swizzleClassMethod(NSBundle.class, @selector(storeAppBundleIdentifier), @selector(hook_storeAppBundleIdentifier));
    swizzle(NSBundle.class, @selector(altstoreAppGroup), @selector(hook_altstoreAppGroup));
    swizzleClassMethod(NSBundle.class, @selector(activeBundle), @selector(hook_activeBundle));
    swizzleClassMethod(NSBundle.class, @selector(baseAltStoreAppGroupID), @selector(hook_baseAltStoreAppGroupID));
    
    // replace altStoreSourceURL
    Method altStoreSourceURLMethod = class_getClassMethod(PrivClass(Source), @selector(altStoreSourceURL));
    method_setImplementation(altStoreSourceURLMethod, (IMP)SideStoreSource_hook_altStoreSourceURL);
    
    if (!NSUserDefaults.isLiveProcess) {
        // add escape button
        Method viewDidLoadMethod = class_getInstanceMethod(PrivClass(MyAppsViewController), @selector(viewDidLoad));
        SideStoreMyAppsViewController_orig_viewDidload = (void (*)(UICollectionViewController *, SEL))method_getImplementation(viewDidLoadMethod);
        method_setImplementation(viewDidLoadMethod, (IMP)SideStoreMyAppsViewController_hook_viewDidload);
        class_addMethod(PrivClass(MyAppsViewController), @selector(escapeButtonTapped:), (IMP)SideStoreMyAppsViewController_hook_escapeButtonTapped, "v@:@");
        
        // name both builds in the settings page's own
        // version label, at the bottom of that page —
        // no floating version window (Ann 2026-11-30).
        // The SwiftUI settings page builds its own footer
        // and cannot be reached by the label hooks below,
        // so the same combined string is also seeded into
        // the guest's defaults for it to show verbatim
        // (Ann 2026-12-01: the new page's footer showed
        // only the SideStore and iOS lines).
        [NSUserDefaults.standardUserDefaults setObject:SSCombinedVersionPlainString()
                                                forKey:@"vaeann.combinedVersionString"];
        Class settingsClass = objc_lookUpClass("SideStore.SettingsViewController");
        if (!settingsClass) {
            settingsClass = objc_lookUpClass("SettingsViewController");
        }
        Method settingsViewDidLoadMethod = settingsClass
            ? class_getInstanceMethod(settingsClass, @selector(viewDidLoad)) : nil;
        if (settingsViewDidLoadMethod) {
            SideStoreSettingsViewController_orig_viewDidload = (void (*)(id, SEL))method_getImplementation(settingsViewDidLoadMethod);
            method_setImplementation(settingsViewDidLoadMethod, (IMP)SideStoreSettingsViewController_hook_viewDidload);
        }
        Method copyVersionMethod = settingsClass
            ? class_getInstanceMethod(settingsClass, @selector(copyVersionLabelTapped)) : nil;
        if (copyVersionMethod) {
            method_setImplementation(copyVersionMethod, (IMP)SideStoreSettingsViewController_hook_copyVersionLabelTapped);
        }

        
    }
    

}
#pragma clang diagnostic pop

void ensureSideStoreHooksInstalled(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        installSideStoreHooks();
    });
}

void installSideStoreNotificationHooks(void) {
    swizzle(UNUserNotificationCenter.class,
            @selector(addNotificationRequest:withCompletionHandler:),
            @selector(lc_addNotificationRequest:withCompletionHandler:));
    swizzle(UNUserNotificationCenter.class,
            @selector(removePendingNotificationRequestsWithIdentifiers:),
            @selector(lc_removePendingNotificationRequestsWithIdentifiers:));
    swizzle(UNUserNotificationCenter.class,
            @selector(getNotificationSettingsWithCompletionHandler:),
            @selector(lc_getNotificationSettingsWithCompletionHandler:));
}
