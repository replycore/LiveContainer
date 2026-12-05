//
//  LCDownloadView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2025/1/22.
//

import SwiftUI

/// Per-app install phase shown on a source row (Ann 2026-11-25):
/// tapping GET no longer jumps to the apps tab — the row's button
/// turns into an App Store-style progress ring driven by this
/// state, published per bundle ID by the install pipeline. The
/// paused sub-state is not a phase: it is isPaused below, and it
/// can only apply to the one active download.
enum LCSourceInstallPhase: Equatable {
    case queued
    case downloading
    case installing
}

public final class DownloadHelper : NSObject, ObservableObject {
    @Published var downloadProgress : Float = 0.0
    @Published var downloadedSize : Int64 = 0
    @Published var totalSize : Int64 = 0
    @Published var isDownloading = false
    @Published var cancelled = false
    /// Pause state of the active download (Ann 2026-11-24: the
    /// capsule gets a pause button next to its close button, and
    /// the button turns into a resume button while paused).
    /// isDownloading stays true while paused — the download
    /// session is still in progress, just not transferring.
    @Published var isPaused = false
    /// What the floating progress capsule shows for the current
    /// download; set by the install flow right before it starts.
    @Published var downloadName : String? = nil
    @Published var downloadIconURL : URL? = nil
    /// Serial-install session state, driven by the app list's
    /// queue processor so the capsule can stay on screen for the
    /// whole session instead of vanishing between the download
    /// and install phases of every job (Ann 2026-11-24).
    @Published var isInstallSessionActive = false
    @Published var isInstallingPhase = false
    @Published var queuedInstallCount = 0
    /// Real decompress/sign progress of the install phase (moved
    /// here from the app list's view state so the capsule reads
    /// the same value the installer writes).
    @Published var installProgressPercentage : Float = 0.0
    /// Unfinished install jobs, current job included. The queue
    /// processor keeps queuedInstallCount at the jobs still
    /// waiting (the running job was removed from the queue when
    /// it started), so remaining is waiting + 1 while a job is
    /// running; 0 when nothing is running (no download, no
    /// session). The circle's badge reads this.
    var remainingTasks: Int {
        guard isDownloading || isInstallSessionActive else { return 0 }
        return queuedInstallCount + 1
    }
    /// Centre label for the circle / pill when no percentage is
    /// available, derived from the queue's real state — never a
    /// bare arrow:
    /// - downloading with no total yet ("fetching"):
    ///   download(url:to:) has started the URLSessionDownloadTask,
    ///   but didWriteData hasn't delivered a total (or the server
    ///   never sends one). This is the gap between one job's
    ///   download finishing and the next job's transfer producing
    ///   its first bytes.
    /// - installing with no progress reported yet ("importing"):
    ///   isInstallingPhase is set and installIpaFile hasn't
    ///   reported anything — still in beginImport's library copy,
    ///   or in install setup before the decompress Progress first
    ///   fires. installProgressPercentage is reset to 0 when the
    ///   phase starts, so 0 here means "not started reporting",
    ///   not "stale from the previous job".
    /// - session active but neither downloading nor installing
    ///   ("fetching"): between jobs — the processor has taken the
    ///   next job and is preparing its download (beginDownload),
    ///   but the transfer hasn't started yet.
    /// nil when a percentage should be shown instead.
    var pendingPhaseLabel: String? {
        if isDownloading {
            return totalSize > 0 ? nil : "lc.download.fetching".loc
        }
        if isInstallingPhase {
            return installProgressPercentage > 0 ? nil : "lc.download.importing".loc
        }
        if isInstallSessionActive {
            return "lc.download.fetching".loc
        }
        return nil
    }
    /// Success card shown in the capsule's place when an install
    /// session ends (Ann 2026-11-24): set by the app list's
    /// session report, cleared by the capsule modifier after a
    /// few seconds unless the card is persistent (batch with
    /// failures — tapping it opens the failure summary).
    @Published var installCompletion : InstallCompletion? = nil
    /// Source-row install states by bundle ID (Ann 2026-11-25):
    /// set when a URL job is queued, advanced by the install
    /// flow, cleared when the job ends. Rows with an entry show
    /// the progress ring instead of the GET capsule.
    @Published var sourceInstallStates: [String: LCSourceInstallPhase] = [:]
    /// Bundle ID of the job whose download currently owns the
    /// single transfer slot (progress/pause readouts belong to
    /// it); nil while a library-page resume owns the slot.
    var activeSourceBundleID: String? = nil
    /// Set by cancelCurrentJob(): the running job — and only it —
    /// was cancelled from its source row. The queue processor
    /// consumes the flag and counts the job as aborted, then
    /// carries on with the rest of the queue (unlike `cancelled`,
    /// which drains everything).
    private(set) var currentJobCancelled = false
    private var downloadTask: URLSessionDownloadTask?
    private var continuation: UnsafeContinuation<(), Never>?
    private var activeError: Error? = nil
    /// Downloads-library record the active task belongs to, and
    /// the file the finished download must land at. Set for both
    /// install-flow downloads and library-page resumes.
    /// Published (read-only outside) so the downloads page can
    /// hide the in-flight record (Ann 2026-11-27: a package she
    /// just started from a source row does not belong in the
    /// library list until it lands or is interrupted — its
    /// progress lives on the source row's ring and the capsule).
    @Published private(set) var activeRecordID: String? = nil
    /// Bundle id of a download adopted at launch (Ann
    /// 2026-11-27 audit): its source row wears the progress
    /// ring like any live download, and when the task ends
    /// with nobody waiting, the ring state is cleared here
    /// rather than by the queue processor (which never ran
    /// for it).
    private(set) var reattachedBundleID: String? = nil
    private var activeDestination: URL? = nil
    /// Resume data of the most recent interrupted download,
    /// captured from the completion error; the install flow
    /// stores it on the record when it marks it partial.
    private(set) var lastResumeData: Data? = nil
    private var lastProgressPersist = Date.distantPast
    /// Pause bookkeeping: pauseRequested marks the completion
    /// that the pause's cancel produces (so it is not mistaken
    /// for a finish or an error), pausedResumeData restarts the
    /// transfer where it stopped, and activeURL restarts it from
    /// scratch when the server gave no resume data.
    private var pauseRequested = false
    private var pausedResumeData: Data? = nil
    private var activeURL: URL? = nil

