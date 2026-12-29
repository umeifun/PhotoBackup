# MinIO S3 双写模式

服务端 v0.2.0 已接入你的 MinIO：每个上传先写入本地 `D:\iPhoneArchive\library`，再写入 MinIO；只有两边都确认存在，App 才能把手机端照片标记为已备份并允许删除。

## 当前部署

| 项目 | 值 |
|---|---|
| S3 API | `http://192.168.31.111:9000` |
| Web 控制台 | `http://192.168.31.111:9001` |
| Bucket | `iphone-backup`（已开启版本控制 versioning） |
| 对象前缀 | `photos/` |
| 服务端专用用户 | `photo-backup-svc` |
| 附加策略 | `photo-backup-rw`（只允许读写/列举/分片，不允许删除对象） |
| 服务端配置 | `D:\iPhoneArchive\_server\minio.json` |

- 这个配置文件包含服务用户密钥，只保存在本机，不提交到仓库。
- `jxtadmin`（root）只在创建 bucket 和创建服务用户时使用；备份服务端使用 `photo-backup-svc`。
- 首次接入时已把存量归档文件回填到 MinIO，后续上传实时双写。

MinIO 控制台进入 `iphone-backup` 后，对象路径形如：

```text
photos/2025/07/20250704-123456_<sha256>_IMG_0001.HEIC
```

对应的本地文件仍在：

```text
D:\iPhoneArchive\library\2025\07\20250704-123456_<sha256>_IMG_0001.HEIC
```

创建 bucket 时已对 `iphone-backup` 开启版本控制；即使发生误覆盖，也能在 MinIO 里取回旧版本。

## 启动服务端

先安装依赖（本机已经装好 boto3）：

```powershell
python -m pip install -r .\server\requirements.txt
```

然后照常启动：

```powershell
.\server\start-server.ps1
```

服务端会自动读取 `D:\iPhoneArchive\_server\minio.json`。启动日志会出现：

```text
S3 mirror: http://192.168.31.111:9000 bucket=iphone-backup prefix=photos
```

想临时改用别的配置文件：

```powershell
python .\server\photo_backup_server.py --archive D:\iPhoneArchive --s3-config D:\iPhoneArchive\_server\minio.json
```

没有 `minio.json` 时会退回纯本地模式（`S3 mirror: disabled`）。

## 工作流程

1. App 上传一个资源。
2. 服务端流式写入本地 archive，并记录 SQLite 元数据。
3. 服务端把本地文件上传到 MinIO 的 `photos/YYYY/MM/...`，然后对对象做 HEAD + 大小校验。
4. 两边都成功后才返回 2xx 给 App；任一步失败返回 5xx，App 不会把该资源记为已备份。
5. App 点“扫描可释放项目”时调用 `/api/v1/verify`，服务端会逐项检查：
   - SQLite 有没有这个 uploadKey；
   - 本地归档文件是否存在且大小一致；
   - MinIO 对象是否存在且 ContentLength 一致。
6. 只有全部通过的 key 才会出现在 App 的删除列表中；任一存储缺失或 MinIO 不可用，删除会被阻止。

## 健康检查

```powershell
Invoke-RestMethod http://192.168.31.245:8787/api/v1/health
```

应返回：

```text
ok       : True
version  : 0.2.0
s3       : True
```

`version` 从 `0.1.0` 升到了 `0.2.0`。这一轮新增的“备份状态检测”和“本次上传文件”计数需要安装新构建的 iOS App 才能看到。

## 开机自动启动与双向收敛

已配置 Windows 登录启动快捷方式：

```text
C:\Users\sanyu\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\PhotoBackupServer.lnk
```

它调用 `server\start-server-background.ps1`，在用户登录后自动启动服务端；如果 8787 端口已经在监听则直接退出，不会启动重复进程。需要重装/重建快捷方式时运行：

```powershell
.\scripts\install-startup.ps1
```

服务端每次启动（包括开机自启）按下面顺序工作：

