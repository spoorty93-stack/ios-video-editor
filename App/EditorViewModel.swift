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

/// معاينة حية موثوقة:
/// - الأساس AVPlayerLayer في الواجهة يعرض الفيديو دائمًا (صورة وصوت واتجاه صحيح)،
///   فلا تظهر شاشة فارغة حتى لو فشل استخراج إطار مفلتر.
/// - فوقه طبقة إطار مفلتر بـ Core Image تُسحب من AVPlayerItemVideoOutput
///   وتُعرض فقط عندما تكون حديثة زمنيًا.
@MainActor
final class PreviewController: ObservableObject {
    @Published private(set) var player: AVPlayer?
    @Published var frame: UIImage?
    /// زمن الإطار المفلتر الحالي داخل الفيديو؛ -1 يعني لا إطار صالح.
    @Published var frameTime: Double = -1
    @Published var isPlaying = false
    @Published var currentTime: Double = 0

    private var output: AVPlayerItemVideoOutput?
    private var displayLink: CADisplayLink?
    private var transform: CGAffineTransform = .identity
    private var transformLoaded = false
    var preset: ColorPreset = ColorPreset.all[0]
    var presetIntensity: Double = 1.0
    var adjustments = Adjustments()
    var smartDolby = false
    var dolbyIntensity: Double = 0.7
    /// تحليل مشاهد تكيفي بأسلوب Dolby Vision (زر مستقل).
    var sceneDolby = false
    var sceneIntensity: Double = 0.8
    /// نسخة تيك توك وكاب كت SDR: المعاينة تعرض نفس تضمين الإضاءة
    /// الذي سيُصدَّر، وبفضاء ألوان 709، حتى يرى المستخدم النتيجة.
    var socialSDRExport = false
    var sourceIsHDR = false
    private let sceneAnalyzer = SceneDolbyAnalyzer()
    /// المعاينة تعرض الفيديو الأصلي كما هو عبر AVPlayerLayer؛ الإطار
    /// المفلتر لا يُصيَّر ولا يغطيها إلا عند اختيار المستخدم فلترًا أو
    /// تعديلًا فعليًا، ودون أي حدة/تحسين إضافي من عندنا.
    var showFiltered = false
    private var lastPublishedSecond: Double = -1
    private var lastRenderHostTime: Double = 0
    private var needsFrameUntil: Double = 0
    private var loadGeneration = 0

