//
//  LCAutoRefresh.swift
//  LiveContainer
//
//  打开 LC 时自动续签：开关（默认关）+ 间隔天数（1–6 天，默认 6 天）。
//  打开 LC（冷启动与回到前台）时，若距上次自动续签成功已满 N 天，
//  就经工作流通道直接跑一次客容器 SS 的 RefreshAllAppsWorkflowIntent
//  （与快捷指令「开始Wi-Fi续签」同一条 XPC 路、同一管线、同一标识
//  与同一混淆名——不是只走 Wi-Fi：管线按当前网络自适应，蜂窝下按
//  静默/覆盖直刷或跳转快捷指令；方法名只是刷新记录里的标签）。
//  但它不等在手动的共享单槽上：自动续签走自己的宿主等候位
//  （performAutoRefreshWorkflowIntent），触发前先查单槽——有手动
//  续签在跑就让路（那轮跳过、不记时间），跑起来后也不占单槽，
//  所以手动快捷指令不会撞上它。客容器侧一次只跑一个 intent，
//  两路同时到时后到的排队。不打开 SS 界面，不用快捷指令；收尾通
//  知走客容器现成的续签通知（受「续签通知」开关/方式控制）。
//  只在成功后更新上次成功时间；失败只记尝试时间。
//
//  自动续签绝不跳快捷指令：宿主在入场券的 continuation 里写
//  "autoRefresh" 标记这次调用；客容器侧的 intent 先算
//  CellularRefreshManager.currentRefreshKind()，若会走数据切换
//  （蜂窝 + 静默关 + 无可用覆盖，或有进行中的工作流会话），整轮
//  跳过并回 state "skippedNoJumps"——不跑管线、不发通知、不记步
//  进卡；宿主看到跳过后什么都不记，下次打开 LC 再试，同时在应用
//  列表顶部弹一条浮动提示（点一下消失，见
//  LCAutoRefreshSkippedNotification 与 LCAppListView 的提醒条）。
//  手动续签（应用内点刷新、快捷指令、四步工作流）不受影响，照旧
//  可以跳转。

import Foundation
import SideStoreSupport

@available(iOS 17.0, *)
@MainActor
enum LCAutoRefresh {
    static let minIntervalDays = 1
    static let maxIntervalDays = 6
    static let defaultIntervalDays = 6

    /// 跳过标记：经工作流通道的入场券 continuation 传给客容器，
    /// 客容器侧 RefreshAllAppsWorkflowIntent 凭此识别自动续签。
    /// 快捷指令的「开始Wi-Fi续签」传空串，不受跳过规则影响。
    static let autoRefreshContinuation = "autoRefresh"

    /// 客容器回的跳过状态（见 SS 侧 RefreshAllAppsWorkflowIntent）：
    /// 这次会走数据切换，已整轮跳过，什么都没做。
    static let skippedNoJumpsState = "skippedNoJumps"

    /// 失败后重试的最短间隔：失败不记成功时间，但 24 小时内不再
    /// 重试，避免每次打开 LC 都跑一次失败刷新、弹一次失败通知。
    /// 跳过不记尝试时间——下次打开 LC 就再试（可能已在 Wi-Fi 下
    /// 或已打开静默）。
    static let failureRetryInterval: TimeInterval = 24 * 60 * 60

    private static let enabledKey = "LCAutoRefreshEnabled"
    private static let intervalDaysKey = "LCAutoRefreshIntervalDays"
    private static let lastSuccessKey = "LCAutoRefreshLastSuccess"
    private static let lastAttemptKey = "LCAutoRefreshLastAttempt"

    /// 客容器也能读到的共享默认值（与设置页同一份，见 LCSettingsView）。
    private static var store: UserDefaults { LCUtils.appGroupUserDefault }

    static var isEnabled: Bool {
        store.bool(forKey: enabledKey)
    }

    /// 1…6 天；0（从未设置）按默认 6 天，非法值夹到 1…6。
    static var intervalDays: Int {
        let raw = store.integer(forKey: intervalDaysKey)
        guard raw != 0 else { return defaultIntervalDays }
        return min(max(raw, minIntervalDays), maxIntervalDays)
    }

