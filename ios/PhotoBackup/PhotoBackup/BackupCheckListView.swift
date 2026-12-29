import SwiftUI

struct BackupCheckListView: View {
    @EnvironmentObject private var engine: BackupEngine
    @State private var filter = 0

    private var items: [BackupCheckItem] {
        switch filter {
        case 1:
            return engine.backupCheckItems.filter { $0.status == .backedUp }
        case 2:
            return engine.backupCheckItems.filter { $0.status == .partial }
        case 3:
            return engine.backupCheckItems.filter { $0.status == .notBackedUp }
        case 4:
            return engine.backupCheckItems.filter { $0.status == .unknown }
        default:
            return engine.backupCheckItems
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("筛选", selection: $filter) {
                Text("全部").tag(0)
                Text("已备份").tag(1)
                Text("部分").tag(2)
                Text("未备份").tag(3)
                Text("未确认").tag(4)
            }
            .pickerStyle(SegmentedPickerStyle())
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            if items.isEmpty {
                Spacer()
                Text("没有符合条件的项目")
                    .foregroundColor(.secondary)
                Spacer()
            } else {
                List(items) { item in
                    HStack(alignment: .top, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.filename)
                                .font(.subheadline)
                                .lineLimit(2)
                            Text(item.detail)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer(minLength: 8)
                        Text(item.status.rawValue)
                            .font(.caption)
                            .foregroundColor(color(for: item.status))
                    }
                }
            }
        }
        .navigationTitle("备份检测结果")
    }

    private func color(for status: BackupCheckStatus) -> Color {
        switch status {
        case .backedUp:
            return .green
        case .partial:
            return .orange
        case .notBackedUp:
            return .red
        case .unknown:
            return .gray
        }
    }
}
