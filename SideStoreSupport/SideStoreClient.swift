//
//  SideStoreClient.swift
//  SideStoreSupport
//
//  Created by s s on 2025/7/20.
//

import Foundation
import AppIntents
import OSLog

enum SideStoreIntentError: LocalizedError {
    case typeNotFound(String)
    case typeIsNotAppIntent(String)

    var errorDescription: String? {
        switch self {
        case .typeNotFound(let name):
            return String(format: ssLocalizedError("SideStore refresh intent type was not found: %@"), name)
        case .typeIsNotAppIntent(let name):
            return String(format: ssLocalizedError("SideStore type is not an AppIntent: %@"), name)
        }
    }
}

@available(iOS 17.0, *)
private func resolveType(_ mangledTypeName: String) throws -> any Any.Type {
    let bytes = Array(mangledTypeName.utf8)
    let resolvedType: Any.Type? = bytes.withUnsafeBufferPointer { buffer in
        guard let baseAddress = buffer.baseAddress else {
            return nil
        }

        // Swift exposes the runtime symbol swift_getTypeByMangledNameInContext
        // as _getTypeByMangledNameInContext. The name intentionally omits
        // the "$s" prefix, which is the form accepted for this module.
        return _getTypeByMangledNameInContext(
            baseAddress,
            UInt(buffer.count),
            genericContext: nil,
            genericArguments: nil
        )
    }

    guard let resolvedType else {
        throw SideStoreIntentError.typeNotFound(mangledTypeName)
    }

    return resolvedType
}

// MARK: - 蜂窝续签工作流的交接文件（与 SS 侧 CellularWorkflowHandoff 对应）
//
// 私有 Link 框架触发 intent 时带不了参数、带不回结构化结果，所以
// 入场券（continuation）与结果纸条都走 SS 的共享容器，格式与 SS 侧
// 约定一致（见 SS 仓库 CellularRenewalWorkflowIntents.swift）：
// - CellularWorkflowPendingRequest.json：{continuation, nonce}，
//   触发前由调用方写下，intent 取走（读完即删）。
// - CellularWorkflowLastResult.json：{nonce, kind, continuation,
//   cellularEnabled, finished, state, taskId, sequence, boolValue}，
//   intent 在结尾写下，调用方按 nonce 核对后读回。
//
// 目录定位的关键：写条子和读条子的代码永远与 SS 的 intent 跑在
// 同一个进程里（guest 进程 / LC 宿主进程内的在进程路径），所以直接
// 用本进程的 containerURL 解析候选 App Group——guest 进程里这个 API
// 被 LC 的 hook 重定向过，但写读两边走的是同一个 hook、结果一致；
// 宿主进程不碰这些文件，结果经 XPC 回调带回（见 RefreshHandler）。
@available(iOS 17.0, *)
enum CellularWorkflowSharedFiles
{
    private static let pendingFileName = "CellularWorkflowPendingRequest.json"
    private static let resultFileName = "CellularWorkflowLastResult.json"

    // 新字段带默认值：旧格式的结果纸条（没有 state / taskId /
    // sequence 三键）照常解得出，不会因为缺键整张读失败。
    private struct ResultNote: Decodable
    {
        var nonce: String?
        var kind: String
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
        var state: String = "running"
        var taskId: String = ""
        var sequence: Int = 0
        var boolValue: Bool
    }

    /// SS 共享目录的候选位置：LC 探测到的商店 App Group 优先，
    /// 再补上按团队号拼出的 SideStore / AltStore 两个组。
    static func candidateDirectories() -> [URL]
    {
        var groupIDs: [String] = []

        let detected = LCSharedUtils.appGroupID() ?? ""
        if !detected.isEmpty, detected != "Unknown"
        {
            groupIDs.append(detected)
        }

        let team = LCSharedUtils.teamIdentifier() ?? ""
        if !team.isEmpty
        {
            groupIDs.append("group.com.SideStore.SideStore.\(team)")
            groupIDs.append("group.com.rileytestut.AltStore.\(team)")
        }

        var seen = Set<String>()
        return groupIDs.compactMap { groupID in
            guard seen.insert(groupID).inserted else { return nil }
            return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        }
    }

    /// 把待执行入场券写进每个候选目录：SS 只会从它自己的共享目录
    /// 取，其余目录里的副本没人读，下次调用会整体覆写。
    static func writePending(continuation: String, nonce: String)
    {
        let payload: [String: String] = ["continuation": continuation, "nonce": nonce]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }

