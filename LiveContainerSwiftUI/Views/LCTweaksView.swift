//
//  LCTweaksView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct LCTweakItem : Hashable {
    let fileUrl: URL
    let isFolder: Bool
    let isFramework: Bool
    let isTweak: Bool
    let isEnabled: Bool
    // Whether the file is currently validly signed on disk.
    // Read from the real code signature (checkCodeSignature),
    // never from a stored flag, so the mark cannot lie.
    let isSigned: Bool
    // Aggregate signature state of the plugins inside a
    // folder (always .none for non-folders). Computed when
    // the item is built, from the same per-plugin check the
    // plugin rows use. No default here: a let with a default
    // is already initialised, so the explicit init below could
    // not assign it again — the default lives on the init's
    // parameter instead.
    let folderSignState: LCFolderSignState

    /// Aggregate signature state of the plugins inside a
    /// folder, for the folder row's leading mark.
    enum LCFolderSignState {
        /// No signable plugin inside (or not a folder): no mark.
        case none
        /// At least one signable plugin inside, all signed.
        case allSigned
        /// At least one signable plugin inside, at least one unsigned.
        case someUnsigned
    }

    /// Explicit memberwise init. The compiler does not
    /// synthesise a memberwise init taking the defaulted
    /// folderSignState (the build failed with "extra argument"
    /// at every call site that passed it), so the call sites
    /// pass it explicitly here. Defaults to .none so the
    /// plain-file call sites need no change.
    init(fileUrl: URL, isFolder: Bool, isFramework: Bool, isTweak: Bool, isEnabled: Bool, isSigned: Bool, folderSignState: LCFolderSignState = .none) {
        self.fileUrl = fileUrl
        self.isFolder = isFolder
        self.isFramework = isFramework
        self.isTweak = isTweak
        self.isEnabled = isEnabled
        self.isSigned = isSigned
        self.folderSignState = folderSignState
    }

    var displayName: String {
        let name = fileUrl.lastPathComponent
        return isEnabled ? name : String(name.dropLast(LCTweakItem.disabledSuffix.count))
    }

    static let disabledSuffix = ".disabled"

    // True when the plugin's executable carries a valid code
    // signature right now. Only .dylib files and .framework
    // bundles are signable; anything else is never marked.
    static func isExecutableSigned(fileUrl: URL, isFramework: Bool, isTweak: Bool) -> Bool {
        guard isFramework || isTweak else { return false }
        let executableURL: URL
        if isFramework {
            guard let bundle = Bundle(url: fileUrl), let exec = bundle.executableURL else { return false }
            executableURL = exec
        } else {
            executableURL = fileUrl
        }
        return checkCodeSignature((executableURL.path as NSString).utf8String)
    }

    // Aggregate signature state of the plugins inside a
    // folder. All-or-nothing: the folder reads signed only
    // when every signable plugin inside is signed, otherwise
    // unsigned — one unsigned plugin makes the whole folder
    // unsigned. A folder with no signable plugin inside shows
    // no mark at all.
    // Each plugin is judged by the same isExecutableSigned
    // check the plugin rows use, and nested folders are
    // scanned too, so the mark matches what the folder shows
    // when opened.
    static func aggregateSignState(folderUrl: URL) -> LCFolderSignState {
        aggregateSignState(folderUrl: folderUrl, depth: 0)
    }

    private static func aggregateSignState(folderUrl: URL, depth: Int) -> LCFolderSignState {
        // Tweak folders are shallow; cap the recursion so a
        // symlink loop (or a pathological nest) cannot spin.
        guard depth < 4 else { return .none }
        let fm = FileManager()
        guard let files = try? fm.contentsOfDirectory(atPath: folderUrl.path) else { return .none }
        var foundSignable = false
        var allSigned = true
        for fileName in files {
            let fileUrl = folderUrl.appendingPathComponent(fileName)
            var isDir: ObjCBool = false
            fm.fileExists(atPath: fileUrl.path, isDirectory: &isDir)
            let isEnabled = !fileName.hasSuffix(disabledSuffix)
            let baseName = isEnabled ? fileName : String(fileName.dropLast(disabledSuffix.count))
            if isDir.boolValue {
                if baseName.hasSuffix(".framework") {
                    foundSignable = true
                    if !isExecutableSigned(fileUrl: fileUrl, isFramework: true, isTweak: false) {
                        allSigned = false
                    }
                } else {
                    // Nested folder: its plugins count too.
                    let sub = aggregateSignState(folderUrl: fileUrl, depth: depth + 1)
                    if sub != .none {
                        foundSignable = true
                        if sub != .allSigned {
                            allSigned = false
                        }
                    }
                }
            } else if baseName.hasSuffix(".dylib") {
                foundSignable = true
                if !isExecutableSigned(fileUrl: fileUrl, isFramework: false, isTweak: true) {
                    allSigned = false
                }
            }
        }
        guard foundSignable else { return .none }
        return allSigned ? .allSigned : .someUnsigned
    }
}

