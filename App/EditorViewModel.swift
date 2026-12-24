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

    func load(url: URL) async {
        stop()
        let asset = AVURLAsset(url: url)
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let t = try? await track.load(.preferredTransform) {
            transform = t
        }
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
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = seconds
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
        currentTime = CMTimeGetSeconds(player.currentTime())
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
        image = VideoProcessor.filtered(image, preset: preset, adj: adjustments)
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
    @Published var preserveOriginal = false
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var exportedURL: URL?
    @Published var statusMessage: String = "اختر فيديو من الصور أو الملفات للبدء."
    @Published var showShare = false

    let preview = PreviewController()
    private var cancellables = Set<AnyCancellable>()

    init() {
        // تمرير تغييرات المعاينة إلى الواجهة حتى تتحدث الإطارات أثناء التشغيل.
        preview.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    private func syncPreview() {
        preview.preset = preset
        preview.adjustments = adjustments
        preview.refreshFrame()
    }

    func loadVideo(url: URL) {
        sourceURL = url
        exportedURL = nil
        statusMessage = "جارٍ فحص الفيديو…"
        Task {
            let info = await Exporter.inspect(url: url)
            sourceInfo = info
            trimStart = 0
            trimEnd = max(0.1, info.duration)
            await preview.load(url: url)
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
            sourceInfo: sourceInfo
        )
        statusMessage = preserveOriginal
            ? "جارٍ التصدير دون معالجة للحفاظ على Dolby Vision…"
            : "جارٍ التصدير… ابقَ داخل التطبيق حتى ينتهي."
        Task {
            do {
                let url = try await Exporter.export(settings: settings) { [weak self] value in
                    Task { @MainActor in self?.exportProgress = value }
                }
                exportedURL = url
                let sizeMB = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                statusMessage = String(format: "اكتمل التصدير (%.1f MB). احفظه في الصور أو شاركه.",
                                       Double(sizeMB) / 1_048_576.0)
            } catch {
                statusMessage = "فشل التصدير: \(error.localizedDescription)"
            }
            isExporting = false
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
