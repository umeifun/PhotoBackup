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

enum BackupCheckStatus: String {
    case backedUp = "已备份"
    case partial = "部分备份"
    case notBackedUp = "未备份"
    case unknown = "未确认"
}

struct BackupCheckItem: Identifiable {
    let id: String
    let filename: String
    let verifiedFiles: Int
    let totalFiles: Int
    let unknownFiles: Int
    let status: BackupCheckStatus

    var detail: String {
        var text = "\(verifiedFiles)/\(totalFiles) 个文件已备份"
        if unknownFiles > 0 {
            text += "，\(unknownFiles) 个未确认"
        }
        return text
    }
}

@MainActor
final class BackupEngine: ObservableObject {
    @Published var serverURL: String
    @Published var token: String
    @Published var minioEndpoint: String
    @Published var minioBucket: String
    @Published var minioPrefix: String
    @Published var minioRegion: String
    @Published var minioAccessKey: String
    @Published var minioSecretKey: String
    @Published var minioStatusText = "未测试"
    @Published private(set) var isRunning = false
    @Published private(set) var isBackupRunning = false
    @Published var statusText = "未连接"
    @Published var currentFile = ""
    @Published var totalLibraryAssets = 0
    @Published var completedAssetsThisRun = 0
    @Published var uploadedFilesThisRun = 0
    @Published var uploadedFileCount = 0
    @Published var backupCheckSummary = "尚未检测"
    @Published var backupCheckItems: [BackupCheckItem] = []
    @Published var lastError = ""
    @Published var logLines: [String] = []
    @Published var pendingDeletionCount = 0
    @Published var maxAssets: Int

    private let defaults = UserDefaults.standard
    private let tokenService = "com.yg.PhotoBackup"
    private let tokenAccount = "apiToken"
    private let minioSecretAccount = "minioSecret"
    private let serverURLKey = "serverURL"
    private let minioEndpointKey = "minioEndpoint"
    private let minioBucketKey = "minioBucket"
    private let minioPrefixKey = "minioPrefix"
    private let minioRegionKey = "minioRegion"
    private let minioAccessKeyKey = "minioAccessKey"
    private let uploadedKeysKey = "uploadedKeys"
    private let uploadRecordsKey = "s3UploadRecords"
    private let maxAssetsKey = "maxAssets"

    private var uploadedKeys: Set<String>
    private var uploadRecords: [String: S3UploadRecord]
    private var pendingDeletionAssets: [PHAsset] = []
    private var stopRequested = false
    private let deviceId: String
    private let dateFormatter: DateFormatter

    init() {
        let savedURL = UserDefaults.standard.string(forKey: "serverURL") ?? "http://192.168.1.10:8787"
        let savedToken = Keychain.get(service: "com.yg.PhotoBackup", account: "apiToken") ?? ""
        let savedKeys = UserDefaults.standard.stringArray(forKey: "uploadedKeys") ?? []
        let savedRecords: [String: S3UploadRecord]
        if let data = UserDefaults.standard.data(forKey: "s3UploadRecords"),
           let decoded = try? JSONDecoder().decode([String: S3UploadRecord].self, from: data) {
            savedRecords = decoded
        } else {
            savedRecords = [:]
        }

        if !MinioBuildConfig.serverURL.isEmpty && !MinioBuildConfig.serverToken.isEmpty {
            serverURL = MinioBuildConfig.serverURL
            token = MinioBuildConfig.serverToken
        } else {
            serverURL = savedURL
            token = savedToken
        }

        let builtAccessKey = MinioBuildConfig.accessKey
        let builtSecretKey = MinioBuildConfig.secretKey
        if !builtAccessKey.isEmpty && !builtSecretKey.isEmpty {
            // Release builds embed the scoped upload credential so the user never
            // has to type an Access Key or Secret Key into the app.
            minioEndpoint = MinioBuildConfig.endpoint
            minioBucket = MinioBuildConfig.bucket
            minioPrefix = MinioBuildConfig.prefix
            minioRegion = MinioBuildConfig.region
            minioAccessKey = builtAccessKey
            minioSecretKey = builtSecretKey
        } else {
            minioEndpoint = UserDefaults.standard.string(forKey: "minioEndpoint") ?? MinioBuildConfig.endpoint
            minioBucket = UserDefaults.standard.string(forKey: "minioBucket") ?? MinioBuildConfig.bucket
            minioPrefix = UserDefaults.standard.string(forKey: "minioPrefix") ?? MinioBuildConfig.prefix
            minioRegion = UserDefaults.standard.string(forKey: "minioRegion") ?? MinioBuildConfig.region
            minioAccessKey = UserDefaults.standard.string(forKey: "minioAccessKey") ?? ""
            minioSecretKey = Keychain.get(service: "com.yg.PhotoBackup", account: "minioSecret") ?? ""
        }

        uploadedKeys = Set(savedKeys)
        uploadRecords = savedRecords
        uploadedFileCount = savedKeys.count
        maxAssets = UserDefaults.standard.integer(forKey: "maxAssets")
        deviceId = UIDevice.current.identifierForVendor?.uuidString ?? "unknown-device"

        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        dateFormatter = formatter
    }

