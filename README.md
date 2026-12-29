# iPhone 照片/视频自动备份到 PC 或 S3（Windows）

> **当前模式（2026-12-29 起）：MinIO 已停用，备份链路切回纯本地。** iPhone App → 电脑服务端（v0.2.0 纯本地模式）→ `D:\iPhoneArchive\library`。服务端不再自动读取 `minio.json`，只有显式传 `--s3-config` 才会启用 S3 双写；iOS 直传和 App 内 MinIO 图库已移除。项目说明见 [SELFHOST.md](SELFHOST.md)，历史 MinIO 配置见 [MINIO.md](MINIO.md)。这一页保留为“使用现成工具”的对比与操作手册。

## 结论

可以，而且建议做成“自动备份到 S3，再定期拉一份到 PC”：

- **想省事、手机直接上传：** 用 **PhotoSync Premium** 把 iPhone 原片自动传到 Cloudflare R2（S3 兼容），充电时自动传，成功后删除手机端。这是最接近你原始想法的方案。
- **想免费、自托管、有网页相册：** 在 PC 上装 **Immich**（Docker）自动备份，再用 `rclone` 把原片同步到 R2/S3。适合 PC 经常开机的情况。
- **已经在付费买 iCloud 空间：** 打开“iCloud 照片 → 优化 iPhone 储存空间”就能自动释放手机空间，不需要手动删原片；但 iCloud 容量仍然被占用。

**最重要的一条：不要第一天就打开“传完自动删除”。** 先拿几张照片、一个长视频、一张 Live Photo 做完整恢复测试；确认 PC 和 S3 都能打开原文件后，再开自动删除并清理“最近删除”。

这台电脑的情况（已检查）：

| 项目 | 现状 |
|---|---|
| 系统 | Windows 11 企业版 LTSC，32GB 内存 |
| 磁盘 | C: 约 79GB 可用；**D: 约 350GB 可用** |
| Docker / WSL | 未安装（方案 B 需要安装并重启） |
| rclone | 已安装 `v1.76.1` |

照片库如果超过 300GB，请准备外接硬盘，或者直接用方案 A（只上传 S3，不依赖 PC 容量）。

---

## 先搞清 3 个会丢数据的坑

1. **iCloud 照片是双向同步。**  
   如果 iPhone 的“iCloud 照片”开着，在手机上删除照片（包括用 PhotoSync / Immich 的“释放空间”）也会删除 iCloud 和各台 Apple 设备上的原片。想保留 iCloud 这份副本，就不要用“删除本地”来腾空间，改用“优化 iPhone 储存空间”。

2. **“最近删除”会占 30 天空间。**  
   删完照片后还要进入“照片 → 最近删除 → 清空”，空间才会马上回来。确认备份可恢复之前，可以先不清理。

3. **原片和 Live Photo 要完整备份。**  
   不要为了省空间选择“HEIC 转 JPEG / HEVC 转 H.264”；这样会改变原始文件。Live Photo 是 HEIC + MOV 一对文件，也要一起保留。推荐保留 HEIC/HEVC 原格式，EXIF 元数据才能保留。

---

# 方案 A：PhotoSync Premium → Cloudflare R2（推荐，少维护）

链路：

```text
iPhone (原片)  ──充电时自动上传──▶  Cloudflare R2 / S3
                                      │
                                      └── 定时 rclone 拉回 D:\iPhoneArchive
```

## A1. 创建 R2 存储

1. 登录 Cloudflare，进入 **R2 Object Storage**（首次开通 R2 通常需要绑定支付方式，免费额度内不收费）。
2. 创建一个 **私有** 存储桶，例如 `iphone-archive`。不要开启公开访问 / `r2.dev`。
3. 记录账户的 S3 endpoint：

   ```text
   https://<ACCOUNT_ID>.r2.cloudflarestorage.com
   ```

4. 在 R2 的 API Token 页面创建 token，权限限定为：
   - **Object Read & Write**
   - 只限这个 bucket（不要给所有 bucket 或账户管理权限）

   记下 **Access Key ID** 和 **Secret Access Key**。只保存到密码管理器，不放进脚本或仓库。
5. 建议额外保护（可选但推荐）：
   - R2 **Bucket lock rules**：给整个桶或 `iphone/` 前缀加一个保留期，例如 365 天。它能阻止上传后的对象被误覆盖或误删；以后需要清理时再移除规则。
   - 没有 bucket lock 时，任何有写权限的 token 都能覆盖对象，R2 本身没有 S3 那种对象版本管理。
