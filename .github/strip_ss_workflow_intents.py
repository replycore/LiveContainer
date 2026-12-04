#!/usr/bin/env python3
"""Strip the cellular-workflow intents (and RefreshAllIntent) from the
bundled SideStore's AppIntents metadata during combined-build assembly.

Why: the combined app registers the cellular-workflow intents twice --
the LiveContainer app itself declares proxy intents (module
LiveContainer, in the app-root Metadata.appintents), and the embedded
SideStoreApp.framework carries SideStore's own registrations of the
same intent identifiers (module SideStore). When both are present,
Shortcuts resolves the actions to the framework's copies, which only
become performable after the framework has been loaded into the
process -- i.e. after the user has opened the built-in SideStore
once. Cold-running the workflow shortcut before that fails with
LNPerformActionErrorCodeActionNotFound (device-verified: with the
app freshly launched or killed and the built-in SideStore never
opened, the workflow actions fail; once SideStore has been opened
they work).

RefreshAllIntent has the same double-registration problem: the
framework copy (SideStore.RefreshAllAppsIntent) and the host proxy
copy (SideStoreSupport.RefreshAllAppsIntent) both register it, so a
cold Shortcuts run may resolve to the framework copy and fail the
same way. It is stripped here for the same reason; the host proxy
copy is the only registration left. The Widget intent is deliberately
left alone: WidgetKit uses it via AppIntentConfiguration.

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
neither is affected by the removal. In-app manual refresh goes
through AppManager and does not consult this metadata either.

Fails the build loudly if any expected entry is missing, so a
future SideStore metadata change cannot silently ship unstripped
(the RefreshAll sed lines below went stale exactly that way).
"""

import json
import sys

WORKFLOW_ACTIONS = [
    "BeginCellularRenewalWorkflowIntent",
    "ContinueCellularRenewalWorkflowIntent",
    "FinishCellularRenewalWorkflowIntent",
]
WORKFLOW_ENTITIES = ["CellularRenewalWorkflowStep"]
WORKFLOW_QUERIES = ["CellularRenewalWorkflowStepQuery"]
# RefreshAllIntent is double-registered the same way (guest framework
# + host proxy); strip the framework copy so a cold Shortcuts run
# lands on the host proxy. The Widget intent is deliberately left
# alone: WidgetKit uses it via AppIntentConfiguration.
REFRESH_ALL_ACTIONS = ["RefreshAllIntent"]


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: strip_ss_workflow_intents.py <extract.actionsdata>", file=sys.stderr)
        return 2

    path = sys.argv[1]
    with open(path, encoding="utf-8") as f:
        data = json.load(f)

    removed = []

    actions = data.get("actions", {})
    for name in WORKFLOW_ACTIONS:
        if name in actions:
            del actions[name]
            removed.append(f"action {name}")
    for name in REFRESH_ALL_ACTIONS:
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
        stripped_ids = set(WORKFLOW_ACTIONS) | set(REFRESH_ALL_ACTIONS)
        kept = [s for s in auto_shortcuts if s.get("actionIdentifier") not in stripped_ids]
        if len(kept) != len(auto_shortcuts):
            removed.append(f"{len(auto_shortcuts) - len(kept)} autoShortcuts")
            data["autoShortcuts"] = kept

    expected = (
        len(WORKFLOW_ACTIONS)
        + len(REFRESH_ALL_ACTIONS)
        + len(WORKFLOW_ENTITIES)
        + len(WORKFLOW_QUERIES)
        + 1
    )
    if len(removed) != expected:
        print(
            "ERROR: expected to strip "
            f"{len(WORKFLOW_ACTIONS)} workflow actions, {len(REFRESH_ALL_ACTIONS)} RefreshAll action, "
            f"{len(WORKFLOW_ENTITIES)} entities, "
            f"{len(WORKFLOW_QUERIES)} queries and the stripped autoShortcuts from {path}, "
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
