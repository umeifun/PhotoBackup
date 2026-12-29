# PhotoBackup iOS 客户端（v0.1）

这是配合 MinIO（直传模式）或 `server/photo_backup_server.py`（备用模式）使用的原生 SwiftUI 客户端。  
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

### MinIO 直传（推荐，电脑关机也能上传）

Release 工作流会从 GitHub Actions Secrets 读取 `MINIO_ACCESS_KEY` / `MINIO_SECRET_KEY`，在构建前写入 `MinioBuildConfig.swift`，因此安装后的 App 已内置连接信息，**界面上没有需要填写的 Key 输入框**。

- 首次安装后，直接打开 App → 点“开始备份”即可直传 MinIO。
- 可点“测试内置 MinIO 连接”确认配置可用。
- 本地源码中的 `MinioBuildConfig.accessKey` / `secretKey` 保持为空；不要把真实密钥提交进仓库。
- 当前内置目标：`http://192.168.31.111:9000` / `iphone-backup` / `photos` / `us-east-1` / `iphone-upload`。
- 照片/视频直接 PUT 到 MinIO，不依赖电脑上的服务端。

- 直传使用 App 内实现的 AWS SigV4；PUT 成功后会 HEAD 校验对象大小，再记为已上传。
- “释放手机空间”会对直传记录调用 MinIO HEAD；旧的上传记录需要电脑服务端在线调用 `/verify` 校验，电脑不在线时会跳过那些旧项目。
- 旧状态保存在 `uploadedKeys`；直传记录保存在 `s3UploadRecords`（uploadKey → S3 key/大小）。
- 最小 iOS 版本保持 15.0。
- App 内的 **图库 → 在手机上浏览 MinIO 照片/视频** 会直接 `ListObjectsV2` 读取 MinIO，并用预签名 URL 显示图片（HEIC 直接显示）和播放视频；电脑关机也能看。

### 备份状态检测（新增）

- App 的“备份状态检测”区块提供“检测哪些照片已备份”按钮：逐张枚举相册中每个照片/视频的全部资源文件。
- 直传记录对 MinIO 执行 `HEAD` 核对对象大小；其余记录调用电脑服务端 `/verify`，同时检查 SQLite、本地归档和 MinIO。
- 结果分为“已备份 / 部分备份 / 未备份 / 未确认”，点击“查看检测结果”可按状态筛选查看每个文件名。
- 检测会同步修正本地的“已备份”标记：确认存在则记为已备份，确认缺失则移除标记；之后再点“开始备份”即可补传缺失文件。

### 上传计数

- “本次上传文件”按资源文件计数（一个 Live Photo 的照片 + 视频算 2 个），与“已记录上传文件”的增长保持一致。
- “本次完成照片/视频”按相册项目计数；两者分开显示，避免误解。

### 电脑服务端（旧记录 / 备用，已内置）

- Release 构建同时从 GitHub Actions Secrets `PHOTO_SERVER_URL` / `PHOTO_SERVER_TOKEN` 注入电脑服务端地址和 token。
- App 界面上已经没有任何 Key/Token 输入框；安装后直接使用。
- 旧的上传记录在“释放空间”时仍需电脑服务端在线；没有旧记录时完全不需要电脑。

首次点“开始备份”时允许“完全访问照片”。备份期间请把 App 保持在前台；后台自动备份还没有实现。

## 文件说明

| 文件 | 作用 |
|---|---|
| `PhotoBackupApp.swift` | App 入口与依赖注入 |
| `ContentView.swift` | 服务器设置、备份、释放空间、日志界面 |
| `BackupEngine.swift` | PhotoKit 读取、上传队列、状态保存、删除前校验、备份状态检测 |
| `BackupCheckListView.swift` | 按状态筛选查看备份检测结果 |
| `APIClient.swift` | `/api/v1/upload`、`/verify`、`/health` 客户端（备用服务器模式） |
| `S3Client.swift` | AWS SigV4 签名、MinIO PUT/HEAD、对象 key 生成 |
| `Keychain.swift` | token 与 MinIO Secret Key 存入 Keychain |
| `Info.plist` | 照片权限、局域网访问、本地 HTTP 的 ATS 例外 |

## 当前范围

- 上传每个 `PHAssetResource` 原始文件（包含 Live Photo 的 paired video、编辑照片的 adjustment data 等）。
- MinIO 直传：每个资源单独 SigV4 PUT；同目录已有记录按 upload key 跳过。
- 服务器模式：沿用原有 `/api/v1/upload` 和去重逻辑，仅在 MinIO 配置不完整时使用。
- “释放手机空间”：直传记录 HEAD MinIO；旧记录调用服务器 `/verify`（v0.2 会同时检查本地和 MinIO）。
- 备份和删除都需要 App 在前台；后台自动备份尚未实现。
- 对象大于 5GB 的视频目前走单次 PutObject，会超出 S3 单对象 PUT 限制（后续可加分片）。
- 删除后资源会进入 iOS“最近删除”，需要手动清空才会立即释放空间。
- iCloud Photos 开启时，删除会同步到 iCloud；如果 iCloud 还有用，请不要使用“释放空间”。

更完整的架构、API 和路线图见项目根目录的 `SELFHOST.md`。
