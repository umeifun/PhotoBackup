import SwiftUI

@main
struct PhotoBackupApp: App {
    @StateObject private var engine = BackupEngine()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
        }
    }
}