struct LCTweakFolderView : View {
    @State var baseUrl : URL
    @State var tweakItems : [LCTweakItem]
    private var isRoot : Bool
    @EnvironmentObject private var sharedModel: SharedModel
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    
    @StateObject private var newFolderInput = InputHelper()
    
    @StateObject private var renameFileInput = InputHelper()
    
    @State private var choosingTweak = false
    
    @State private var isTweakSigning = false

    // Transient feedback shown right after tapping Sign.
    // Auto-dismisses; tap to dismiss early.
    @State private var signFeedback: String?
    @State private var signFeedbackIsGood = true
    
    init(baseUrl: URL, isRoot: Bool = false) {
        _baseUrl = State(initialValue: baseUrl)
        self.isRoot = isRoot
        var tmpTweakItems : [LCTweakItem] = []
        let fm = FileManager()
        do {
            let files = try fm.contentsOfDirectory(atPath: baseUrl.path)
            for fileName in files {
                let fileUrl = baseUrl.appendingPathComponent(fileName)
                var isFolder : ObjCBool = false
                fm.fileExists(atPath: fileUrl.path, isDirectory: &isFolder)
                let isEnabled = !fileName.hasSuffix(LCTweakItem.disabledSuffix)
                let baseName = isEnabled ? fileName : String(fileName.dropLast(LCTweakItem.disabledSuffix.count))
                let isFramework = isFolder.boolValue && baseName.hasSuffix(".framework")
                let isTweak = !isFolder.boolValue && baseName.hasSuffix(".dylib")
                let isSigned = LCTweakItem.isExecutableSigned(fileUrl: fileUrl, isFramework: isFramework, isTweak: isTweak)
                // Folder rows carry the aggregate of the plugins
                // inside; plain files never do.
                let folderState: LCTweakItem.LCFolderSignState = (isFolder.boolValue && !isFramework)
                    ? LCTweakItem.aggregateSignState(folderUrl: fileUrl)
                    : .none
                tmpTweakItems.append(LCTweakItem(fileUrl: fileUrl, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: isEnabled, isSigned: isSigned, folderSignState: folderState))
            }
            _tweakItems = State(initialValue: tmpTweakItems)
        } catch {
            NSLog("[LC] failed to load tweaks \(error.localizedDescription)")
            _errorShow = State(initialValue: true)
            _errorInfo = State(initialValue: error.localizedDescription)
            _tweakItems = State(initialValue: [])
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(tweakItems, id:\.self) { tweakItem in
                    HStack {
                        // Signature mark first, ahead of the
                        // icon: signed / unsigned for plugins,
                        // the aggregate for folders.
                        signMark(for: tweakItem)
                            .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        Group {
                            if tweakItem.isFolder && !tweakItem.isFramework {
                                Label(tweakItem.displayName, systemImage: "folder.fill")
                                Spacer()
                                Image(systemName: "chevron.forward")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(.secondary)
                            } else if tweakItem.isFramework {
                                Label(tweakItem.displayName, systemImage: "shippingbox.fill")
                                Spacer()
                            } else if tweakItem.isTweak {
                                Label(tweakItem.displayName, systemImage: "building.columns.fill")
                                Spacer()
                            } else {
                                Label(tweakItem.displayName, systemImage: "document.fill")
                                Spacer()
                            }
                        }
                        .labelStyle(RowIconLabelStyle())
                        .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        if tweakItem.displayName != "TweakLoader.dylib" {
                            Toggle("", isOn: Binding(
                                get: { tweakItem.isEnabled },
                                set: { setTweakEnabled(tweakItem: tweakItem, enabled: $0) }
                            ))
                            .labelsHidden()
                        }
                    }
                    .background {
                        // Hidden link so the folder row navigates
                        // without the toggle triggering it. In
                        // .background so it takes no part in the
                        // row's layout: the folder Label is now a
                        // direct Group child like the file rows,
                        // so its leading edge matches theirs.
                        // (The ZStack + inner HStack nesting it
                        // replaced dropped the 8pt HStack spacing
                        // between the sign mark and the Label,
                        // shifting the whole folder row ~8pt left
                        // of the file rows. List still detects the
                        // link in .background, so the row stays
                        // navigable; the Toggle sits above it in
                        // the foreground, so tapping the Toggle
                        // still toggles instead of navigating.)
                        if tweakItem.isFolder && !tweakItem.isFramework {
                            NavigationLink {
                                LCTweakFolderView(baseUrl: tweakItem.fileUrl, isRoot: false)
                            } label: {
                                EmptyView()
                            }
                            .opacity(0)
                        }
                    }
                    .contextMenu {
                        Button {
                            Task { await renameTweakItem(tweakItem: tweakItem)}
                        } label: {
                            Label("lc.common.rename".loc, systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            deleteTweakItem(tweakItem: tweakItem)
                        } label: {
                            Label("lc.common.delete".loc, systemImage: "trash")
                        }
                    }

                }.onDelete { indexSet in
                    deleteTweakItem(indexSet: indexSet)
                }
            } footer: {
                if isRoot {
                    Text("lc.tweakView.globalFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                } else {
                    Text("lc.tweakView.appFolderDesc".loc)
                        .foregroundStyle(.gray)
                        .font(.system(size: 12))
                }
            }
        }
        // Re-read signatures on appear (e.g. coming back from
        // a subfolder where a plugin was toggled or signed),
        // so the marks — and the folder aggregates — never go
        // stale.
        .onAppear {
            refreshSignedStates()
        }
        // Feedback toast after tapping Sign: a capsule pinned to
        // the top, green on success, orange when nothing was signed.
        // Auto-dismisses after 3 s; tap to dismiss early.
        .overlay(alignment: .top) {
            if let feedback = signFeedback {
                HStack(spacing: 6) {
                    Image(systemName: signFeedbackIsGood ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    Text(feedback)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                }
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(signFeedbackIsGood ? Color.green : Color.orange, in: Capsule())
                .shadow(radius: 4)
                .padding(.top, 8)
                .padding(.horizontal, 16)
                .transition(.move(edge: .top).combined(with: .opacity))
                .onTapGesture {
                    withAnimation { signFeedback = nil }
                }
            }
        }
        .navigationTitle(isRoot ? "lc.tabView.tweaks".loc : baseUrl.lastPathComponent)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning && LCSharedUtils.certificatePassword() != nil {
                    Button {
                        Task { await signAllTweaks() }
                    } label: {
                        Label("sign".loc, systemImage: "signature")
                    }
                }

            }
            ToolbarItem(placement: .topBarTrailing) {
                if !isTweakSigning {
                    Menu {
                        Button {
                            if choosingTweak {
                                choosingTweak = false
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: {
                                    choosingTweak = true
                                })
                            } else {
                                choosingTweak = true
                            }
                        } label: {
                            Label("lc.tweakView.importTweak".loc, systemImage: "square.and.arrow.down")
                        }
                        
                        Button {
                            Task { await createNewFolder() }
                        } label: {
                            Label("lc.tweakView.newFolder".loc, systemImage: "folder.badge.plus")
                        }
                    } label: {
                        Label("add", systemImage: "plus")
                    }
                } else {
                    ProgressView().progressViewStyle(.circular)
                }

            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {
            })
        } message: {
            Text(errorInfo)
        }
        .textFieldAlert(
            isPresented: $newFolderInput.show,
            title: "lc.common.enterNewFolderName".loc,
            text: $newFolderInput.initVal,
            placeholder: "",
            action: { newText in
                newFolderInput.close(result: newText)
            },
            actionCancel: {_ in
                newFolderInput.close(result: "")
            }
        )
        .textFieldAlert(
            isPresented: $renameFileInput.show,
            title: "lc.common.enterNewName".loc,
            text: $renameFileInput.initVal,
            placeholder: "",
            action: { newText in
                renameFileInput.close(result: newText)
            },
            actionCancel: {_ in
                renameFileInput.close(result: "")
            }
        )
        .betterFileImporter(isPresented: $choosingTweak, types: [.dylib, .lcFramework, /*.deb*/], multiple: true, callback: { fileUrls in
            Task { await startInstallTweak(fileUrls) }
        }, onDismiss: {
            choosingTweak = false
        })
    }
    
    /// Leading signature mark for one row. Signable plugins
    /// (dylib / framework) always show one — signed green,
    /// unsigned orange (the same orange the post-sign toast
    /// uses for "nothing signed"); folder rows show the
    /// aggregate of the plugins inside; anything else shows
    /// nothing. Compact (caption2) so it never stretches the
    /// row.
    @ViewBuilder
    private func signMark(for tweakItem: LCTweakItem) -> some View {
        if tweakItem.isTweak || tweakItem.isFramework {
            signMarkLabel(signed: tweakItem.isSigned)
        } else if tweakItem.isFolder {
            switch tweakItem.folderSignState {
            case .allSigned:
                signMarkLabel(signed: true)
            case .someUnsigned:
                signMarkLabel(signed: false)
            case .none:
                EmptyView()
            }
        }
    }

    /// Distance from a body text line's baseline up to the
    /// centre of the line — the point a Label centres its
    /// icon on. Derived from the live body font metrics, so
    /// it follows Dynamic Type instead of hard-coding a
    /// point size.
    private static var bodyLineCentreAboveBaseline: CGFloat {
        let body = UIFont.preferredFont(forTextStyle: .body)
        // descender is negative, so this is (ascent − descent) / 2.
        return (body.ascender + body.descender) / 2
    }

    /// Row filename Label style: centres the leading icon on the
    /// body text line's centre. A bare Label lays its icon out on
    /// the glyph's own baseline, and SF Symbols differ in optical
    /// size/baseline per glyph — folder.fill sits visibly off-line
    /// against document.fill / building.columns.fill /
    /// shippingbox.fill at the same font size, so the folder row's
    /// icon never lined up with the file rows'. The .88 attempt
    /// centred each glyph's own bounding box (dimensions.height/2),
    /// but that is not enough: a glyph's visible shape is not
    /// centred in its own box — folder.fill's bulk sits low, so
    /// centring its box still leaves the folder visibly low
    /// against the temple/document glyphs (device screenshot
    /// 2026-12-06 15:46, 3.8.15.88). So every icon is now forced
    /// into the SAME fixed square frame and centred in it, and the
    /// alignment guide uses the frame's fixed height, not the
    /// glyph's own height — all four glyphs share identical
    /// geometry, so their visual centres land on one line. Only
    /// the icon placement is forced; the title is untouched.
    /// Applied to the row Group only — the context-menu and
    /// toolbar Labels keep the default style.
    private struct RowIconLabelStyle: LabelStyle {
        /// Fixed icon box: the body line is ~21pt tall, so a
        /// 22pt square holds any of the four glyphs with room
        /// to centre them.
        private static let iconBox: CGFloat = 22

        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                configuration.icon
                    .frame(width: Self.iconBox, height: Self.iconBox, alignment: .center)
                    .alignmentGuide(.firstTextBaseline) { _ in
                        Self.iconBox / 2 + LCTweakFolderView.bodyLineCentreAboveBaseline
                    }
                configuration.title
            }
        }
    }

    /// The mark itself: seal icon + Signed / Unsigned.
    /// The seal icon is body-sized (17pt) so it sits at the
    /// same visual size as the file/folder icon in the Label
    /// next to it; only the text stays caption2. The inner
    /// HStack is aligned on .firstTextBaseline, so the mark's
    /// caption2 text and the Label's body filename share one
    /// baseline. A smaller font's baseline otherwise sits
    /// higher when both lines are vertically centred, because
    /// a line's baseline is (ascender + descender) / 2 below
    /// its centre and that distance grows with the font size
    /// — which is why the row still looked crooked after the
    /// .85 fix: the icons matched, the texts did not. The seal
    /// is centred on the body line's centre with an alignment
    /// guide, so it sits exactly where the Label's file icon
    /// sits. The row HStack stays vertically centred, so the
    /// Toggle and the folder chevron are unaffected.
    private func signMarkLabel(signed: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 2) {
            Image(systemName: signed ? "checkmark.seal.fill" : "xmark.seal.fill")
                .font(.system(size: 17))
                .alignmentGuide(.firstTextBaseline) { dimensions in
                    dimensions.height / 2 + Self.bodyLineCentreAboveBaseline
                }
            Text(signed ? "lc.tweakView.signed".loc : "lc.tweakView.unsigned".loc)
                .font(.caption2.weight(.semibold))
        }
        .foregroundColor(signed ? .green : .orange)
    }

    func setTweakEnabled(tweakItem: LCTweakItem, enabled: Bool) {
        if tweakItem.isEnabled == enabled {
            return
        }
        let displayName = tweakItem.displayName
        let newName = enabled ? displayName : displayName + LCTweakItem.disabledSuffix
        let newUrl = baseUrl.appendingPathComponent(newName)
        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        guard let index = tweakItems.firstIndex(of: tweakItem) else {
            return
        }
        tweakItems[index] = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: enabled, isSigned: tweakItem.isSigned, folderSignState: tweakItem.folderSignState)
    }

    func deleteTweakItem(indexSet: IndexSet) {
        var indexToRemove : [Int] = []
        let fm = FileManager()
        do {
            for i in indexSet {
                let tweakItem = tweakItems[i]
                try fm.removeItem(at: tweakItem.fileUrl)
                indexToRemove.append(i)
            }
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        if isRoot {
            for iToRemove in indexToRemove {
                sharedModel.tweakFolderNames.removeAll(where: { s in
                    return s == tweakItems[iToRemove].displayName
                })
            }
        }

        tweakItems.remove(atOffsets: IndexSet(indexToRemove))
    }

    func deleteTweakItem(tweakItem: LCTweakItem) {
        var indexToRemove : Int?
        let fm = FileManager()
        do {

            try fm.removeItem(at: tweakItem.fileUrl)
            indexToRemove = tweakItems.firstIndex(where: { s in
                return s == tweakItem
            })
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }

        guard let indexToRemove = indexToRemove else {
            return
        }
        tweakItems.remove(at: indexToRemove)
        if isRoot {
            sharedModel.tweakFolderNames.removeAll(where: { s in
                return s == tweakItem.displayName
            })
        }
    }
    
    func renameTweakItem(tweakItem: LCTweakItem) async {
        guard let newName = await renameFileInput.open(initVal: tweakItem.displayName), newName != "" else {
            return
        }

        let indexToRename = tweakItems.firstIndex(where: { s in
            return s == tweakItem
        })
        guard let indexToRename = indexToRename else {
            return
        }
        let newFileName = tweakItem.isEnabled ? newName : newName + LCTweakItem.disabledSuffix
        let newUrl = self.baseUrl.appendingPathComponent(newFileName)

        let fm = FileManager()
        do {
            try fm.moveItem(at: tweakItem.fileUrl, to: newUrl)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        tweakItems.remove(at: indexToRename)
        let newTweakItem = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: tweakItem.isEnabled, isSigned: tweakItem.isSigned, folderSignState: tweakItem.folderSignState)
        tweakItems.insert(newTweakItem, at: indexToRename)

        if isRoot {
            let indexToRename2 = sharedModel.tweakFolderNames.firstIndex(of: tweakItem.displayName)
            guard let indexToRename2 = indexToRename2 else {
                return
            }
            sharedModel.tweakFolderNames.remove(at: indexToRename2)
            sharedModel.tweakFolderNames.insert(newName, at: indexToRename2)

        }
    }
    
    func signAllTweaks() async {
        do {
            defer {
                isTweakSigning = false
            }
            
            let outcome = try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: true) { p in
                isTweakSigning = true
            }
            // Re-read the real signatures so the rows show the new state.
            refreshSignedStates()
            switch outcome {
            case .signed(let count):
                showSignFeedback("lc.tweakView.signDone %@".localizeWithFormat("\(count)"), isGood: true)
            case .alreadySigned:
                showSignFeedback("lc.tweakView.signAlreadySigned".loc, isGood: true)
            case .noFiles:
                showSignFeedback("lc.tweakView.signNoFiles".loc, isGood: false)
            case .skippedNoCertificate:
                showSignFeedback("lc.tweakView.signNoCertificate".loc, isGood: false)
            case .skippedFolderMissing:
                showSignFeedback("lc.tweakView.signFolderMissing".loc, isGood: false)
            }

        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }

    // Re-check every row's code signature on disk. This is what
    // the signed marks show, so a mark is only ever set when the
    // file is actually validly signed. Folder aggregates are
    // re-computed too.
    func refreshSignedStates() {
        tweakItems = tweakItems.map { item in
            LCTweakItem(fileUrl: item.fileUrl, isFolder: item.isFolder, isFramework: item.isFramework, isTweak: item.isTweak, isEnabled: item.isEnabled, isSigned: LCTweakItem.isExecutableSigned(fileUrl: item.fileUrl, isFramework: item.isFramework, isTweak: item.isTweak), folderSignState: (item.isFolder && !item.isFramework) ? LCTweakItem.aggregateSignState(folderUrl: item.fileUrl) : .none)
        }
    }

    // Show the post-sign feedback toast. It auto-dismisses after
    // 3 s (only clears if no newer message replaced it).
    func showSignFeedback(_ message: String, isGood: Bool) {
        signFeedbackIsGood = isGood
        withAnimation {
            signFeedback = message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if signFeedback == message {
                withAnimation { signFeedback = nil }
            }
        }
    }
    
    func createNewFolder() async {
        guard let newName = await renameFileInput.open(), newName != "" else {
            return
        }
        let fm = FileManager()
        let dest = baseUrl.appendingPathComponent(newName)
        do {
            try fm.createDirectory(at: dest, withIntermediateDirectories: false)
        } catch {
            errorShow = true
            errorInfo = error.localizedDescription
            return
        }
        tweakItems.append(LCTweakItem(fileUrl: dest, isFolder: true, isFramework: false, isTweak: false, isEnabled: true, isSigned: false))
        if isRoot {
            sharedModel.tweakFolderNames.append(newName)
        }
    }
    
    func startInstallTweak(_ urls: [URL]) async {
        do {
            let fm = FileManager()
            // Sign right after import: a guest restored on relaunch
            // loads global tweaks without passing the launch signing.
            
            for fileUrl in urls {
                // handle deb file
                if(!fileUrl.isFileURL) {
                    throw "lc.tweakView.notFileError %@".localizeWithFormat(fileUrl.lastPathComponent)
                }
                let toPath = self.baseUrl.appendingPathComponent(fileUrl.lastPathComponent)
                try fm.moveItem(at: fileUrl, to: toPath)
                LCParseMachO((toPath.path as NSString).utf8String, false) { path, header, _, _ in
                    LCPatchAddRPath(path, header);
                }

                let isFramework = toPath.lastPathComponent.hasSuffix(".framework")
                let isTweak = toPath.lastPathComponent.hasSuffix(".dylib")
                let isSigned = LCTweakItem.isExecutableSigned(fileUrl: toPath, isFramework: isFramework, isTweak: isTweak)
                self.tweakItems.append(LCTweakItem(fileUrl: toPath, isFolder: false, isFramework: isFramework, isTweak: isTweak, isEnabled: true, isSigned: isSigned))
            }
            try await LCUtils.signTweaks(tweakFolderUrl: self.baseUrl, force: false)
            refreshSignedStates()
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true            
            return
        }
    }
}

struct LCTweaksView: View {
    var body: some View {
        NavigationView {
            LCTweakFolderView(baseUrl: LCPath.tweakPath, isRoot: true)
        }
        .navigationViewStyle(StackNavigationViewStyle())

    }
}