    /// One background session with a FIXED identifier (Ann
    /// 2026-11-24, resumable downloads): the old code created a
    /// throwaway session with a random UUID per download, so a
    /// download whose app exited could never be reattached. With
    /// a stable identifier the system keeps the transfer going
    /// while LiveContainer is gone and delivers the outcome to
    /// this delegate when the session is recreated at launch.
    static let backgroundSessionIdentifier = "com.livecontainer.download"
    /// Completion handler handed over by the app delegate for
    /// background-session events; called and cleared once the
    /// session has delivered everything after a relaunch.
    static var backgroundEventsCompletionHandler: (() -> Void)? = nil

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.backgroundSessionIdentifier)
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    override init() {
        super.init()
        reattachToRunningTask()
    }

    /// If a download from a previous launch is still running in
    /// the background session (LiveContainer was killed or
    /// restarted mid-download), adopt it: its record stays
    /// "downloading" and the completion lands in the library.
    private func reattachToRunningTask() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            guard self.downloadTask == nil,
                  let task = tasks.compactMap({ $0 as? URLSessionDownloadTask }).first else { return }
            self.downloadTask = task
            self.isDownloading = true
            self.cancelled = false
            self.downloadedSize = task.countOfBytesReceived
            self.totalSize = task.countOfBytesExpectedToReceive
            if self.totalSize > 0 {
                self.downloadProgress = Float(self.downloadedSize) / Float(self.totalSize)
            }
            if let urlStr = task.originalRequest?.url?.absoluteString,
               let record = LCDownloadStore.shared.packages.first(where: { !$0.isComplete && $0.sourceURL == urlStr }) {
                self.activeRecordID = record.id
                self.activeDestination = LCDownloadStore.shared.fileURL(for: record)
                self.downloadName = record.appName
                self.downloadIconURL = record.iconURL.flatMap { URL(string: $0) }
                // The source row rejoins the live states
                // too (Ann 2026-11-27 audit): without this
                // the row showed Get, and tapping it threw
                // the half-finished transfer away and
                // started over.
                if let bundleID = record.bundleID {
                    self.activeSourceBundleID = bundleID
                    self.reattachedBundleID = bundleID
                    self.setSourceInstallState(bundleID, .downloading)
                }
            }
        }
    }

    func download(url: URL, to: URL, recordID: String? = nil) async throws {
        // A task adopted at launch that is fetching exactly
        // this URL is not stale — it IS this download (Ann
        // 2026-11-27 audit). Adopt it as the job's transfer:
        // hook the waiter onto its completion instead of
        // cancelling it and starting from zero. Ownership
        // passes to the job, whose processor clears the
        // source-row state when it ends.
        if let running = downloadTask, running.originalRequest?.url == url {
            activeError = nil
            lastResumeData = nil
            activeDestination = to
            activeURL = url
            pauseRequested = false
            pausedResumeData = nil
            currentJobCancelled = false
            reattachedBundleID = nil
            await MainActor.run {
                cancelled = false
                isPaused = false
                isDownloading = true
                activeRecordID = recordID
            }
            await withUnsafeContinuation { c in
                continuation = c
            }
            if let activeError {
                throw activeError
            }
            return
        }
        // A task adopted at launch may still be running; stop it
        // (its record stays partial and resumable) before the new
        // download takes over the single active slot.
        if let stale = downloadTask {
            stale.cancel()
            downloadTask = nil
            activeDestination = nil
            await MainActor.run {
                activeRecordID = nil
            }
        }
        activeError = nil
        lastResumeData = nil
        activeDestination = to
        activeURL = url
        pauseRequested = false
        pausedResumeData = nil
        currentJobCancelled = false

        await MainActor.run {
            cancelled = false
            isPaused = false

            downloadProgress = 0.0
            downloadedSize = 0
            totalSize = 0

            isDownloading = true
            activeRecordID = recordID
        }

        await withUnsafeContinuation { c in
            continuation = c
            downloadTask = session.downloadTask(with: url)
            downloadTask?.resume()
        }
        if let activeError {
            throw activeError
        }
    }

    /// Continues an interrupted library download (from the
    /// downloads page): resume data when the system provided
    /// some, otherwise a fresh request for the same URL. Nobody
    /// waits on a continuation here — completion only registers
    /// the package in the library, nothing installs on its own.
    func resumeDownload(record: LCDownloadedPackage) {
        // The single active slot is also occupied while a queue
        // download is merely paused (its waiter is still pending).
        guard downloadTask == nil, continuation == nil else { return }
        let store = LCDownloadStore.shared
        activeError = nil
        lastResumeData = nil
        activeRecordID = record.id
        activeDestination = store.fileURL(for: record)
        activeURL = record.sourceURL.flatMap { URL(string: $0) }
        pauseRequested = false
        pausedResumeData = nil
        isPaused = false
        cancelled = false
        downloadName = record.appName
        downloadIconURL = record.iconURL.flatMap { URL(string: $0) }
        downloadedSize = record.downloadedBytes
        totalSize = record.totalBytes
        downloadProgress = record.totalBytes > 0 ? Float(record.downloadedBytes) / Float(record.totalBytes) : 0
        isDownloading = true
        if record.hasResumeData,
           let data = try? Data(contentsOf: store.resumeDataURL(for: record)) {
            downloadTask = session.downloadTask(withResumeData: data)
        } else if let sourceURL = record.sourceURL, let url = URL(string: sourceURL) {
            downloadTask = session.downloadTask(with: url)
        }
        downloadTask?.resume()
    }

    /// Pauses the active download: the task is cancelled in the
    /// resume-data-producing way, but unlike cancel() the waiter
    /// is NOT unblocked and the session stays alive — the
    /// completion handler recognizes the pause (pauseRequested),
    /// parks the resume data, and resumePausedDownload() later
    /// recreates the task from it. The library record is marked
    /// partial right away, so even if the app exits while paused
    /// the downloads page can continue the transfer.
    func pauseDownload() {
        guard isDownloading, !isPaused, let downloadTask else { return }
        pauseRequested = true
        isPaused = true
        downloadTask.cancel(byProducingResumeData: { [weak self] data in
            if let data {
                self?.pausedResumeData = data
                self?.lastResumeData = data
            }
        })
    }

    /// Restarts a paused download from its resume data, or from
    /// the original URL when the server provided none (a plain
    /// restart in that case). The pending waiter from download()
    /// simply sees the new task's completion.
    func resumePausedDownload() {
        guard isPaused else { return }
        isPaused = false
        pauseRequested = false
        if let pausedResumeData {
            downloadTask = session.downloadTask(withResumeData: pausedResumeData)
        } else if let activeURL {
            downloadTask = session.downloadTask(with: activeURL)
        }
        pausedResumeData = nil
        downloadTask?.resume()
    }

    // MARK: - Source-row install states (Ann 2026-11-25)

    func setSourceInstallState(_ bundleID: String, _ phase: LCSourceInstallPhase) {
        sourceInstallStates[bundleID] = phase
    }

    func clearSourceInstallState(_ bundleID: String) {
        sourceInstallStates[bundleID] = nil
        if activeSourceBundleID == bundleID {
            activeSourceBundleID = nil
        }
    }

    func clearAllSourceInstallStates() {
        sourceInstallStates = [:]
        activeSourceBundleID = nil
    }

    /// Cancels ONLY the job whose download is running (or paused)
    /// — the rest of the queue is untouched. Mirrors cancel()'s
    /// two shapes: a live task is cancelled producing resume data
    /// (the interrupted package stays resumable in the library),
    /// and a paused download's parked waiter is resumed directly.
    /// The install flow sees currentJobCancelled where it checks
    /// the cancelled flag and stops this job without an error.
    func cancelCurrentJob() {
        guard isDownloading || continuation != nil else { return }
        currentJobCancelled = true
        isPaused = false
        pauseRequested = false
        if let downloadTask {
            downloadTask.cancel(byProducingResumeData: { [weak self] data in
                if let data {
                    self?.lastResumeData = data
                }
            })
        } else if let continuation {
            continuation.resume()
            self.continuation = nil
        }
        isDownloading = false
    }

    /// Reads and resets the per-job cancel flag (queue processor,
    /// once per finished job).
    func consumeCurrentJobCancelled() -> Bool {
        defer { currentJobCancelled = false }
        return currentJobCancelled
    }

    func cancel() {
        cancelled = true
        isPaused = false
        pauseRequested = false
        clearAllSourceInstallStates()
        if let downloadTask {
            // Producing resume data lets the downloads page offer
            // to continue this download later; the completion
            // callback below captures it and unblocks the waiter.
            downloadTask.cancel(byProducingResumeData: { [weak self] data in
                if let data {
                    self?.lastResumeData = data
                }
            })
        } else if let continuation {
            continuation.resume()
            self.continuation = nil
        }
        isDownloading = false
        // Cancelling a download also cancels every install still
        // waiting in the serial install queue (Ann 2026-11-24: the
        // capsule's x means stop everything, not just this one).
        // The app list observes this and drains its pending jobs;
        // the running job aborts itself via the cancelled flag.
        NotificationCenter.default.post(name: NSNotification.InstallCancelAllNotification, object: nil)
    }
}

