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
//   cellularEnabled, finished, boolValue}，intent 在结尾写下，
//   调用方按 nonce 核对后读回。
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

    private struct ResultNote: Decodable
    {
        var nonce: String?
        var kind: String
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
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
                                                 boolValue: note.boolValue)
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

    // call this when no IntentContext exists (when sidestore is loaded in LiveProcess)
    func callRefreshIntent2(identifier: String, mangledTypeName: String, progressCallback: (Progress)->Void ) async throws {
        try await withUnsafeThrowingContinuation { (c: UnsafeContinuation<(), any Error>) in
            let parent = PrivateIntentRunner.run(
                        identifier: identifier,
                        mangledTypeName: mangledTypeName
                    ) { result, error in
                        print("performAction result=\(String(describing: result)), " +
                              "error=\(String(describing: error))")
                        if let error {
                            c.resume(throwing: error)
                        } else {
                            c.resume()
                        }
                    }
            if let parent {
                progressCallback(parent)
            }
        }
    }
}

@available(iOS 17.0, *)
@objc extension SideStoreClient {
    // Guest side of the cellular workflow forwarding: stash the pending
    // continuation for the intent about to run, trigger it through the
    // private Link runner (which cannot carry parameters or results),
    // then read the result note the intent left in the shared container
    // (same process, so containerURL resolves exactly like SideStore's
    // own altstoreSharedDirectory) and report the fields back over XPC.
    @objc(performCellularWorkflowForRealWithIdentifier:mangledTypeName:continuation:nonce:server:)
    func performCellularWorkflowForReal(identifier: String, mangledTypeName: String, continuation: String, nonce: String, server: any RefreshServer) {
        Task {
            CellularWorkflowSharedFiles.writePending(continuation: continuation, nonce: nonce)
            CellularWorkflowSharedFiles.removeResultNote()
            do {
                try await SideStoreIntentCaller.shared.callRefreshIntent2(identifier: identifier, mangledTypeName: mangledTypeName) { _ in }
            } catch {
                server.finishCellularWorkflow(withContinuation: continuation, cellularEnabled: true, finished: false, boolValue: false, error: error.localizedDescription)
                return
            }

            guard let result = CellularWorkflowSharedFiles.readResultNote(nonce: nonce) else {
                server.finishCellularWorkflow(withContinuation: continuation, cellularEnabled: true, finished: false, boolValue: false, error: ssLocalizedError("SideStore workflow intent did not return a result."))
                return
            }
            server.finishCellularWorkflow(withContinuation: result.continuation, cellularEnabled: result.cellularEnabled, finished: result.finished, boolValue: result.boolValue, error: nil)
        }
    }

    @objc(performRefreshForRealWithIdentifier:mangledTypeName:server:)
    func performRefreshForReal(identifier: String, mangledTypeName: String, server: any RefreshServer) {
        Task {
            do {
                var obs: NSKeyValueObservation? = nil
                try await SideStoreIntentCaller.shared.callRefreshIntent2(identifier: identifier, mangledTypeName: mangledTypeName) { progress in
                    obs = progress.observe(\.fractionCompleted, options: [.new]) { progress, change in
                        if let newValue = change.newValue {
                            server.updateProgress(newValue)
                        }
                    }
                }
                obs?.invalidate()
                server.finish(nil)
            } catch {
                server.finish(error.localizedDescription)
            }
        }
    }

}