        for directory in self.candidateDirectories()
        {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: directory.appendingPathComponent(self.pendingFileName), options: [.atomic])
        }
    }

    /// 清掉所有候选目录里的旧结果纸条，防止读到上一次的。
    static func removeResultNote()
    {
        for directory in self.candidateDirectories()
        {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(self.resultFileName))
        }
    }

    /// 扫描候选目录，找 nonce 对得上的结果纸条（SS 只会在它自己的
    /// 共享目录里写，命中即唯一）。
    static func readResultNote(nonce: String) -> CellularWorkflowForwardResult?
    {
        for directory in self.candidateDirectories()
        {
            let url = directory.appendingPathComponent(self.resultFileName)
            guard let data = try? Data(contentsOf: url),
                  let note = try? JSONDecoder().decode(ResultNote.self, from: data),
                  note.nonce == nonce else { continue }

            return CellularWorkflowForwardResult(continuation: note.continuation,
                                                 cellularEnabled: note.cellularEnabled,
                                                 finished: note.finished,
                                                 boolValue: note.boolValue,
                                                 state: note.state,
                                                 taskId: note.taskId,
                                                 sequence: note.sequence)
        }
        return nil
    }
}

@available(iOS 17.0, *)
struct SideStoreIntentCaller {
    static let shared = SideStoreIntentCaller()
    
    // call this when a IntentContext already exists (when sidestore is loaded in LiveContainer itself)
    func callRefreshIntent(mangledTypeName: String) async throws {
        let resolvedType = try resolveType(mangledTypeName)
        guard let intentType = resolvedType as? any ProgressReportingIntent.Type else {
            throw SideStoreIntentError.typeIsNotAppIntent(mangledTypeName)
        }
        
        let intent = intentType.init()
        let _ = try await intent.perform()
    }
    
    // call this when a IntentContext already exists (when sidestore is loaded in LiveContainer itself)
    // Cellular workflow variant: the workflow intents are plain AppIntents
    // (not ProgressReportingIntent), and their parameters/results travel
    // through the shared-container handoff files instead of the call itself.
    func callCellularWorkflowIntent(identifier: String, mangledTypeName: String, continuation: String) async throws -> CellularWorkflowForwardResult {
        let nonce = UUID().uuidString
        CellularWorkflowSharedFiles.writePending(continuation: continuation, nonce: nonce)
        CellularWorkflowSharedFiles.removeResultNote()

        let resolvedType = try resolveType(mangledTypeName)
        guard let intentType = resolvedType as? any AppIntent.Type else {
            throw SideStoreIntentError.typeIsNotAppIntent(mangledTypeName)
        }

        let intent = intentType.init()
        let _ = try await intent.perform()

        guard let result = CellularWorkflowSharedFiles.readResultNote(nonce: nonce) else {
            throw NSError(domain: "SideStore", code: 1, userInfo: [NSLocalizedDescriptionKey: ssLocalizedError("SideStore workflow intent did not return a result.")])
        }
        return result
    }

    // Resolve and perform a cellular workflow intent DIRECTLY from the
    // Swift runtime, without the private Link runner (LNAppContext).
    // The Link runner resolves actions from the intent registry, which is
    // built from Metadata.appintents — and the packaging strip removes
    // the four workflow actions from the SideStore frameworks' metadata
    // (so Shortcuts resolves to the host proxies instead). On a cold
    // guest launch the registry therefore has no entry for them and the
    // Link runner fails with LNPerformActionErrorCodeActionNotFound; it
    // only works right after the SideStore app has run in the foreground
    // (in-process registration), which is why a reload made the shortcut
    // succeed exactly once and the next run failed again. The workflow
    // intents' perform() needs no IntentContext (it reads the continuation
    // from the handoff ticket and writes the result note), so resolving
    // the type straight from the runtime and calling perform() is
    // sufficient — and repeatable, with no dependency on the registry.
    // Unlike callCellularWorkflowIntent, this does NOT manage the handoff
    // files; the caller (performCellularWorkflowForReal) already wrote the
    // pending ticket with its own nonce and reads the result note itself.
    func performCellularWorkflowIntentDirect(mangledTypeName: String) async throws {
        let resolvedType = try resolveType(mangledTypeName)
        guard let intentType = resolvedType as? any AppIntent.Type else {
            throw SideStoreIntentError.typeIsNotAppIntent(mangledTypeName)
        }

        let intent = intentType.init()
        let _ = try await intent.perform()
    }

    // Resolve and perform the Refresh All Apps intent DIRECTLY from the
    // Swift runtime, without the private Link runner (LNAppContext).
    // The Link runner resolves actions from the intent registry, which
    // may have no entry for this intent on a cold guest launch, and
    // direct resolution needs no registry entry, as the cellular
    // workflow path already does via performCellularWorkflowIntentDirect.
    // The intent is a ProgressReportingIntent, so progress flows from
    // the intent's own progress via the KVO observation below.
    func performRefreshIntentDirect(mangledTypeName: String, progressCallback: @escaping (Double) -> Void) async throws {
        let resolvedType = try resolveType(mangledTypeName)
        guard let intentType = resolvedType as? any ProgressReportingIntent.Type else {
            throw SideStoreIntentError.typeIsNotAppIntent(mangledTypeName)
        }

        let intent = intentType.init()
        let observation = intent.progress.observe(\.fractionCompleted, options: [.new]) { _, change in
            if let fraction = change.newValue {
                progressCallback(fraction)
            }
        }
        defer { observation.invalidate() }
        let _ = try await intent.perform()
    }
}

