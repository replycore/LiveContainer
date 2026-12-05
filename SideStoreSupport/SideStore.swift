//
//  SideStore.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import UserNotifications

/// 框架内抛给快捷指令的错误文案：按框架自带本地化目录取中文。
/// 不用 Bundle.main——跑这段代码的宿主进程可能是主应用，也可能是扩展。
func ssLocalizedError(_ key: String) -> String {
    NSLocalizedString(key, bundle: Bundle(for: RefreshHandler.self), comment: "")
}

func ssLocalizedError(format key: String, _ args: CVarArg...) -> String {
    String(format: NSLocalizedString(key, bundle: Bundle(for: RefreshHandler.self), comment: ""), arguments: args)
}

@available(iOS 17.0, *)
func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws -> Bool {
    intentProgress.totalUnitCount = 100
    if UserDefaults.isSideStore() {
        try await SideStoreIntentCaller.shared.callRefreshIntent(mangledTypeName: mangledTypeName)
        return true
    } else {
        RefreshHandler.shared.progress = intentProgress
        return try await RefreshHandler.shared.startRefresh(identifier: identifier, mangledName: mangledTypeName)
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsWidgetIntent: AppIntent, ProgressReportingIntent
{
    public static var title: LocalizedStringResource { "Refresh Apps via Widget" }
    public static var isDiscoverable: Bool { false } // Don't show in Shortcuts or Spotlight.
    
    public init() {}
    
    public func perform() async throws -> some IntentResult
    {
        _ = try await performIntentRefresh(identifier: "RefreshAllAppsWidgetIntent", mangledTypeName: "9SideStore26RefreshAllAppsWidgetIntentV", intentProgress: progress)
        return .result()
    }
}

@available(iOS 17.0, *)
public struct RefreshAllAppsIntent: AppIntent, CustomIntentMigratedAppIntent, PredictableIntent, ProgressReportingIntent, ForegroundContinuableIntent
{
    public static let intentClassName = "RefreshAllIntent"
    
    public static var title: LocalizedStringResource = "Refresh All Apps"
    public static var description = IntentDescription("Refreshes your sideloaded apps to prevent them from expiring.")
    
    public init() {}
    
    public static var parameterSummary: some ParameterSummary {
        Summary("Refresh All Apps")
    }
    
    public static var predictionConfiguration: some IntentPredictionConfiguration {
        IntentPrediction {
            DisplayRepresentation(
                title: "Refresh All Apps",
                subtitle: ""
            )
        }
    }
    
    public func perform() async throws -> some IntentResult & ProvidesDialog
    {
        let finished = try await performIntentRefresh(identifier: "RefreshAllIntent", mangledTypeName: "9SideStore20RefreshAllAppsIntentV", intentProgress: progress)
        return .result(dialog: finished ? "All apps have been refreshed." : "Refresh continues in the background.")
    }

}

// MARK: - 蜂窝续签工作流代理口
//
// SS 侧四个真口在 SS 仓库实现（CellularRenewalWorkflowIntents.swift），
// 二合一里快捷指令看不见它们，所以 LC 名下摆四个同名代理口转发：
// 入场券（continuation）经 XPC 控制通道带进 guest，结果纸条由 guest
// 侧经共享容器交接后、再经 XPC 回调带回（见 RefreshHandler 的
// runCellularWorkflow 与 SideStoreClient 的 performCellularWorkflowForReal）。
// 显示名、参数名与 SS 侧一字不差，已搭好的指令换到二合一继续可用。
// 四个代理口与纸条实体的声明在主应用 target 的
// LiveContainer/CellularWorkflowIntents.swift：实体必须由主应用
// 二进制自己声明，主应用的 AppIntents 花名册才登记得到（326 教训，
// 见该文件头）。本文件只留转发入口与 RefreshHandler。

@available(iOS 17.0, *)
public func performCellularWorkflowIntent(identifier: String, mangledTypeName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
    if UserDefaults.isSideStore() {
        return try await SideStoreIntentCaller.shared.callCellularWorkflowIntent(identifier: identifier, mangledTypeName: mangledTypeName, continuation: continuation)
    } else {
        return try await RefreshHandler.shared.runCellularWorkflow(identifier: identifier, mangledName: mangledTypeName, continuation: continuation)
    }
}

class RefreshHandler: NSObject, RefreshServer {
    var c: UnsafeContinuation<Bool, any Error>? = nil
    // When the refresh request was sent to the guest; used to tell a
    // genuine guest completion apart from the guest's early return
    // (see finish(_:)). Nilled out at every resume site so a late
    // finish() is a no-op.
    var refreshSentAt: Date? = nil
    var workflowContinuation: UnsafeContinuation<CellularWorkflowForwardResult, any Error>? = nil
    var workflowNonce: String? = nil
    var launchContinuation: UnsafeContinuation<(), any Error>? = nil
    var progress: Progress? = nil
    var listener: NSXPCListener? = nil
    var sideStorePid: Int32 = 0
    var client: RefreshClient? = nil
    var ext: NSExtension? = nil
    
    static var shared = RefreshHandler()
    
    // Returns true when the guest reported a genuine finish, false
    // when the host resumed early on its own budget (the refresh keeps
    // running in the guest; the armed notification reports the outcome).
    // Single overall budget of 20s from entry, measured against the
    // same clock the guest intent uses, so the host return plus the
    // guest's ~20s early return stay well inside Shortcuts' ~30s window.
    func startRefresh(identifier: String, mangledName: String) async throws -> Bool {
        let hostDeadline = Date().addingTimeInterval(20)

        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
            self.c = nil
            self.refreshSentAt = nil
        }
        
        if c != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Another refresh task is in progress.")])
        }
        
        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
        }

        // launch SideStore if it's not running
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            // 书签拿不到绝不能强制解包崩溃（原写法会让冷跑直接崩掉宿主进程）：走现成的 throws 通道把错误交回快捷指令，底层原因 bookmarkForURL 已记日志。
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法为内置 SideStore 创建数据目录书签，快捷指令无法继续。请先在 LiveContainer 里打开一次内置 SideStore 后再重试；若仍失败，请重新安装 LiveContainer+SideStore。"])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Unable to locate LiveProcess bundle. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use PlumeImpactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.")])
            }
            
            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError(format: "Failed to start extension %@. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.", "\(error)")])
            }
            guard let ext else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start extension.")])
            }
            self.ext = ext
            
            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
                self.c = nil
                self.refreshSentAt = nil
                self.sideStorePid = 0
                self.launchContinuation = nil
            }
            
            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)
            
            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                // The cold guest launch can take longer than the 20s host
                // budget (extension start + AppDelegate + up to 5s boot
                // gate). Give the launch the same 300s the cellular path
                // allows, instead of throwing at 20s and killing the
                // guest before it can report finishedLaunching. The
                // overall return is still bounded by hostDeadline below,
                // so once the guest is up the host returns early.
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore failed to start in reasonable time")]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }
        self.refreshSentAt = Date()
        self.client?.refreshAllApps(withIdentifier: identifier, mangledTypeName: mangledName)
        
        // The guest normally finishes well inside Shortcuts' limit, but if
        // it never calls finish (crashed, or the intent hung), do not wait
        // forever: resume early with false instead of throwing, so the
        // shortcut returns a background-continuation dialog and the
        // guest's armed notification reports the real outcome. Bounded
        // by whatever is left of the 20s host budget.
        return try await withUnsafeThrowingContinuation { c in
            self.c = c
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, hostDeadline.timeIntervalSinceNow)) {
                if let c = self.c {
                    c.resume(returning: false)
                    self.c = nil
                    self.refreshSentAt = nil
                }
            }
        }
        
    }
    
    // MARK: 蜂窝续签工作流转发
    //
    // 与 startRefresh 平行的一条路：确保 guest 在运行后，经 XPC 把
    // 入场券带给 guest 侧跑对应的真口，等 finishCellularWorkflow 回调
    // 带回纸条字段。单次往返上限 120 秒（SS 侧「下一步」自己的轮询
    // 上限是 25 秒，120 秒留足了 Link 执行与进程调度的余量，又远低于
    // startRefresh 的 300 秒拉起上限）；超时以 code 2 报错，代理口
    // 按各自语义兜底（下一步回旧纸条、结束回 false、检查回 false），
    // 绝不把快捷指令挂死。迟到的回调仍会刷新纸条缓存。
    func runCellularWorkflow(identifier: String, mangledName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c = workflowContinuation {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
            self.workflowContinuation = nil
            self.workflowNonce = nil
        }

        if workflowContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Another cellular workflow task is in progress.")])
        }

        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
        }

        // launch SideStore if it's not running (same shape as startRefresh)
        if (sideStorePid <= 0 || getpgid(sideStorePid) <= 0) && launchContinuation == nil {
            let lcHome = String(cString:getenv("LC_HOME_PATH"))
            let sideStoreHomeURL = URL(fileURLWithPath: lcHome).appendingPathComponent("Documents/SideStore")
            // 书签拿不到绝不能强制解包崩溃（原写法会让冷跑直接崩掉宿主进程）：走现成的 throws 通道把错误交回快捷指令，底层原因 bookmarkForURL 已记日志。
            guard let bookmarkData = bookmarkForURL(sideStoreHomeURL) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法为内置 SideStore 创建数据目录书签，快捷指令无法继续。请先在 LiveContainer 里打开一次内置 SideStore 后再重试；若仍失败，请重新安装 LiveContainer+SideStore。"])
            }

            // start LiveProcess
            let extensionItem = NSExtensionItem()
            extensionItem.userInfo = [
                "selected": "builtinSideStore",
                "bookmarks": [bookmarkData],
                "endpoint": listener.endpoint
            ]

            guard let liveProcessURL = UserDefaults.lcMainBundle().builtInPlugInsURL?.appendingPathComponent("LiveProcess.appex"),
                  let liveProcessBundle = Bundle(url: liveProcessURL)
            else {
                NSLog("Unable to locate LiveProcess bundle")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Unable to locate LiveProcess bundle. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use PlumeImpactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.")])
            }

            var ext : NSExtension?
            do {
                ext = try NSExtension(identifier: liveProcessBundle.bundleIdentifier)
            } catch {
                NSLog("Failed to start extension \(error)")
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError(format: "Failed to start extension %@. To use the Refresh All Apps shortcut, reinstall LiveContainer+SideStore with LiveProcess installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.", "\(error)")])
            }
            guard let ext else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start extension.")])
            }
            self.ext = ext

            ext.setRequestInterruptionBlock { uuid in
                self.c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
                self.c = nil
                self.workflowContinuation?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
                self.workflowContinuation = nil
                self.workflowNonce = nil
                self.sideStorePid = 0
                self.launchContinuation = nil
            }

            let uuid = await ext.beginRequest(withInputItems: [extensionItem])
            sideStorePid = ext.pid(forRequestIdentifier: uuid)

            try await withUnsafeThrowingContinuation { c in
                self.launchContinuation = c
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    if let c = self.launchContinuation {
                        c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore failed to start in reasonable time")]))
                        self.launchContinuation = nil
                        ext._kill(9)
                    }
                }
            }
        }

        let nonce = UUID().uuidString
        return try await withUnsafeThrowingContinuation { c in
            self.workflowContinuation = c
            self.workflowNonce = nonce
            DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                if self.workflowNonce == nonce, let c = self.workflowContinuation {
                    c.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Cellular workflow intent timed out")]))
                    self.workflowContinuation = nil
                    self.workflowNonce = nil
                }
            }
            self.client?.runCellularWorkflowIntent(withIdentifier: identifier, mangledTypeName: mangledName, continuation: continuation, nonce: nonce)
        }
    }

    func finishCellularWorkflow(withContinuation continuation: String, cellularEnabled: Bool, finished: Bool, boolValue: Bool, state: String, taskId: String, sequence: Int, error: String?) {
        // 先更新纸条缓存：就算等待方已经超时离场，迟到的结果也能让
        // 后续的 EntityQuery 与「下一步」超时兜底用上最新状态。
        if #available(iOS 17.0, *), error == nil, !continuation.isEmpty {
            storeCellularWorkflowStep(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished,
                                      state: state, taskId: taskId, sequence: sequence)
        }

        guard let c = workflowContinuation else {
            return
        }
        workflowContinuation = nil
        workflowNonce = nil

        if let error {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
        } else {
            c.resume(returning: CellularWorkflowForwardResult(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished, boolValue: boolValue,
                                                              state: state, taskId: taskId, sequence: sequence))
        }
    }

    func updateProgress(_ value: Double) {
        progress?.completedUnitCount = Int64(value*100)
    }
    
    func finish(_ error: String?) {
        if let error {
            c?.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            c = nil
        } else {
            // Tell a genuine guest completion apart from the guest's
            // early return: the guest returns early ~20s after its own
            // perform() entry when the refresh is still running, and
            // finish() is also how it reports a genuine completion.
            // A finish within ~18s of sending the request is genuine
            // (allowing ~1-2s of XPC skew against the guest's 20s
            // deadline); anything later is the early return, and the
            // armed notification carries the real outcome.
            let genuinelyFinished: Bool
            if let sentAt = refreshSentAt {
                genuinelyFinished = Date().timeIntervalSince(sentAt) < 18
            } else {
                genuinelyFinished = false
            }
            refreshSentAt = nil
            c?.resume(returning: genuinelyFinished)
            c = nil
        }
    }
    
    func onConnection(_ connection: NSXPCConnection!) {
        connection.remoteObjectInterface = NSXPCInterface(with: RefreshClient.self)
        client = connection.remoteObjectProxy as? RefreshClient
    }
    
    func finishedLaunching() {
        launchContinuation?.resume()
        launchContinuation = nil
    }

    func add(_ request: UNNotificationRequest) {
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                NSLog("Failed to add SideStore notification: \(error)")
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }
    
}