    // MARK: - Settings

    private var isMinioConfigured: Bool {
        return !trimmed(minioEndpoint).isEmpty
            && !trimmed(minioBucket).isEmpty
            && !trimmed(minioAccessKey).isEmpty
            && !trimmed(minioSecretKey).isEmpty
    }

    private func trimmed(_ value: String) -> String {
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func directConfig() -> MinIOConfig {
        let region = trimmed(minioRegion)
        return MinIOConfig(
            endpoint: trimmed(minioEndpoint),
            bucket: trimmed(minioBucket),
            prefix: S3Client.normalizedPrefix(minioPrefix),
            region: region.isEmpty ? "us-east-1" : region,
            accessKey: trimmed(minioAccessKey),
            secretKey: trimmed(minioSecretKey)
        )
    }

    func galleryMinioConfig() -> MinIOConfig? {
        guard isMinioConfigured else { return nil }
        return directConfig()
    }

    func saveSettings() {
        var normalized = trimmed(serverURL)
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        var endpoint = trimmed(minioEndpoint)
        while endpoint.hasSuffix("/") {
            endpoint.removeLast()
        }
        var region = trimmed(minioRegion)
        if region.isEmpty {
            region = "us-east-1"
        }
        let trimmedToken = trimmed(token)
        let bucket = trimmed(minioBucket)
        let prefix = S3Client.normalizedPrefix(minioPrefix)
        let accessKey = trimmed(minioAccessKey)
        let secretKey = trimmed(minioSecretKey)

        serverURL = normalized
        token = trimmedToken
        minioEndpoint = endpoint
        minioBucket = bucket
        minioPrefix = prefix
        minioRegion = region
        minioAccessKey = accessKey
        minioSecretKey = secretKey

        defaults.set(normalized, forKey: serverURLKey)
        defaults.set(endpoint, forKey: minioEndpointKey)
        defaults.set(bucket, forKey: minioBucketKey)
        defaults.set(prefix, forKey: minioPrefixKey)
        defaults.set(region, forKey: minioRegionKey)
        defaults.set(accessKey, forKey: minioAccessKeyKey)
        defaults.set(maxAssets, forKey: maxAssetsKey)
        Keychain.set(trimmedToken, service: tokenService, account: tokenAccount)
        Keychain.set(secretKey, service: tokenService, account: minioSecretAccount)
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

    func saveMinioAndTest() async {
        saveSettings()
        guard isMinioConfigured else {
            minioStatusText = "请填写 Endpoint、Bucket、Access Key、Secret Key"
            return
        }
        do {
            try await S3Client.testConnection(config: directConfig())
            minioStatusText = "MinIO 连接成功"
            lastError = ""
        } catch {
            minioStatusText = "MinIO 连接失败"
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
        let direct = isMinioConfigured

        if direct {
            do {
                try await S3Client.testConnection(config: directConfig())
            } catch {
                lastError = "MinIO 连接失败：\(error.localizedDescription)"
                minioStatusText = "MinIO 连接失败"
                statusText = "MinIO 连接失败"
                appendLog(lastError)
                return
            }
        } else {
            guard !token.isEmpty else {
                lastError = "请先填写 MinIO 直传配置，或填写电脑服务端 Token"
                return
            }
            guard URL(string: serverURL) != nil else {
                lastError = "请填写有效的服务器地址"
                return
            }
        }

        isRunning = true
        isBackupRunning = true
        stopRequested = false
        lastError = ""
        completedAssetsThisRun = 0
        uploadedFilesThisRun = 0
        currentFile = ""
        appendLog(direct ? "开始 MinIO 直传备份" : "开始服务器上传备份")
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
                statusText = direct
                    ? "直传 MinIO：\(item.resource.originalFilename)"
                    : "上传：\(item.resource.originalFilename)"

                do {
                    let fileURL = try await materialize(item.resource)
                    defer { try? FileManager.default.removeItem(at: fileURL) }

                    if direct {
                        let config = directConfig()
                        let sha256 = try S3Client.sha256Hex(fileURL: fileURL)
                        let objectKey = S3KeyBuilder.objectKey(
                            prefix: minioPrefix,
                            createdAt: asset.creationDate ?? Date(),
                            sha256: sha256,
                            originalFilename: item.resource.originalFilename
                        )
                        let size = try fileSize(of: fileURL)
                        try await S3Client.putObject(
                            config: config,
                            fileURL: fileURL,
                            key: objectKey,
                            payloadSHA256: sha256
                        )
                        guard let remoteSize = try await S3Client.headObject(config: config, key: objectKey),
                              remoteSize == size else {
                            throw S3ClientError.verificationFailed
                        }
                        uploadedKeys.insert(item.key)
                        uploadRecords[item.key] = S3UploadRecord(key: objectKey, size: size)
                        uploadedFilesThisRun += 1
                        appendLog("已直传 MinIO：\(item.resource.originalFilename)")
                    } else {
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
                        uploadedFilesThisRun += 1
                        if response.duplicate {
                            appendLog("服务器已有：\(item.resource.originalFilename)")
                        } else {
                            appendLog("已上传：\(item.resource.originalFilename)")
                        }
                    }
                } catch S3ClientError.unauthorized {
                    stopRequested = true
                    assetFailed = true
                    lastError = "MinIO 拒绝了访问，请检查 Access Key、Secret Key、bucket 和 Region"
                    appendLog(lastError)
                    break
                } catch APIClientError.unauthorized {
                    stopRequested = true
                    assetFailed = true
                    lastError = "Token 未通过服务器校验，请检查设置"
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

    // MARK: - Backup status check

    func checkBackupStatus() async {
        guard !isRunning else { return }
        saveSettings()
        let directConfigured = isMinioConfigured
        let hasServer = !token.isEmpty && URL(string: serverURL) != nil
        guard directConfigured || hasServer else {
            lastError = "请先配置 MinIO 直传，或填写电脑服务端 Token"
            return
        }

        isRunning = true
        isBackupRunning = false
        stopRequested = false
        pendingDeletionAssets = []
        pendingDeletionCount = 0
        lastError = ""
        backupCheckSummary = "正在检测备份状态…"
        statusText = "正在检测备份状态…"
        defer { isRunning = false }

        let status = await requestPhotoAccess()
        guard status == .authorized || status == .limited else {
            lastError = BackupError.photoAccessDenied.localizedDescription
            backupCheckSummary = "检测未完成：没有照片访问权限"
            return
        }

        let assets = fetchAssets()
        totalLibraryAssets = assets.count
        if assets.isEmpty {
            backupCheckItems = []
            backupCheckSummary = "相册为空"
            statusText = "相册为空"
            return
        }

        var assetEntries: [(asset: PHAsset, keys: [String], filename: String)] = []
        var allKeys = Set<String>()
        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            if resources.isEmpty { continue }
            let keys = resources.map { uploadKey(for: asset, resource: $0) }
            let filename = resources.first?.originalFilename ?? "未命名"
            assetEntries.append((asset: asset, keys: keys, filename: filename))
            allKeys.formUnion(keys)
        }

        var verified = Set<String>()
        var missing = Set<String>()
        var unknown = Set<String>()

        let directKeys = Set(allKeys.filter { uploadRecords[$0] != nil })
        if !directKeys.isEmpty {
            if directConfigured {
                let config = directConfig()
                let list = Array(directKeys)
                for (index, key) in list.enumerated() {
                    if index % 25 == 0 {
                        statusText = "正在核对 MinIO \(index)/\(list.count)…"
                    }
                    guard let record = uploadRecords[key] else { continue }
                    do {
                        if let remoteSize = try await S3Client.headObject(config: config, key: record.key),
                           remoteSize == record.size {
                            verified.insert(key)
                        } else {
                            missing.insert(key)
                        }
                    } catch {
                        unknown.insert(key)
                    }
                }
            } else {
                unknown.formUnion(directKeys)
            }
        }

        let serverKeys = allKeys.subtracting(directKeys)
        if !serverKeys.isEmpty {
            if hasServer {
                let list = Array(serverKeys)
                var index = 0
                while index < list.count {
                    statusText = "正在核对电脑服务端 \(index)/\(list.count)…"
                    let end = min(index + 500, list.count)
                    let chunk = Array(list[index..<end])
                    do {
                        let response = try await APIClient.verify(
                            serverURL: serverURL,
                            token: token,
                            keys: chunk
                        )
                        let chunkMissing = Set(response.missing)
                        for key in chunk {
                            if chunkMissing.contains(key) {
                                missing.insert(key)
                            } else {
                                verified.insert(key)
                            }
                        }
                    } catch {
                        unknown.formUnion(list[index..<list.count])
                        lastError = "电脑服务端校验失败：\(error.localizedDescription)"
                        appendLog(lastError)
                        break
                    }
                    index = end
                }
            } else {
                unknown.formUnion(serverKeys)
            }
        }

        if !verified.isEmpty || !missing.isEmpty {
            for key in missing {
                uploadedKeys.remove(key)
                uploadRecords.removeValue(forKey: key)
            }
            for key in verified {
                uploadedKeys.insert(key)
            }
            persistState()
        }

        var items: [BackupCheckItem] = []
        var backedUpCount = 0
        var partialCount = 0
        var notBackedUpCount = 0
        var unknownCount = 0
        for entry in assetEntries {
            let total = entry.keys.count
            let ok = entry.keys.filter { verified.contains($0) }.count
            let bad = entry.keys.filter { missing.contains($0) }.count
            let unsure = total - ok - bad
            let checkStatus: BackupCheckStatus
            if unsure == total {
                checkStatus = .unknown
                unknownCount += 1
            } else if ok == total {
                checkStatus = .backedUp
                backedUpCount += 1
            } else if ok > 0 {
                checkStatus = .partial
                partialCount += 1
            } else {
                checkStatus = .notBackedUp
                notBackedUpCount += 1
            }
            items.append(
                BackupCheckItem(
                    id: entry.asset.localIdentifier,
                    filename: entry.filename,
                    verifiedFiles: ok,
                    totalFiles: total,
                    unknownFiles: unsure,
                    status: checkStatus
                )
            )
        }

        backupCheckItems = items
        var summary = "共 \(assetEntries.count) 个项目：已备份 \(backedUpCount)，部分备份 \(partialCount)，未备份 \(notBackedUpCount)"
        if unknownCount > 0 {
            summary += "，未确认 \(unknownCount)"
        }
        summary += "。文件：已确认 \(verified.count)，缺失 \(missing.count)"
        if !unknown.isEmpty {
            summary += "，未确认 \(unknown.count)"
        }
        backupCheckSummary = summary
        statusText = "检测完成：已备份 \(backedUpCount) / \(assetEntries.count) 个项目"
        appendLog("备份检测完成：" + summary)
    }

    // MARK: - Free up space

    func prepareFreeUpSpace() async {
        guard !isRunning else { return }
        saveSettings()

        let directConfigured = isMinioConfigured
        let hasServer = !token.isEmpty && URL(string: serverURL) != nil
        guard directConfigured || hasServer else {
            lastError = "请先配置 MinIO 直传，或填写电脑服务端 Token"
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
        var candidateAssets: [PHAsset] = []
        var candidateKeys: [[String]] = []

        for asset in assets {
            let resources = PHAssetResource.assetResources(for: asset)
            if resources.isEmpty { continue }
            let keys = resources.map { uploadKey(for: asset, resource: $0) }
            if keys.allSatisfy({ uploadedKeys.contains($0) }) {
                candidateAssets.append(asset)
                candidateKeys.append(keys)
            }
        }

        guard !candidateAssets.isEmpty else {
            statusText = "没有可释放的项目"
            appendLog("没有可释放的项目（先完成备份）")
            return
        }

        statusText = "正在校验 \(candidateAssets.count) 个项目…"
        let hasDirectRecords = candidateKeys.contains { keys in
            keys.contains { uploadRecords[$0] != nil }
        }
        if hasDirectRecords && !directConfigured {
            lastError = "存在 MinIO 直传记录，请先填写并保存 MinIO 配置"
            appendLog(lastError)
            return
        }

        var directValid = Set<String>()
        var directMissing = Set<String>()
        if directConfigured {
            let config = directConfig()
            for keys in candidateKeys {
                for key in keys {
                    guard let record = uploadRecords[key] else { continue }
                    if directValid.contains(key) || directMissing.contains(key) { continue }
                    do {
                        if let remoteSize = try await S3Client.headObject(config: config, key: record.key),
                           remoteSize == record.size {
                            directValid.insert(key)
                        } else {
                            directMissing.insert(key)
                        }
                    } catch {
                        lastError = "MinIO 校验失败：\(error.localizedDescription)"
                        appendLog(lastError)
                        return
                    }
                }
            }
        }

        var legacyKeys = Set<String>()
        for keys in candidateKeys {
            for key in keys where uploadRecords[key] == nil {
                legacyKeys.insert(key)
            }
        }

        var legacyValid = Set<String>()
        var legacyMissing = Set<String>()
        var legacyUnavailable = false
        if !legacyKeys.isEmpty {
            if hasServer {
                let list = Array(legacyKeys)
                do {
                    var index = 0
                    while index < list.count {
                        let end = min(index + 500, list.count)
                        let chunk = Array(list[index..<end])
                        let response = try await APIClient.verify(
                            serverURL: serverURL,
                            token: token,
                            keys: chunk
                        )
                        legacyMissing.formUnion(response.missing)
                        index = end
                    }
                    legacyValid = legacyKeys.subtracting(legacyMissing)
                } catch {
                    legacyUnavailable = true
                    appendLog("电脑服务端校验旧记录失败：\(error.localizedDescription)")
                }
            } else {
                legacyUnavailable = true
                appendLog("旧上传记录需要电脑服务端在线才能校验")
            }
        }

        let allMissing = directMissing.union(legacyMissing)
        if !allMissing.isEmpty {
            for key in allMissing {
                uploadedKeys.remove(key)
                uploadRecords.removeValue(forKey: key)
            }
            persistState()
            lastError = "发现 \(allMissing.count) 个缺失记录，已更新本地状态并取消对应删除"
            appendLog(lastError)
        }

        var verified: [PHAsset] = []
        var skipped = 0
        for (index, keys) in candidateKeys.enumerated() {
            var ok = true
            for key in keys {
                if uploadRecords[key] != nil {
                    if !directValid.contains(key) {
                        ok = false
                        break
                    }
                } else if legacyValid.contains(key) {
                    continue
                } else {
                    ok = false
                    break
                }
            }
            if ok {
                verified.append(candidateAssets[index])
            } else {
                skipped += 1
            }
        }

        guard !verified.isEmpty else {
            if legacyUnavailable && !legacyKeys.isEmpty {
                statusText = "旧记录需要电脑服务端在线"
            } else {
                statusText = "没有通过校验的项目"
            }
            appendLog("没有可释放的项目（通过校验 0 个，跳过 \(skipped) 个）")
            return
        }

        pendingDeletionAssets = verified
        pendingDeletionCount = verified.count
        statusText = "校验通过：可释放 \(verified.count) 个项目"
        appendLog("可释放 \(verified.count) 个项目，跳过 \(skipped) 个")
        if legacyUnavailable && skipped > 0 {
            appendLog("部分含旧上传记录的项目被跳过，需要电脑服务端在线校验")
        }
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

    private func fileSize(of url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.size] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: - Local state

    private func persistState() {
        defaults.set(Array(uploadedKeys), forKey: uploadedKeysKey)
        if let data = try? JSONEncoder().encode(uploadRecords) {
            defaults.set(data, forKey: uploadRecordsKey)
        }
        uploadedFileCount = uploadedKeys.count
    }

    private func appendLog(_ message: String) {
        logLines.append("[\(dateFormatter.string(from: Date()))] \(message)")
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }
}