    func load(url: URL) async {
        loadGeneration += 1
        let generation = loadGeneration
        stop(clearFrame: true)
        sceneAnalyzer.reset()
        transform = .identity
        transformLoaded = false
        lastPublishedSecond = -1
        lastRenderHostTime = 0
        // إنشاء المشغّل فورًا حتى يعرض AVPlayerLayer الصورة دون انتظار فحص الاتجاه.
        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ])
        item.add(out)
        output = out
        let p = AVPlayer(playerItem: item)
        p.actionAtItemEnd = .pause
        p.automaticallyWaitsToMinimizeStalling = true
        player = p
        currentTime = 0
        needsFrameUntil = CACurrentMediaTime() + 2.0
        startDisplayLink()
        // إظهار أول إطار دون تشغيل؛ تسامح واسع حتى لا يفشل seek قبل الجاهزية،
        // وعند اكتماله نطلب إطارًا مفلترًا قسريًا.
        p.seek(to: CMTime(seconds: 0.1, preferredTimescale: 600),
               toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
               toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                self?.needsFrameUntil = CACurrentMediaTime() + 1.5
                self?.renderCurrentFrame(force: true)
            }
        }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let t = try? await track.load(.preferredTransform) {
            guard generation == loadGeneration else { return }
            transform = t
        }
        guard generation == loadGeneration else { return }
        transformLoaded = true
        needsFrameUntil = CACurrentMediaTime() + 1.5
        renderCurrentFrame(force: true)
    }

    func playPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
            renderCurrentFrame(force: true)
        } else {
            if let item = player.currentItem {
                let end = CMTimeGetSeconds(item.duration)
                let now = CMTimeGetSeconds(player.currentTime())
                if end.isFinite, now.isFinite, end > 0, now >= end - 0.05 {
                    player.seek(to: .zero,
                                toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                                toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { _ in }
                }
            }
            startDisplayLink()
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, let player else { return }
        let target = max(0, seconds)
        // إبطال الإطار المفلتر القديم فورًا؛ طبقة المشغّل تعرض الموضع الصحيح
        // حتى يصل إطار مفلتر جديد، فلا يغطي إطار قديم الصورة الحالية.
        frame = nil
        frameTime = -1
        sceneAnalyzer.reset()
        currentTime = target
        lastPublishedSecond = target
        needsFrameUntil = CACurrentMediaTime() + 2.0
        startDisplayLink()
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                    toleranceBefore: CMTime(seconds: 0.25, preferredTimescale: 600),
                    toleranceAfter: CMTime(seconds: 0.25, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                self?.needsFrameUntil = CACurrentMediaTime() + 1.5
                self?.renderCurrentFrame(force: true)
            }
        }
    }

    func refreshFrame() {
        needsFrameUntil = CACurrentMediaTime() + 1.0
        renderCurrentFrame(force: true)
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFramesPerSecond = 30
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func tick() {
        guard let player else { return }
        let seconds = CMTimeGetSeconds(player.currentTime())
        if seconds.isFinite, abs(seconds - lastPublishedSecond) > 0.05 {
            lastPublishedSecond = seconds
            currentTime = max(0, seconds)
        }
        if player.timeControlStatus == .paused, isPlaying {
            isPlaying = false
        }
        let now = CACurrentMediaTime()
        let wantsFrame = showFiltered && (isPlaying || frame == nil || now < needsFrameUntil)
        // حدّ تصيير الفلاتر إلى ~30 إطارًا/ثانية؛ العتبة بهامش صغير
        // وختم البداية حتى لا ينخفض المعدل فعليًا إلى ~15.
        if wantsFrame, now - lastRenderHostTime >= 1.0 / 30.0 - 0.005 {
            lastRenderHostTime = now
            renderCurrentFrame(force: frame == nil || now < needsFrameUntil)
        }
    }

    private func renderCurrentFrame(force: Bool) {
        guard showFiltered else {
            if frame != nil { frame = nil; frameTime = -1 }
            return
        }
        guard transformLoaded, let player, let output,
              let item = player.currentItem else { return }
        // الزمن الصحيح للإخراج هو زمن العنصر المقابل لزمن المضيف الحالي،
        // لا item.currentTime() وحده (قد يتأخر عن الإطار المعروض فعليًا).
        var itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        if !itemTime.isValid || itemTime.isIndefinite {
            itemTime = item.currentTime()
        }
        guard itemTime.isValid, !itemTime.isIndefinite else { return }
        if !force, !output.hasNewPixelBuffer(forItemTime: itemTime) { return }
        autoreleasepool {
            var displayTime = CMTime.invalid
            guard let buffer = output.copyPixelBuffer(forItemTime: itemTime,
                                                      itemTimeForDisplay: &displayTime) else { return }
            var image = CIImage(cvPixelBuffer: buffer)
            guard image.extent.width.isFinite, image.extent.height.isFinite,
                  image.extent.width > 0, image.extent.height > 0 else { return }
            // اتجاه صحيح: preferredTransform بإحداثيات Y لأسفل وCIImage
            // بـ Y لأعلى؛ التطبيق المباشر كان يقلب الفيديو رأسًا على عقب.
            image = VideoProcessor.oriented(image, preferredTransform: transform)
            // إطار الفلتر حتى 1440 للضلع الطويل (فوق بكسلات الشاشة
            // الفعلية ~1248) حتى لا يُكبَّر عند العرض فيبدو مغوّشًا.
            image = VideoProcessor.downscaled(image, maxSide: 1440)
            // تحليل المشهد من الإطار الأصلي (قبل الفلاتر حتى لا
            // تتغذى المعالجة على ناتجها)، على نسخة صغيرة وبمعدل
            // مخفّض داخل المحلّل، مع تنعيم زمني ضد الوميض.
            let sceneParams = sceneDolby
                ? sceneAnalyzer.params(for: image,
                                       at: CMTimeGetSeconds(itemTime),
                                       context: VideoProcessor.ciContext)
                : nil
            image = VideoProcessor.filtered(image, preset: preset, adj: adjustments,
                                            smartDolby: smartDolby,
                                            dolbyIntensity: dolbyIntensity,
                                            presetIntensity: presetIntensity,
                                            sceneParams: sceneParams,
                                            sceneIntensity: sceneIntensity)
            if socialSDRExport {
                let intensity = sceneDolby ? sceneIntensity
                    : (smartDolby ? dolbyIntensity : 0.65)
                image = VideoProcessor.bakedSocialSDR(
                    image, intensity: intensity, sourceIsHDR: sourceIsHDR)
            }
            guard image.extent.width.isFinite, image.extent.height.isFinite,
                  image.extent.width > 0, image.extent.height > 0 else { return }
            if let cg = VideoProcessor.ciContext.createCGImage(
                image, from: image.extent, format: .RGBA8,
                colorSpace: CGColorSpace(name: socialSDRExport
                    ? CGColorSpace.itur_709 : CGColorSpace.displayP3)
                    ?? CGColorSpaceCreateDeviceRGB()) {
                frame = UIImage(cgImage: cg)
                let shown = displayTime.isValid && !displayTime.isIndefinite
                    ? CMTimeGetSeconds(displayTime)
                    : CMTimeGetSeconds(itemTime)
                frameTime = shown.isFinite ? max(0, shown) : currentTime
                lastRenderHostTime = CACurrentMediaTime()
            }
        }
    }

    /// إيقاف كامل وتحرير المشغّل.
    func stop(clearFrame: Bool = true) {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        displayLink?.invalidate()
        displayLink = nil
        player = nil
        output = nil
        isPlaying = false
        if clearFrame {
            frame = nil
            frameTime = -1
        }
    }

    /// قبل التصدير: إيقاف المعاينة وتحرير فك الترميز والذاكرة، مع إبقاء
    /// آخر إطار صغير كملصق خلف مؤشر التقدم بدل شاشة سوداء.
    func stopForExport() {
        stop(clearFrame: false)
    }
}

