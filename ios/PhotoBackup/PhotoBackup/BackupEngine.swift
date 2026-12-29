import CryptoKit
import Foundation
import Photos
import SwiftUI
import UIKit

enum BackupError: LocalizedError {
    case photoAccessDenied
    case deleteFailed

    var errorDescription: String? {
        switch self {
        case .photoAccessDenied:
            return "没有照片访问权限，请在 设置 > 隐私与安全性 > 照片 中允许访问"
        case .deleteFailed:
            return "删除照片失败"
        }
    }
}

@MainActor
final class BackupEngine: ObservableObject {
    @Published var serverURL: String
    @Published var token: String
    @Published private(set) var isRunning = false
    @Published private(set) var isBackupRunning = false
    @Published var statusText = "未连接"
    @Published var currentFile = ""
    @Published var totalLibraryAssets = 0
    @Published var completedAssetsThisRun = 0
    @Published var uploadedFileCount = 0
    @Published var lastError = ""
    @Published var logLines: [String] = []
    @Published var pendingDeletionCount = 0
    @Published var maxAssets: Int

    private let defaults = UserDefaults.standard
    private let tokenService = "com.yg.PhotoBackup"
    private let tokenAccount = "apiToken"
    private let serverURLKey = "serverURL"
    private let uploadedKeysKey = "uploadedKeys"
    private let maxAssetsKey = "maxAssets"
    private var uploadedKeys: Set<String>
    private var pendingDeletionAssets: [PHAsset] = []
    private var stopRequested = false
    private let deviceId: String
    private let dateFormatter: DateFormatter

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "serverURL") ?? "http://192.168.1.10:8787"
        let savedToken = Keychain.get(service: "com.yg.PhotoBackup", account: "apiToken") ?? ""
        let savedKeys = Set(UserDefaults.standard.stringArray(forKey: "uploadedKeys") ?? [])

        if !MinioBuildConfig.serverURL.isEmpty && !MinioBuildConfig.serverToken.isEmpty {
            serverURL = MinioBuildConfig.serverURL
            token = MinioBuildConfig.serverToken
        } else {
            serverURL = savedURL
            token = savedToken
        }

        // MinIO direct uploads were retired. Drop their local records so the next
        // backup sends those assets through the PC server and records them there.
        var directKeys = Set<String>()
        if let data = UserDefaults.standard.data(forKey: "s3UploadRecords"),
           let records = try? JSONDecoder().decode([String: S3UploadRecord].self, from: data) {
            directKeys = Set(records.keys)
        }
        let migratedKeys = savedKeys.subtracting(directKeys)
        UserDefaults.standard.removeObject(forKey: "s3UploadRecords")
        if migratedKeys != savedKeys {
            UserDefaults.standard.set(Array(migratedKeys), forKey: "uploadedKeys")
        }

        uploadedKeys = migratedKeys
        uploadedFileCount = migratedKeys.count
        maxAssets = UserDefaults.standard.integer(forKey: "maxAssets")
        deviceId = UIDevice.current.identifierForVendor?.uuidString ?? "unknown-device"

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        dateFormatter = formatter
    }

    // MARK: - Settings

    private func trimmed(_ value: String) -> String {
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func saveSettings() {
        var normalized = trimmed(serverURL)
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        let trimmedToken = trimmed(token)

        serverURL = normalized
        token = trimmedToken
        defaults.set(normalized, forKey: serverURLKey)
        defaults.set(maxAssets, forKey: maxAssetsKey)
        Keychain.set(trimmedToken, service: tokenService, account: tokenAccount)
    }

    func saveAndTest() async {
        saveSettings()
        do {
            let health = try await APIClient.health(serverURL: serverURL)
            if health.ok {
                statusText = "服务器连接成功（v\(health.version)）"
                lastError = ""
            } else {
                statusText = "服务器返回异常"
            }
        } catch {
            statusText = "连接失败"
            lastError = error.localizedDescription
        }
    }

    func stop() {
        stopRequested = true
        statusText = "正在停止…"
    }

    // MARK: - Library summary

    func refreshLibrarySummary() async {
        let status = await requestPhotoAccess()
        switch status {
        case .authorized, .limited:
            let assets = fetchAssets()
            totalLibraryAssets = assets.count
            statusText = "相册 \(assets.count) 个，已记录上传文件 \(uploadedFileCount) 个"
        case .denied, .restricted:
            statusText = "没有照片访问权限"
        case .notDetermined:
            statusText = "等待照片权限"
        @unknown default:
            statusText = "未知照片权限状态"
        }
    }

    // MARK: - Backup

    func startBackup() async {
        guard !isRunning else { return }
        saveSettings()
        guard !token.isEmpty else {
            lastError = "没有内置服务器 Token，请重新构建安装包"
            return
        }
        guard URL(string: serverURL) != nil else {
            lastError = "服务器地址无效"
            return
        }

        isRunning = true
        isBackupRunning = true
        stopRequested = false
        lastError = ""
        completedAssetsThisRun = 0
        currentFile = ""
        appendLog("开始服务器上传备份")
        defer {
            isRunning = false
            isBackupRunning = false
            currentFile = ""
        }

        let status = await requestPhotoAccess()
        guard status == .authorized || status == .limited else {
            lastError = BackupError.photoAccessDenied.localizedDescription
            statusText = "没有照片访问权限"
            appendLog(lastError)
            return
        }

        let assets = fetchAssets()
        totalLibraryAssets = assets.count
        appendLog("相册中有 \(assets.count) 个照片/视频")
        if assets.isEmpty {
            statusText = "相册为空"
            return
        }

        var processedAssets = 0
        var failedAssets = 0

        for asset in assets {
            if stopRequested { break }
            if maxAssets > 0 && processedAssets >= maxAssets { break }

            let resources = PHAssetResource.assetResources(for: asset)
            if resources.isEmpty { continue }

            let keyedResources = resources.map { resource in
                (resource: resource, key: uploadKey(for: asset, resource: resource))
            }
            let missing = keyedResources.filter { !uploadedKeys.contains($0.key) }
            if missing.isEmpty { continue }

            processedAssets += 1
            var assetFailed = false

            for item in missing {
                if stopRequested { break }
                currentFile = item.resource.originalFilename
                statusText = "上传：\(item.resource.originalFilename)"

                do {
                    let fileURL = try await materialize(item.resource)
                    defer { try? FileManager.default.removeItem(at: fileURL) }

                    let meta = UploadMeta(
                        deviceId: deviceId,
                        assetId: asset.localIdentifier,
                        uploadKey: item.key,
                        filename: item.resource.originalFilename,
                        resourceKind: String(item.resource.type.rawValue),
                        createdAt: asset.creationDate?.timeIntervalSince1970 ?? 0
                    )
                    let response = try await APIClient.upload(
                        serverURL: serverURL,
                        token: token,
                        fileURL: fileURL,
                        meta: meta
                    )
                    uploadedKeys.insert(item.key)
                    if response.duplicate {
                        appendLog("服务器已有：\(item.resource.originalFilename)")
                    } else {
                        appendLog("已上传：\(item.resource.originalFilename)")
                    }
                } catch APIClientError.unauthorized {
                    stopRequested = true
                    assetFailed = true
                    lastError = "Token 未通过服务器校验，请重新构建安装包以更新内置配置"
                    appendLog(lastError)
                    break
                } catch {
                    assetFailed = true
                    lastError = "\(item.resource.originalFilename)：\(error.localizedDescription)"
                    appendLog("失败：\(lastError)")
                    break
                }
            }

            persistState()
            if assetFailed {
                failedAssets += 1
            } else if !stopRequested {
                completedAssetsThisRun += 1
            }
        }

        if stopRequested {
            statusText = "已停止（已经上传的内容会保留）"
            appendLog("已停止")
        } else if failedAssets > 0 {
            statusText = "完成，\(failedAssets) 个项目失败，可再次运行续传"
            appendLog("本次结束，失败 \(failedAssets) 个项目")
        } else {
            statusText = "备份完成"
            appendLog("本次备份完成")
        }
    }

    // MARK: - Free up space

    func prepareFreeUpSpace() async {
        guard !isRunning else { return }
        saveSettings()
        guard !token.isEmpty else {
            lastError = "没有内置服务器 Token，请重新构建安装包"
            return
        }
        guard URL(string: serverURL) != nil else {
            lastError = "服务器地址无效"
            return
        }

        isRunning = true
        isBackupRunning = false
        stopRequested = false
        pendingDeletionAssets = []
        pendingDeletionCount = 0
        lastError = ""
        defer { isRunning = false }

        let status = await requestPhotoAccess()
        guard status == .authorized || status == .limited else {
            lastError = BackupError.photoAccessDenied.localizedDescription
            appendLog(lastError)
            return
        }

        let assets = fetchAssets()
        var candidates: [PHAsset] = []
        var keysToVerify: [String] = []

        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            if resources.isEmpty { continue }
            let keys = resources.map { uploadKey(for: asset, resource: $0) }
            if keys.allSatisfy({ uploadedKeys.contains($0) }) {
                candidates.append(asset)
                keysToVerify.append(contentsOf: keys)
            }
        }

        guard !candidates.isEmpty else {
            statusText = "没有可释放的项目"
            appendLog("没有可释放的项目（先完成备份）")
            return
        }

        statusText = "正在向服务器核对 \(candidates.count) 个项目…"
        var missing = Set<String>()

        do {
            var index = 0
            while index < keysToVerify.count {
                let end = min(index + 500, keysToVerify.count)
                let chunk = Array(keysToVerify[index..<end])
                let response = try await APIClient.verify(
                    serverURL: serverURL,
                    token: token,
                    keys: chunk
                )
                missing.formUnion(response.missing)
                index = end
            }
        } catch {
            lastError = error.localizedDescription
            appendLog("服务器校验失败：\(lastError)")
            return
        }

        if !missing.isEmpty {
            uploadedKeys.subtract(missing)
            persistState()
            lastError = "服务器缺少 \(missing.count) 个文件，已取消删除并修正本地记录"
            appendLog(lastError)
            return
        }

        pendingDeletionAssets = candidates
        pendingDeletionCount = candidates.count
        statusText = "服务器确认 \(candidates.count) 个项目都已备份"
        appendLog("可释放 \(candidates.count) 个项目")
    }

    func deletePendingAssets() async {
        guard !isRunning, !pendingDeletionAssets.isEmpty else { return }

        isRunning = true
        isBackupRunning = false
        defer { isRunning = false }

        let assetsToDelete = pendingDeletionAssets
        pendingDeletionAssets = []
        pendingDeletionCount = 0
        lastError = ""

        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHPhotoLibrary.shared().performChanges({
                    PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
                }) { success, error in
                    if success {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: error ?? BackupError.deleteFailed)
                    }
                }
            }
            statusText = "已移除 \(assetsToDelete.count) 个项目；请清空“最近删除”"
            appendLog("已从相册移除 \(assetsToDelete.count) 个项目")
            totalLibraryAssets = max(0, totalLibraryAssets - assetsToDelete.count)
        } catch {
            lastError = error.localizedDescription
            appendLog("删除失败：\(lastError)")
        }
    }

    // MARK: - PhotoKit helpers

    private func requestPhotoAccess() async -> PHAuthorizationStatus {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { (continuation: CheckedContinuation<PHAuthorizationStatus, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func fetchAssets() -> [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        options.includeHiddenAssets = false
        let result = PHAsset.fetchAssets(with: options)
        var assets: [PHAsset] = []
        result.enumerateObjects { asset, _, _ in
            if asset.mediaType == .image || asset.mediaType == .video {
                assets.append(asset)
            }
        }
        return assets
    }

    private func uploadKey(for asset: PHAsset, resource: PHAssetResource) -> String {
        let modified = asset.modificationDate?.timeIntervalSince1970 ?? 0
        let raw = "\(asset.localIdentifier)|\(resource.type.rawValue)|\(resource.originalFilename)|\(modified)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func materialize(_ resource: PHAssetResource) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PhotoBackupResources", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: nil
        )
        let destination = directory.appendingPathComponent(UUID().uuidString)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(
                for: resource,
                toFile: destination,
                options: options
            ) { error in
                if let error = error {
                    try? FileManager.default.removeItem(at: destination)
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
        return destination
    }

    // MARK: - Local state

    private func persistState() {
        defaults.set(Array(uploadedKeys), forKey: uploadedKeysKey)
        uploadedFileCount = uploadedKeys.count
    }

    private func appendLog(_ message: String) {
        logLines.append("[\(dateFormatter.string(from: Date()))] \(message)")
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
