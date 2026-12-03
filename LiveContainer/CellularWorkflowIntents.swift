//
//  CellularWorkflowIntents.swift
//  LiveContainer
//
//  蜂窝续签工作流的 LC 侧「露面层」：纸条实体 + 四个代理口。
//
//  为什么这份声明必须住在主应用 target（2026-12-03 搬家）：它们原
//  先住在 SideStoreSupport 框架里，326 包实测——框架自己的
//  extract.actionsdata 里实体齐全，但主应用的 extract.actionsdata
//  里 LCCellularRenewalWorkflowStep 出现 0 次，快捷指令的花名册
//  登记不到它：编辑器里点「步骤」没有「接续标识」可选，运行时取
//  属性回落成显示名「蜂窝续签步骤」，Continue 拿着这四个字找不到
//  会话（325/326 两轮真机日志实锤）。实体与代理口改由主应用二进
//  制自己声明后，主应用元数据必然收录——SS 独立版就是这个摆法
//  （实体在应用本体里），从没出过这事。
//
//  分工：本文件只管声明与组装返回值；转发（XPC + 入场券/结果纸
//  条交接）在框架的 performCellularWorkflowIntent，纸条存档（内
//  存 + 落盘）在框架的 CellularWorkflowStep.swift，两边靠它公开
//  的三个存取函数对接。
//
//  与 SS 侧真口的对应：类名、显示名、参数名与 SS 侧一字不差，
//  已搭好的快捷指令继续可用；指令文件里不存实体类型名、字段
//  只按属性名绑，所以这次搬家（类型换模块）不需要重搭指令。
//
//  显示文案走本地化目录：代码里只写英文键，中文在
//  Resources/Localizable.xcstrings 里取，不直接写中文串。
//

import AppIntents
import Foundation
import SideStoreSupport

// MARK: - Step 实体（递给快捷指令的纸条，镜像 SS 侧同名实体）

@available(iOS 17.0, *)
struct LCCellularRenewalWorkflowStep: AppEntity
{
    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        return "Cellular Renewal Step"
    }

    static var defaultQuery = LCCellularRenewalWorkflowStepQuery()

    // 接续标识同时就是实体的 id：快捷指令靠它把同一次会话串起来。
    var id: String { self.continuation }

    @Property(title: "Continuation")
    var continuation: String

    @Property(title: "Cellular Enabled")
    var cellularEnabled: Bool

    @Property(title: "Finished")
    var finished: Bool

    var displayRepresentation: DisplayRepresentation {
        return DisplayRepresentation(title: "Cellular Renewal Step")
    }

    init(continuation: String, cellularEnabled: Bool, finished: Bool)
    {
        self.continuation = continuation
        self.cellularEnabled = cellularEnabled
        self.finished = finished
    }

    init(result: CellularWorkflowForwardResult)
    {
        self.init(continuation: result.continuation, cellularEnabled: result.cellularEnabled, finished: result.finished)
    }
}

@available(iOS 17.0, *)
struct LCCellularRenewalWorkflowStepQuery: EntityQuery
{
    func entities(for identifiers: [LCCellularRenewalWorkflowStep.ID]) async throws -> [LCCellularRenewalWorkflowStep]
    {
        // 宿主进程读不到 guest 的会话存档，纸条只能来自本侧的纸条存档
        // （在框架里，内存 + 落盘两级，落盘保证换个进程来查也查得到
        // ——与 SS 侧查询背后有落盘会话存档是同一个道理）。
        return identifiers.compactMap { continuation in
            cachedCellularWorkflowStep(forContinuation: continuation).map { LCCellularRenewalWorkflowStep(result: $0) }
        }
    }

    func suggestedEntities() async throws -> [LCCellularRenewalWorkflowStep]
    {
        return allCachedCellularWorkflowSteps().map { LCCellularRenewalWorkflowStep(result: $0) }
    }
}

// MARK: - 四个代理口（转发到 guest 侧的 SS 真口）

/// 转发超时在 RefreshHandler 里以 domain "SideStore" / code 2 报错。
private func isCellularWorkflowTimeout(_ error: Error) -> Bool {
    let nsError = error as NSError
    return nsError.domain == "SideStore" && nsError.code == 2
}

@available(iOS 17.0, *)
struct RequiresCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "Check Renewal Network"
    static var description = IntentDescription("Check whether cellular renewal is needed: returns true when cellular renewal is enabled and there is currently no Wi-Fi.")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "RequiresCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore37RequiresCellularRenewalWorkflowIntentV", continuation: "")
            return .result(value: result.boolValue)
        } catch {
            if isCellularWorkflowTimeout(error) {
                // 超时先重试一次：冷启动拉起 guest 可能只是慢。
                // 再超时回「真」往蜂窝方向失败，至少让指令去试 Begin；
                // 回「假」会走 Wi-Fi 分支，那条分支没有工作流会话，
                // 管线开关回退到打开链接，锁屏下打不开，必报 InvalidVPN。
                do {
                    let retry = try await performCellularWorkflowIntent(identifier: "RequiresCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore37RequiresCellularRenewalWorkflowIntentV", continuation: "")
                    return .result(value: retry.boolValue)
                } catch {
                    if isCellularWorkflowTimeout(error) {
                        NSLog("[CellularWorkflow] Requires forwarding timed out twice, failing toward cellular (true)")
                        return .result(value: true)
                    }
                    throw error
                }
            }
            throw error
        }
    }
}