@MainActor
final class EditorViewModel: ObservableObject {
    @Published var sourceURL: URL?
    @Published var sourceInfo = SourceInfo()
    @Published var preset: ColorPreset = ColorPreset.all[0] {
        didSet { syncPreview() }
    }
    @Published var presetIntensity: Double = 1.0 {
        didSet { syncPreview() }
    }
    @Published var adjustments = Adjustments() {
        didSet { syncPreview() }
    }
    @Published var trimStart: Double = 0
    @Published var trimEnd: Double = 0
    @Published var speed: Double = 1.0
    @Published var aspect: AspectChoice = .original {
        didSet { syncPreview() }
    }
    @Published var title: String = ""
    @Published var audioURL: URL?
    @Published var audioName: String = ""
    @Published var audioVolume: Double = 0.8
    @Published var muteOriginal = false
    /// الافتراضي لمسار المستخدم المعتاد: مصدر 4K يُصدَّر 1080p بمعدل
    /// 60 إطارًا ثابتًا. خيارات الأصلية/720p و30/120fps تبقى متاحة.
    @Published var fps: Int = 60
    @Published var exportQuality: ExportQuality = .fullHD
    @Published var preserveOriginal = false {
        didSet {
            if preserveOriginal {
                smartDolby = false
                sceneDolby = false
                socialSDRExport = false
                aiUpscale = false
                aiDeblur = false
            }
        }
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
    /// زر «Dolby Vision تحليل المشاهد»: تحليل إضاءة كل مشهد
    /// وتحسين تكيفي + تصدير HDR10/PQ. مستقل عن Dolby الذكي
    /// الثابت، وليس بيانات DV ديناميكية أصلية.
    @Published var sceneDolby = false {
        didSet {
            if sceneDolby { preserveOriginal = false }
            syncPreview()
        }
    }
    @Published var sceneIntensity: Double = 0.8 {
        didSet { syncPreview() }
    }
    /// نسخة تيك توك وكاب كت (إضاءة ثابتة): تصدير SDR Rec.709
    /// مضمّن الإضاءة بدل HDR10/PQ. تعمل مع Dolby الذكي/تحليل
    /// المشاهد والفلاتر وAI، وتتعارض فقط مع الحفاظ على الأصلي.
    @Published var socialSDRExport = false {
        didSet {
            if socialSDRExport { preserveOriginal = false }
            syncPreview()
        }
    }
    /// توضيح زوم طبيعي عند التصدير فقط (استرجاع لطيف بلا حدة زائدة، أبطأ وأثقل
    /// على البطارية/الحرارة). لا يؤثر في المعاينة.
    @Published var advancedZoomExport = false {
        didSet { if advancedZoomExport { aiUpscale = false } }
    }
    /// AI Upscale حقيقي بنموذج Real-ESRGAN عند التصدير فقط.
    /// النموذج مضمّن داخل التطبيق؛ تفعيله يجهّزه (والتنزيل fallback فقط).
    @Published var aiUpscale = false {
        didSet {
            if aiUpscale {
                preserveOriginal = false
                advancedZoomExport = false
                prepareAIModel()
            }
        }
    }
    /// مساعد AI إزالة الغواشة (DeblurPro/NAFNet) عند التصدير.
    /// النموذج مضمّن داخل التطبيق؛ تفعيله يجهّزه (والتنزيل fallback فقط).
    @Published var aiDeblur = false {
        didSet {
            if aiDeblur {
                preserveOriginal = false
                prepareDeblurModel()
            }
        }
    }
    @Published var aiDeblurStrength: Double = 0.8
    let aiModelManager = AIUpscaleModelManager()
    let deblurModelManager = AIDeblurModelManager()
    @Published var isExporting = false
    @Published var exportProgress: Double = 0
    @Published var exportedURL: URL?
    @Published var savedToPhotos = false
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
        aiModelManager.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        deblurModelManager.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    /// تنزيل/تجهيز نموذج AI Upscale عند التفعيل، مع رسائل حالة عربية.
    func prepareAIModel() {
        guard !aiModelManager.isReady else { return }
        statusMessage = aiModelManager.isBundledModel
            ? "جارٍ تجهيز نموذج AI Upscale المضمّن داخل التطبيق…"
            : "جارٍ تنزيل نموذج AI Upscale (حوالي 2.5MB) أول مرة…"
        Task {
            do {
                _ = try await aiModelManager.ensureModel()
                statusMessage = "نموذج AI Upscale جاهز. التصدير به أبطأ بكثير؛ المقاطع القصيرة أنسب."
            } catch {
                statusMessage = "تعذّر تنزيل نموذج AI Upscale: \(error.localizedDescription) تحقق من الاتصال وأعد المحاولة من لوحة التصدير."
            }
        }
    }

    /// تنزيل/تجهيز نموذج إزالة الغواشة عند التفعيل.
    func prepareDeblurModel() {
        guard !deblurModelManager.isReady else { return }
        statusMessage = deblurModelManager.isBundledModel
            ? "جارٍ تجهيز نموذج إزالة الغواشة المضمّن داخل التطبيق…"
            : "جارٍ تنزيل نموذج إزالة الغواشة (حوالي 32MB) أول مرة…"
        Task {
            do {
                _ = try await deblurModelManager.ensureModel()
                statusMessage = "نموذج إزالة الغواشة جاهز. جمعه مع AI Upscale أبطأ بكثير ويسخّن الجهاز."
            } catch {
                statusMessage = "تعذّر تنزيل نموذج إزالة الغواشة: \(error.localizedDescription) تحقق من الاتصال وأعد المحاولة من لوحة التصدير."
            }
        }
    }

    /// هل اختار المستخدم فلترًا/تعديلًا فعليًا؟ إن لا، المعاينة هي
    /// الفيديو الأصلي كما هو تمامًا دون أي طبقة مفلترة فوقه.
    var hasUserAdjustments: Bool {
        (preset.id != "none" && presetIntensity > 0.01)
            || adjustments != Adjustments()
            || smartDolby
            || sceneDolby
            || socialSDRExport
    }

    private func syncPreview() {
        preview.showFiltered = hasUserAdjustments
        preview.preset = preset
        preview.presetIntensity = presetIntensity
        preview.adjustments = adjustments
        preview.smartDolby = smartDolby
        preview.dolbyIntensity = dolbyIntensity
        preview.sceneDolby = sceneDolby
        preview.sceneIntensity = sceneIntensity
        preview.socialSDRExport = socialSDRExport
        preview.sourceIsHDR = sourceInfo.isHDR
        preview.refreshFrame()
    }

    /// وصف دقة الإخراج الفعلية (نفس حساب التصدير) لعرضه دائمًا.
    var exportResolutionText: String {
        guard sourceInfo.width > 0, sourceInfo.height > 0 else { return "" }
        if preserveOriginal {
            return "نسخ أصلي: \(sourceInfo.width)×\(sourceInfo.height)"
        }
        let size = Exporter.outputSize(source: sourceInfo, aspect: aspect,
                                       quality: exportQuality, fps: fps)
        return "الإخراج \(Int(size.width))×\(Int(size.height)) • \(aspect.rawValue) • \(fps) fps ثابت"
    }

    func loadVideo(url: URL) {
        loadGeneration += 1
        let generation = loadGeneration
        sourceURL = url
        // كل فيديو جديد يبدأ بنسبة أبعاده الأصلية دائمًا؛ لا تبقى نسبة
        // قالب/مربع سابق لاصقة فتُحفظ مربعة دون اختيار صريح.
        aspect = .original
        sourceInfo = SourceInfo()
        exportedURL = nil
        savedToPhotos = false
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
        guard let sourceURL, !isExporting,
              sourceInfo.width > 0, sourceInfo.height > 0 else { return }
        if trimEnd - trimStart < 0.2 {
            statusMessage = "مدة القص قصيرة جدًا."
            return
        }
        isExporting = true
        ExportBackgroundManager.shared.beginExport()
        exportProgress = 0
        exportedURL = nil
        savedToPhotos = false
        preview.stopForExport()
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
            exportQuality: exportQuality,
            preserveOriginal: preserveOriginal,
            presetIntensity: presetIntensity,
            smartDolby: smartDolby,
            dolbyIntensity: dolbyIntensity,
            sceneDolby: sceneDolby,
            sceneIntensity: sceneIntensity,
            socialSDRExport: socialSDRExport,
            advancedZoomExport: advancedZoomExport,
            aiUpscale: aiUpscale,
            aiDeblur: aiDeblur,
            aiDeblurStrength: aiDeblurStrength,
            sourceInfo: sourceInfo
        )
        statusMessage = preserveOriginal
            ? "جارٍ التصدير دون معالجة للحفاظ على Dolby Vision الأصلي…"
            : (socialSDRExport
               ? "جارٍ تصدير نسخة تيك توك وكاب كت (SDR بإضاءة ثابتة)… يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
               : (aiUpscale && aiDeblur
               ? "جارٍ التصدير بنموذجي AI (إزالة غواشة + Upscale)… بطيء جدًا ويسخّن الجهاز، يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
               : (aiUpscale
               ? "جارٍ التصدير بـ AI Upscale (Real-ESRGAN)… بطيء ويسخّن الجهاز، يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
               : (aiDeblur
               ? "جارٍ التصدير بمساعد AI إزالة الغواشة… بطيء ويسخّن الجهاز، يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
               : (advancedZoomExport
               ? "جارٍ التصدير بتوضيح الزوم الطبيعي (بدون حدة زائدة)… أبطأ من المعتاد، يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
               : (sceneDolby
                  ? "جارٍ التصدير بتحليل المشاهد التكيفي (HDR10/PQ)… يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
                  : (smartDolby
                  ? "جارٍ التصدير بمعالجة Dolby Vision الذكية (HDR10/PQ)… يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك."
                  : "جارٍ التصدير… يمكنك الخروج من التطبيق وسيحاول إكمال التصدير بالخلفية وإشعارك حتى ينتهي.")))))))
        Task {
            do {
                let url = try await Exporter.export(settings: settings,
                                                    aiModelManager: aiModelManager,
                                                    deblurModelManager: deblurModelManager) { [weak self] value in
                    Task { @MainActor in self?.exportProgress = value.isFinite ? min(max(value, 0), 1) : 0 }
                }
                exportedURL = url
                let sizeMB = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                // حفظ تلقائي مباشر في الاستديو دون زر إضافي.
                statusMessage = String(format: "اكتمل التصدير (%.1f MB). جارٍ الحفظ في الاستديو…",
                                       Double(sizeMB) / 1_048_576.0)
                await saveExportedToPhotos(url: url, sizeMB: sizeMB)
            } catch {
                statusMessage = "فشل التصدير: \(error.localizedDescription)"
                ExportBackgroundManager.shared.finishExport(
                    success: false, message: statusMessage)
            }
            isExporting = false
            // أعد تشغيل المعاينة التي أُوقفت قبل التصدير.
            await preview.load(url: sourceURL)
            syncPreview()
        }
    }

