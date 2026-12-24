import Foundation
import Combine
import AVFoundation
import CoreImage
import Photos
import SwiftUI
import UIKit
import QuartzCore
import CoreTransferable
import UniformTypeIdentifiers

/// ملف فيديو مستورد من مكتبة الصور، يُنسخ إلى مجلد مؤقت.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("import-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

/// معاينة حية: يسحب إطارات من AVPlayer ويطبّق الفلاتر بـ Core Image.
@MainActor
final class PreviewController: ObservableObject {
    @Published var frame: UIImage?
    @Published var isPlaying = false
    @Published var currentTime: Double = 0

    private var player: AVPlayer?
    private var output: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
    private var transform: CGAffineTransform = .identity
    var preset: ColorPreset = ColorPreset.all[0]
    var adjustments = Adjustments()
    var smartDolby = false
    var dolbyIntensity: Double = 0.7
    private var lastPublishedSecond: Double = -1
    private var loadGeneration = 0

    func load(url: URL) async {
        loadGeneration += 1
        let generation = loadGeneration
        stop()
        transform = .identity
        lastPublishedSecond = -1
        let asset = AVURLAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let t = try? await track.load(.preferredTransform) {
            transform = t
        }
        guard generation == loadGeneration else { return }
        let item = AVPlayerItem(asset: asset)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        item.add(out)
        output = out
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .pause
        player = p
        frame = nil
        currentTime = 0
        startDisplayLink()
        // إظهار أول إطار دون تشغيل.
        p.seek(to: CMTime(seconds: 0.05, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
    }

    func playPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            // إن كان عند النهاية، أعد من البداية بدل البقاء عالقًا.
            if let item = player.currentItem {
                let end = CMTimeGetSeconds(item.duration)
                let now = CMTimeGetSeconds(player.currentTime())
                if end.isFinite, now.isFinite, end > 0, now >= end - 0.05 {
                    player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
                }
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        player?.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
        currentTime = target
        lastPublishedSecond = target
    }

    func refreshFrame() {
        renderCurrentFrame(force: true)
    }

    private func startDisplayLink() {
        displayLink?.invalidate()
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        guard let player else { return }
        // currentTime قد يكون indefinite (NaN) قبل الجاهزية؛ نشر NaN إلى
        // Slider في SwiftUI سبب معروف للانهيار، لذا نتحقق ونخفف النشر.
        let seconds = CMTimeGetSeconds(player.currentTime())
        if seconds.isFinite, abs(seconds - lastPublishedSecond) > 0.05 {
            lastPublishedSecond = seconds
            currentTime = max(0, seconds)
        }
        if player.timeControlStatus == .paused, isPlaying {
            isPlaying = false
        }
        renderCurrentFrame(force: false)
    }

    private func renderCurrentFrame(force: Bool) {
        guard let player, let output, let item = player.currentItem else { return }
        let time = item.currentTime()
        guard force || output.hasNewPixelBuffer(forItemTime: time) else { return }
        guard let buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return }
        var image = CIImage(cvPixelBuffer: buffer)
        guard image.extent.width.isFinite, image.extent.height.isFinite,
              image.extent.width > 0, image.extent.height > 0 else { return }
        if transform != .identity {
            image = image.transformed(by: transform)
        }
        if image.extent.origin != .zero {
            image = image.transformed(by: CGAffineTransform(
                translationX: -image.extent.origin.x, y: -image.extent.origin.y))
        }
        // تصغير للمعاينة السريعة.
        let maxWidth: CGFloat = 960
        if image.extent.width > maxWidth {
            let s = maxWidth / image.extent.width
            image = image.transformed(by: CGAffineTransform(scaleX: s, y: s))
        }
        image = VideoProcessor.filtered(image, preset: preset, adj: adjustments,
                                        smartDolby: smartDolby,
                                        dolbyIntensity: dolbyIntensity)
        guard image.extent.width.isFinite, image.extent.height.isFinite,
              image.extent.width > 0, image.extent.height > 0 else { return }
        if let cg = VideoProcessor.ciContext.createCGImage(image, from: image.extent) {
            frame = UIImage(cgImage: cg)
        }
    }

    func stop() {
        player?.pause()
        displayLink?.invalidate()
        displayLink = nil
        player = nil
        output = nil
        isPlaying = false
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var sourceInfo = SourceInfo()
    @Published var preset: ColorPreset = ColorPreset.all[0] {
        didSet { syncPreview() }
    }
    @Published var adjustments = Adjustments() {
        didSet { syncPreview() }
    }
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0
    @Published var speed: Double = 1.0
    @Published var aspect: AspectChoice = .original
    @Published var title: String = ""
    @Published var audioURL: URL?
    @Published var audioName: String = ""
    @Published var audioVolume: Double = 0.8
    @Published var muteOriginal = false
    @Published var fps: Int = 60
    @Published var preserveOriginal = false {
        didSet { if preserveOriginal { smartDolby = false } }
    }
    /// معالجة ذكية بأسلوب Dolby Vision + تصدير HDR10/PQ (ليست بيانات DV أصلية).
    @Published var smartDolby = false {
        didSet {
            if smartDolby { preserveOriginal = false }
            syncPreview()
        }
    }
    @Published var dolbyIntensity: Double = 0.7 {
        didSet { syncPreview() }
    }
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var exportedURL: URL?
    @Published var statusMessage: String = "اختر فيديو من الصور أو الملفات للبدء."
    @Published var showShare = false

    let preview = PreviewController()
    private var cancellables = Set<AnyCancellable>()
    private var loadGeneration = 0

    init() {
        // تمرير تغييرات المعاينة إلى الواجهة حتى تتحدث الإطارات أثناء التشغيل.
        preview.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    private func syncPreview() {
        preview.preset = preset
        preview.adjustments = adjustments
        preview.smartDolby = smartDolby
        preview.dolbyIntensity = dolbyIntensity
        preview.refreshFrame()
    }

    func loadVideo(url: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        sourceURL = url
        exportedURL = nil
        statusMessage = "جارٍ فحص الفيديو…"
        Task {
            let info = await Exporter.inspect(url: url)
            // تجاهل نتيجة تحميل سابق إن اختار المستخدم فيديو آخر أثناء الفحص.
            guard generation == loadGeneration else { return }
            guard info.width > 0, info.height > 0, info.duration.isFinite, info.duration > 0 else {
                sourceURL = nil
                statusMessage = "تعذّر قراءة هذا الفيديو أو أنه بلا مسار صورة صالح."
                return
            }
            sourceInfo = info
            trimStart = 0
            trimEnd = max(0.1, info.duration)
            await preview.load(url: url)
            guard generation == loadGeneration else { return }
            syncPreview()
            statusMessage = "تم تحميل الفيديو. عدّل ثم صدّر."
        }
    }

    func loadAudio(url: URL) {
        audioURL = url
        audioName = url.lastPathComponent
        statusMessage = "تم استيراد الصوت: \(audioName)"
    }

    func applyTemplate(_ template: Template) {
        if let found = ColorPreset.all.first(where: { $0.id == template.presetID }) {
            preset = found
        }
        aspect = template.aspect
        title = template.suggestedTitle
        statusMessage = "طُبّق قالب «\(template.name)»."
    }

    func export() {
        guard let sourceURL, !isExporting else { return }
        if trimEnd - trimStart < 0.2 {
            statusMessage = "مدة القص قصيرة جدًا."
            return
        }
        isExporting = true
        exportProgress = 0
        exportedURL = nil
        preview.stop()
        let settings = ExportSettings(
            sourceURL: sourceURL,
            preset: preset,
            adjustments: adjustments,
            trimStart: trimStart,
            trimEnd: trimEnd,
            speed: speed,
            aspect: aspect,
            title: title,
            audioURL: audioURL,
            audioVolume: audioVolume,
            muteOriginal: muteOriginal,
            fps: fps,
            preserveOriginal: preserveOriginal,
            smartDolby: smartDolby,
            dolbyIntensity: dolbyIntensity,
            sourceInfo: sourceInfo
        )
        statusMessage = preserveOriginal
            ? "جارٍ التصدير دون معالجة للحفاظ على Dolby Vision الأصلي…"
            : (smartDolby
               ? "جارٍ التصدير بمعالجة Dolby Vision الذكية (HDR10/PQ)… ابقَ داخل التطبيق."
               : "جارٍ التصدير… ابقَ داخل التطبيق حتى ينتهي.")
        Task {
            do {
                let url = try await Exporter.export(settings: settings) { [weak self] value in
                    Task { @MainActor in self?.exportProgress = value.isFinite ? min(max(value, 0), 1) : 0 }
                }
                exportedURL = url
                let sizeMB = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                statusMessage = String(format: "اكتمل التصدير (%.1f MB). احفظه في الصور أو شاركه.",
                                       Double(sizeMB) / 1_048_576.0)
            } catch {
                statusMessage = "فشل التصدير: \(error.localizedDescription)"
            }
            isExporting = false
            // أعد تشغيل المعاينة التي أُوقفت قبل التصدير.
            if let sourceURL {
                await preview.load(url: sourceURL)
                syncPreview()
            }
        }
    }

    func saveToPhotos() {
        guard let exportedURL else { return }
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                statusMessage = "لا توجد صلاحية للوصول إلى الصور."
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: exportedURL)
                }
                statusMessage = "حُفظ الفيديو في مكتبة الصور."
            } catch {
                statusMessage = "تعذّر الحفظ في الصور: \(error.localizedDescription)"
            }
        }
    }
}
