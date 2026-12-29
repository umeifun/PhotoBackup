import AVKit
import SwiftUI

struct MinIOGalleryItem: Identifiable {
    let id: String
    let key: String
    let name: String
    let kind: String
    let size: Int64
    let dateLabel: String
    let url: URL
}

@MainActor
final class MinIOGalleryModel: ObservableObject {
    @Published var items: [MinIOGalleryItem] = []
    @Published var isLoading = false
    @Published var errorMessage = ""
    @Published var loaded = false

    private var signature = ""
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "webp"]
    private static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "3gp"]

    func load(engine: BackupEngine, force: Bool = false) async {
        guard let config = engine.galleryMinioConfig() else {
            items = []
            errorMessage = "请先在设置里填写 MinIO Endpoint、Bucket、Access Key 和 Secret Key"
            loaded = true
            return
        }
        let newSignature = "\(config.endpoint)|\(config.bucket)|\(config.prefix)"
        if !force && loaded && newSignature == signature && !items.isEmpty {
            return
        }
        isLoading = true
        errorMessage = ""
        defer {
            isLoading = false
            loaded = true
        }

        do {
            let objects = try await S3Client.listObjects(config: config, prefix: config.prefix)
            var built: [MinIOGalleryItem] = []
            for object in objects {
                let ext = (object.key as NSString).pathExtension.lowercased()
                let kind: String
                if Self.imageExtensions.contains(ext) {
                    kind = "image"
                } else if Self.videoExtensions.contains(ext) {
                    kind = "video"
                } else {
                    continue
                }
                guard let url = try? S3Client.presignedGetURL(config: config, key: object.key, expiresIn: 3600) else {
                    continue
                }
                built.append(
                    MinIOGalleryItem(
                        id: object.key,
                        key: object.key,
                        name: (object.key as NSString).lastPathComponent,
                        kind: kind,
                        size: object.size,
                        dateLabel: Self.dateLabel(for: object.key),
                        url: url
                    )
                )
            }
            items = built.sorted { $0.key > $1.key }
            signature = newSignature
        } catch {
            items = []
            errorMessage = error.localizedDescription
        }
    }

    private static func dateLabel(for key: String) -> String {
        let parts = key.components(separatedBy: "/")
        if parts.count >= 3, parts[0].count == 4, parts[1].count == 2 {
            return "\(parts[0])-\(parts[1])"
        }
        if parts.count >= 4, parts[1].count == 4, parts[2].count == 2 {
            return "\(parts[1])-\(parts[2])"
        }
        return ""
    }
}

struct MinIOGalleryView: View {
    @EnvironmentObject private var engine: BackupEngine
    @StateObject private var model = MinIOGalleryModel()
    @State private var filter = 0
    @State private var selectedItem: MinIOGalleryItem?

    private let columns = [GridItem(.adaptive(minimum: 104), spacing: 5)]

    private var filtered: [MinIOGalleryItem] {
        switch filter {
        case 1:
            return model.items.filter { $0.kind == "image" }
        case 2:
            return model.items.filter { $0.kind == "video" }
        default:
            return model.items
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.isLoading && model.items.isEmpty {
                Spacer()
                ProgressView("正在读取 MinIO…")
                Spacer()
            } else if !model.errorMessage.isEmpty && model.items.isEmpty {
                Spacer()
                VStack(spacing: 14) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(.orange)
                    Text(model.errorMessage)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("重试") {
                        Task { await model.load(engine: engine, force: true) }
                    }
                }
                Spacer()
            } else if model.items.isEmpty {
                Spacer()
                Text("MinIO 里还没有照片或视频")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                Picker("类型", selection: $filter) {
                    Text("全部").tag(0)
                    Text("照片").tag(1)
                    Text("视频").tag(2)
                }
                .pickerStyle(SegmentedPickerStyle())
                .padding(.horizontal, 14)
                .padding(.top, 8)
                .padding(.bottom, 6)

                ScrollView {
                    LazyVGrid(columns: columns, spacing: 5) {
                        ForEach(filtered) { item in
                            Button {
                                selectedItem = item
                            } label: {
                                tile(item)
                            }
                            .buttonStyle(PlainButtonStyle())
                        }
                    }
                    .padding(.horizontal, 5)
                    .padding(.bottom, 12)
                }
                if model.isLoading {
                    ProgressView()
                        .padding(.vertical, 6)
                }
            }
        }
        .navigationTitle("MinIO 图库")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("刷新") {
                    Task { await model.load(engine: engine, force: true) }
                }
            }
        }
        .onAppear {
            if !model.loaded {
                Task { await model.load(engine: engine) }
            }
        }
        .sheet(item: $selectedItem) { item in
            MinIOMediaViewer(item: item)
        }
    }

    @ViewBuilder
    private func tile(_ item: MinIOGalleryItem) -> some View {
        ZStack(alignment: .bottomLeading) {
            if item.kind == "image" {
                AsyncImage(url: item.url) { phase in
                    if let image = phase.image {
                        image.resizable().scaledToFill()
                    } else if phase.error != nil {
                        Color(white: 0.13)
                            .overlay(
                                Image(systemName: "photo")
                                    .foregroundColor(.gray)
                            )
                    } else {
                        Color(white: 0.10)
                            .overlay(ProgressView())
                    }
                }
            } else {
                LinearGradient(
                    gradient: Gradient(colors: [
                        Color(red: 0.10, green: 0.16, blue: 0.24),
                        Color(red: 0.05, green: 0.08, blue: 0.12)
                    ]),
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .overlay(
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 34))
                        .foregroundColor(.white.opacity(0.88))
                )
            }

            if item.kind == "video" {
                Text("视频")
                    .font(.caption2)
                    .foregroundColor(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.65))
                    .cornerRadius(4)
                    .padding(5)
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(1, contentMode: .fit)
        .clipped()
        .cornerRadius(7)
        .background(Color.black.opacity(0.35))
    }
}

struct MinIOMediaViewer: View {
    let item: MinIOGalleryItem
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?

    var body: some View {
        NavigationView {
            Group {
                if item.kind == "image" {
                    AsyncImage(url: item.url) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFit()
                        } else if phase.error != nil {
                            VStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.largeTitle)
                                    .foregroundColor(.orange)
                                Text("图片加载失败，返回后点刷新重试")
                                    .font(.footnote)
                                    .foregroundColor(.secondary)
                            }
                        } else {
                            ProgressView()
                        }
                    }
                    .padding(6)
                } else if let player = player {
                    VideoPlayer(player: player)
                        .onAppear {
                            player.play()
                        }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(item.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("关闭") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            if item.kind == "video" {
                player = AVPlayer(url: item.url)
            }
        }
        .onDisappear {
            player?.pause()
        }
    }
}
