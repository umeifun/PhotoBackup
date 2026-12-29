# 自己写：iPhone 照片/视频备份软件（v0.1）

仓库里已经有一套可以运行和继续扩展的 MVP：

```text
┌─────────────────────────────┐
│  iPhone (SwiftUI + PhotoKit)│
│  · 读取原始 PHAssetResource │
│  · 顺序上传                 │
│  · 服务器校验后删除手机副本 │
└──────────────┬──────────────┘
               │ HTTP + Bearer Token
               │ 原始文件流 + 元数据
               ▼
┌─────────────────────────────┐
│ Windows: Python 3 服务端    │
│  · SQLite 元数据 + SHA-256  │
│  · D:\iPhoneArchive\library │
│  · 去重、校验、断点续传基础 │
└──────────────┬──────────────┘
               │ rclone copy（独立任务）
               ▼
       Cloudflare R2 / S3
```

- PC 服务端：`server/photo_backup_server.py`（Python 3.10+；纯本地模式只用标准库，S3 双写需要 `server/requirements.txt`）
- iOS 客户端：`ios/PhotoBackup/`（SwiftUI + PhotoKit，需 macOS/Xcode 编译）
- **当前模式：纯本地备份**。服务端默认忽略 `minio.json`，文件只写入 `D:\iPhoneArchive\library`；iPhone 只通过电脑服务端上传。
- S3 镜像（可选，当前停用）：上一轮的 `scripts/configure-rclone-s3.ps1` 和 `scripts/rclone-sync.ps1` 仍保留
- MinIO 双写（可选，当前停用）：需要显式给服务端传 `--s3-config D:\iPhoneArchive\_server\minio.json`，见 [MINIO.md](MINIO.md)
- iOS 直传 MinIO、App 内 MinIO 图库：已移除；旧版直传记录会在新版首次启动时清除并重新通过电脑服务端备份
- Web 画廊 [GALLERY.md](GALLERY.md) 依赖 MinIO，MinIO 停用期间不可用

这套软件和成品 App 的差异在文末“v0.1 边界与路线图”里写清楚了。先跑通“手机 → PC → 校验 → 删除”，再补后台自动上传和 S3 确认。

---

## 1. 启动 PC 服务端

在项目根目录执行：

```powershell
.\server\start-server.ps1
```

等价于：

```powershell
python .\server\photo_backup_server.py --archive D:\iPhoneArchive --host 0.0.0.0 --port 8787
```

第一次启动会：

1. 创建 `D:\iPhoneArchive\_server\`、`incoming\` 和 `library\`。
2. 生成 `D:\iPhoneArchive\_server\token.txt`，终端会打印这个新 token。
3. 打印本机局域网地址，例如 `http://192.168.1.10:8787`。

以后 token 不重新生成；需要换 token 时删除 `token.txt` 再启动，或在 App 里同步更新。也可以传 `--token` / 环境变量 `PHOTO_BACKUP_TOKEN` 临时指定。

### 放行 Windows 防火墙

用管理员 PowerShell 执行一次（只对专用/家庭网络开放）：

```powershell
New-NetFirewallRule `
  -DisplayName "Photo Backup 8787" `
  -Direction Inbound `
  -Protocol TCP `
  -LocalPort 8787 `
  -Action Allow `
  -Profile Private
```

### 手动确认服务端

浏览器或 PowerShell：

```powershell
Invoke-RestMethod http://localhost:8787/api/v1/health
```

应返回 `ok = True` 和版本号。

### 目录结构

```text
D:\iPhoneArchive\
├─ library\
│  └─ 2025\07\
│     └─ 20250704-123456_<sha256>_IMG_0001.HEIC
├─ _server\
│  ├─ photo_backup.sqlite3
│  ├─ token.txt
│  └─ incoming\          # 上传中的 .part 临时文件
```

- 原片按创建月份分目录，文件名保留原始名称，并带完整 SHA-256，方便排查重复。
- 所有资源都会保留：照片、视频、Live Photo 的 paired video、编辑产生的 adjustment data 等。
- 服务端**不会**删除归档文件；目前也没有网页相册界面（用资源管理器查看即可）。

