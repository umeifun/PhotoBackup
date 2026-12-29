# 用 GitHub Actions 的 macOS runner 编译 iOS App

项目已经带有 workflow：

- `.github/workflows/ios-build.yml`
- 运行环境：`macos-15-intel`（截至 2026-12 默认带 Xcode 16.4 / iOS 18.5 SDK）
- 产物：未签名的 `PhotoBackup-unsigned.ipa`
- 触发：推送 `ios/PhotoBackup/**` 或手动 `workflow_dispatch`

这套流程只做编译打包，不需要 Apple Developer 账号或签名证书。构建会从 `PHOTO_SERVER_URL` / `PHOTO_SERVER_TOKEN` 两个 Secrets 注入电脑服务端连接信息（不再注入任何 MinIO 凭证）；如这两个 Secrets 未配置，构建会在“Inject local server connection into build”步骤失败。

> 当前使用 `macos-15-intel`：实测 `macos-15` 和 `macos-26` 的 ARM64 队列等待时间很长，换成 Intel 镜像后几分钟内就跑完了。如果 Intel 队列也拥堵，可以换成 `macos-26` 或 `macos-latest`。本项目使用 iOS 15.0 部署目标（需兼容 iPhone 13 / iOS 15.0.1），Xcode 16 和 26 都能编译。

首次成功构建记录（2026-12-29）：[run 52445873028](https://github.com/umeifun/PhotoBackup/actions/runs/52445873028)，全部步骤成功，已产出 `PhotoBackup-unsigned-ipa` 和 `xcodebuild-log`。

---

## 1. 先把代码推到 GitHub

当前目录还不是 git 仓库。先在 GitHub 网页创建一个空仓库（不要勾选 README / .gitignore），然后在项目根目录执行：

```powershell
git init
git add .
git commit -m "Initial commit"
git branch -M main
git remote add origin https://github.com/<你的用户名>/<仓库名>.git
git push -u origin main
```

`.gitignore` 已排除 `logs/`、`__pycache__/`、生成的 `.xcodeproj` 和 Xcode 构建输出。

仓库可以是私有。费用规则（2026-12）：公开仓库使用标准 GitHub-hosted runner 免费；私有仓库占用每月包含额度，macOS runner 约 `$0.062/分钟`，GitHub Free 每月包含 `$12` 计算额度（约 193 分钟 macOS）。以 [GitHub Actions 计费文档](https://docs.github.com/en/billing/concepts/product-billing/github-actions) 和账单页为准。

---

## 2. 手动触发一次构建

1. 打开 GitHub 仓库 → **Actions**。
2. 左侧选择 **iOS unsigned build**。
3. 右侧 **Run workflow** → 选择 `main` → 再点 **Run workflow**。
4. 等 job `Build unsigned IPA (macOS runner)` 完成，通常 2–6 分钟（首次安装 XcodeGen 会多花一点时间）。

之后只要修改 `ios/PhotoBackup/` 下的文件并 push，也会自动触发。

---

## 3. 下载产物

进入这次运行 → 页面底部 **Artifacts**：

- `PhotoBackup-unsigned-ipa`：下载后解压得到 `PhotoBackup-unsigned.ipa`
- `xcodebuild-log`：构建失败时下载，搜索 `error:` 查看编译错误

workflow 的构建命令等价于：

```bash
cd ios/PhotoBackup
xcodegen generate
xcodebuild \
  -project PhotoBackup.xcodeproj \
  -scheme PhotoBackup \
  -configuration Release \
  -sdk iphoneos \
  -destination 'generic/platform=iOS' \
  -derivedDataPath "$PWD/build" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY="" \
  DEVELOPMENT_TEAM="" \
  build
```

然后把 `build/Build/Products/Release-iphoneos/PhotoBackup.app` 放进 `Payload/`，压缩成 `.ipa`。

---

## 4. 把 IPA 装到 iPhone

GitHub 产出的是**未签名 IPA**，不能直接装到 iPhone；需要用自己的 Apple ID 签名后再安装。

### 路线 A：Sideloadly / AltStore（无需 Mac，可用免费 Apple ID）

1. 在 Windows 上安装 Apple Devices 或 iTunes（提供 iPhone 驱动），并安装 [Sideloadly](https://sideloadly.io/)。
2. iPhone 连接电脑并信任电脑，开启“开发者模式”（设置 → 隐私与安全性 → 开发者模式）。
3. Sideloadly 选择刚解压出的 `PhotoBackup-unsigned.ipa`，Apple ID 填自己的账号，开始签名并安装。
4. 首次运行若提示“未受信任的开发者”，到 设置 → 通用 → VPN 与设备管理 中信任对应证书。
5. 免费 Apple ID 的签名通常 7 天有效，到期后重新签名；同一时间有 App 数量限制。

### 路线 B：付费 Apple Developer Program

用付费账号创建 Development 证书和 Provisioning Profile（或让 Xcode 自动管理），再在 macOS GitHub runner 上用 `xcodebuild archive` 和 `-exportArchive` 导出已签名 IPA。需要把证书 `.p12`、密码、描述文件和 Team ID 放进 GitHub Secrets；当前 workflow 只读取服务端连接 Secrets，没有配置签名证书，所以这条路线需要在后续单独配置。

### 路线 C：借一台 Mac

按 [ios/PhotoBackup/README.md](ios/PhotoBackup/README.md) 在 Xcode 里选择 Team 直接 Run 到手机。

---

## 5. 常见失败点

- **找不到 scheme**：确认 `ios/PhotoBackup/project.yml` 里有 `schemes.PhotoBackup`，并且 workflow 在 `ios/PhotoBackup` 目录下执行 `xcodegen generate`。
- **编译错误**：下载 `xcodebuild-log` artifact，搜索 `error:`。这份 iOS 代码还没有在 Mac 上实际编译过，第一次跑发现 Swift/API 小问题属于预期，按日志修正后重新 push 即可。
- **`PhotoBackup.app` 不存在**：查看完整日志，通常是构建提前失败；产物路径为 `ios/PhotoBackup/build/Build/Products/Release-iphoneos/PhotoBackup.app`。
- **YAML 格式错误**：workflow 文件位于 `.github/workflows/ios-build.yml`，注意缩进。
- **macOS 额度用完**：把仓库改为 public（标准 runner 免费）或等到下个月额度重置；也可以先在本机/朋友的 Mac 上编译。
- **`macos-15-intel` 镜像不可用**：把 `runs-on` 改为 `macos-26`、`macos-15` 或 `macos-latest`。
- **想指定 Xcode 版本**：在构建前加一步：

  ```yaml
  - name: Select Xcode
    run: sudo xcode-select -s /Applications/Xcode_16.4.app
  ```

  路径以运行日志里列出的 Xcode 版本为准。

---

## 6. 这套 workflow 没有做的事

- 没有签名，也没有上传 App Store Connect / TestFlight。
- 没有运行单元测试或模拟器 UI 测试。
- 没有在 CI 中连接 Windows 备份服务端；它只负责验证编译和产出 IPA。
- 没有上传 `.dSYM`；后续做崩溃符号化时可以在 `Package unsigned IPA` 前把 `build/Build/Products/Release-iphoneos/PhotoBackup.app.dSYM` 一并打包。

如果后面要产出“下载后可直接装”的签名 IPA，再单独加一个使用 Secrets 的 workflow；当前先把编译链路跑通。
