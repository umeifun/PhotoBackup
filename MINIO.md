# MinIO S3 双写模式（已停用，保留为恢复手册）

> **当前状态（2026-12-29）：MinIO 已停用，备份已切回纯本地。** 服务端默认不再读取 `D:\iPhoneArchive\_server\minio.json`，`/api/v1/health` 返回 `"s3": false`；iPhone 也只走电脑服务端上传，文件落盘到 `D:\iPhoneArchive\library`。
>
> 恢复 MinIO 时才显式启用：
>
> ```powershell
> python .\server\photo_backup_server.py --archive D:\iPhoneArchive --s3-config D:\iPhoneArchive\_server\minio.json
> ```
>
> 以下内容为历史双写模式的说明。

服务端 v0.2.0 曾接入你的 MinIO：每个上传先写入本地 `D:\iPhoneArchive\library`，再写入 MinIO；只有两边都确认存在，App 才能把手机端照片标记为已备份并允许删除。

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

然后照常启动（当前纯本地模式）：

```powershell
.\server\start-server.ps1
```

启动日志会出现：

```text
S3 mirror: disabled (local-only archive)
```

`minio.json` 现在不会被自动读取。只有显式传入配置文件才会启用 S3 双写：

```powershell
python .\server\photo_backup_server.py --archive D:\iPhoneArchive --s3-config D:\iPhoneArchive\_server\minio.json
```

启用后启动日志会出现：

```text
S3 mirror: http://192.168.31.111:9000 bucket=iphone-backup prefix=photos
```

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

当前纯本地模式应返回：

```text
ok       : True
version  : 0.2.0
s3       : False
```

只有显式传 `--s3-config` 启用双写后 `s3` 才为 `True`。

`version` 从 `0.1.0` 升到了 `0.2.0`，App 的“保存并测试连接”会显示新版本；不需要重装 iOS App。

## 开机自动启动与双向收敛

已配置 Windows 登录启动快捷方式：

```text
C:\Users\sanyu\AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup\PhotoBackupServer.lnk
```

它调用 `server\start-server-background.ps1`，在用户登录后自动启动服务端；如果 8787 端口已经在监听则直接退出，不会启动重复进程。需要重装/重建快捷方式时运行：

```powershell
.\scripts\install-startup.ps1
```

当前纯本地模式下，服务端启动（包括开机自启）只检查本地 `D:\iPhoneArchive\library` 和 SQLite，然后监听 `0.0.0.0:8787`，不会连接 MinIO。

只有显式传 `--s3-config` 启用 S3 双写时，才按下面顺序工作：

1. 检查 MinIO bucket 是否可达；不可达则启动失败并把原因写进 `logs\server.err.log`。
2. **从 MinIO 补齐本地**：分页列出 bucket 的 `photos/` 对象，对比 `D:\iPhoneArchive\library\` 中对应路径：
   - 本地缺失：下载到临时文件，校验大小后原子替换到本地；
   - 本地大小不一致（损坏/半截）：用 MinIO 对象覆盖修复；
   - 本地已有一致文件：跳过，不重复下载。
3. **把本地旧数据补传 MinIO**：首次启用 S3 时会回填历史本地文件，完成后写入 `_server\s3-backfill.marker`；以后新上传实时双写，marker 存在时跳过全量回填。
4. 开始监听 `0.0.0.0:8787`。

启动日志示例：

```text
S3 pull checked 1694 object(s), restored 0, failed 0.
Photo backup server v0.2.0
S3 mirror: http://192.168.31.111:9000 bucket=iphone-backup prefix=photos
```

启用 S3 双写时，如果 MinIO 在上传时临时不可用，上传返回 503；App 显示失败并可以重试。已落地的本地文件会保留，重试时复用本地文件再补传 MinIO。如果 MinIO 在 `verify` 时不可用，接口返回 503，App 不会删除手机上的资源。

> 历史限制（已解决）：早期只有“电脑服务端”上传模式，电脑关机期间新照片到不了 MinIO。后来加入过 iOS MinIO 直传模式；**2026-12-29 起 MinIO 停用，iOS 直传和 App 内 MinIO 图库均已移除**，App 只通过电脑服务端保存到本地。新版首次启动会清除旧直传记录，那些照片会在下一次备份中重新走电脑服务端上传（服务器按 SHA-256 去重），然后才能再次“释放空间”。

## 安全说明

- 服务端用户 `photo-backup-svc` 的策略仅允许：
  - `s3:GetBucketLocation`、`s3:ListBucket`
  - `s3:GetObject`、`s3:PutObject`
  - `s3:AbortMultipartUpload`、`s3:ListBucketMultipartUploads`、`s3:ListMultipartUploadParts`
- 没有 `s3:DeleteObject` 权限，误删保护更强。需要清理 MinIO 对象时使用 root 或 MinIO 控制台。
- `minio.json` 应只允许当前 Windows 用户读取；不要提交到 git 或发给别人。
- bucket 没有设置公开访问；所有访问都走内网地址 `192.168.31.111`。

## iOS MinIO 直传（已移除）

- 该模式曾使用专用用户 `iphone-upload` 直传 MinIO，并在 App 内提供 MinIO 图库。
- 2026-12-29 起，iOS 客户端已恢复为只通过电脑服务端上传；GitHub Actions 只注入 `PHOTO_SERVER_URL` / `PHOTO_SERVER_TOKEN`，不再注入任何 MinIO 凭证。App 内 MinIO 图库已删除。
- 旧版本留下的 `s3UploadRecords` 会在新版首次启动时清除，对应资源会被视为“未通过电脑服务端备份”，下一次备份自动重新上传到 PC。

## 相关软件

- [GALLERY.md](GALLERY.md)：电脑端 MinIO 照片浏览器，依赖 MinIO，当前停用期间不可用。

## 已验证内容

- Python 服务端 5 个 HTTP 单测通过。
- 真实 MinIO 集成测试通过：上传 1MB 文件 → 本地与 MinIO 同时存在 → `/verify` 返回空 missing → 删除 MinIO 对象后 `/verify` 返回缺失 → 重传同一内容时复用本地文件并重新补齐 MinIO。
- 现有归档回填校验：SQLite 中全部唯一本地路径在 MinIO 均存在，缺失数为 0。
- MinIO 服务用户无法删除对象（AccessDenied），符合只增备份策略。
- 反向同步测试通过：向 MinIO 写入对象 → 空本地 archive 启动后自动恢复到 `library\...`；本地文件人为损坏后再次启动会用 MinIO 版本覆盖修复。
- 开机自启快捷方式与后台启动脚本已安装并验证（端口占用时不会重复启动）。
