import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var engine: BackupEngine
    @State private var showDeleteAlert = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("MinIO 直传（已内置）")) {
                    Text("Bucket：\(engine.minioBucket) · Prefix：\(engine.minioPrefix)")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button("测试内置 MinIO 连接") {
                        Task { await engine.saveMinioAndTest() }
                    }
                    Text(engine.minioStatusText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Text("MinIO 地址和专用凭证已经编进 App，无需填写。照片会直接上传到 MinIO，不需要电脑开机。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("图库")) {
                    NavigationLink(destination: MinIOGalleryView()) {
                        Text("在手机上浏览 MinIO 照片/视频")
                    }
                }

                Section(header: Text("备份")) {
                    Text(engine.statusText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if !engine.lastError.isEmpty {
                        Text(engine.lastError)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    HStack {
                        Text("相册")
                        Spacer()
                        Text("\(engine.totalLibraryAssets) 个")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("本次上传文件")
                        Spacer()
                        Text("\(engine.uploadedFilesThisRun) 个")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("本次完成照片/视频")
                        Spacer()
                        Text("\(engine.completedAssetsThisRun) 个")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("已记录上传文件")
                        Spacer()
                        Text("\(engine.uploadedFileCount) 个")
                            .foregroundColor(.secondary)
                    }
                    Stepper(value: $engine.maxAssets, in: 0...5000, step: 50) {
                        Text(engine.maxAssets == 0 ? "本次处理：全部" : "本次最多处理：\(engine.maxAssets) 个资源")
                    }
                    .disabled(engine.isRunning)

                    if engine.isBackupRunning {
                        Text(engine.currentFile.isEmpty ? "准备中…" : "正在处理：\(engine.currentFile)")
                            .font(.footnote)
                            .lineLimit(2)
                    }

                    HStack {
                        Button("开始备份") {
                            Task { await engine.startBackup() }
                        }
                        .disabled(engine.isRunning)
                        if engine.isBackupRunning {
                            Button("停止", role: .destructive) {
                                engine.stop()
                            }
                        }
                    }
                }

                Section(header: Text("备份状态检测")) {
                    Text("逐张核对每个照片/视频的所有资源文件是否真的已保存到 MinIO 或电脑服务端，并修正本地“已备份”记录。检测出缺失后，再次点“开始备份”即可补传。")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    Button("检测哪些照片已备份") {
                        Task { await engine.checkBackupStatus() }
                    }
                    .disabled(engine.isRunning)
                    Text(engine.backupCheckSummary)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if !engine.backupCheckItems.isEmpty {
                        NavigationLink(destination: BackupCheckListView()) {
                            Text("查看检测结果（\(engine.backupCheckItems.count) 项）")
                        }
                    }
                }

                Section(header: Text("释放手机空间")) {
                    Text("新直传记录用 MinIO HEAD 校验；旧的上传记录需要电脑服务端在线校验。iCloud 照片开启时，删除会同步到 iCloud；清空“最近删除”后空间才会立即释放。")
                        .font(.footnote)
                    Button("扫描可释放项目") {
                        Task { await engine.prepareFreeUpSpace() }
                    }
                    .disabled(engine.isRunning)

                    if engine.pendingDeletionCount > 0 {
                        Button(role: .destructive) {
                            showDeleteAlert = true
                        } label: {
                            Text("删除 \(engine.pendingDeletionCount) 个已备份项目")
                        }
                        .disabled(engine.isRunning)
                    }
                }

                Section(header: Text("日志")) {
                    ScrollView {
                        Text(engine.logLines.isEmpty ? "暂无日志" : engine.logLines.joined(separator: "\n"))
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minHeight: 80, maxHeight: 220)
                }
            }
            .navigationTitle("照片备份")
            .onAppear {
                Task { await engine.refreshLibrarySummary() }
            }
            .alert("删除已备份的照片/视频？", isPresented: $showDeleteAlert) {
                Button("取消", role: .cancel) { }
                Button("删除", role: .destructive) {
                    Task { await engine.deletePendingAssets() }
                }
            } message: {
                Text("将删除 \(engine.pendingDeletionCount) 个已通过校验的项目。删除后会进入“最近删除”，需要手动清空才能立即释放空间。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
