//
//  LCBundledSideStoreTranslator.swift
//  LiveContainerSwiftUI
//
//  内置 SideStore 翻译插件（dompling 的 SideStoreTranslator.dylib）
//  的部署。二合一包里以 base64 形式携带——散装 dylib 会被装机重签
//  改坏加载命令，和 CZFKeepAlive 同样的教训——LC 启动时解码、写
//  进全局插件目录的 SideStoreTranslator 子文件夹并签名。子文件
//  夹不会被 TweakLoader 自动加载（它只加载根目录和各 App 自选
//  的文件夹），LCBootstrap 在内置 SideStore 启动时单独 dlopen
//  它，所以这个插件只进 SideStore，不进其他 App。独立版没有
//  base64 资源，本部署自动跳过。
//

import CryptoKit
import Foundation

enum LCBundledSideStoreTranslator {
    private static let folderName = "SideStoreTranslator"
    private static let dylibName = "SideStoreTranslator.dylib"
    private static let signedDigestKey = "LCSideStoreTranslatorSignedDigest"

    static func sync() {
        guard let b64URL = Bundle.main.url(forResource: "SideStoreTranslator.dylib", withExtension: "b64"),
              let b64Data = try? Data(contentsOf: b64URL),
              let data = Data(base64Encoded: b64Data, options: .ignoreUnknownCharacters) else {
            return
        }
        let fm = FileManager.default
        // 签名纪律与 CZFKeepAlive 部署一致：内容变了才重签；已签
        // 摘要存标准 defaults（重装会清掉），对不上时也重签一次。
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let alreadySigned = UserDefaults.standard.string(forKey: signedDigestKey) == digest
        var foldersToSign: [URL] = []
        for root in [LCPath.tweakPath, LCPath.lcGroupTweakPath] {
            let folder = root.appendingPathComponent(folderName)
            // 用户把 dylib 改名成 .disabled 就是要关掉它：尊重这个
            // 状态，不再重新部署这个文件夹。
            if fm.fileExists(atPath: folder.appendingPathComponent(dylibName + ".disabled").path) {
                continue
            }
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent(dylibName)
            let existing = try? Data(contentsOf: dest)
            var updated = false
            if existing != data {
                // 先写临时文件再换位，写失败时旧文件原样保留。
                let tmp = dest.appendingPathExtension("tmp")
                try? fm.removeItem(at: tmp)
                if (try? data.write(to: tmp)) != nil {
                    try? fm.removeItem(at: dest)
                    try? fm.moveItem(at: tmp, to: dest)
                    updated = true
                }
            }
            // A matching digest alone is not proof the file is
            // signed: before .31 the digest was saved even when
            // signTweaks silently skipped signing (e.g. no
            // certificate password), so a stale digest can claim
            // "signed" for an unsigned file. Only skip when the
            // file on disk is also validly signed right now;
            // otherwise re-sign and self-heal the digest.
            if updated || !alreadySigned || !checkCodeSignature((dest.path as NSString).utf8String) {
                foldersToSign.append(folder)
            }
        }
        guard !foldersToSign.isEmpty else { return }
        // 两个文件夹的签名在一个 Task 里串行做：LCUtils 的签名机
        // 器不是并发安全的（CZFKeepAlive 部署的既有教训）。
        // 只有两个文件夹都真正签上了才存摘要：没有证书密码时
        // signTweaks 会静默返回（不抛错），直接存摘要会让以后
        // 启动永远跳过签名，而插件一直没签上。
        Task {
            var allSigned = true
            for folder in foldersToSign {
                do {
                    let outcome = try await LCUtils.signTweaks(tweakFolderUrl: folder, force: true)
                    if !outcome.didSign {
                        NSLog("[SideStoreTranslator] sign skipped for %@: %@", folder.path, "\(outcome)")
                        allSigned = false
                    }
                } catch {
                    NSLog("[SideStoreTranslator] sign failed for %@: %@", folder.path, error.localizedDescription)
                    return
                }
            }
            guard allSigned else { return }
            UserDefaults.standard.set(digest, forKey: signedDigestKey)
        }
    }
}
