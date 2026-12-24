import SwiftUI

@main
struct VideoEditorApp: App {
    init() {
        // تسجيل مهمة معالجة الخلفية للتصدير عند الإقلاع.
        ExportBackgroundManager.shared.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