---

## 2. 编译 iOS 客户端

需要一台 Mac 和 Xcode 15+：

```bash
brew install xcodegen
cd ios/PhotoBackup
xcodegen generate
open PhotoBackup.xcodeproj
```

在 Xcode 中：

1. 选中 `PhotoBackup` target → Signing & Capabilities → 选择 Team。
2. 把 Bundle Identifier 改成自己的唯一值，例如 `com.yourname.PhotoBackup`。
3. 连接 iPhone，选择设备后 Run。首次真机运行需要在 iPhone 设置里开启“开发者模式”。
4. 免费 Apple ID 的签名一般 7 天过期；长期自用建议加入 Apple Developer Program。

如果不想用 XcodeGen，也可以新建一个 SwiftUI iOS App，把 `ios/PhotoBackup/PhotoBackup/` 下的 `.swift` 和 `Info.plist` 拖进工程，设置同样的 Info.plist 权限和 iOS 15.0 部署目标。更细的说明见 `ios/PhotoBackup/README.md`。

### 没有 Mac 怎么办

- 用 GitHub Actions 的 macOS runner 编译无签名包，再在本机用 Sideloadly / AltStore 等方式签名安装；工作流和操作步骤见 [GITHUB_ACTIONS.md](GITHUB_ACTIONS.md)。
- 用云 Mac 编译。
- 先做一个 iOS Shortcuts 版本验证接口（Shortcuts 可以 POST 文件，但自动读取全部相册、逐个校验、删除后确认这些流程会更脆弱），等原型稳定后再上原生 App。

---

## 3. 使用流程

1. 启动 PC 服务端，打开打印出的 URL；浏览器访问 `http://localhost:8787/api/v1/health` 应看到 `"s3": false`。
2. iPhone 连同一个 Wi-Fi，打开新版 App（服务器地址和 token 已内置）→ 点“测试服务器连接”。
3. 点“开始备份”。首次会弹出照片权限；授予“完全访问”后 App 顺序读取每个照片/视频的所有资源，写出临时文件，再上传到 PC。
4. 观察 App 日志和 `D:\iPhoneArchive\library` 是否持续出现文件。
5. **先跑 S3 镜像（如果 S3 是必需的）：**

   ```powershell
   .\scripts\configure-rclone-s3.ps1 -Provider Cloudflare -Bucket iphone-archive
   .\scripts\rclone-sync.ps1 `
     -Source D:\iPhoneArchive\library `
     -Remote iphone_s3:iphone-archive/pc `
     -Preset Photos `
     -Verify
   ```

   可以把这条命令加入任务计划程序，每天执行。`rclone copy` 只增不删，`-Verify` 会以大小/哈希做一次单向校验；`-DeepVerify` 会下载对象做逐字节比较。
6. 确认 PC 和 S3 都有数据后，在 App 点“扫描可释放项目”。App 会先调用服务端 `/api/v1/verify`，确认每个上传 key 在数据库里有记录、归档文件存在且大小一致；全部通过后才显示“删除 N 个已备份项目”。
7. 删除后进入 iPhone“照片 → 最近删除 → 清空”，空间才会立即释放。

> 当前删除校验只覆盖 PC 服务端的本地归档。MinIO 已停用，不再作为删除前置条件；以后若要恢复 S3，需要显式传 `--s3-config` 重新启用双写与双重校验。

---

## 3.1 为什么先做 PC 服务端，而不是手机直传 S3

- 手机上不保存 S3 密钥，避免把云账户权限放进 App；token 只管自己的局域网服务端。
- PC 服务端已经有完整原片和 SQLite 索引，`rclone` 镜像到 R2/S3 可以独立重试、独立校验，也能方便地换云服务商。
- iOS 端协议更简单：POST 原始字节流即可；直传 S3 要做 SigV4 / 预签名 URL / 分片上传，还要处理云厂商差异。
- 后续可以把 S3 状态纳入服务端，让“S3 已确认”成为删除手机副本的前置条件；或者再增加 iOS 直传 S3 的通道。