// MARK: - 客容器侧工作流串行化
//
// 宿主原来用单槽保证同一时间只有一个工作流调用在跑，交接文件
// （入场券 + 结果纸条）才敢假设单飞。现在自动续签有了自己的宿
// 主等候位，手动与自动可能同时在宿主层在途——若同时进客容器，
// 后到的会盖掉先到的入场券（丢掉 "autoRefresh" 标记），结果纸
// 条也会串。所以客容器侧一次只跑一个 intent：后到的排队等前一
// 个跑完。宿主看门狗照常兜底（手动 35 秒、自动 120 秒）：超时
// 那路先报错，排队的任务仍会在轮到时跑完，结果按 nonce 回到已
// 离场的等候位——回调对不上就只更新纸条缓存，不会串到别人头上。
// 客容器侧的 Task 从不取消，所以用不响应取消的
// withCheckedContinuation 即可；客进程死掉时锁随进程一起消失，
// 真卡死时重启 LC（拉起新客进程）即恢复。
@available(iOS 17.0, *)
actor CellularWorkflowGuestSerializer {
    static let shared = CellularWorkflowGuestSerializer()

    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ work: @escaping () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await work()
    }

    private func acquire() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

@available(iOS 17.0, *)
@objc extension SideStoreClient {
    // Guest side of the cellular workflow forwarding: stash the pending
    // continuation for the intent about to run, resolve the intent type
    // directly from the Swift runtime and perform it (see
    // performCellularWorkflowIntentDirect: the private Link runner cannot
    // see the workflow intents because the packaging strip removes them
    // from the frameworks' Metadata.appintents, so it fails with
    // LNPerformActionErrorCodeActionNotFound on a cold guest launch),
    // then read the result note the intent left in the shared container
    // (same process, so containerURL resolves exactly like SideStore's
    // own altstoreSharedDirectory) and report the fields back over XPC.
    // Both paths now use direct resolution; progress flows from the
    // intent's own progress (see performRefreshIntentDirect).
    @objc(performCellularWorkflowForRealWithIdentifier:mangledTypeName:continuation:nonce:server:)
    func performCellularWorkflowForReal(identifier: String, mangledTypeName: String, continuation: String, nonce: String, server: any RefreshServer) {
        Task {
            // 串行化：一次只跑一个 intent（见上）。排队等到锁时，
            // 前一个调用的结果已按它自己的 nonce 回完，不会串。
            await CellularWorkflowGuestSerializer.shared.run {
                CellularWorkflowSharedFiles.writePending(continuation: continuation, nonce: nonce)
                CellularWorkflowSharedFiles.removeResultNote()
                do {
                    // identifier is kept for the XPC interface; resolution is
                    // by mangled type name only.
                    _ = identifier
                    try await SideStoreIntentCaller.shared.performCellularWorkflowIntentDirect(mangledTypeName: mangledTypeName)
                } catch {
                    // 失败路：没有结果纸条可读，新字段只能给保底值——
                    // 状态记 failed，会话标识与序号未知（空串 / 0）。
                    server.finishCellularWorkflow(withContinuation: continuation, cellularEnabled: true, finished: false, boolValue: false, state: "failed", taskId: "", sequence: 0, error: error.localizedDescription, nonce: nonce)
                    return
                }

                guard let result = CellularWorkflowSharedFiles.readResultNote(nonce: nonce) else {
                    server.finishCellularWorkflow(withContinuation: continuation, cellularEnabled: true, finished: false, boolValue: false, state: "failed", taskId: "", sequence: 0, error: ssLocalizedError("SideStore workflow intent did not return a result."), nonce: nonce)
                    return
                }
                server.finishCellularWorkflow(withContinuation: result.continuation, cellularEnabled: result.cellularEnabled, finished: result.finished, boolValue: result.boolValue, state: result.state, taskId: result.taskId, sequence: result.sequence, error: nil, nonce: nonce)
            }
        }
    }

    @objc(performRefreshForRealWithIdentifier:mangledTypeName:server:)
    func performRefreshForReal(identifier: String, mangledTypeName: String, server: any RefreshServer) {
        Task {
            do {
                // identifier is kept for the XPC interface; resolution is
                // by mangled type name only.
                _ = identifier
                try await SideStoreIntentCaller.shared.performRefreshIntentDirect(mangledTypeName: mangledTypeName) { fraction in
                    server.updateProgress(fraction)
                }
                server.finish(nil)
            } catch {
                server.finish(error.localizedDescription)
            }
        }
    }

}
