# MinIO 照片浏览器（PC 本地 Web 软件）

> 手机上也可以看：新版 iOS App 内新增了 **图库 → 在手机上浏览 MinIO 照片/视频**，直接读取 MinIO，不依赖电脑开机。这一页的 Web 画廊用于电脑端浏览、批量同步到本地和 ZIP 打包下载。

这是一个运行在 Windows 上的本地网页软件，用来浏览 `iphone-backup` bucket 里的照片和视频，并把选中的内容同步到电脑或打包下载。

## 启动

```powershell
.\gallery\start-gallery.ps1
```

它会启动本地服务并自动打开：

```text
http://127.0.0.1:8899
```

只看不打开浏览器：

```powershell
.\gallery\start-gallery.ps1 -NoOpen
```

更换端口或本地目录：

```powershell
.\gallery\start-gallery.ps1 -Port 8900 -LocalDir D:\SomeFolder
```

关闭：在运行终端按 `Ctrl+C`。

后台启动（开机自启使用，不打开浏览器、不占终端）：

```powershell
.\gallery\start-gallery-background.ps1 -Config D:\iPhoneArchive\_server\minio.json -LocalDir D:\iPhoneArchive\library -Port 8899
```

`scripts\install-startup.ps1` 会同时创建 `PhotoBackupServer.lnk` 和 `PhotoBackupGallery.lnk` 两个登录启动快捷方式。

## 功能

- 展示 MinIO `photos/` 前缀下的图片和视频，支持搜索文件名/日期、按照片/视频筛选。
- 缩略图：
  - JPEG / PNG / HEIC / HEIF 等图片直接生成缩略图；
  - MOV / MP4 等视频提取第一帧作为缩略图。
- 点击缩略图查看大图；视频点击“播放”时按需转码为 H.264 MP4（首次慢，之后读取缓存）。
- 勾选一个或多个项目：
  - **同步到本地**：把选中对象下载到 `D:\iPhoneArchive\library`（或 `-LocalDir` 指定的目录），保持 `YYYY/MM/<文件名>` 结构；本地已有且大小一致的项目跳过。
  - **下载选中 ZIP**：浏览器下载一个 ZIP，里面按 `YYYY/MM/...` 保留相对路径。
- 每个项目可“打开 / 下载原文件”（通过 30 分钟有效的预签名链接直接访问 MinIO）。
- `.AAE` 调整数据、`.plist` 等非媒体对象不在画廊中显示；Live Photo 的照片和配对视频会分别显示为两个项目。

## 配置与依赖

画廊读取与 PC 服务端相同的 MinIO 配置文件：

```text
D:\iPhoneArchive\_server\minio.json
```

使用的 MinIO 用户是 `photo-backup-svc`（有读/列举权限，无删除权限）。浏览器页本身只监听 `127.0.0.1`，S3 密钥不会发送到浏览器。

依赖：

```powershell
python -m pip install -r .\gallery\requirements.txt
```

本机已安装：boto3、Pillow、pillow-heif、imageio-ffmpeg。

缓存目录：`gallery\cache\`（已被 `.gitignore` 排除）：

- `thumbs\`：缩略图
- `previews\`：大图预览
- `videos\`：视频转码结果
- `zips\`：下载时的临时 ZIP（发送后自动删除）

可以随时删除 `gallery\cache\`，下次访问会重新生成。

## 当前已验证

- MinIO 中识别到 1411 个媒体对象（1169 张图片、242 个视频）；`.aae` / `.plist` 被过滤。
- JPEG、HEIC 缩略图和大图预览均生成成功。
- MOV 视频缩略图提取成功；小视频按需转码为 H.264 MP4 成功，并支持 Range（拖动进度条）。
- 同步接口把选中的 JPG + HEIC 下载到本地目录成功。
- 多选 ZIP 下载成功，ZIP 内路径为 `YYYY/MM/<文件名>`。
- 前缀之外的 key 被拒绝（400）。

## 大数据量 / MinIO 较慢时

- 画廊会把媒体索引缓存在 `gallery\cache\items.json`，页面请求 `/api/items` 不再等待 MinIO 全量列举，通常 1 秒内返回。
- 索引缺失时先用本地归档 `D:\iPhoneArchive\library` 快速生成索引并展示；同时在后台按页抓取 MinIO 全量索引，页面显示“后台刷新索引中…”，每 8 秒自动合并新索引。
- 背景任务抓取期间会定期把已抓到的 MinIO 对象与本地索引合并，所以不需要等全量完成才能看。
- 页面每次只渲染 200 个卡片，底部“加载更多”继续追加，避免一次向 MinIO 请求上千个缩略图。
- 缩略图/视频帧生成最多 4 个并发；有本地归档文件时优先读取本地文件，不再从 MinIO 下载。
- 如果 MinIO 对象数量很大（例如 2 万以上）且使用机械硬盘，直接 `ListObjectsV2` 全量列举可能非常慢；画廊自动避开页面阻塞，但后台全量索引可能需要几分钟。

## 限制与注意

- 视频首次播放要等待转码；较大的视频时间更久。转码结果会缓存，后续播放直接读取。
- 画廊只负责浏览和下载，不会删除 MinIO 里的对象；服务端用户也没有删除权限。
- 如果 MinIO 对象被同名覆盖，旧的缩略图/转码缓存可能仍在，需要删除 `gallery\cache\` 里对应文件（或整个缓存目录）。
- 当前只按对象列表展示，没有相册和 Live Photo 分组。