extension DownloadHelper: URLSessionDownloadDelegate {
    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard downloadTask == self.downloadTask else { return }
        downloadedSize = totalBytesWritten
        totalSize = totalBytesExpectedToWrite
        downloadProgress = totalBytesExpectedToWrite > 0 ? Float(totalBytesWritten) / Float(totalBytesExpectedToWrite) : 0
        // Keep the library record's progress roughly current so
        // an interrupted download shows real numbers (throttled:
        // the index file is rewritten on every persist).
        if let activeRecordID, Date().timeIntervalSince(lastProgressPersist) > 1 {
            lastProgressPersist = Date()
            LCDownloadStore.shared.updateProgress(id: activeRecordID, downloadedBytes: totalBytesWritten, totalBytes: totalBytesExpectedToWrite)
        }
    }

    public func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard downloadTask == self.downloadTask, let destination = activeDestination else { return }
        // HTTP errors are failures even though a body arrived.
        if let httpResponse = downloadTask.response as? HTTPURLResponse, !(200...299).contains(httpResponse.statusCode) {
            activeError = NSError(domain: "", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP Error: \(httpResponse.statusCode)"])
            return
        }
        // The temp file is deleted when this callback returns —
        // move it into the library synchronously.
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: location, to: destination)
        } catch {
            activeError = error
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let finishedTask = task as? URLSessionDownloadTask, finishedTask == downloadTask else { return }
        // The completion a pause produces: park the transfer
        // instead of finishing the download. The waiter stays
        // pending, the record is marked partial with the resume
        // data, and resumePausedDownload() recreates the task.
        // (error == nil means the download had already finished
        // before the pause landed — fall through and complete
        // normally; cancelled means the close button overtook
        // the pause — also normal processing.)
        if pauseRequested, !cancelled, let error {
            if let resumeData = (error as NSError).userInfo["NSURLSessionDownloadTaskResumeData"] as? Data {
                pausedResumeData = resumeData
                lastResumeData = resumeData
            }
            downloadTask = nil
            if let activeRecordID {
                LCDownloadStore.shared.markPartial(id: activeRecordID, downloadedBytes: downloadedSize, totalBytes: totalSize, resumeData: lastResumeData)
            }
            return
        }
        pauseRequested = false
        pausedResumeData = nil
        isPaused = false
        isDownloading = false
        downloadTask = nil
        let recordID = activeRecordID
        activeRecordID = nil
        activeDestination = nil
        activeURL = nil

        if let error {
            let nsError = error as NSError
            // The userInfo key's bridged Swift constant is not
            // visible in this SDK; its string value is stable.
            if let resumeData = nsError.userInfo["NSURLSessionDownloadTaskResumeData"] as? Data {
                lastResumeData = resumeData
            }
            if cancelled {
                // User cancel is not an error for the waiter;
                // the install flow sees the cancelled flag.
            } else if currentJobCancelled {
                // Same for a per-job cancel from a source row:
                // not an error; the flow sees the flag.
            } else if activeError == nil {
                activeError = error
            }
            // Nobody waiting (page resume / reattached task):
            // record the interruption right here.
            if continuation == nil, let recordID {
                LCDownloadStore.shared.markPartial(id: recordID, downloadedBytes: downloadedSize, totalBytes: totalSize, resumeData: lastResumeData)
            }
        } else if activeError == nil {
            // Finished cleanly with nobody waiting: register it.
            if continuation == nil, let recordID {
                LCDownloadStore.shared.markCompleted(id: recordID)
            }
        } else if continuation == nil, let recordID {
            // e.g. an HTTP error body "downloaded" fine.
            LCDownloadStore.shared.markPartial(id: recordID, downloadedBytes: downloadedSize, totalBytes: totalSize, resumeData: nil)
        }

        // An adopted download that ended with nobody
        // waiting leaves its source-row ring behind (Ann
        // 2026-11-27 audit): the queue processor clears
        // rings for jobs it ran, but this one never had a
        // job. (When a job adopted it mid-flight the
        // marker is already nil and the processor owns
        // the clearing.)
        if continuation == nil, let reattachedBundleID {
            clearSourceInstallState(reattachedBundleID)
            self.reattachedBundleID = nil
        }

        if let continuation {
            continuation.resume()
            self.continuation = nil
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        if let handler = Self.backgroundEventsCompletionHandler {
            Self.backgroundEventsCompletionHandler = nil
            handler()
        }
    }
}

