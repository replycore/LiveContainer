import UIKit
import SwiftUI
import Intents
import UserNotifications

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")

        // Renewal-notification taps open the built-in SideStore guest
        // (see the UNUserNotificationCenterDelegate extension below).
        // No new permission is requested here; authorization is already
        // handled by the guest SideStore app.
        UNUserNotificationCenter.current().delegate = self
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit"){
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }

        // zh 式两件套保活：宿主侧装观察者；游客侧 dylib 按开关部署
        // （重装后不打开设置页也要部署到位）。宿主自加载时由
        // LCBootstrap 排除这个 dylib——宿主有本体保活，不需要它。
        CZFHostKeepAlive.shared.install()
        CZFHostKeepAlive.syncGuestModule(enabled: UserDefaults.standard.object(forKey: "LCKeepAliveEnabled") as? Bool ?? true)

        // 内置 SideStore 翻译插件的部署（仅二合一包带 base64 资源，
        // 独立版自动跳过）。
        LCBundledSideStoreTranslator.sync()

        return true
    }
    
    /// Background download events (resumable downloads, Ann
    /// 2026-11-24): when iOS relaunches the app to deliver a
    /// finished background download, hand the completion handler
    /// to DownloadHelper — it calls it once its session has
    /// delivered every pending event.
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        if identifier == DownloadHelper.backgroundSessionIdentifier {
            DownloadHelper.backgroundEventsCompletionHandler = completionHandler
        } else {
            completionHandler()
        }
    }

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        // The built-in SideStore guest sets itself as the notification
        // center delegate while it runs; re-assert ours when LC comes
        // back so renewal-notification taps keep opening the guest.
        UNUserNotificationCenter.current().delegate = self

        // 打开 LC 时自动续签（开关默认关，见 LCAutoRefresh）：到间隔
        // 就经工作流通道跑一次客容器 SS 的全部刷新。检查本身是轻量
        // 的（读几个共享默认值），刷新在后台任务里跑，不阻塞启动；
        // 冷启动与回到前台都会经过这里，间隔与失败退避由引擎节流。
        if #available(iOS 17.0, *) {
            Task { await LCAutoRefresh.checkAndRefreshIfNeeded() }
        }
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        self.window = (scene as? UIWindowScene)?.keyWindow
    }
    
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    // Foreground presentation matches the guest SideStore app's own
    // delegate (banner + sound), so renewal notices still show while
    // the user is in the LC app list.
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        defer { completionHandler() }
        let content = response.notification.request.content
        // Renewal completion notifications carry category
        // "sidestore-renewal" (set by the built-in SideStore's
        // CellularWorkflowCoordinator): tapping one opens the
        // built-in SideStore guest instead of the LC app list.
        // All other notifications fall through to the default
        // behavior (just open LC normally).
        guard content.categoryIdentifier == "sidestore-renewal"
            || (content.userInfo["openSideStore"] as? Bool) == true else {
            return
        }
        Task { @MainActor in
            // Already running in a multitask window: bring it forward,
            // exactly like tapping the app in the app list.
            let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
            if #available(iOS 16.0, *),
               let folderName = sideStoreApp.uiSelectedContainer?.folderName,
               MultitaskManager.isUsing(container: folderName) {
                var found = false
                if #available(iOS 16.1, *) {
                    found = MultitaskWindowManager.openExistingAppWindow(dataUUID: folderName)
                }
                if !found {
                    found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: folderName, from: nil)
                }
                if found { return }
            }
            // Not running: launch the built-in SideStore guest.
            LCUtils.openSideStore()
        }
    }
}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        newOptions!._setRequestFullscreen(UIScreen.main.bounds == self.keyWindow!.bounds)
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}
