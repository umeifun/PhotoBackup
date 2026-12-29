# PhotoBackup iOS 客户端（v0.1）

这是配合 `server/photo_backup_server.py` 使用的原生 SwiftUI 客户端。  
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

- 在 Windows 上启动服务端，记下终端输出的 `Server URL`（例如 `http://192.168.1.10:8787`）和 token 文件里的 token。
- iPhone 和 PC 连接同一个 Wi-Fi。
- 在 App 的“服务器”里填入 URL 和 token，点“保存并测试连接”。
- 首次点“开始备份”时允许“完全访问照片”。备份期间请把 App 保持在前台，v0.1 还没有后台 URLSession。

## 文件说明

| 文件 | 作用 |
|---|---|
| `PhotoBackupApp.swift` | App 入口与依赖注入 |
| `ContentView.swift` | 服务器设置、备份、释放空间、日志界面 |
| `BackupEngine.swift` | PhotoKit 读取、上传队列、状态保存、删除前校验 |
| `APIClient.swift` | `/api/v1/upload`、`/verify`、`/health` 客户端 |
| `Keychain.swift` | token 存入 Keychain |
| `Info.plist` | 照片权限、局域网访问、本地 HTTP 的 ATS 例外 |

## v0.1 的范围

- 上传每个 `PHAssetResource` 原始文件（包含 Live Photo 的 paired video、编辑照片的 adjustment data 等）。
- 每个资源单独上传；服务器按 SHA-256 去重。
- 本地记录已上传的 upload key，重复运行只补传缺的部分。
- “释放手机空间”会先调用服务端 `/verify`，确认文件存在且大小一致，再删除对应 `PHAsset`。
- 备份和删除都需要 App 在前台；后台自动备份留到 v0.2。
- App 只验证 PC 服务端；R2/S3 是另一条 `rclone copy` 链路，删除前请先跑 S3 镜像。
- 删除后资源会进入 iOS“最近删除”，需要手动清空才会立即释放空间。
- iCloud Photos 开启时，删除会同步到 iCloud；如果 iCloud 还有用，请不要使用“释放空间”。

更完整的架构、API 和路线图见项目根目录的 `SELFHOST.md`。