/// Confirmation shown before EVERY cancel-download action
/// (Ann 2026-11-25): a source row's per-job cancel and the
/// capsule's cancel-all alike ask first — a cancel deletes the
/// package now, so it must never be one stray tap. Presented
/// from the topmost view controller so it works from any tab,
/// like the install replace prompt; the async hop lets a
/// context menu finish dismissing before the alert appears.
func lcConfirmCancelDownload(_ action: @escaping () -> Void) {
    DispatchQueue.main.async {
        let keyWindow = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
        var presenter = keyWindow?.rootViewController
        while let presented = presenter?.presentedViewController {
            presenter = presented
        }
        guard let presenter else { return }
        let alert = UIAlertController(
            title: "lc.download.cancelConfirm.title".loc,
            message: nil,
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "lc.common.no".loc, style: .cancel))
        alert.addAction(UIAlertAction(title: "lc.common.yes".loc, style: .destructive) { _ in
            action()
        })
        presenter.present(alert, animated: true)
    }
}

// Floating download progress capsule (Ann 2026-11-24, plan A):
// replaces the old full-screen DownloadAlert, whose dim layer
// swallowed every touch and froze the whole app for the length of
// a download. The capsule floats above the tab bar and is the
// only touchable surface it adds — everything behind it stays
// fully usable while a download runs.
/// Condensed pill content: the old full-width bottom card's
/// content (app name, progress bar, %, pause, X) squeezed into
/// a 44pt-tall pill half the old card's width. The name
/// truncates, and the size / status line is folded into the %
/// (the pill shows the number, not a separate status row).
/// The pause and X buttons stay tappable; tapping the icon or
/// the text areas collapses the pill (onBodyTap), tapping a
/// button never also collapses it.
struct DownloadPillContent: View {
    @ObservedObject var helper: DownloadHelper
    /// Collapses the pill back to the circle (set by the
    /// modifier; nil when the pill is not expandable).
    /// Attached to the icon + text areas only, which are
    /// siblings of the pause / close buttons — so tapping a
    /// button never also collapses the pill.
    var onBodyTap: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 6) {
            Group {
                if let iconURL = helper.downloadIconURL {
                    SourceIconView(url: iconURL)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color(UIColor.tertiarySystemFill))
                        Image(systemName: "arrow.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: 24, height: 24)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .onTapGesture { onBodyTap?() }

            VStack(alignment: .leading, spacing: 2) {
                Text(helper.downloadName ?? "")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                if helper.isDownloading {
                    if helper.totalSize > 0 {
                        ProgressView(value: clampedProgress, total: 1)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                    }
                } else {
                    // Install phase of the current job: the pill
                    // stays up with the real decompress/sign
                    // progress instead of disappearing until the
                    // next download starts.
                    ProgressView(value: min(max(helper.installProgressPercentage, 0), 1), total: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .onTapGesture { onBodyTap?() }

            // % (the old status line folded in): the current
            // phase's percentage, bold, so the pill still shows
            // the number without a separate status row — or the
            // queue's phase while no % exists yet (same label
            // as the circle), never a bare arrow.
            if let phaseLabel = helper.pendingPhaseLabel {
                Text(phaseLabel)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text("\(Int(currentProgress * 100))%")
                    .font(.caption)
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            if helper.isDownloading {
                // Pause / resume (Ann 2026-11-24): pauses the
                // transfer where it stands; while paused the
                // button becomes the start button.
                Button(action: togglePause) {
                    Image(systemName: helper.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color(UIColor.tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
            if helper.isDownloading || helper.queuedInstallCount > 0 {
                Button(action: cancelDownload) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(Circle().fill(Color(UIColor.tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
    }

    private var clampedProgress: Float {
        min(max(helper.downloadProgress, 0), 1)
    }

    /// Download % while downloading, install % while
    /// installing — the single number the pill shows.
    private var currentProgress: Float {
        if helper.isDownloading {
            return min(max(helper.downloadProgress, 0), 1)
        }
        return min(max(helper.installProgressPercentage, 0), 1)
    }

    func cancelDownload() {
        lcConfirmCancelDownload {
            helper.cancel()
        }
    }

    func togglePause() {
        if helper.isPaused {
            helper.resumePausedDownload()
        } else {
            helper.pauseDownload()
        }
    }
}

/// Content of the capsule's success card. Fresh installs and
/// updates deliberately look different (Ann 2026-11-24, as drawn):
/// a green check for a new install, a blue up-arrow for an update,
/// and one counts card for a whole batch.
struct InstallCompletion: Equatable {
    enum Kind: Equatable {
        case installed
        case updated
        case batch
    }

    let id = UUID()
    var kind: Kind
    var title: String
    var subtitle: String
    /// When set, the card shows an Open button launching this app.
    var bundleID: String? = nil
    /// Batch-with-failures cards stay until tapped.
    var persistent: Bool = false
    var hasFailures: Bool = false

    static func single(name: String, isUpdate: Bool, version: String?, bundleID: String?) -> InstallCompletion {
        if isUpdate {
            return InstallCompletion(
                kind: .updated,
                title: "lc.download.updatedTitle".loc,
                subtitle: version != nil
                    ? "lc.download.updatedTo %@ %@".localizeWithFormat(name, version!)
                    : "lc.download.updated %@".localizeWithFormat(name),
                bundleID: bundleID)
        }
        return InstallCompletion(
            kind: .installed,
            title: "lc.download.completedTitle".loc,
            subtitle: "lc.download.installed %@".localizeWithFormat(name),
            bundleID: bundleID)
    }

    /// A picked IPA file was not downloaded from anywhere, so it
    /// gets its own title (Ann 2026-11-24) over the same green
    /// check and "installed" line.
    static func localFile(name: String) -> InstallCompletion {
        return InstallCompletion(
            kind: .installed,
            title: "lc.download.installCompleteTitle".loc,
            subtitle: "lc.download.installed %@".localizeWithFormat(name))
    }

    static func batch(done: Int, failed: Int, updates: Int, installs: Int) -> InstallCompletion {
        // Only name the kinds that actually happened: a plain
        // update-all session is all updates, a queue of fresh
        // installs is all new — "0 of the other kind" is noise.
        // A mixed line-up only occurs when the user queues more
        // installs while a session is already running.
        let counts: String
        if updates > 0 && installs > 0 {
            counts = "lc.download.batchCounts %lld %lld".localizeWithFormat(updates, installs)
        } else if updates > 0 {
            counts = "lc.download.batchUpdatesOnly %lld".localizeWithFormat(updates)
        } else if installs > 0 {
            counts = "lc.download.batchInstallsOnly %lld".localizeWithFormat(installs)
        } else {
            counts = ""
        }
        if failed > 0 {
            return InstallCompletion(
                kind: .batch,
                title: "lc.download.batchPartial %lld %lld".localizeWithFormat(done, failed),
                subtitle: counts,
                persistent: true,
                hasFailures: true)
        }
        return InstallCompletion(
            kind: .batch,
            title: "lc.download.batchCompletedTitle".loc,
            subtitle: counts)
    }
}

/// The success card that replaces the progress capsule in place
/// when an install session ends.
struct CompletionCapsule: View {
    @ObservedObject var helper: DownloadHelper
    let completion: InstallCompletion

    var body: some View {
        Group {
            if completion.hasFailures {
                Button(action: openSummary) {
                    cardContent
                }
                .buttonStyle(.plain)
            } else {
                cardContent
                    .onTapGesture { dismiss() }
            }
        }
        .downloadCapsuleChrome()
    }

    private var cardContent: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.system(size: 30))
                .foregroundStyle(iconColor)
                .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(completion.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                if !completion.subtitle.isEmpty {
                    Text(completion.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let bundleID = completion.bundleID {
                Button {
                    NotificationCenter.default.post(name: NSNotification.OpenInstalledAppNotification, object: bundleID)
                    dismiss()
                } label: {
                    Text("lc.sources.action.open".loc)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color(UIColor.tertiarySystemFill)))
                }
                .buttonStyle(.plain)
            }
            if completion.hasFailures {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var iconName: String {
        if completion.hasFailures {
            return "exclamationmark.circle.fill"
        }
        switch completion.kind {
        case .installed, .batch:
            return "checkmark.circle.fill"
        case .updated:
            return "arrow.up.circle.fill"
        }
    }

    private var iconColor: Color {
        if completion.hasFailures {
            return .orange
        }
        switch completion.kind {
        case .installed, .batch:
            return .green
        case .updated:
            return .blue
        }
    }

    private func openSummary() {
        NotificationCenter.default.post(name: NSNotification.ShowInstallSummaryNotification, object: nil)
        dismiss()
    }

    private func dismiss() {
        withAnimation(.easeInOut(duration: 0.25)) {
            helper.installCompletion = nil
        }
    }
}

/// Morphing progress control: a fixed 44pt circle that
/// stretches horizontally from its own centre into a pill
/// when tapped (same height, 44pt), and collapses back.
/// The pill is half the old bottom card's width. One number in
/// the centre when collapsed — the current phase's percentage:
/// download % while downloading, install % while installing.
/// The look reuses the material card (regularMaterial,
/// separator stroke, black 0.22 shadow), so it reads as one
/// control, not two. The circle is 44pt everywhere — snapped
/// or free-floating — and never enlarges on drag.
struct DownloadProgressControl: View {
    @ObservedObject var helper: DownloadHelper
    /// True while stretched into the pill.
    var isExpanded: Bool = false
    /// Pill width: half the old bottom card's width
    /// (screen width minus 24pt padding, halved).
    var pillWidth: CGFloat = 208
    /// Collapses the pill back to the circle (set by the
    /// modifier; nil when the control is not expandable).
    /// Attached to the pill body only — the pause / X
    /// buttons are siblings, so tapping one never also
    /// collapses the pill.
    var onBodyTap: (() -> Void)? = nil

    /// Fixed diameter: 44pt, snapped or floating alike.
    static let diameter: CGFloat = 44

    var body: some View {
        ZStack {
            // One shape for both forms: a capsule 44pt wide
            // IS a circle, so the background itself morphs
            // as the width animates.
            Capsule()
                .fill(.regularMaterial)
                .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
            Capsule()
                .strokeBorder(Color(UIColor.separator), lineWidth: 0.5)
            // Collapsed: progress ring + % (the old snapped
            // circle). Fades out as the pill stretches open.
            circleContent
                .opacity(isExpanded ? 0 : 1)
            // Expanded: condensed pill content. Fades in as
            // the pill stretches open; clipped to the capsule
            // so it is revealed by the stretch instead of
            // spilling out while the pill is still narrow.
            DownloadPillContent(helper: helper, onBodyTap: onBodyTap)
                .frame(width: pillWidth)
                .opacity(isExpanded ? 1 : 0)
        }
        .frame(width: isExpanded ? pillWidth : Self.diameter, height: Self.diameter)
        .clipShape(Capsule())
        .animation(.easeInOut(duration: 0.25), value: isExpanded)
        // Remaining-task badge on the circle's top-trailing
        // corner, half outside so it reads as a badge, not
        // part of the ring — and still visible in the
        // edge-snapped %-only form (the corner it sits on
        // stays on screen). Hidden while expanded: the pill's
        // trailing end holds the pause / X buttons, and the
        // count belongs to the collapsed circle. Never
        // intercepts touches.
        .overlay(alignment: .topTrailing) {
            if !isExpanded, helper.remainingTasks > 0 {
                Text("\(helper.remainingTasks)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Capsule().fill(Color.red))
                    .offset(x: 2, y: -5)
                    .allowsHitTesting(false)
            }
        }
    }

    private var circleContent: some View {
        ZStack {
            // Progress ring around the number. Only while a %
            // is actually shown — a stale ring (the previous
            // job's 100%) must not frame a phase label.
            if hasKnownProgress {
                Circle()
                    .stroke(Color(UIColor.tertiarySystemFill), lineWidth: 3)
                    .padding(2)
                Circle()
                    .trim(from: 0, to: CGFloat(currentProgress))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(2)
            }
            if let phaseLabel = helper.pendingPhaseLabel {
                // No % to show yet (fetching the next item, or
                // importing the current one): the queue's phase
                // instead of the old bare download arrow.
                Text(phaseLabel)
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            } else {
                Text("\(Int(currentProgress * 100))%")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.primary)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
        }
    }

    /// Download % while downloading, install % while
    /// installing — the single number the circle shows.
    /// (The installer writes installProgressPercentage from
    /// LCAppListView; downloadProgress comes from the
    /// URLSession delegate in this file.)
    private var currentProgress: Float {
        if helper.isDownloading {
            return min(max(helper.downloadProgress, 0), 1)
        }
        return min(max(helper.installProgressPercentage, 0), 1)
    }

    /// True only while a percentage is actually shown: the
    /// ring and the % are drawn together, and both give way to
    /// the phase label in the gaps (see pendingPhaseLabel).
    private var hasKnownProgress: Bool {
        helper.pendingPhaseLabel == nil
    }
}

public struct DownloadCapsuleModifier: ViewModifier {
    @ObservedObject var helper : DownloadHelper
    @ObservedObject var sharedModel: SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var show = false

    /// Expanded (pill) state: the circle stretches into the
    /// pill in place, and tapping the pill body, or anywhere
    /// outside the pill, collapses back to the circle. The
    /// pill's X keeps the old semantics — confirm, then
    /// cancel everything (DownloadHelper.cancel) — it is NOT
    /// a collapse.
    @State private var isExpanded = false
    /// The circle's centre in the overlay's coordinates, plus
    /// the in-flight drag offset. The dock's model
    /// (MultitaskDockView): a base position and a transient
    /// dragOffset, snapped to an edge on release.
    @State private var circleCenter = CGPoint.zero
    @State private var dragOffset = CGSize.zero
    @State private var hasPlacedCircle = false
    /// Persisted position, as fractions of the screen (so a
    /// rotation keeps the circle in the same relative spot),
    /// plus which edge it is snapped to ("" = free-floating).
    /// -1 = never placed yet: the default spot is used.
    @AppStorage("lc.downloadCircle.relX") private var storedRelX = -1.0
    @AppStorage("lc.downloadCircle.relY") private var storedRelY = -1.0
    @AppStorage("lc.downloadCircle.snappedEdge") private var storedSnappedEdge = ""

    /// True while the circle is snapped to a screen edge.
    /// Position only now — the circle is 44pt whether
    /// snapped or free-floating.
    private var isSnapped: Bool { !storedSnappedEdge.isEmpty }

    public func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { geometry in
                    ZStack {
                        if show {
                            if let completion = helper.installCompletion, !helper.isInstallSessionActive {
                                // The success card is unchanged:
                                // it still replaces the progress
                                // UI in place, bottom-anchored,
                                // and dismisses itself.
                                bottomCard {
                                    CompletionCapsule(helper: helper, completion: completion)
                                }
                            } else {
                                if isExpanded {
                                    // Clear full-screen catcher:
                                    // any tap outside the pill
                                    // collapses back to the circle.
                                    // It sits under the pill, so
                                    // the pill's buttons still work.
                                    Color.clear
                                        .contentShape(Rectangle())
                                        .onTapGesture { collapse() }
                                }
                                // The morphing control: fixed 44pt
                                // circle, stretches into the pill
                                // from its own centre on tap.
                                DownloadProgressControl(
                                    helper: helper,
                                    isExpanded: isExpanded,
                                    pillWidth: pillWidth(in: geometry.size),
                                    onBodyTap: collapse
                                )
                                .position(controlCenter(in: geometry.size))
                                .gesture(circleDragGesture(in: geometry.size))
                                .onTapGesture { toggleExpanded() }
                                .transition(.scale.combined(with: .opacity))
                            }
                        }
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .onAppear {
                        placeCircleIfNeeded(in: geometry.size)
                    }
                    .onChange(of: geometry.size) { newSize in
                        clampCircle(in: newSize)
                    }
                }
            }
            .onAppear {
                refreshShow()
            }
            .onChange(of: helper.isDownloading) { _ in
                refreshShow()
            }
            .onChange(of: helper.isInstallSessionActive) { _ in
                refreshShow()
            }
            .onChange(of: sharedModel.selectedTab) { _ in
                refreshShow()
            }
            .onChange(of: helper.installCompletion) { completion in
                refreshShow()
                if completion != nil {
                    // A result card replaces the progress UI; an
                    // expanded pill must not survive into the
                    // next session.
                    isExpanded = false
                }
                guard let completion else { return }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                // Non-persistent cards dismiss themselves after a
                // few seconds; the batch-with-failures card stays
                // until tapped.
                guard !completion.persistent else { return }
                let cardID = completion.id
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    if helper.installCompletion?.id == cardID {
                        withAnimation(.easeInOut(duration: 0.25)) {
                            helper.installCompletion = nil
                        }
                    }
                }
            }
    }

    /// The bottom-anchored card slot: full width, floating
    /// just above the tab bar. Used for the success card
    /// only now (the progress UI is the morphing circle /
    /// pill, not a bottom card).
    @ViewBuilder
    private func bottomCard<Card: View>(@ViewBuilder content: () -> Card) -> some View {
        VStack {
            Spacer()
            content()
                .padding(.horizontal, 12)
                .padding(.bottom, capsuleBottomOffset)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toggleExpanded() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        withAnimation(.easeInOut(duration: 0.25)) {
            isExpanded.toggle()
        }
    }

    private func collapse() {
        guard isExpanded else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            isExpanded = false
        }
    }

    // MARK: - Circle placement (drag / snap / persist)

    /// The circle's live centre: base position plus the
    /// in-flight drag offset (the dock's model).
    private var circleCenterWithDrag: CGPoint {
        CGPoint(x: circleCenter.x + dragOffset.width, y: circleCenter.y + dragOffset.height)
    }

    /// The control's live centre: when collapsed, the
    /// circle's centre (base position plus the in-flight
    /// drag offset); when expanded, the pill's centre — the
    /// circle's spot clamped so the pill stays fully
    /// on-screen. The pill grows symmetrically from the
    /// circle's centre, and extends rightward when the
    /// circle sits at the left edge, leftward at the right
    /// edge.
    private func controlCenter(in size: CGSize) -> CGPoint {
        isExpanded ? pillCenter(in: size) : circleCenterWithDrag
    }

    /// Pill width: half the old bottom card's width (the
    /// card was full width minus 24pt horizontal padding).
    private func pillWidth(in size: CGSize) -> CGFloat {
        (size.width - 24) / 2
    }

    /// Pill centre: the circle's centre, clamped so the
    /// pill (pillWidth wide) never leaves the screen
    /// (4pt margin, same as the circle clamp).
    private func pillCenter(in size: CGSize) -> CGPoint {
        let width = pillWidth(in: size)
        let half = width / 2
        let x = max(half + 4, min(size.width - half - 4, circleCenter.x))
        return CGPoint(x: x, y: clampedCircleY(circleCenter.y, in: size))
    }

    /// The dock's drag (MultitaskDockView): minimumDistance 8
    /// so a tap still lands, the first 8pt subtracted so the
    /// circle tracks the finger 1:1 once the drag engages,
    /// and the same magnetic snap spring on release. The
    /// circle stays 44pt throughout — dragging away from an
    /// edge no longer enlarges it, and it never sits
    /// off-screen mid-drag.
    private func circleDragGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { value in
                // A drag out of the edge-snapped form unsnaps
                // it (its centre stays, so no jump); a drag
                // while expanded collapses the pill so the
                // finger owns the circle.
                if isSnapped {
                    storedSnappedEdge = ""
                }
                if isExpanded {
                    isExpanded = false
                }
                let translation = value.translation
                let distance = hypot(translation.width, translation.height)
                if distance > 8 {
                    let scale = (distance - 8) / distance
                    dragOffset = CGSize(width: translation.width * scale, height: translation.height * scale)
                } else {
                    dragOffset = .zero
                }
            }
            .onEnded { _ in
                let dropped = circleCenterWithDrag
                dragOffset = .zero
                let target = snapTarget(for: dropped, in: size)
                withAnimation(.spring(response: 0.34, dampingFraction: 0.85)) {
                    circleCenter = target.center
                    storedSnappedEdge = target.edge
                }
                if !target.edge.isEmpty {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                storedRelX = Double(target.center.x / size.width)
                storedRelY = Double(target.center.y / size.height)
            }
    }

    /// Drop within this distance of the left / right edge
    /// snaps to that edge (compact %–only form).
    private var snapThreshold: CGFloat { 72 }
    /// Half the fixed 44pt diameter, for clamping.
    private var freeHalfDiameter: CGFloat { 22 }

    private var safeAreaInsets: UIEdgeInsets {
        sceneDelegate.window?.safeAreaInsets ?? .zero
    }

    /// The dock's snap math (MultitaskDockView): clamp the drop
    /// vertically clear of the status bar / notch and the tab
    /// bar, snap horizontally to the nearest edge when dropped
    /// within the threshold, otherwise keep the drop spot.
    private func snapTarget(for center: CGPoint, in size: CGSize) -> (center: CGPoint, edge: String) {
        let clampedY = clampedCircleY(center.y, in: size)
        if center.x < snapThreshold {
            return (CGPoint(x: snappedCenterX(edge: "left", in: size), y: clampedY), "left")
        }
        if center.x > size.width - snapThreshold {
            return (CGPoint(x: snappedCenterX(edge: "right", in: size), y: clampedY), "right")
        }
        let clampedX = max(freeHalfDiameter + 4, min(size.width - freeHalfDiameter - 4, center.x))
        return (CGPoint(x: clampedX, y: clampedY), "")
    }

    /// Top: below the status bar / notch. Bottom: above the tab
    /// bar (49) + bottom safe area (home indicator), so the
    /// circle never covers a tab or the home indicator.
    private func clampedCircleY(_ y: CGFloat, in size: CGSize) -> CGFloat {
        let minY = safeAreaInsets.top + 44
        let maxY = size.height - safeAreaInsets.bottom - 49 - 44
        return max(minY, min(maxY, y))
    }

    /// Compact 44pt circle, 4pt in from the edge.
    private func snappedCenterX(edge: String, in size: CGSize) -> CGFloat {
        edge == "left" ? 26 : size.width - 26
    }

    /// First layout: restore the persisted spot, or the default
    /// spot (bottom-right, just above the tab bar).
    private func placeCircleIfNeeded(in size: CGSize) {
        guard !hasPlacedCircle else { return }
        hasPlacedCircle = true
        if storedRelX >= 0, storedRelY >= 0 {
            circleCenter = CGPoint(x: storedRelX * size.width, y: storedRelY * size.height)
            clampCircle(in: size)
        } else {
            circleCenter = CGPoint(
                x: size.width - 48,
                y: size.height - safeAreaInsets.bottom - 49 - 48
            )
        }
    }

    /// Keep the circle on screen after a rotation / size change.
    private func clampCircle(in size: CGSize) {
        var center = circleCenter
        if isSnapped {
            center.x = snappedCenterX(edge: storedSnappedEdge, in: size)
        } else {
            center.x = max(freeHalfDiameter + 4, min(size.width - freeHalfDiameter - 4, center.x))
        }
        center.y = clampedCircleY(center.y, in: size)
        circleCenter = center
    }

    // The control lives for the whole install session — downloads
    // and the install phases in between — and then hands its
    // place to the success card when the session report sets one.
    // The progress form shows on EVERY tab, the sources tab
    // included (Ann 2026-11-27, reversing the 2026-11-25 rule
    // that hid it there): the circle / pill is the session's
    // control panel — pause / cancel, queue count, the install
    // phase — while a source row's ring is only that row's
    // progress; the two are not duplicates, and a control that
    // pops in and out as tabs change reads as a bug. Result
    // cards (success / batch failures) show on every tab as
    // before.
    private func refreshShow() {
        let resultCard = helper.installCompletion != nil && !helper.isInstallSessionActive
        let progress = helper.isDownloading || helper.isInstallSessionActive
        let newShow = resultCard || progress
        withAnimation(.easeInOut(duration: 0.25)) {
            show = newShow
            if !newShow {
                isExpanded = false
            }
        }
    }

    // Tab bar height (49) + bottom safe area + a small gap, so the
    // success card floats just above the tab bar on any device.
    private var capsuleBottomOffset: CGFloat {
        49 + (sceneDelegate.window?.safeAreaInsets.bottom ?? 0) + 10
    }
}

extension View {
    // Internal, not public: SharedModel is an internal type, so
    // a public signature cannot name it (build error caught
    // 2026-11-25). The only caller is in this module anyway.
    func downloadCapsule(helper: DownloadHelper, sharedModel: SharedModel) -> some View {
        self.modifier(DownloadCapsuleModifier(helper: helper, sharedModel: sharedModel))
    }

    /// The shared material-card look of the progress capsule and
    /// its success card.
    func downloadCapsuleChrome() -> some View {
        self
            .padding(12)
            .background {
                RoundedRectangle(cornerRadius: 22)
                    .fill(.regularMaterial)
                    .shadow(color: .black.opacity(0.22), radius: 12, y: 4)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22)
                    .strokeBorder(Color(UIColor.separator), lineWidth: 0.5)
            }
    }
}