    /// حفظ تلقائي بعد التصدير. عند رفض الإذن تبقى المشاركة متاحة
    /// ويظهر زر إعادة محاولة الحفظ في الواجهة.
    private func saveExportedToPhotos(url: URL, sizeMB: Int) async {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            savedToPhotos = false
            statusMessage = String(format: "اكتمل التصدير (%.1f MB) لكن لا توجد صلاحية حفظ في الاستديو. شاركه أو فعّل الصلاحية ثم أعد الحفظ.",
                                   Double(sizeMB) / 1_048_576.0)
            ExportBackgroundManager.shared.finishExport(
                success: true, message: statusMessage)
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            }
            savedToPhotos = true
            statusMessage = String(format: "اكتمل التصدير وحُفظ في الاستديو مباشرة (%.1f MB) ✅",
                                   Double(sizeMB) / 1_048_576.0)
            ExportBackgroundManager.shared.finishExport(
                success: true, message: statusMessage)
        } catch {
            savedToPhotos = false
            statusMessage = "اكتمل التصدير لكن تعذّر الحفظ في الاستديو: \(error.localizedDescription)"
            ExportBackgroundManager.shared.finishExport(
                success: true, message: statusMessage)
        }
    }

    func saveToPhotos() {
        guard let exportedURL else { return }
        let sizeMB = (try? FileManager.default.attributesOfItem(atPath: exportedURL.path)[.size] as? Int) ?? 0
        Task { await saveExportedToPhotos(url: exportedURL, sizeMB: sizeMB) }
    }
}