    /// 同一进程里重复触发只跑一次（applicationDidBecomeActive
    /// 会在每次回到前台时都响一次）。
    private static var running = false

    /// 到间隔就跑一次自动续签；不到间隔、开关关、已有自动刷新在跑，
    /// 或上次失败不到 24 小时时直接跳过。只在成功后更新上次成功
    /// 时间；失败记尝试时间（24 小时退避）；客容器跳过（会走数据
    /// 切换）时什么都不记，下次打开 LC 再试，并弹一条浮动提示。
    static func checkAndRefreshIfNeeded() async {
        guard isEnabled else { return }
        guard !running else { return }

        let now = Date()
        let interval = TimeInterval(intervalDays * 24 * 60 * 60)
        let lastSuccess = Date(timeIntervalSince1970: store.double(forKey: lastSuccessKey))
        if lastSuccess.timeIntervalSince1970 > 0,
           now.timeIntervalSince(lastSuccess) < interval {
            return
        }
        // 上次尝试失败过（尝试时间晚于成功时间）且不到 24 小时：退避。
        let lastAttempt = Date(timeIntervalSince1970: store.double(forKey: lastAttemptKey))
        if lastAttempt.timeIntervalSince1970 > 0, lastAttempt > lastSuccess,
           now.timeIntervalSince(lastAttempt) < failureRetryInterval {
            return
        }
        // 有手动续签正在跑（占着工作流单槽）时让路：这次不触发，
        // 不记成功也不记尝试，下次打开 LC 再试——手动那路自己会把
        // 应用刷好。只在单槽空闲时才跑（跑起来后走自己的等候位，
        // 不占单槽，所以之后进来的手动调用也不会被它挡住）。
        if isCellularWorkflowInProgress() { return }

        running = true
        defer { running = false }

        do {
            // 与快捷指令「开始Wi-Fi续签」同一条 XPC 路、同一管线、
            // 同一标识与同一混淆名，但走自动续签自己的宿主等候位
            // （performAutoRefreshWorkflowIntent），不占手动单槽，
            // 所以跑着的时候手动快捷指令不会撞上单槽保护；客容器
            // 侧一次只跑一个 intent，两路同时到时后到的排队。
            // continuation 传自动续签标记（不是空串），客容器凭此
            // 在会走数据切换时整轮跳过。客容器侧跑完整管线并按续
            // 签通知设置发收尾通知；120 秒看门狗超时时客容器仍会
            // 跑完并发通知，这里只记为失败。
            let result = try await performAutoRefreshWorkflowIntent(
                identifier: "RefreshAllAppsWorkflowIntent",
                mangledTypeName: "9SideStore28RefreshAllAppsWorkflowIntentV",
                continuation: autoRefreshContinuation)
            if result.state == skippedNoJumpsState {
                // 客容器跳过了（这次会走数据切换）：什么都没做，
                // 不记成功也不记尝试，下次打开 LC 再试；应用列表
                // 顶部弹一条浮动提示（点一下消失），只此一次。
                NSLog("[LCAutoRefresh] Auto-refresh skipped (would need the data toggle); will retry on next open.")
                NotificationCenter.default.post(name: NSNotification.LCAutoRefreshSkippedNotification, object: nil)
                return
            }
            guard result.boolValue else {
                // 管线跑了但失败：记尝试时间，24 小时内不再试。
                store.set(now.timeIntervalSince1970, forKey: lastAttemptKey)
                NSLog("[LCAutoRefresh] Auto-refresh finished with failure result; last success unchanged.")
                return
            }
            store.set(now.timeIntervalSince1970, forKey: lastSuccessKey)
            store.set(now.timeIntervalSince1970, forKey: lastAttemptKey)
            NSLog("[LCAutoRefresh] Auto-refresh succeeded.")
        } catch {
            // 失败（含 120 秒超时、已有刷新在进行）：记尝试时间，
            // 24 小时内不再试。已有刷新在进行时那一路自己会发收尾
            // 通知；超时时客容器仍会跑完并发通知。
            store.set(now.timeIntervalSince1970, forKey: lastAttemptKey)
            NSLog("[LCAutoRefresh] Auto-refresh failed: \(error.localizedDescription)")
        }
    }
}