## 4. 服务端 API

鉴权：除 `/api/v1/health` 外都要求：

```http
Authorization: Bearer <token>
```

### `GET /api/v1/health`

```json
{"ok": true, "version": "0.2.0", "s3": false}
```

### `POST /api/v1/upload`

请求体是原始文件字节流（不是 multipart）。元数据放在 `X-Photo-Meta`，内容为 base64(JSON)：

```json
{
  "deviceId": "设备标识",
  "assetId": "PHAsset.localIdentifier",
  "uploadKey": "同设备同资源的稳定哈希",
  "filename": "IMG_0001.HEIC",
  "resourceKind": "1",
  "createdAt": 1720000000.0
}
```

服务端会：

- 按 `Content-Length` 流式写入 `_server/incoming/*.part`，边写边算 SHA-256；
- 写完 `fsync` 后在 `library/YYYY/MM/` 下落盘；
- 若相同 SHA-256 已存在，去掉重复文件，返回已有路径；
- 在 SQLite 的 `uploads` 表记录 `upload_key`、元数据和路径。

返回：

```json
{
  "status": "ok",
  "sha256": "…",
  "duplicate": false,
  "uploadKey": "…",
  "storedPath": "library/2025/07/…",
  "size": 12345
}
```

- 新文件 `201`，内容重复 `200`；JSON 字段使用 camelCase，iOS 端直接 Codable 解码。
- 同一个 `uploadKey` 重复上传（例如 App 在上传后崩溃没保存状态）会再次按内容去重并返回成功。

### `POST /api/v1/verify`

```json
{"keys": ["uploadKey-1", "uploadKey-2"]}
```

返回：

```json
{"missing": ["uploadKey-2"]}
```

服务端不只查数据库，还会检查 `storedPath` 是否存在、大小是否一致。iOS 在“释放空间”前会按 500 个 key 一批调用。

### 当前约束

- 单个上传请求必须完整成功；失败时客户端会重试整个资源。大视频的断点续传在路线图中。
- 服务端单进程、SQLite 单写锁；对个人/家庭规模够用。
- 没有 TLS；只在可信局域网里使用。需要公网访问时放在 Tailscale/WireGuard 后面，或者加 Caddy/Nginx TLS 反代。

---

## 5. iOS 客户端实现要点

- `PHAssetResource.assetResources(for:)` 拿到一个照片/视频的全部资源。Live Photo 会得到照片 + 配对视频；编辑过的照片可能包含 adjustment data。每个资源单独上传，避免漏掉 Live Photo 的视频部分。
- `PHAssetResourceManager.writeData(for:toFile:options:completionHandler:)` 把资源写到临时文件，再用 `URLSession.upload(for:fromFile:)` 流式上传，避免把大视频整体读进内存。
- `uploadKey` = SHA-256(`localIdentifier | resource.type | originalFilename | modificationDate`)。资源或编辑结果变化时会生成新 key；旧文件保留在服务器。
- 已上传 key 存在 `UserDefaults`。App 重启后，所有 key 都齐全的资源直接跳过；部分上传的资源只补缺的资源。
- `APIClient` 用 Bearer token 和 `X-Photo-Meta`；token 保存在 Keychain。
- “释放空间”分两步：先 `/verify`，再 `PHPhotoLibrary.performChanges` 调用 `PHAssetChangeRequest.deleteAssets`。系统会再弹出删除确认。
- 本地状态只记录“服务器确认收到”。如果服务器被清空，`/verify` 会返回 missing，App 会移除对应本地记录并取消删除。
- `Info.plist` 加了照片权限、本地网络权限，以及本地 HTTP 的 ATS 例外（`NSAllowsArbitraryLoads`）。生产环境应改用 HTTPS 并去掉这个例外。

### 已知限制

