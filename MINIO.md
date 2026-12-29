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

`version` 从 `0.1.0` 升到了 `0.2.0`，App 的“保存并测试连接”会显示新版本；不需要重装 iOS App。

## 持久化与重启

- 服务端重启后会自动检查 bucket 是否可达；不可达会直接启动失败并打印原因。
- 首次启用 S3 时会扫描已有 SQLite 记录，把本地文件回填到 MinIO。完成后写入 `_server\s3-backfill.marker`，以后重启不会重复全量扫描。
- 如果回填时有文件失败，marker 不会写入，下次启动会继续尝试回填。
- 如果 MinIO 在上传时临时不可用，上传返回 503；App 显示失败并可以重试。已落地的本地文件会保留，重试时复用本地文件再补传 MinIO，不会重复下载大文件。
- 如果 MinIO 在 `verify` 时不可用，接口返回 503，App 不会删除手机上的资源。

## 安全说明

- 服务端用户 `photo-backup-svc` 的策略仅允许：
  - `s3:GetBucketLocation`、`s3:ListBucket`
  - `s3:GetObject`、`s3:PutObject`
  - `s3:AbortMultipartUpload`、`s3:ListBucketMultipartUploads`、`s3:ListMultipartUploadParts`
- 没有 `s3:DeleteObject` 权限，误删保护更强。需要清理 MinIO 对象时使用 root 或 MinIO 控制台。
- `minio.json` 应只允许当前 Windows 用户读取；不要提交到 git 或发给别人。
- bucket 没有设置公开访问；所有访问都走内网地址 `192.168.31.111`。

## 已验证内容

- Python 服务端 5 个 HTTP 单测通过。
- 真实 MinIO 集成测试通过：上传 1MB 文件 → 本地与 MinIO 同时存在 → `/verify` 返回空 missing → 删除 MinIO 对象后 `/verify` 返回缺失 → 重传同一内容时复用本地文件并重新补齐 MinIO。
- 现有归档回填校验：SQLite 中全部唯一本地路径在 MinIO 均存在，缺失数为 0。
- MinIO 服务用户无法删除对象（AccessDenied），符合只增备份策略。
