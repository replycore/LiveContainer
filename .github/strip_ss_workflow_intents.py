#!/usr/bin/env python3
"""Strip the cellular-workflow intents and Refresh All Apps from the
bundled SideStore's AppIntents metadata during combined-build assembly.

Why: the combined app registers these intents twice -- the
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

Removing the framework-side registrations leaves exactly one
registration per intent: the host proxy. A cold shortcut delivery
then lands on the proxy, which launches SideStore as a LiveProcess
guest and forwards the call over XPC (RefreshHandler) -- the path
the combined build was designed around. The standalone SideStore
IPA is untouched: this only edits the copy embedded in the
combined package, at assembly time.

The guest-side XPC re-entry resolves the real intent types by
mangled name at runtime and does not consult this metadata, and
the takeover path goes through the proxy's in-process branch, so
neither is affected by the removal. The Refresh All Apps proxy
itself lives in the main app binary (LiveContainer/
CellularWorkflowIntents.swift), so it is in the app-root metadata
and is resolvable cold.

Fails the build loudly if any expected entry is missing, so a
future SideStore metadata change cannot silently ship unstripped.
"""

import json
import sys

WORKFLOW_ACTIONS = [
    "BeginCellularRenewalWorkflowIntent",
    "ContinueCellularRenewalWorkflowIntent",
    "FinishCellularRenewalWorkflowIntent",
]
# Refresh All Apps: same double-registration as the workflow intents
# (host proxy in the main app binary + guest copy in
# SideStoreApp.framework). The guest copy carries the AppShortcuts
# phrases, so Shortcuts resolves to it and fails cold with
# ActionNotFound; stripping it leaves the main-app proxy as the only
# registration. The guest's RefreshAllAppsWidgetIntent is left alone:
# it is the widget's action, not the shortcut's.
REFRESH_ACTIONS = [
    "RefreshAllIntent",
]
WORKFLOW_ENTITIES = ["CellularRenewalWorkflowStep"]
WORKFLOW_QUERIES = ["CellularRenewalWorkflowStepQuery"]

STRIPPED_ACTIONS = WORKFLOW_ACTIONS + REFRESH_ACTIONS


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
