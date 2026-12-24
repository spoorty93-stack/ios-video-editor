import Foundation
import UIKit
import BackgroundTasks
import UserNotifications

/// دعم استمرار التصدير عند خروج المستخدم من التطبيق، بأفضل ما
/// يسمح به iOS فعليًا ودون حيل مخالفة:
///
/// 1) `beginBackgroundTask`: مهلة قصيرة من النظام (عادة حتى ~30
///    ثانية وقد تمتد لدقائق) تُبقي التصدير حيًا بعد الخروج.
/// 2) `BGProcessingTask`: طلب معالجة خلفية مسجل في Info.plist؛
///    النظام وحده يقرر متى يمنح وقتًا إضافيًا (غالبًا عند الشحن
///    وهدوء الجهاز)، فلا ضمان لاستمرار تصدير طويل كاملًا بالخلفية.
/// 3) إشعار محلي عند اكتمال التصدير/الحفظ أو فشله.
///
/// بصراحة: iOS لا يضمن بقاء تطبيق معالجة فيديو يعمل 40 دقيقة
/// بالخلفية؛ إن علّق النظام التطبيق يتوقف التصدير مؤقتًا ويستأنف
/// عند منح وقت خلفية أو عند عودة المستخدم للتطبيق.
@MainActor
final class ExportBackgroundManager {
    static let shared = ExportBackgroundManager()
    static let taskIdentifier = "com.qah.videoeditor.export"

    private var assertionID: UIBackgroundTaskIdentifier = .invalid
    private(set) var isExportActive = false
    private var registered = false

    private init() {}

    /// يُستدعى مرة عند إقلاع التطبيق (قبل انتهاء didFinishLaunching
    /// عمليًا: من init التطبيق) لتسجيل معالج مهمة الخلفية.
    func register() {
        guard !registered else { return }
        registered = true
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.taskIdentifier,
            using: nil
        ) { [weak self] task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor [weak self] in
                self?.handle(processing)
            }
        }
    }

    private func handle(_ task: BGProcessingTask) {
        // النظام منح وقت خلفية: أبقِ العملية حيّة ما دام التصدير
        // جاريًا، وأنهِ المهمة عند اكتماله أو عند انتهاء المهلة.
        let box = ExpirationBox()
        task.expirationHandler = { box.expired = true }
        Task { @MainActor [weak self] in
            while let self, self.isExportActive, !box.expired {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            task.setTaskCompleted(success: !(self?.isExportActive ?? false))
        }
    }

    /// بداية التصدير: مهلة خلفية فورية + طلب معالجة خلفية +
    /// طلب إذن إشعارات (مرة واحدة، ورفضه لا يعيق التصدير).
    func beginExport() {
        isExportActive = true
        if assertionID == .invalid {
            assertionID = UIApplication.shared.beginBackgroundTask(
                withName: "VideoExport"
            ) { [weak self] in
                Task { @MainActor [weak self] in self?.endAssertion() }
            }
        }
        let request = BGProcessingTaskRequest(identifier: Self.taskIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? BGTaskScheduler.shared.submit(request)
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { _, _ in }
    }

    /// نهاية التصدير (نجاحًا أو فشلًا) مع إشعار للمستخدم إن كان
    /// خارج التطبيق.
    func finishExport(success: Bool, message: String) {
        isExportActive = false
        endAssertion()
        let content = UNMutableNotificationContent()
        content.title = success ? "اكتمل التصدير ✅" : "توقف التصدير"
        content.body = message
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "export-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private func endAssertion() {
        if assertionID != .invalid {
            UIApplication.shared.endBackgroundTask(assertionID)
            assertionID = .invalid
        }
    }
}

private final class ExpirationBox: @unchecked Sendable {
    var expired = false
}
