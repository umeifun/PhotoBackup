import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var engine: BackupEngine
    @State private var showDeleteAlert = false

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("服务器")) {
                    TextField("http://192.168.1.10:8787", text: $engine.serverURL)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    SecureField("API Token", text: $engine.token)
                    Button("保存并测试连接") {
                        Task { await engine.saveAndTest() }
                    }
                    Text(engine.statusText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                    if !engine.lastError.isEmpty {
                        Text(engine.lastError)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }

                Section(header: Text("备份")) {
                    HStack {
                        Text("相册")
                        Spacer()
                        Text("\(engine.totalLibraryAssets) 个")
                            .foregroundColor(.secondary)
                    }
                    HStack {
                        Text("本次完成")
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

                Section(header: Text("释放手机空间")) {
                    Text("只处理备份记录完整、且 PC 服务端确认文件存在的项目。S3 镜像由 rclone 单独执行，开启删除前请先确认镜像成功。iCloud 照片开启时，删除会同步到 iCloud；清空“最近删除”后空间才会立即释放。")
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
                Text("将删除 \(engine.pendingDeletionCount) 个已通过服务器校验的项目。删除后会进入“最近删除”，需要手动清空才能立即释放空间。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