1. 检查 MinIO bucket 是否可达；不可达则启动失败并把原因写进 `logs\server.err.log`。
2. **从 MinIO 补齐本地**：分页列出 bucket 的 `photos/` 对象，对比 `D:\iPhoneArchive\library\` 中对应路径：
   - 本地缺失：下载到临时文件，校验大小后原子替换到本地；
   - 本地大小不一致（损坏/半截）：用 MinIO 对象覆盖修复；
   - 本地已有一致文件：跳过，不重复下载。
3. **把本地归档补传 MinIO**：每次启动都会对比 SQLite 记录与 MinIO 对象，缺失或大小不一致的文件会重新上传。这样 MinIO 丢对象、或在纯本地期间新增的归档都会自动补齐，不再依赖一次性完成标记。
4. 开始监听 `0.0.0.0:8787`。
5. 服务端运行期间每 300 秒再把 MinIO 中新增对象拉回本地一次（`--sync-interval 秒数` 可调整，`0` 关闭）。手机直传后的照片无需重启服务端，最多等一个同步周期就会出现在 `D:\iPhoneArchive\library`。

启动日志示例：

```text
S3 pull checked 1070 object(s), restored 1070, failed 0.
S3 backfill checked 1700 missing object(s), uploaded 1700, failed 0.
Photo backup server v0.2.0
S3 mirror: http://192.168.31.111:9000 bucket=iphone-backup prefix=photos
S3 periodic pull: every 300s
```

## iOS 备份状态检测与计数

- App 新增“备份状态检测”区块：按钮“检测哪些照片已备份”会逐张枚举照片/视频的全部资源文件。
  - 有 MinIO 直传记录的文件用 `HEAD` 校验对象是否存在且大小一致；
  - 其余文件批量调用电脑服务端 `/api/v1/verify`（同时核对 SQLite、本地归档和 MinIO）。
- 检测结果分为“已备份 / 部分备份 / 未备份 / 未确认”，可进入列表按状态筛选查看每个文件名。
- 检测完成后会修正 App 本地的“已备份”记录：已验证的补上，确认缺失的移除。随后再次点“开始备份”即可补传缺失文件。
- 备份界面的计数拆分为：
  - “本次上传文件”：本次运行中每成功处理一个资源文件就加 1（Live Photo 的照片和视频会算 2 个）；
  - “本次完成照片/视频”：按相册项目计数；
  - “已记录上传文件”：本机记录的已上传资源文件总数。
  这样不会再出现“文件加了 3 个但本次只增加 1 次”的歧义。

如果 MinIO 在上传时临时不可用，上传返回 503；App 显示失败并可以重试。已落地的本地文件会保留，重试时复用本地文件再补传 MinIO。如果 MinIO 在 `verify` 时不可用，接口返回 503，App 不会删除手机上的资源。

> 关键限制：若手机仍使用“电脑服务端”上传模式，电脑关机期间新照片到不了 MinIO；开机后从 MinIO 同步也拉不到这些照片。要覆盖这种情况，iOS App 已加入 **MinIO 直传模式**：Release 构建从 GitHub Actions Secrets 注入 `iphone-upload` 的 Access Key/Secret Key，新资源会直接 PUT 到 MinIO，不再依赖电脑开机；旧的上传记录仍然通过电脑服务端 `/verify` 校验。电脑开机后服务端会把 MinIO 中新增对象拉到本地。

## 安全说明

- 服务端用户 `photo-backup-svc` 的策略仅允许：
  - `s3:GetBucketLocation`、`s3:ListBucket`
  - `s3:GetObject`、`s3:PutObject`
  - `s3:AbortMultipartUpload`、`s3:ListBucketMultipartUploads`、`s3:ListMultipartUploadParts`
- 没有 `s3:DeleteObject` 权限，误删保护更强。需要清理 MinIO 对象时使用 root 或 MinIO 控制台。
- `minio.json` 应只允许当前 Windows 用户读取；不要提交到 git 或发给别人。
- bucket 没有设置公开访问；所有访问都走内网地址 `192.168.31.111`。

## iOS MinIO 直传

- MinIO 新建了专用用户 `iphone-upload`，策略 `iphone-upload-rw`：只能对 `iphone-backup/photos/*` 执行 Put/Get、列 bucket，不能删除对象。
- iOS 发布构建通过 GitHub Actions Secrets（`MINIO_ACCESS_KEY` / `MINIO_SECRET_KEY`、`PHOTO_SERVER_URL` / `PHOTO_SERVER_TOKEN`）在构建前把 MinIO 和旧服务端连接信息写入 `MinioBuildConfig.swift`，App 界面没有任何 Key/Token 输入框。App 使用自实现的 AWS SigV4 直接 PUT 到 MinIO，并在 PUT 后 HEAD 校验大小。
- App 本地保存 `s3UploadRecords`（uploadKey → S3 object key/size）；“释放空间”时对直传记录直接 HEAD MinIO，对旧记录才调用电脑服务端 `/verify`。电脑不在线时，旧记录对应的资源会被跳过。
- 对象 key 与电脑服务端一致：`photos/YYYY/MM/<日期>_<sha256>_<原文件名>`，因此电脑启动时的 MinIO→本地同步可以直接识别。
- 直传不写电脑服务端的 SQLite；电脑只负责从 MinIO 拉回本地副本，画廊也不依赖 SQLite。

## 相关软件

- [GALLERY.md](GALLERY.md)：在电脑上浏览 MinIO 里的照片和视频，支持多选同步到本地、ZIP 下载、HEIC 缩略图和视频转码预览。
- iOS App 内也已加入 **MinIO 图库**：手机上直接浏览 MinIO 照片和视频（HEIC 图片、视频播放），使用 `iphone-upload` 凭证，不依赖电脑开机。

## 已验证内容

- Python 服务端 5 个 HTTP 单测通过。
- 真实 MinIO 集成测试通过：上传 1MB 文件 → 本地与 MinIO 同时存在 → `/verify` 返回空 missing → 删除 MinIO 对象后 `/verify` 返回缺失 → 重传同一内容时复用本地文件并重新补齐 MinIO。
- 现有归档回填校验：SQLite 中全部唯一本地路径在 MinIO 均存在，缺失数为 0。
- MinIO 服务用户无法删除对象（AccessDenied），符合只增备份策略。
- 反向同步测试通过：向 MinIO 写入对象 → 空本地 archive 启动后自动恢复到 `library\...`；本地文件人为损坏后再次启动会用 MinIO 版本覆盖修复。
- 开机自启快捷方式与后台启动脚本已安装并验证（端口占用时不会重复启动）。
