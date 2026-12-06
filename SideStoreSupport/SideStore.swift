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
public func performIntentRefresh(identifier: String, mangledTypeName: String, intentProgress: Progress) async throws -> Bool {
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

// MARK: - 蜂窝续签工作流代理口
//
// 注意：Refresh All Apps 的代理口不在这里，也不在主应用里了。
// 主应用不再代理 Refresh All Apps：guest 侧的 RefreshAllIntent
// 只在客体（SideStoreApp.framework）里注册一次、独立提供，
// 主应用的 Info.plist 也不再声明它（见 .github/build_github.sh）。
// Wi-Fi 续签走工作流通道：主应用里的 RefreshAllAppsWorkflowIntent
// 代理口（LiveContainer/CellularWorkflowIntents.swift）经本文件
// 的 performCellularWorkflowIntent 转发到 guest 侧同名真口。
// 这里只留 RefreshAllAppsWidgetIntent（小组件用）。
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

// MARK: - 自动续签的工作流通道（不占单槽）
//
// 与 performCellularWorkflowIntent 同一条 XPC 路、同一客容器真口，
// 但结果不在共享的 workflowContinuation 单槽上等：自动续签跑在
// 打开 LC 时，若占了单槽，同一窗口里手动跑快捷指令就会撞上
// "Another cellular workflow task is in progress." 而失败。所以自
// 动续签走自己的等候位（runAutoRefreshWorkflow），回调按 nonce
// 路由回各自的等候方；客容器侧仍按 nonce 读写同一套交接文件，
// 但一次只跑一个 intent（见 SideStoreClient 的 guest 序列化）。
@available(iOS 17.0, *)
public func performAutoRefreshWorkflowIntent(identifier: String, mangledTypeName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
    if UserDefaults.isSideStore() {
        return try await SideStoreIntentCaller.shared.callCellularWorkflowIntent(identifier: identifier, mangledTypeName: mangledTypeName, continuation: continuation)
    } else {
        return try await RefreshHandler.shared.runAutoRefreshWorkflow(identifier: identifier, mangledName: mangledTypeName, continuation: continuation)
    }
}

/// 是否已有手动蜂窝工作流调用占着共享单槽。自动续签触发前查这个
/// 让路（那轮跳过、不记时间，下次打开再试），免得两边同时跑。
@available(iOS 17.0, *)
public func isCellularWorkflowInProgress() -> Bool {
    RefreshHandler.shared.isWorkflowBusy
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
    // 自动续签的等候位：与上面手动单槽平行。自动续签绝不占手动单槽，
    // 它的结果由 finishCellularWorkflow 按 nonce 路由到这里。
    var autoRefreshContinuation: UnsafeContinuation<CellularWorkflowForwardResult, any Error>? = nil
    var autoRefreshNonce: String? = nil
    /// 手动蜂窝工作流调用是否占着共享单槽（供自动续签触发前让路）。
    var isWorkflowBusy: Bool { workflowContinuation != nil }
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
    // 带回纸条字段。单次往返上限 35 秒：SS 侧「下一步」自己的轮询
    // 上限是 25 秒（continuePollTimeout），单步调用都落在这个上限
    // 内，35 秒 = 25 秒 + 10 秒调度余量；原来 120 秒太久——快捷
    // 指令约 30 秒就放弃了，单槽却一直占到 120 秒，30–120 秒窗口
    // 里的重试全撞上单槽保护。超时以 code 2 报错，代理口按各自语
    // 义兜底（下一步回旧纸条、结束回 false、检查回 false），绝不把
    // 快捷指令挂死。快捷指令超时/取消时宿主还会立刻收到取消通知
    // （onCancel），马上放掉单槽，不等看门狗。迟到的回调仍会刷新
    // 纸条缓存。自动续签走下面单独的 runAutoRefreshWorkflow（看门
    // 狗仍是 120 秒，那路跑的是整条刷新管线，没有 25 秒单步上限）。
    //
    // 等候位只取一次：客回调（XPC 队列）、看门狗（主队列）、取
    // 消 handler（任务线程）三路都可能 resume 同一个等候位，
    // 不加锁的「先判 nonce 再清空」会在线程交错时 double-resume
    // （UnsafeContinuation 重复 resume 直接 trap 崩宿主进程）。
    // take 只做判空+清空，不 resume、不 await，锁内不嵌套。
    private let waiterLock = NSLock()

    /// 取走仍属于 `nonce` 的手动单槽等候位（没有则返回 nil）。
    /// 拿到非 nil 的那一路负责 resume，别的路什么都不做。
    private func takeWorkflowContinuation(nonce: String) -> UnsafeContinuation<CellularWorkflowForwardResult, any Error>? {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard workflowNonce == nonce, let c = workflowContinuation else { return nil }
        workflowContinuation = nil
        workflowNonce = nil
        return c
    }

    /// 取走仍属于 `nonce` 的自动续签等候位（没有则返回 nil）。
    private func takeAutoRefreshContinuation(nonce: String) -> UnsafeContinuation<CellularWorkflowForwardResult, any Error>? {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard autoRefreshNonce == nonce, let c = autoRefreshContinuation else { return nil }
        autoRefreshContinuation = nil
        autoRefreshNonce = nil
        return c
    }

    /// 不问 nonce，取走当前手动单槽等候位（没有则返回 nil）。只
    /// 用于客进程已死的清理：那次调用的客已死，绝不可能再正常
    /// 回调，取走即让它以失败结束，单槽马上空出来给本次调用。
    private func takeWorkflowContinuationAny() -> UnsafeContinuation<CellularWorkflowForwardResult, any Error>? {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard let c = workflowContinuation else { return nil }
        workflowContinuation = nil
        workflowNonce = nil
        return c
    }

    /// 装上手动单槽等候位（槽空才装，返回 true；已被占返回 false）。
    /// 在 continuation 闭包里调，让「检查+装上」原子化：两路手动
    /// 调用可能都通过前面的早期检查、又都在等客进程拉起，若不
    /// 在这里再查一次，后装的会盖掉先装的等候位（先到的那次永远
    /// 等不到 resume）。装不上时调用方直接以单槽保护报错。
    private func installWorkflowContinuation(_ c: UnsafeContinuation<CellularWorkflowForwardResult, any Error>, nonce: String) -> Bool {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard workflowContinuation == nil else { return false }
        workflowContinuation = c
        workflowNonce = nonce
        return true
    }

    /// 同上，装自动续签等候位。
    private func installAutoRefreshContinuation(_ c: UnsafeContinuation<CellularWorkflowForwardResult, any Error>, nonce: String) -> Bool {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard autoRefreshContinuation == nil else { return false }
        autoRefreshContinuation = c
        autoRefreshNonce = nonce
        return true
    }

    /// 同上，取走自动续签等候位（客死清理用）。
    private func takeAutoRefreshContinuationAny() -> UnsafeContinuation<CellularWorkflowForwardResult, any Error>? {
        waiterLock.lock()
        defer { waiterLock.unlock() }
        guard let c = autoRefreshContinuation else { return nil }
        autoRefreshContinuation = nil
        autoRefreshNonce = nil
        return c
    }

    /// 确保客进程在运行且 XPC 已连上，供手动单槽与自动续签两路
    /// 共用。原来这段拉起逻辑只在 runCellularWorkflow 里（单槽
    /// 挡住了第二路，所以不会撞上）；现在两路都可能同时走到这
    /// 里：若另一路正在拉起，只等它（轮询 pid/连接，上限 120 秒），
    /// 绝不再拉第二个客进程。
    func ensureGuestRunning() async throws {
        if listener == nil {
            guard let listener = startAnonymousListener(self) else {
                throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
            }
            self.listener = listener
        }
        guard let listener = self.listener else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Failed to start XPC listener.")])
        }

        // 客进程还在跑就直接用。
        guard sideStorePid <= 0 || getpgid(sideStorePid) <= 0 else { return }

        // 另一路正在拉起：等它起来，别再拉一个。轮询上限 120 秒；
        // 超时即报错，调用方各自兜底（手动回超时错、自动记尝试）。
        if launchContinuation != nil {
            let deadline = Date().addingTimeInterval(120)
            while Date() < deadline {
                if sideStorePid > 0, getpgid(sideStorePid) > 0, client != nil { return }
                try await Task.sleep(nanoseconds: 250_000_000)
            }
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore failed to start in reasonable time")])
        }

        // launch SideStore if it's not running (same shape as startRefresh)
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
            // 客进程中断：两路等候位都以失败结束（take 加锁，
            // 与看门狗/客回调/取消互斥，恰好 resume 一次）。
            if let c = self.takeWorkflowContinuationAny() {
                c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
            }
            if let c = self.takeAutoRefreshContinuationAny() {
                c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
            }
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

    func runCellularWorkflow(identifier: String, mangledName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c = takeWorkflowContinuationAny() {
            // 客进程已死而等候位还在：让上一次调用以失败结束，
            // 单槽马上空出来给本次调用（take 加锁，恰好 resume 一次）。
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
        }

        if workflowContinuation != nil {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Another cellular workflow task is in progress.")])
        }

        try await ensureGuestRunning()

        let nonce = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { c in
                // 任务在挂起前已被取消（onCancel 已跑过、但那时等候
                // 位还没装上）：直接以取消结束，不占单槽。
                if Task.isCancelled {
                    c.resume(throwing: CancellationError())
                    return
                }
                // 原子装上（见 installWorkflowContinuation）：若另一
                // 路手动调用先装上了，这里直接报单槽保护，不盖掉它。
                guard installWorkflowContinuation(c, nonce: nonce) else {
                    c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Another cellular workflow task is in progress.")]))
                    return
                }
                // 看门狗 35 秒：客侧「下一步」轮询上限是 25 秒
                // （CellularWorkflowCoordinator.continuePollTimeout），
                // 单步 intent 调用（开始/下一步/结束）都落在这个
                // 上限内；35 秒 = 25 秒 + 10 秒调度余量。原来 120 秒
                // 太久：快捷指令约 30 秒就放弃了，单槽却一直占到
                // 120 秒，30–120 秒窗口里的重试全撞上单槽保护。
                // 现在槽最迟在快捷指令放弃后约 5 秒就空出来。
                DispatchQueue.main.asyncAfter(deadline: .now() + 35) {
                    if let c = self.takeWorkflowContinuation(nonce: nonce) {
                        c.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Cellular workflow intent timed out")]))
                    }
                }
                self.client?.runCellularWorkflowIntent(withIdentifier: identifier, mangledTypeName: mangledName, continuation: continuation, nonce: nonce)
            }
        } onCancel: {
            // 快捷指令超时/取消时宿主不会被另行通知——没有这个
            // handler，单槽要等到看门狗才释放。take 加锁，与看门
            // 狗/客回调互斥，恰好 resume 一次。
            if let c = self.takeWorkflowContinuation(nonce: nonce) {
                c.resume(throwing: CancellationError())
            }
        }
    }

    /// 自动续签的工作流通道：与 runCellularWorkflow 同一条 XPC 路、
    /// 同一个客容器真口，但结果不等在共享单槽上（见文件头的
    /// performAutoRefreshWorkflowIntent）。单独的等候位 + nonce 路由，
    /// 这样自动续签跑着的时候，手动快捷指令不会撞上单槽保护。
    /// 看门狗仍是 120 秒：这路跑的是整条刷新管线
    /// （RefreshAllAppsWorkflowIntent 没有 25 秒那样的单步上限，
    /// 管线跑多久就等多久，120 秒是客侧写明的兜底），不能按单步
    /// 的 35 秒收。客死/中断/取消的清理与手动路同款。
    func runAutoRefreshWorkflow(identifier: String, mangledName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
        if sideStorePid <= 0 || getpgid(sideStorePid) <= 0, let c = takeAutoRefreshContinuationAny() {
            c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Built-in SideStore quit unexpectedly")]))
        }

        try await ensureGuestRunning()

        let nonce = UUID().uuidString
        return try await withTaskCancellationHandler {
            try await withUnsafeThrowingContinuation { c in
                if Task.isCancelled {
                    c.resume(throwing: CancellationError())
                    return
                }
                guard installAutoRefreshContinuation(c, nonce: nonce) else {
                    c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Another cellular workflow task is in progress.")]))
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 120) {
                    if let c = self.takeAutoRefreshContinuation(nonce: nonce) {
                        c.resume(throwing: NSError(domain: "SideStore", code: 2, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("Cellular workflow intent timed out")]))
                    }
                }
                self.client?.runCellularWorkflowIntent(withIdentifier: identifier, mangledTypeName: mangledName, continuation: continuation, nonce: nonce)
            }
        } onCancel: {
            if let c = self.takeAutoRefreshContinuation(nonce: nonce) {
                c.resume(throwing: CancellationError())
            }
        }
    }

    func finishCellularWorkflow(withContinuation continuation: String, cellularEnabled: Bool, finished: Bool, boolValue: Bool, state: String, taskId: String, sequence: Int, error: String?, nonce: String) {
        // 先更新纸条缓存：就算等待方已经超时离场，迟到的结果也能让
        // 后续的 EntityQuery 与「下一步」超时兜底用上最新状态。
        if #available(iOS 17.0, *), error == nil, !continuation.isEmpty {
            storeCellularWorkflowStep(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished,
                                      state: state, taskId: taskId, sequence: sequence)
        }

        // 按 nonce 路由：回调属于发来这次调用的那一路（手动单槽
        // 或自动续签等候位）。刷新全部的结果纸条 continuation
        // 为空，分不清两路，只能靠 nonce。take 加锁，恰好 resume
        // 一次；两路都对不上就是迟到的回调，上面已更新缓存，直接丢弃。
        if let c = takeAutoRefreshContinuation(nonce: nonce) {
            if let error {
                c.resume(throwing: NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: error]))
            } else {
                c.resume(returning: CellularWorkflowForwardResult(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished, boolValue: boolValue,
                                                                  state: state, taskId: taskId, sequence: sequence))
            }
            return
        }

        guard let c = takeWorkflowContinuation(nonce: nonce) else {
            return
        }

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
