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

    // True when this item is a plain folder and every signable
    // item inside it is currently validly signed (see
    // checkFolderAllSigned). Only meaningful for folders;
    // always false for files and .framework bundles.
    // No default here: the explicit init below assigns it once,
    // and a default here would double-initialize the let.
    let isFolderAllSigned: Bool

    // Explicit memberwise init: the synthesized one does not
    // accept the newer isFolderAllSigned argument, so call
    // sites passing it fail to compile without this.
    init(fileUrl: URL, isFolder: Bool, isFramework: Bool, isTweak: Bool, isEnabled: Bool, isSigned: Bool, isFolderAllSigned: Bool = false) {
        self.fileUrl = fileUrl
        self.isFolder = isFolder
        self.isFramework = isFramework
        self.isTweak = isTweak
        self.isEnabled = isEnabled
        self.isSigned = isSigned
        self.isFolderAllSigned = isFolderAllSigned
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

    // True when a plain folder contains at least one signable
    // item (.dylib file or .framework bundle, searched
    // recursively) and every signable item inside is currently
    // validly signed. An empty folder, or one with no signable
    // items, is false. Lets a folder row carry the same green
    // mark as a signed plugin. Mirrors the signTweaks walk:
    // plain subfolders are recursed into, .disabled folders
    // are skipped, symlinks are never followed.
    static func checkFolderAllSigned(folderUrl: URL) -> Bool {
        let fm = FileManager.default
        var foundSignable = false
        var allSigned = true
        func walk(_ url: URL, depth: Int) {
            guard depth < 8, allSigned else { return }
            guard let entries = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) else { return }
            for entry in entries {
                guard allSigned else { return }
                guard let attributes = try? fm.attributesOfItem(atPath: entry.path),
                      let fileType = attributes[.type] as? FileAttributeType,
                      (fileType == FileAttributeType.typeDirectory || fileType == FileAttributeType.typeRegular) else { continue }
                let name = entry.lastPathComponent
                let baseName = name.hasSuffix(disabledSuffix) ? String(name.dropLast(disabledSuffix.count)) : name
                if fileType == FileAttributeType.typeDirectory {
                    if baseName.hasSuffix(".framework") {
                        foundSignable = true
                        if !isExecutableSigned(fileUrl: entry, isFramework: true, isTweak: false) {
                            allSigned = false
                        }
                    } else {
                        if name.hasSuffix(disabledSuffix) { continue }
                        walk(entry, depth: depth + 1)
                    }
                } else if baseName.hasSuffix(".dylib") {
                    foundSignable = true
                    if !isExecutableSigned(fileUrl: entry, isFramework: false, isTweak: true) {
                        allSigned = false
                    }
                }
            }
        }
        walk(folderUrl, depth: 0)
        return foundSignable && allSigned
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
                let isFolderAllSigned = (isFolder.boolValue && !isFramework) ? LCTweakItem.checkFolderAllSigned(folderUrl: fileUrl) : false
                tmpTweakItems.append(LCTweakItem(fileUrl: fileUrl, isFolder: isFolder.boolValue, isFramework: isFramework, isTweak: isTweak, isEnabled: isEnabled, isSigned: isSigned, isFolderAllSigned: isFolderAllSigned))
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
                        Group {
                            if tweakItem.isFolder && !tweakItem.isFramework {
                                // hidden link so the row navigates without the toggle triggering it
                                ZStack {
                                    NavigationLink {
                                        LCTweakFolderView(baseUrl: tweakItem.fileUrl, isRoot: false)
                                    } label: {
                                        EmptyView()
                                    }
                                    .opacity(0)
                                    HStack {
                                        Label(tweakItem.displayName, systemImage: "folder.fill")
                                        Spacer()
                                        Image(systemName: "chevron.forward")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundColor(.secondary)
                                    }
                                }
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
                        .opacity(tweakItem.isEnabled ? 1 : 0.4)
                        // Signed mark: for a signable plugin whose
                        // code signature is currently valid on disk,
                        // and for a plain folder whose every signable
                        // item inside is validly signed.
                        if ((tweakItem.isTweak || tweakItem.isFramework) && tweakItem.isSigned)
                            || (tweakItem.isFolder && !tweakItem.isFramework && tweakItem.isFolderAllSigned) {
                            HStack(spacing: 2) {
                                Image(systemName: "checkmark.seal.fill")
                                Text("lc.tweakView.signed".loc)
                            }
                            .font(.caption2.weight(.semibold))
                            .foregroundColor(.green)
                        }
                        if tweakItem.displayName != "TweakLoader.dylib" {
                            Toggle("", isOn: Binding(
                                get: { tweakItem.isEnabled },
                                set: { setTweakEnabled(tweakItem: tweakItem, enabled: $0) }
                            ))
                            .labelsHidden()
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
        tweakItems[index] = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: enabled, isSigned: tweakItem.isSigned, isFolderAllSigned: tweakItem.isFolderAllSigned)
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
        let newTweakItem = LCTweakItem(fileUrl: newUrl, isFolder: tweakItem.isFolder, isFramework: tweakItem.isFramework, isTweak: tweakItem.isTweak, isEnabled: tweakItem.isEnabled, isSigned: tweakItem.isSigned, isFolderAllSigned: tweakItem.isFolderAllSigned)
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
    // file is actually validly signed.
    func refreshSignedStates() {
        tweakItems = tweakItems.map { item in
            LCTweakItem(fileUrl: item.fileUrl, isFolder: item.isFolder, isFramework: item.isFramework, isTweak: item.isTweak, isEnabled: item.isEnabled, isSigned: LCTweakItem.isExecutableSigned(fileUrl: item.fileUrl, isFramework: item.isFramework, isTweak: item.isTweak), isFolderAllSigned: (item.isFolder && !item.isFramework) ? LCTweakItem.checkFolderAllSigned(folderUrl: item.fileUrl) : false)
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
            // we will sign later before app launch
            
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