6. 费用参考（2026-12 官方价格）：R2 Standard 每月 10GB 免费，超出约 `$0.015–0.0185/GB/月`，下载/出站流量免费。100GB 大约 `$1.5–1.9/月`，最终以控制台账单为准。

## A2. 配置 PhotoSync

1. App Store 安装 **PhotoSync**，解锁 **Premium**（S3、自动传输、客户端加密属于 Premium；主要是买断或订阅，以 App Store 页面为准）。
2. iPhone 设置里给 PhotoSync：
   - 照片权限：**完全访问**
   - 后台 App 刷新：开启
3. 在 PhotoSync 里新建 S3 目标：
   - 类型：Amazon S3 / S3-compatible / Custom S3
   - Endpoint：`https://<ACCOUNT_ID>.r2.cloudflarestorage.com`
   - Region：`auto`
   - Bucket：`iphone-archive`
   - Access Key / Secret Key：填入刚才的 R2 token
   - 目标前缀：如果界面有 subfolder/path 字段，填 `iphone`；没有就写到桶根目录，后面的命令改成桶根即可
   - 如果界面有“Path-style”开关，默认优先使用标准 S3 模式；连接失败再切换一次测试
4. 先用测试连接/测试上传确认成功。

## A3. 第一轮：只上传，不删除

1. 选择要备份的相册（建议先选“最近项目”或按年份分批）。
2. iPhone 接电源、连 Wi-Fi，保持 PhotoSync 在前台完成第一批。大库首次上传可能要数小时。
3. 在 PhotoSync 的传输记录里确认没有失败项；到 R2 控制台确认对象数量和总大小在增长。
4. 用 PC 拉取并打开验证（先配置 rclone，见下文）。
5. 可选：从 R2 控制台下载一张原图和一段视频，确认能正常打开。

### 配置 PC 上的 rclone

在项目目录运行（会提示输入 endpoint、Access Key、Secret Key）：

```powershell
.\scripts\configure-rclone-s3.ps1 -Provider Cloudflare -Bucket iphone-archive
```

连接测试通过后，把 S3 内容拉到 PC 并做快速校验：

```powershell
.\scripts\pull-from-s3.ps1 `
  -Remote iphone_s3:iphone-archive `
  -Destination D:\iPhoneArchive `
  -Verify
```

如果 PhotoSync 设置了 `iphone` 前缀：

```powershell
.\scripts\pull-from-s3.ps1 `
  -Remote iphone_s3:iphone-archive/iphone `
  -Destination D:\iPhoneArchive `
  -Verify
```

需要逐字节校验时加 `-DeepVerify`（会把对象重新下载一遍，耗时长但最稳；偶尔跑一次即可）：

```powershell
.\scripts\pull-from-s3.ps1 -Remote iphone_s3:iphone-archive -Destination D:\iPhoneArchive -Verify -DeepVerify
```

> `rclone copy` 只增不删：不会因为 S3 上少了文件就删掉 PC 本地已有文件，反之亦然。脚本只使用 `copy`，不要改成 `sync`。

## A4. 开启自动传输和自动删除

测试通过后再做：

1. PhotoSync → Autotransfer：触发条件选 **When Charging**（iOS 上的触发条件只有“充电”和“地理位置”；按 Wi-Fi SSID 触发属于 Android 版功能）；来源选 Camera/Recents 或全部照片；目标选刚建好的 S3。
2. 网络限制选 Wi-Fi only（如果界面有该选项）。iOS 会自己调度后台任务，实时性由系统决定；手机接电源时最可靠，定期打开一下 App 也能推动它。
3. 先开着自动传输但 **关闭删除** 跑几天。
4. 确认每天的新照片都到了 S3，且随机抽查可打开，再打开 **Delete after transfer**。
5. 每次删除后，需要释放空间时，进入 iPhone“照片 → 最近删除 → 清空”。

如果照片在 iCloud 里被“优化”为仅云端原片，PhotoSync 上传时会临时从 iCloud 拉原片，手机需要一些临时空间。手机完全满时，先删几个不常用 App 或清理缓存腾出几 GB。

## A5. 建议的 PC 二次备份

- 每周或每天在任务计划程序里运行一次 `pull-from-s3.ps1`，把 S3 拉回 `D:\iPhoneArchive`。
- 任务计划程序里可以新建每日任务，程序填：

  ```text
  powershell.exe
  ```

  参数填（按实际路径和远程名修改）：

  ```text
  -NoProfile -ExecutionPolicy Bypass -File "C:\Users\sanyu\Documents\ios瘦身\scripts\pull-from-s3.ps1" -Remote iphone_s3:iphone-archive -Destination D:\iPhoneArchive -Verify
  ```

