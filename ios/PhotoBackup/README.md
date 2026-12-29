# PhotoBackup iOS 客户端（纯本地服务器模式）

这是配合 `server/photo_backup_server.py` 使用的原生 SwiftUI 客户端。当前版本已停用 MinIO 直传和 App 内 MinIO 图库，照片/视频只通过局域网上传到电脑服务端，落盘到 `D:\iPhoneArchive\library`。

需要 **macOS + Xcode 15 或更新版本** 编译；Windows 上可以写代码，但 iOS 目标必须用 Xcode / macOS SDK 构建。

## 不买 Mac 也能编译

仓库已带 [GitHub Actions 工作流](../../.github/workflows/ios-build.yml)，会把 Xcode 工程生成、无签名 IPA 构建和 artifact 上传全部放到 GitHub 的 `macos-15-intel` runner 上执行。步骤、产物下载和 Sideloadly 签名安装见 [GITHUB_ACTIONS.md](../../GITHUB_ACTIONS.md)。

## 生成并打开工程

项目用 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 描述：

```bash
brew install xcodegen
cd ios/PhotoBackup
xcodegen generate
open PhotoBackup.xcodeproj
```

也可以不用 XcodeGen：在 Xcode 新建一个 iOS App（SwiftUI、Swift），把 `PhotoBackup/` 下的 `.swift` 和 `Info.plist` 拖进工程，再设置：

- Product Bundle Identifier：改成你自己的唯一 ID
- Info.plist：使用本目录的 `PhotoBackup/Info.plist`（或把这些键复制到工程）
- Deployment Target：iOS 15.0

## 签名与真机

1. Xcode → 选择 `PhotoBackup` target → Signing & Capabilities → 选择你的 Apple ID Team。
2. `PRODUCT_BUNDLE_IDENTIFIER` 改成唯一值（例如 `com.yourname.PhotoBackup`）。
3. iPhone 打开开发者模式：设置 → 隐私与安全性 → 开发者模式。
4. 通过 USB 或 Wi-Fi 连接 iPhone，在 Xcode 选择设备后 Run。
5. 免费 Apple ID 也能安装到自己的设备，签名通常 7 天需要重签；长期使用建议加入 Apple Developer Program。

## 使用前准备

- Release 工作流从 GitHub Actions Secrets 读取 `PHOTO_SERVER_URL` / `PHOTO_SERVER_TOKEN`，构建前写入 `MinioBuildConfig.swift`，因此安装后不需要填写地址或 Token。
- 电脑服务端需在局域网内运行：默认监听 `0.0.0.0:8787`，归档目录 `D:\iPhoneArchive\library`。
- 首次点“开始备份”时允许“完全访问照片”。备份期间请把 App 保持在前台；后台自动备份还没有实现。
- “释放手机空间”只调用电脑服务端 `/api/v1/verify`；只有服务器确认本地文件存在且大小一致的项目才允许删除。
- iOS 端不再包含 MinIO 凭证、直传逻辑或 App 内 MinIO 图库。旧版本留下的 `s3UploadRecords` 会在首次启动新版时清除，对应照片会在下一次备份中重新走电脑服务端上传以补齐本地索引。

## 文件说明

| 文件 | 作用 |
|---|---|
| `PhotoBackupApp.swift` | App 入口与依赖注入 |
| `ContentView.swift` | 服务器状态、备份、释放空间、日志界面 |
| `BackupEngine.swift` | PhotoKit 读取、上传队列、状态保存、删除前校验 |
| `APIClient.swift` | `/api/v1/upload`、`/verify`、`/health` 客户端 |
| `Keychain.swift` | 服务端 token 存入 Keychain |
| `Info.plist` | 照片权限、局域网访问、本地 HTTP 的 ATS 例外 |

`S3Client.swift` 仅保留给独立的 S3 签名测试工作流使用，App 备份流程不会调用它。

## 当前范围

- 上传每个 `PHAssetResource` 原始文件（包含 Live Photo 的 paired video、编辑照片的 adjustment data 等）。
- 服务器模式：沿用 `/api/v1/upload` 和 SHA-256 去重逻辑。
- 备份和删除都需要 App 在前台；后台自动备份尚未实现。
- 删除后资源会进入 iOS“最近删除”，需要手动清空才会立即释放空间。
- iCloud Photos 开启时，删除会同步到 iCloud；如果 iCloud 还有用，请不要使用“释放空间”。

更完整的架构、API 和路线图见项目根目录的 [SELFHOST.md](../../SELFHOST.md)。
