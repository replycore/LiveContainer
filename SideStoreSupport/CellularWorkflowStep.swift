//
//  CellularWorkflowStep.swift
//  SideStoreSupport
//
//  蜂窝续签工作流的 LC 侧「存储层」：转发结果 + 本侧纸条存档。
//
//  纸条实体（LCCellularRenewalWorkflowStep）、它的查询与四个代理口
//  的声明已经搬到主应用 target 的
//  LiveContainer/CellularWorkflowIntents.swift（2026-12-03 搬家）：
//  326 包实测，实体只住框架时，主应用的 extract.actionsdata 里它
//  出现 0 次——快捷指令的花名册登记不到，编辑器里点「步骤」没有
//  「接续标识」可选，运行时取属性回落成显示名「蜂窝续签步骤」。
//  实体必须由主应用二进制自己声明（SS 独立版就是把实体摆在应用
//  本体里，从没出过这事）。搬家后本文件只留两样：
//  - CellularWorkflowForwardResult：一次转发调用带回的结果；
//  - 纸条存档：实体住在主应用、存档住框架，两边靠下面三个存取
//    函数对接（存档要用的 LCSharedUtils 只在框架的桥接头里可见，
//    而且存盘位置与格式保持原样，老存档文件继续可读）。
//
//  与 SS 侧 CellularRenewalWorkflowStep 的对应关系（2026-12-03 修订，
//  2026-12-04 补三字段）：
//  - 必须一字不差的：实体的显示名（蜂窝续签步骤）、六个属性的名字与
//    中文标题（continuation/接续标识、cellularEnabled/开启蜂窝、
//    finished/已结束、state/状态、taskId/任务标识、sequence/序号）。
//    快捷指令里对纸条字段的引用靠属性名对上。
//  - 必须不同的：Swift 类型名。二合一包里同时住着 SS 宾客侧的
//    CellularRenewalWorkflowStep（模块 SideStore）与本镜像，326 前
//    同名时应用级元数据按简单名合并、名字被宾客侧抢注（325 真机
//    日志实锤）。本镜像改名 LCCellularRenewalWorkflowStep 且搬进主
//    应用后，类型身份唯一、登记落点明确。SS 侧改字段时实体那边
//    仍须同步改字段。
//
//  三个新字段（2026-12-04，SS 侧协调器新增，本侧原样透传、不解读）：
//  - state：具名阶段，"running" / "dataOffRequested" / "dataOnRequested" /
//    "succeeded" / "failed" / "interrupted"，由 SS 侧协调器定值；
//  - taskId：一次会话的 UUID，与 continuation 不同；
//  - sequence：本纸条在会话内的序号（宣布开关请求的编号，首张为 0）。
//

import Foundation

/// 一次转发调用带回来的结果：纸条六字段 + Bool 口（检查/结束）的返回值。
public struct CellularWorkflowForwardResult
{
    public var continuation: String
    public var cellularEnabled: Bool
    public var finished: Bool
    public var state: String
    public var taskId: String
    public var sequence: Int
    public var boolValue: Bool

    public init(continuation: String, cellularEnabled: Bool, finished: Bool, boolValue: Bool,
                state: String = "running", taskId: String = "", sequence: Int = 0)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
        self.state = state
        self.taskId = taskId
        self.sequence = sequence
        self.boolValue = boolValue
    }
}

// MARK: - 本侧纸条存档的对外存取（主应用 target 的实体查询与代理口用）

/// 存一张纸条（代理口每次拿到新纸条都会存一份，RefreshHandler 收到
/// guest 迟到的结果回调时也会存）。新字段有默认值：老调用方只传
/// 前三字段时，存为「还在跑」的会话。
@available(iOS 17.0, *)
public func storeCellularWorkflowStep(continuation: String, cellularEnabled: Bool, finished: Bool,
                                      state: String = "running", taskId: String = "", sequence: Int = 0)
{
    CellularWorkflowStepCache.shared.store(continuation: continuation, cellularEnabled: cellularEnabled, finished: finished,
                                           state: state, taskId: taskId, sequence: sequence)
}

/// 按接续标识取回存档的纸条（boolValue 恒为 false，存档不记这一位）。
@available(iOS 17.0, *)
public func cachedCellularWorkflowStep(forContinuation continuation: String) -> CellularWorkflowForwardResult?
{
    guard let record = CellularWorkflowStepCache.shared.step(forContinuation: continuation) else { return nil }
    return CellularWorkflowForwardResult(continuation: continuation,
                                         cellularEnabled: record.cellularEnabled,
                                         finished: record.finished,
                                         boolValue: false,
                                         state: record.state,
                                         taskId: record.taskId,
                                         sequence: record.sequence)
}