- 这样最终至少有两份：R2 一份 + PC 一份。PC 硬盘和 R2 都不在手机上，手机里的照片删除就没有那么危险。

---

# 方案 B：Immich（PC 自动备份）+ rclone 到 R2（免费、自托管）

链路：

```text
iPhone ──Wi-Fi 自动上传──▶ Immich (D:\Immich) ──rclone copy──▶ Cloudflare R2
   ▲                                                              │
   └──────────── 释放手机空间（已备份且校验后）──────────────────┘
```

优点：有类似 Google Photos 的网页/App 相册、时间线、搜索；Free Up Space 会先让你预览要删什么；不需要每次手动选文件。
代价：需要装 WSL2 + Docker Desktop，PC 要开机；首次全量索引可能比较久。

## B1. 安装 Docker Desktop

需要管理员权限，可能需要重启：

```powershell
wsl --install
```

重启后安装 Docker Desktop：

```powershell
winget install -e --id Docker.DockerDesktop
```

启动 Docker Desktop，确认使用 WSL 2 引擎并正常启动。若公司策略或虚拟化环境限制 Docker，直接走方案 A。

## B2. 部署 Immich

建议把数据放在 D 盘：

```powershell
New-Item -ItemType Directory -Path D:\Immich -Force
Invoke-WebRequest -Uri https://github.com/immich-app/immich/releases/latest/download/docker-compose.yml -OutFile D:\Immich\docker-compose.yml
Invoke-WebRequest -Uri https://github.com/immich-app/immich/releases/latest/download/example.env -OutFile D:\Immich\.env
notepad D:\Immich\.env
```

在 `.env` 里至少设置：

```dotenv
UPLOAD_LOCATION=./immich-data
DB_DATA_LOCATION=./postgres
DB_PASSWORD=改成纯字母数字的随机密码
TZ=Asia/Shanghai
```

其他值（包括 `IMMICH_VERSION`）保持下载时的默认值。然后在 `D:\Immich` 启动：

```powershell
cd D:\Immich
docker compose up -d
```

打开 `http://localhost:2283` 创建管理员账户。手机和 PC 必须在同一局域网；用 `ipconfig` 找到 PC 的 IPv4 地址，手机访问：

```text
http://<PC的IPv4地址>:2283
```

如果手机连不上，在管理员 PowerShell 放行端口：

```powershell
New-NetFirewallRule -DisplayName "Immich 2283" -Direction Inbound -Protocol TCP -LocalPort 2283 -Action Allow
```

## B3. iPhone 自动备份

1. App Store 安装 **Immich**，服务器地址填 `http://<PC的IPv4地址>:2283`。
2. 设置里打开后台 App 刷新。
3. Backup 页面选择 Camera/Recents（或全部相册），开启备份；网络选 Wi-Fi only。
4. 首次全量备份时让 App 保持前台，手机接电源。之后 iOS 会按系统调度在后台运行；经常打开 App 能促使它更快执行。
5. 等 Backup 页面显示所有资源都已备份。Immich 会对每个文件计算校验值并去重。

## B4. 把 Immich 原片备份到 R2

每日 2:00 左右 Immich 自动生成数据库备份，放在 `UPLOAD_LOCATION\backups`。把每日 rclone 任务安排在后半夜，例如 3:00：

```powershell
.\scripts\rclone-sync.ps1 `
  -Source D:\Immich\immich-data `
  -Remote iphone_s3:iphone-archive/immich `
  -Preset Immich `
  -Verify
```

- `rclone copy` 不会删除远端文件。
- `-Preset Immich` 会跳过 `thumbs` 和 `encoded-video`（可重建的缩略图/转码文件），保留 `upload`、`library`、`profile`、`backups`。
- 如果之前没配置 remote，先运行 A3 里的 `configure-rclone-s3.ps1`。
- 第一次上传完成后可以运行 `-DeepVerify` 做一次全量内容校验。

建议用任务计划程序每天自动执行一次。注意先确认 Immich 数据和 S3 转存都完成，再让 iPhone 释放空间；因为 Immich 的“Free Up Space”只检查 Immich 服务器备份，不知道 R2 是否已备份。

## B5. 释放 iPhone 空间

