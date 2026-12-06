# CHANGES (vs vaeann)

This is a personal-use fork of vaeann's LiveContainer (LiveContainer 3.8.15.103, bundled SideStore 0.7.0.89; stable 3.8.15.97 / 0.7.0.87). Only functional changes and additions are listed below.

## LiveContainer

### Fan quick switcher

- Tapping the edge pill expands it into a full icon dock; swiping toward the centre summons a fan switcher, releasing opens the selected app, and swiping past the fan to the arc edge returns to the app list.
- The fan morphs out from the pill and follows the swipe distance as it appears; the current app's icon has a breathing light.
- The fan's arc line stays visible on light-coloured apps.

### Download progress

- Download / install progress shows as a draggable floating circle that snaps to the screen edge and shows only the percentage when snapped.
- Tapping the circle expands it sideways into a capsule showing the app name, progress bar, percentage, pause, and close.
- The capsule shows a badge with the number of remaining tasks; when there is no progress number it shows the current phase (fetching / importing).
- The circle stays a fixed 44pt size and never grows or goes off-screen while dragging.

### Renewal & Shortcuts

- Opening LiveContainer can auto-renew apps (a toggle in Settings, off by default; interval 1–6 days, default 6 days).
- Auto-renewal skips the round when it would need to toggle cellular data, and a floating tip appears at the top of the app list that disappears when tapped.
- Auto-renewal never blocks a manual Shortcuts renewal; when both happen at the same time, the manual renewal goes first.
- If a renewal gets stuck, it frees up quickly so you can retry right away.
- Shortcuts renewal still works after the app has been killed, instead of failing outright.
- Shortcuts renewal runs in the background without bringing the app to the foreground.
- Shortcuts gains a "Start Wi-Fi Renewal" action; the combined build no longer provides the old "Renew All Apps" action.
- Shortcuts action names and titles are all in Chinese.
- When a renewal fails, Shortcuts returns the result promptly instead of hanging.

### Notifications

- Tapping a renewal-completed notification opens the built-in SideStore directly.
- A completion notification is also sent when a renewal finishes quickly, stating how many succeeded and the earliest expiry time.

### Modules

- Each row in the Modules list shows its signing status at the front: green for signed, orange for unsigned.
- Folder rows show the combined signing status of the plugins inside.
- Row icons and file names are aligned on the same centre line.
- After signing, a toast shows how many were signed successfully, and says so when nothing was signed.

### Signing

- App signing uses the system's native signer.
- Importing a certificate checks the team ID, and a certificate with a mismatched team ID is rejected.
- The SideStore info page shows the device model.

### Updates

- The update source offers both a stable channel and a nightly channel, switchable in Settings.

## Built-in SideStore

### Renewal & refresh

- Apps can be refreshed directly over cellular inside the app: with Silent Cellular Refresh on, no Shortcuts jump happens; with a loopback address filled in and reachable, it also refreshes directly.
- Cellular refresh automatically retries transient failures (certificate, provisioning profile, and install steps).
- Refresh and in-app updates automatically retry a transient "session has expired" error instead of failing outright.
- The four-step cellular renewal workflow (Begin / Continue / Finish + Step) runs while the phone is locked.
- The loopback address can be entered manually; excluded peer IPs can be set (single IP or CIDR range).
- When the App ID limit is reached, the failure message states the earliest expiry time of an App ID.
- Refresh reuses an existing App ID.

### Health status

- The Apps page has a health indicator in the top-right corner (green / orange / grey); tapping it opens the health check page.
- The health check page shows four core statuses: network, VPN, device connectivity, and pairing.
- Network status shows as normal on cellular data and no longer requires Wi-Fi.
- The health indicator is no longer affected by JIT / Developer Mode.

### Refresh history & progress

- Every refresh is recorded (method, result, time); tapping the top of the Apps page opens the refresh history.
- Shortcuts refreshes are also recorded in the refresh history.
- While a refresh / download / install is running, the Apps page shows a step progress card, one card per task.
- A failed task stops at the step that failed instead of showing everything as completed.
- Step names on the progress card match the actual progress (Silent refresh does not show the data-toggle steps).

### Notifications

- The renewal-completed notification states how many succeeded, how many failed, and the next expiry time.
- Renewal notifications have a master switch (on by default) with a choice of all notifications or failures only.

### Console log

- The console log page has a Clear button in the top-right corner; confirming clears the current log file.

### Sources

- The source update list only shows entries that have a newer version, with per-row update or Update All.
- The app opens on the Apps page by default.

### Settings & localisation

- Cellular refresh settings (shortcut names, delays, silent mode) are all configurable.
- Widget configuration, Shortcuts action titles, health check, and settings text are all in Chinese.

### Updates

- The update source offers both a stable channel and a nightly channel, switchable in Settings.
