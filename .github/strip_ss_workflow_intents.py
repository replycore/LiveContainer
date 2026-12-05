#!/usr/bin/env python3
"""Strip the workflow-channel intents (three cellular + Wi-Fi renewal)
and the Refresh All Apps intent from the bundled SideStore's
AppIntents metadata during combined-build assembly.

Why: the combined app registers the workflow intents twice -- the
LiveContainer app itself declares proxy intents (module
LiveContainer, in the app-root Metadata.appintents), and the embedded
SideStoreApp.framework carries SideStore's own registrations of the
same intent identifiers (module SideStore). When both are present,
Shortcuts resolves the actions to the framework's copies, which only
become performable after the framework has been loaded into the
process -- i.e. after the user has opened the built-in SideStore
once. Cold-running the shortcut before that fails immediately with
LNPerformActionErrorCodeActionNotFound (device-verified for the
cellular workflow: with the app freshly launched or killed and the
built-in SideStore never opened, the workflow actions fail; once
SideStore has been opened they work -- and for Refresh All Apps on
3.8.14.56: killed-case runs fail at once, t=0, with no Refresh
History entry, while background runs work; the 300s launch wait in
.56 did not help because the failure is at invocation, before any
waiting, not a launch timeout).

Removing the framework-side workflow registrations leaves exactly
one registration per intent: the host proxy. A cold shortcut
delivery then lands on the proxy, which launches SideStore as a
LiveProcess guest and forwards the call over XPC (RefreshHandler)
-- the path the combined build was designed around. The standalone
SideStore IPA is untouched: this only edits the copy embedded in
the combined package, at assembly time.

The guest-side XPC re-entry resolves the real intent types by
mangled name at runtime and does not consult this metadata, and
the takeover path goes through the proxy's in-process branch, so
neither is affected by the removal. The four workflow proxies
themselves live in the main app binary (LiveContainer/
CellularWorkflowIntents.swift), so they are in the app-root metadata
and are resolvable cold.

Refresh All Apps IS stripped too, at the user's request: the main
app no longer proxies it, so the guest copy was its only
registration -- and Shortcuts kept offering "Refresh All Apps" for
the combined build, even though Wi-Fi renewal is meant to go
through the workflow-channel proxy (RefreshAllAppsWorkflowIntent,
「开始Wi-Fi续签」) instead. Removing the guest registration stops
Shortcuts offering it for the combined version. The standalone
SideStore keeps the intent, and the guest's
RefreshAllAppsWidgetIntent is left alone: it is the widget's
action, not the shortcut's. The guest's RefreshAllAppsIntent.swift
source is untouched -- this is a build-time metadata strip only.

Fails the build loudly if any expected entry is missing, so a
future SideStore metadata change cannot silently ship unstripped.
"""

import json
import sys

WORKFLOW_ACTIONS = [
    "BeginCellularRenewalWorkflowIntent",
    "ContinueCellularRenewalWorkflowIntent",
    "FinishCellularRenewalWorkflowIntent",
    # Wi-Fi 续签：与上面三条蜂窝口同一条转发通道，主应用里有
    # 同名代理口（LiveContainer/CellularWorkflowIntents.swift），
    # 客体那份去掉后只剩主应用一份注册，冷启动可解析。
    "RefreshAllAppsWorkflowIntent",
]
# Refresh All Apps 也剥离（用户要求）：主应用不再代理它，客体那份是
# 唯一注册，Shortcuts 会继续给合并版提供「续签全部应用」；剥掉后
# Shortcuts 不再提供它，Wi-Fi 续签走工作流通道口
# RefreshAllAppsWorkflowIntent（「开始Wi-Fi续签」）。独立版
# SideStore 不受影响（本脚本只改合并包里的客体元数据），客体的
# RefreshAllAppsWidgetIntent 也照旧留下：它是小组件的动作，
# 不是快捷指令的。
EXTRA_STRIPPED_ACTIONS = [
    "RefreshAllIntent",
]
WORKFLOW_ENTITIES = ["CellularRenewalWorkflowStep"]
WORKFLOW_QUERIES = ["CellularRenewalWorkflowStepQuery"]

STRIPPED_ACTIONS = WORKFLOW_ACTIONS + EXTRA_STRIPPED_ACTIONS


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: strip_ss_workflow_intents.py <extract.actionsdata>", file=sys.stderr)
        return 2

    path = sys.argv[1]
    with open(path, encoding="utf-8") as f:
        data = json.load(f)

    removed = []

    actions = data.get("actions", {})
    for name in STRIPPED_ACTIONS:
        if name in actions:
            del actions[name]
            removed.append(f"action {name}")

    entities = data.get("entities", {})
    for name in WORKFLOW_ENTITIES:
        if name in entities:
            del entities[name]
            removed.append(f"entity {name}")

    queries = data.get("queries", {})
    for name in WORKFLOW_QUERIES:
        if name in queries:
            del queries[name]
            removed.append(f"query {name}")

    auto_shortcuts = data.get("autoShortcuts")
    if isinstance(auto_shortcuts, list):
        kept = [s for s in auto_shortcuts if s.get("actionIdentifier") not in STRIPPED_ACTIONS]
        if len(kept) != len(auto_shortcuts):
            removed.append(f"{len(auto_shortcuts) - len(kept)} autoShortcuts")
            data["autoShortcuts"] = kept

    expected = len(STRIPPED_ACTIONS) + len(WORKFLOW_ENTITIES) + len(WORKFLOW_QUERIES) + 1
    if len(removed) != expected:
        print(
            "ERROR: expected to strip "
            f"{len(STRIPPED_ACTIONS)} actions, {len(WORKFLOW_ENTITIES)} entities, "
            f"{len(WORKFLOW_QUERIES)} queries and the workflow autoShortcuts from {path}, "
            f"but only removed: {removed or 'nothing'}. "
            "SideStore's AppIntents metadata has changed shape; update this script.",
            file=sys.stderr,
        )
        return 1

    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, ensure_ascii=False, separators=(",", ":"))

    print(f"strip_ss_workflow_intents: removed {', '.join(removed)} from {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