/// 取回全部存档纸条（供实体查询的 suggestedEntities）。
@available(iOS 17.0, *)
public func allCachedCellularWorkflowSteps() -> [CellularWorkflowForwardResult]
{
    return CellularWorkflowStepCache.shared.allSteps().map {
        CellularWorkflowForwardResult(continuation: $0.continuation,
                                      cellularEnabled: $0.cellularEnabled,
                                      finished: $0.finished,
                                      boolValue: false,
                                      state: $0.state,
                                      taskId: $0.taskId,
                                      sequence: $0.sequence)
    }
}

// MARK: - 本侧纸条存档（内存 + 落盘）

/// 代理口每次拿到纸条就存一份，供 EntityQuery 解析快捷指令手里的
/// Step 引用，也供「下一步」转发超时时回一张「还在干」的旧纸条，
/// 不把指令挂死。
///
/// 为什么必须落盘：快捷指令取纸条属性时走 EntityQuery，来查的进程
/// 不一定是刚跑完 Begin 的那个进程（宿主进程被系统回收后重拉是常
/// 态）。只存内存时新进程里查无此纸条，快捷指令取不到「接续标识」
/// 就退化成显示名——SS 侧同理，其查询背后是落盘的会话存档，所以
/// 独立版从没出过这事。落盘位置取 LC 自己的 App Group 容器（宿主
/// 进程可直读），取不到时退到本进程文档目录。
@available(iOS 17.0, *)
final class CellularWorkflowStepCache: @unchecked Sendable
{
    static let shared = CellularWorkflowStepCache()

    // 新字段带默认值：老存档文件（CellularWorkflowSteps.json）里没
    // 有这三个键时，合成的 Decodable 初始化用默认值补上，旧文件
    // 照常读得出，不会整盘丢掉。
    struct StoredStep: Codable
    {
        var cellularEnabled: Bool
        var finished: Bool
        var state: String = "running"
        var taskId: String = ""
        var sequence: Int = 0
    }

    struct StepRecord
    {
        var continuation: String
        var cellularEnabled: Bool
        var finished: Bool
        var state: String
        var taskId: String
        var sequence: Int
    }

    private let lock = NSLock()
    private var stepsByContinuation: [String: StoredStep] = [:]
    private var didLoadFromDisk = false

    private init() {}

    // MARK: 落盘

    private var storageFileURL: URL? {
        if let groupID = LCSharedUtils.appGroupID(), !groupID.isEmpty, groupID != "Unknown",
           let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
        {
            return container.appendingPathComponent("CellularWorkflowSteps.json")
        }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("CellularWorkflowSteps.json")
    }

    /// 必须在 lock 内调用。把落盘的纸条并进内存（只补内存里没有的，
    /// 内存里的更新，不让旧存档盖掉）。
    private func loadFromDiskIfNeededLocked()
    {
        guard !self.didLoadFromDisk else { return }
        self.didLoadFromDisk = true

        guard let url = self.storageFileURL,
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: StoredStep].self, from: data) else { return }

        for (continuation, record) in stored where self.stepsByContinuation[continuation] == nil
        {
            self.stepsByContinuation[continuation] = record
        }
    }

    /// 必须在 lock 内调用。写盘失败不致命：内存缓存仍在，本进程内的
    /// 解析不受影响，只是跨进程解析退化回旧行为。
    private func persistLocked()
    {
        guard let url = self.storageFileURL else { return }

        if let data = try? JSONEncoder().encode(self.stepsByContinuation)
        {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic])
        }
    }

    // MARK: 存取

    func store(continuation: String, cellularEnabled: Bool, finished: Bool,
               state: String = "running", taskId: String = "", sequence: Int = 0)
    {
        self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            self.stepsByContinuation[continuation] = StoredStep(cellularEnabled: cellularEnabled, finished: finished,
                                                                state: state, taskId: taskId, sequence: sequence)
            self.persistLocked()
        }
    }

    func step(forContinuation continuation: String) -> StepRecord?
    {
        return self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            guard let record = self.stepsByContinuation[continuation] else { return nil }
            return StepRecord(continuation: continuation, cellularEnabled: record.cellularEnabled, finished: record.finished,
                              state: record.state, taskId: record.taskId, sequence: record.sequence)
        }
    }

    func allSteps() -> [StepRecord]
    {
        return self.lock.withLock {
            self.loadFromDiskIfNeededLocked()
            return self.stepsByContinuation.map { StepRecord(continuation: $0.key, cellularEnabled: $0.value.cellularEnabled, finished: $0.value.finished,
                                                             state: $0.value.state, taskId: $0.value.taskId, sequence: $0.value.sequence) }
        }
    }
}