- 备份、删除都需要 App 在前台；切到后台/锁屏时大库传输会暂停。
- 还没有“充电时自动开始”“仅 Wi-Fi”“后台静默上传”的调度。
- 没有断点续传和大文件分片；大视频上传中断后会整个重来。
- 没有恢复回 iPhone 的界面；目前可以从 PC 文件或 S3 取出原文件。
- 删除校验只覆盖 PC 服务端，不含 R2/S3 镜像。
- 没有网页相册、搜索、去重展示等功能。
- 服务端包含 5 个 HTTP 级 unittest；iOS 端尚未在 Mac/Xcode 上编译验证，首次构建时需要处理签名和可能出现的 SDK 适配提示。

---

## 6. 安全模型

当前版本适合“家里/私人 Wi-Fi”或 VPN 内部使用：

- 服务端监听 `0.0.0.0:8787`，HTTP 明文，Bearer token 防未授权接口调用，但 **不加密传输内容**。
- token 等同于密码；不要发到公开聊天、不要提交到仓库。它保存在 `D:\iPhoneArchive\_server\token.txt`，iOS 端放在 Keychain。
- 不要把 8787 端口映射到公网。需要外网访问时，用 Tailscale/WireGuard 建私有网络，或在前面加 HTTPS 反向代理。
- 上传文件名会被清洗并加日期/SHA 前缀，归档文件始终位于 `library` 下；下载/校验路径也有目录逃逸检查。
- `NSAllowsArbitraryLoads` 仅用于本地 HTTP 开发；正式使用建议给服务端配 TLS。
- 如果手机开启了 iCloud Photos，App 删除本地照片会同步删除 iCloud 中的原片；请先从 App 的设置或系统设置确认这一点。

---

## 7. v0.1 边界与路线图

按优先级：

1. **后台自动备份**：改用 `URLSessionConfiguration.background` + `URLSessionUploadTask`，把上传任务映射保存到磁盘；再加 `BGProcessingTask`（充电、Wi-Fi）触发。这样 App 退到后台、锁屏时任务还能继续。
2. **断点续传**：增加 `POST /api/v1/uploads` 发起 session、`PUT` 分片、`GET` 已接收偏移，服务端写 `.part` 并校验每片摘要；大视频不用从头重来。
3. **S3 双重确认**：服务端落盘后入队 `rclone copyto`，记录 `s3_state`；`/verify` 可要求 `provider=pc` 或 `provider=s3`，通过后 App 才允许删除。
4. **自动调度与网络策略**：仅 Wi-Fi、仅充电、低电量模式暂停、失败指数退避；在 App 里显示当前队列和最后备份时间。
5. **恢复**：把 PC/S3 文件导回 iPhone；Live Photo 配对恢复、编辑调整数据重新关联；保留相册/文件夹结构。
6. **更完整的相册支持**：受限照片库（limited library）、隐藏相册、共享相册、iCloud 原片下载进度。
7. **工程化**：服务端 pytest + pytest-httpserver 测试、Swift 单元测试、签名版 iOS 构建、Token 轮换、TLS。macOS runner 的未签名构建已配置在 `.github/workflows/ios-build.yml`，用法见 [GITHUB_ACTIONS.md](GITHUB_ACTIONS.md)。

---

## 8. 快速验证服务端

服务端自带 HTTP 级测试：

```powershell
python -m unittest discover -s .\server -p 'test_*.py' -v
```

启动后，用 Python 标准库即可跑一轮小测试：

```powershell
python -c "import base64, json, urllib.request, pathlib; meta=json.dumps({'deviceId':'pc-test','assetId':'a1','uploadKey':'test-key-1','filename':'test.bin','resourceKind':'1','createdAt':0}).encode(); token=pathlib.Path(r'D:\iPhoneArchive\_server\token.txt').read_text().strip(); req=urllib.request.Request('http://127.0.0.1:8787/api/v1/upload', data=b'hello', method='POST', headers={'Authorization':'Bearer '+token,'X-Photo-Meta':base64.b64encode(meta).decode(),'Content-Type':'application/octet-stream'}); print(urllib.request.urlopen(req).read().decode())"
```

也可以用以下命令查看 `library` 数量：

```powershell
(Get-ChildItem D:\iPhoneArchive\library -Recurse -File).Count
```

把 `test-key-1` 换掉即可模拟下一次上传；服务端会用 SHA-256 识别重复内容。