1. 确认 Immich 备份完成，R2 最近的 `rclone-sync` 也成功。
2. Immich App → Backup → **Free Up Space**。
3. 设置 cutoff date；按需保留收藏、相册和“始终保留照片/视频”。
4. 先看扫描结果和将删除的数量，再确认。Immich 每批最多处理 10000 个 iOS 资源，必要时多点几次。
5. 打开 iPhone 照片 App → 最近删除 → 清空，空间才会立刻回来。

再次提醒：iCloud 照片开着时，Immich 的 Free Up Space 也会把照片从 iCloud 删除（Apple 的双向同步）。如果你还付费保留 iCloud 副本，改用 iCloud 的“优化 iPhone 储存空间”，不要用 Free Up Space。

---

# 方案 C：已有 iCloud+，只求手机不爆

设置 → 照片 → 打开 iCloud 照片 → 选 **优化 iPhone 储存空间**。

- 手机只保留压缩预览，原片留在 iCloud；自动生效、无需 PC。
- 这不释放 iCloud 容量，只释放手机容量；需要 iCloud+ 付费空间。如果 iCloud 已满，先清理或升级。
- 不适合作为“停掉 iCloud、备份到本地”的方案；要停 iCloud 就先用 A 或 B 把原片备份出去。

---

# 删除前检查清单

- [ ] 至少成功恢复 1 张 HEIC、1 段视频、1 张 Live Photo（HEIC + MOV）
- [ ] 备份文件能在 PC 上打开，时间/EXIF 正常（Windows 预览 HEIC/HEVC 可能需装 HEIF/HEVC 扩展，VLC 可播放原片）
- [ ] R2 对象数量/合计大小和手机照片数量大体一致，不是只传了一部分
- [ ] `rclone check` 通过；至少跑过一次 `-DeepVerify`
- [ ] 知道 iCloud 照片是否开启，以及删手机是否连带删除 iCloud
- [ ] 删除后清理“最近删除”，并再次检查手机可用空间
- [ ] 保留 PC 副本 `D:\iPhoneArchive`，并给 PC 硬盘做定期备份（或不定期再拷一块移动硬盘）

# 常见问题

**PhotoSync 没自动传？**  
iOS 只允许有限的自动触发（充电/位置）；确认后台 App 刷新开启、低电量模式关闭、连的是 Wi-Fi、手机插着电。手动打开 App 一次会补传。首次大库请在前台完成。

**PhotoSync 上传到 iCloud 时手机空间不够？**  
先腾出几 GB（卸载不用的 App、清理缓存、删除已完整备份的相册批次），再分批上传。不要在全量备份没校验前一次性清空相册。

**R2 连接失败？**  
检查 endpoint 是否带 `https://`、region 是否 `auto`、Access Key/Secret 是否属于这个 bucket 的 token，以及 token 是否有 Object Read & Write。用 `rclone lsd iphone_s3:iphone-archive` 单独测试。

**手机连不上 Immich？**  
确认 PC 和手机在同一 Wi-Fi、PC IP 没变（可在路由器给 PC 固定 DHCP 地址）、Windows 防火墙放行 2283；PC 休眠时也访问不了，检查电源设置。

**Windows 打不开 HEIC/HEVC？**  
安装 Microsoft 的 HEIF Image Extensions 和 HEVC Video Extensions（商店里可能有付费/免费版本），或用 VLC；这不代表备份文件损坏。

**想换云服务商？**  
脚本支持 `-Provider AWS` 和其他 S3 兼容服务（用 `-Provider Other` 加 endpoint）。R2 的优势是出站流量免费；Backblaze B2、Wasabi、AWS S3 也都可以，只需改远程配置和费用。

# 项目文件

- `scripts/configure-rclone-s3.ps1`：创建/更新 rclone 的 S3 remote（支持 R2、AWS、其他 S3 兼容）。
- `scripts/rclone-sync.ps1`：PC → S3 的 `rclone copy`，可选快速/深度校验，适合 Immich 与普通照片目录。
- `scripts/pull-from-s3.ps1`：S3 → PC 的 `rclone copy`，可选快速/深度校验，适合方案 A。
- `logs/`：rclone 运行日志；脚本自动只保留最近 30 份（每种脚本分别保留）。

安全提醒：rclone 的 secret key 保存在当前 Windows 用户的 rclone 配置文件里（默认在 `%APPDATA%\rclone\rclone.conf`）。不要把该文件提交到仓库；如果 token 泄露，到 Cloudflare 撤销并重新生成。