@available(iOS 17.0, *)
struct BeginCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "Begin Cellular Renewal"
    static var description = IntentDescription("Start a cellular renewal workflow and return the first step note.")
    static var openAppWhenRun = false

    func perform() async throws -> some IntentResult & ReturnsValue<LCCellularRenewalWorkflowStep>
    {
        // SS 侧 Begin 只点火、立刻返回纸条，转发层同样不等管线干完。
        do {
            return .result(value: try await beginStep())
        } catch {
            // 超时重试一次：冷启动拉起 guest 可能只是慢。绝不降级成
            // 假纸条——根本还没有会话，假纸条只会让指令空转。
            if isCellularWorkflowTimeout(error) {
                NSLog("[CellularWorkflow] Begin forwarding timed out, retrying once")
                return .result(value: try await beginStep())
            }
            throw error
        }
    }

    private func beginStep() async throws -> LCCellularRenewalWorkflowStep
    {
        let result = try await performCellularWorkflowIntent(identifier: "BeginCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore34BeginCellularRenewalWorkflowIntentV", continuation: "")
        let step = LCCellularRenewalWorkflowStep(result: result)
        storeCellularWorkflowStep(continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished)
        return step
    }
}

@available(iOS 17.0, *)
struct ContinueCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "Continue Cellular Renewal"
    static var description = IntentDescription("Pass the continuation identifier back to get the next step note: whether cellular data should be on or off, and whether it has finished. Calling it means you have set cellular data as instructed by the previous note.")
    static var openAppWhenRun = false

    @Parameter(title: "Continuation")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("Continue Cellular Renewal \(\.$continuation)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<LCCellularRenewalWorkflowStep>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "ContinueCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore37ContinueCellularRenewalWorkflowIntentV", continuation: continuation)
            let step = LCCellularRenewalWorkflowStep(result: result)
            storeCellularWorkflowStep(continuation: step.continuation, cellularEnabled: step.cellularEnabled, finished: step.finished)
            return .result(value: step)
        } catch {
            // 任何转发错误都降级，绝不抛给快捷指令：指令没有「出错
            // 继续」，循环中途一抛错，后面的恢复段（无条件开数据 +
            // 再 Finish 一次）整段不跑，数据可能留关着（全线核查清
            // 单一·1）。此前只对超时（code 2）回退，像转发单槽被占
            // （code 1）这类错误照样打断指令。降级口径与原超时回退
            // 相同：有缓存纸条回缓存当「还在干」，没有回「蜂窝开、
            // 未结束」的保底纸条，让指令循环继续转；错误原因留日志。
            NSLog("[CellularWorkflow] Continue forwarding failed (%@), degrading to cached/default step", error.localizedDescription)
            if let cached = cachedCellularWorkflowStep(forContinuation: continuation) {
                return .result(value: LCCellularRenewalWorkflowStep(result: cached))
            }
            return .result(value: LCCellularRenewalWorkflowStep(continuation: continuation, cellularEnabled: true, finished: false))
        }
    }
}

@available(iOS 17.0, *)
struct FinishCellularRenewalWorkflowIntent: AppIntent
{
    static var title: LocalizedStringResource = "Finish Cellular Renewal"
    static var description = IntentDescription("Finish a cellular renewal workflow and clean up the session. Shortcuts should unconditionally turn cellular data back on before calling it, whether it succeeded or failed.")
    static var openAppWhenRun = false

    @Parameter(title: "Continuation")
    var continuation: String

    static var parameterSummary: some ParameterSummary {
        Summary("Finish Cellular Renewal \(\.$continuation)")
    }

    func perform() async throws -> some IntentResult & ReturnsValue<Bool>
    {
        do {
            let result = try await performCellularWorkflowIntent(identifier: "FinishCellularRenewalWorkflowIntent", mangledTypeName: "9SideStore35FinishCellularRenewalWorkflowIntentV", continuation: continuation)
            return .result(value: result.boolValue)
        } catch {
            // 与 Continue 同口径：任何转发错误都回 false、绝不抛错
            // 打断指令。回 false 表示「未确认结束」：会话在 SS 侧
            // 保留，指令侧的无条件开蜂窝收尾照常执行，数据不会被
            // 忘在关着；错误原因留日志。
            NSLog("[CellularWorkflow] Finish forwarding failed (%@), reporting false", error.localizedDescription)
            return .result(value: false)
        }
    }
}
