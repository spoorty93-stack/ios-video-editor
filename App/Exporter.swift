import Foundation
import AVFoundation
import CoreImage
import CoreMedia
import UIKit
import VideoToolbox

struct ExportSettings {
    var sourceURL: URL
    var preset: ColorPreset
    var adjustments: Adjustments
    var trimStart: Double
    var trimEnd: Double
    var speed: Double
    var aspect: AspectChoice
    var title: String
    var audioURL: URL?
    var audioVolume: Double
    var muteOriginal: Bool
    var fps: Int = 60
    var exportQuality: ExportQuality = .fullHD
    var preserveOriginal: Bool
    var presetIntensity: Double = 1.0
    /// معالجة ذكية بأسلوب Dolby Vision وتصدير HDR10/PQ. لا تولّد بيانات
    /// Dolby Vision ديناميكية حقيقية (غير متاحة عبر AVFoundation).
    var smartDolby: Bool = false
    var dolbyIntensity: Double = 0.7
    var sourceInfo: SourceInfo
}

enum ExportError: LocalizedError {
    case noVideoTrack
    case readerFailed(String)
    case writerFailed(String)
    case passthroughFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .noVideoTrack: return "لا يوجد مسار فيديو في الملف المختار."
        case .readerFailed(let m): return "فشلت قراءة الفيديو: \(m)"
        case .writerFailed(let m): return "فشلت كتابة الفيديو: \(m)"
        case .passthroughFailed(let m): return "فشل التصدير بدون معالجة: \(m)"
        case .cancelled: return "أُلغي التصدير."
        }
    }
}

enum Exporter {

    // MARK: - فحص المصدر

    static func inspect(url: URL) async -> SourceInfo {
        let asset = AVURLAsset(url: url)
        var info = SourceInfo()
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            info.duration = seconds.isFinite ? max(0, seconds) : 0
        }
        guard let tracks = try? await asset.loadTracks(withMediaType: .video),
              let track = tracks.first else { return info }
        if let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let oriented = size.applying(transform)
            info.width = Int(abs(oriented.width).rounded())
            info.height = Int(abs(oriented.height).rounded())
        }
        if let rate = try? await track.load(.nominalFrameRate), rate.isFinite {
            info.fps = Double(rate)
        }
        if let descriptions = try? await track.load(.formatDescriptions),
           let desc = descriptions.first {
            let subtype = CMFormatDescriptionGetMediaSubType(desc)
            info.codec = fourCCString(subtype)
            // Dolby Vision يظهر عادة بترميز dvh1 / dvhe داخل حاوية MP4/MOV.
            if info.codec == "dvh1" || info.codec == "dvhe" || info.codec == "dvav" {
                info.isDolbyVision = true
                info.isHDR = true
            }
            if let ext = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                let transfer = (ext[kCMFormatDescriptionExtension_TransferFunction as String] as? String) ?? ""
                let primaries = (ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String) ?? ""
                if transfer.contains("2084") || transfer.localizedCaseInsensitiveContains("PQ") {
                    info.isHDR = true
                    info.transferFunction = "PQ"
                } else if transfer.localizedCaseInsensitiveContains("HLG") || transfer.contains("2100") {
                    info.isHDR = true
                    info.transferFunction = "HLG"
                }
                if primaries.contains("2020") && info.isHDR {
                    // تأكيد إضافي على HDR واسع النطاق.
                    info.isHDR = true
                }
            }
        }
        return info
    }

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff),
            UInt8((code >> 8) & 0xff), UInt8(code & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "—"
    }

    // MARK: - نقطة الدخول

    static func export(settings: ExportSettings,
                       progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        if settings.preserveOriginal {
            return try await passthroughExport(settings: settings, progress: progress)
        }
        return try await Task.detached(priority: .userInitiated) {
            try filteredExport(settings: settings, progress: progress)
        }.value
    }

    // MARK: - وضع الحفاظ على الأصلي (Passthrough)
    // ينسخ المسارات كما هي دون إعادة ترميز، فيحافظ على بيانات Dolby Vision
    // الديناميكية. في هذا الوضع تُتجاهل الفلاتر والنص والصوت الخارجي والسرعة،
    // ويُطبَّق القص فقط.

    private static func passthroughExport(settings: ExportSettings,
                                          progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: settings.sourceURL)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough) else {
            throw ExportError.passthroughFailed("تعذّر إنشاء جلسة التصدير.")
        }
        let outURL = outputURL(extension: "mov")
        session.outputURL = outURL
        session.outputFileType = .mov
        let safeStart = settings.trimStart.isFinite ? max(0, settings.trimStart) : 0
        let safeEnd = settings.trimEnd.isFinite ? max(safeStart + 0.1, settings.trimEnd) : safeStart + 0.1
        let start = CMTime(seconds: safeStart, preferredTimescale: 600)
        let end = CMTime(seconds: safeEnd, preferredTimescale: 600)
        session.timeRange = CMTimeRange(start: start, end: end)
        session.shouldOptimizeForNetworkUse = false

        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            progress(Double(session.progress))
        }
        defer { timer.invalidate() }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously { continuation.resume() }
        }
        progress(1)
        switch session.status {
        case .completed:
            return outURL
        case .cancelled:
            throw ExportError.cancelled
        default:
            throw ExportError.passthroughFailed(session.error?.localizedDescription ?? "خطأ غير معروف")
        }
    }

    // MARK: - التصدير مع الفلاتر (Reader/Writer)

    private static func outputURL(extension ext: String) -> URL {
        let name = "video-edited-\(Int(Date().timeIntervalSince1970)).\(ext)"
        return FileManager.default.temporaryDirectory.appendingPathComponent(name)
    }

    /// حجم الإخراج بحد أقصى للضلع الطويل حسب الدقة المختارة،
    /// ويقصّ من المنتصف لنسب الأبعاد المطلوبة. الأبعاد زوجية دائمًا لمتطلبات HEVC.
    private static func renderSize(source: SourceInfo, aspect: AspectChoice, maxSide: CGFloat = 1920) -> CGSize {
        var w = CGFloat(max(2, source.width))
        var h = CGFloat(max(2, source.height))
        let scale = min(1, maxSide / max(w, h))
        w *= scale; h *= scale
        if let ratio = aspect.ratio {
            let current = w / h
            if current > ratio {
                w = h * ratio
            } else {
                h = w / ratio
            }
        }
        func even(_ v: CGFloat) -> CGFloat { max(2, (v / 2).rounded() * 2) }
        return CGSize(width: even(w), height: even(h))
    }

    private static func filteredExport(settings: ExportSettings,
                                       progress: @escaping @Sendable (Double) -> Void) throws -> URL {
        // بناء Composition: فيديو + صوت أصلي (مقصوص ومسرّع) + صوت خارجي.
        let source = AVURLAsset(url: settings.sourceURL)
        let semaphore = DispatchSemaphore(value: 0)
        var compositionBox: AVMutableComposition?
        var audioMixBox: AVMutableAudioMix?
        var transformBox: CGAffineTransform = .identity
        var buildError: Error?
        Task {
            do {
                let built = try await buildComposition(settings: settings, source: source)
                compositionBox = built.0
                audioMixBox = built.1
                transformBox = built.2
            } catch {
                buildError = error
            }
            semaphore.signal()
        }
        semaphore.wait()
        if let buildError { throw buildError }
        guard let composition = compositionBox else { throw ExportError.noVideoTrack }

        let safeSpeed = settings.speed.isFinite ? min(max(settings.speed, 0.1), 4) : 1
        let outputDuration = max(0.1, (settings.trimEnd - settings.trimStart) / safeSpeed)
        let fps = min(max(1, settings.fps), 120)
        // الافتراضي 1080p60 لمصدر 4K؛ «الأصلية» خيار متاح حتى 4K
        // عند 30/60fps. الحد الوحيد عند 120fps (2560) لحماية ذاكرة
        // أجهزة مثل iPhone 11 Pro Max من قتل النظام للتطبيق.
        var maxSide = settings.exportQuality.maxSide
        if fps > 60 { maxSide = min(maxSide, 2560) }
        let size = renderSize(source: settings.sourceInfo, aspect: settings.aspect,
                              maxSide: maxSide)
        // الوضع الذكي يفرض إخراج HDR حتى لو كان المصدر SDR.
        let isHDR = settings.smartDolby || settings.sourceInfo.isHDR

        // القارئ
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = CMTimeRange(start: .zero,
                                       duration: CMTime(seconds: outputDuration, preferredTimescale: 600))
        guard let videoTrack = composition.tracks(withMediaType: .video).first else {
            throw ExportError.noVideoTrack
        }
        // قراءة BGRA دائمًا: طلب 64RGBAHalf من القارئ يفشل مع مصادر
        // Dolby Vision/HDR على بعض الأجهزة. التحويل إلى 10-bit يتم عند الكتابة.
        let readerPixelFormat: OSType = kCVPixelFormatType_32BGRA
        // 64RGBAHalf فقط لمسار HDR؛ مع autoreleasepool لكل إطار يبقى
        // استهلاك الذاكرة محدودًا حتى عند الدقة الأصلية.
        let writerPixelFormat: OSType = isHDR
            ? kCVPixelFormatType_64RGBAHalf
            : kCVPixelFormatType_32BGRA
        // جودة التصغير (المسار المعتاد: مصدر 4K ← إخراج 1080p60):
        // لا نطلب من القارئ التصغير مباشرة إلى حجم الإخراج، لأن مصغّر
        // فك الترميز أقل جودة من Lanczos. بدلًا من ذلك نقرأ بإفراط
        // عيّنة (supersampling): حتى 2560 للضلع الطويل، ثم يُصغَّر
        // الإطار إلى الإخراج بـ Lanczos في process(). هذا قريب جدًا من
        // جودة التصغير من الإطار 4K الكامل، لكن بذاكرة أقل بكثير
        // (إطار BGRA ‏2560×1440 ≈ 15MB مقابل 33MB لـ4K) فلا يعرّض
        // iPhone 11 Pro Max لقتل النظام، خاصة مع autoreleasepool لكل
        // إطار وإيقاف المعاينة أثناء التصدير.
        // الأبعاد هنا قبل تطبيق اتجاه المصدر، لذا تُبدَّل عند الدوران.
        let outputLongest = max(size.width, size.height)
        // إفراط عيّنة 4/3 حتى سقف 2560؛ وعند إخراج كبير أصلًا (الأصلية
        // 4K) نقرأ بالحجم الكامل دون أي تصغير عند فك الترميز.
        let readerMaxSide = outputLongest >= 2560
            ? outputLongest
            : min(2560, outputLongest * 4 / 3)
        let orientedReaderSize = renderSize(source: settings.sourceInfo,
                                            aspect: .original, maxSide: readerMaxSide)
        let rotated = abs(transformBox.b) > 0.5 || abs(transformBox.c) > 0.5
        let rawReaderWidth = Int(rotated ? orientedReaderSize.height : orientedReaderSize.width)
        let rawReaderHeight = Int(rotated ? orientedReaderSize.width : orientedReaderSize.height)
        // لا تصغير عند فك الترميز إلا إذا كانت دقة القراءة أصغر فعلًا من
        // المصدر؛ التصغير غير الضروري يفقد الوضوح.
        var readerSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: readerPixelFormat,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let sourceLongest = max(settings.sourceInfo.width, settings.sourceInfo.height)
        if max(orientedReaderSize.width, orientedReaderSize.height) < CGFloat(sourceLongest) - 1 {
            readerSettings[kCVPixelBufferWidthKey as String] = max(2, rawReaderWidth)
            readerSettings[kCVPixelBufferHeightKey as String] = max(2, rawReaderHeight)
        }
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack,
                                                   outputSettings: readerSettings)
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw ExportError.readerFailed("تعذّرت إضافة مخرج الفيديو.") }
        reader.add(videoOutput)

        var audioOutput: AVAssetReaderAudioMixOutput?
        let audioTracks = composition.tracks(withMediaType: .audio)
        if !audioTracks.isEmpty {
            let out = AVAssetReaderAudioMixOutput(audioTracks: audioTracks, audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ])
            out.audioMix = audioMixBox
            out.alwaysCopiesSampleData = false
            if reader.canAdd(out) {
                reader.add(out)
                audioOutput = out
            }
        }

        // الكاتب
        let outURL = outputURL(extension: "mp4")
        let writer = try AVAssetWriter(outputURL: outURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false

        // بتريت عالٍ قريب من الأصل: ~0.15 بت/بكسل/إطار HEVC
        // (1080p60 ≈ 18.7Mbps ضمن نطاق 16-20 المطلوب، ‏4K30 ≈ 37Mbps،
        // ‏4K60 ≈ 60Mbps كحد أقصى).
        let bitrate = Int(min(60_000_000, max(8_000_000,
            Double(size.width * size.height) * Double(fps) * 0.15)))
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoAllowFrameReorderingKey: true
        ]
        compression[AVVideoProfileLevelKey] = isHDR
            ? kVTProfileLevel_HEVC_Main10_AutoLevel as String
            : kVTProfileLevel_HEVC_Main_AutoLevel as String

        var videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
            AVVideoCompressionPropertiesKey: compression
        ]
        if isHDR {
            let transfer = (!settings.smartDolby && settings.sourceInfo.transferFunction == "HLG")
                ? AVVideoTransferFunction_ITU_R_2100_HLG
                : AVVideoTransferFunction_SMPTE_ST_2084_PQ
            videoSettings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_2020,
                AVVideoTransferFunctionKey: transfer,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
            ]
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        // مدة إطار ثابتة = معدل إطارات ثابت CFR.
        videoInput.mediaTimeScale = CMTimeScale(fps)
        guard writer.canAdd(videoInput) else { throw ExportError.writerFailed("تعذّرت إضافة مدخل الفيديو.") }
        writer.add(videoInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: writerPixelFormat,
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
            ])

        var audioInput: AVAssetWriterInput?
        if audioOutput != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ])
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard reader.startReading() else {
            throw ExportError.readerFailed(reader.error?.localizedDescription ?? "خطأ غير معروف")
        }
        guard writer.startWriting() else {
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "خطأ غير معروف")
        }
        writer.startSession(atSourceTime: .zero)

        // الصوت على خيط مستقل.
        let group = DispatchGroup()
        if let audioOutput, let audioInput {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                var keepGoing = true
                while keepGoing {
                    autoreleasepool {
                        guard let sample = audioOutput.copyNextSampleBuffer() else {
                            keepGoing = false
                            return
                        }
                        var waited = 0.0
                        while !audioInput.isReadyForMoreMediaData {
                            if writer.status == .failed || writer.status == .cancelled
                                || waited > 10 {
                                keepGoing = false
                                return
                            }
                            Thread.sleep(forTimeInterval: 0.005)
                            waited += 0.005
                        }
                        if !audioInput.append(sample) { keepGoing = false }
                    }
                }
                audioInput.markAsFinished()
                group.leave()
            }
        }

        // الفيديو: إعادة أخذ عينات زمنية لإنتاج CFR ثابت (تكرار/حذف عند الحاجة).
        let title = VideoProcessor.titleImage(text: settings.title, size: size)
        let renderRect = CGRect(origin: .zero, size: size)
        let colorSpace: CGColorSpace = isHDR
            ? (CGColorSpace(name: CGColorSpace.itur_2100_PQ) ?? CGColorSpaceCreateDeviceRGB())
            : CGColorSpaceCreateDeviceRGB()
        let maxFrames = Int64(outputDuration * Double(fps)) + Int64(fps)
        let frameStep = 1.0 / Double(fps)
        var nextOutTime = 0.0
        var lastImage: CIImage?
        var lastProgress = -1.0
        var frameIndex: Int64 = 0

        func appendFrame(_ image: CIImage, at seconds: Double) throws {
            guard frameIndex < maxFrames else { return }
            if writer.status == .failed {
                throw ExportError.writerFailed(writer.error?.localizedDescription ?? "خطأ غير معروف")
            }
            var buffer: CVPixelBuffer?
            if let pool = adaptor.pixelBufferPool {
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            }
            if buffer == nil {
                // الـ pool قد يكون nil في البداية؛ أنشئ بفرًا مباشرة بدل إسقاط الإطار.
                let attrs: [String: Any] = [
                    kCVPixelBufferPixelFormatTypeKey as String: writerPixelFormat,
                    kCVPixelBufferWidthKey as String: Int(size.width),
                    kCVPixelBufferHeightKey as String: Int(size.height),
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
                ]
                CVPixelBufferCreate(nil, Int(size.width), Int(size.height),
                                    writerPixelFormat, attrs as CFDictionary, &buffer)
            }
            guard let pixelBuffer = buffer else {
                throw ExportError.writerFailed("تعذّر تخصيص إطار للإخراج (ذاكرة غير كافية؟ جرّب دقة 1080p).")
            }
            VideoProcessor.exportContext.render(image, to: pixelBuffer,
                                                bounds: renderRect, colorSpace: colorSpace)
            var waited = 0.0
            while !videoInput.isReadyForMoreMediaData {
                if writer.status == .failed || writer.status == .cancelled {
                    throw ExportError.writerFailed(writer.error?.localizedDescription ?? "خطأ غير معروف")
                }
                if waited > 15 {
                    throw ExportError.writerFailed("توقف المرمّز عن الاستجابة. جرّب دقة أقل أو معدل إطارات أقل.")
                }
                Thread.sleep(forTimeInterval: 0.005)
                waited += 0.005
            }
            // زمن عرض عقلاني دقيق: إطار رقم n عند n/fps تمامًا (CFR حقيقي).
            let time = CMTime(value: frameIndex, timescale: CMTimeScale(fps))
            frameIndex += 1
            guard adaptor.append(pixelBuffer, withPresentationTime: time) else {
                throw ExportError.writerFailed(writer.error?.localizedDescription
                    ?? "رفض الكاتب إطارًا. جرّب دقة 1080p.")
            }
            let p = min(1, seconds / outputDuration)
            if p - lastProgress > 0.02 {
                lastProgress = p
                progress(p)
            }
        }

        func process(_ sample: CMSampleBuffer) -> CIImage? {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { return nil }
            var image = CIImage(cvPixelBuffer: pixelBuffer)
            guard image.extent.width.isFinite, image.extent.height.isFinite,
                  image.extent.width > 0, image.extent.height > 0 else { return nil }
            // اتجاه صحيح لكل اتجاهات تصوير الآيفون: preferredTransform
            // بإحداثيات Y لأسفل، وتطبيقه مباشرة على CIImage (Y لأعلى)
            // كان يقلب الناتج. oriented() يقترنه بانعكاس Y.
            image = VideoProcessor.oriented(image, preferredTransform: transformBox)
            // ملء الإطار مع قصّ من المنتصف لنسبة الأبعاد المطلوبة.
            // التصغير بـ Lanczos عالي الجودة للحفاظ على الوضوح.
            let scale = max(size.width / image.extent.width,
                            size.height / image.extent.height)
            if scale < 0.999 {
                image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                    kCIInputScaleKey: scale,
                    kCIInputAspectRatioKey: 1.0
                ])
            } else if abs(scale - 1) > 0.001 {
                image = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            }
            let dx = (size.width - image.extent.width) / 2 - image.extent.origin.x
            let dy = (size.height - image.extent.height) / 2 - image.extent.origin.y
            image = image.transformed(by: CGAffineTransform(translationX: dx, y: dy))
            image = image.cropped(to: renderRect)
            image = VideoProcessor.filtered(image, preset: settings.preset,
                                            adj: settings.adjustments,
                                            smartDolby: settings.smartDolby,
                                            dolbyIntensity: settings.dolbyIntensity,
                                            presetIntensity: settings.presetIntensity)
            // حدة تعويضية خفيفة بعد تصغير Lanczos (مثل 4K ← 1080p)
            // لاستعادة وضوح الحواف دون هالات؛ لا تُطبَّق عند الإخراج
            // بالحجم الكامل حتى لا تُضخَّم حدة الفلاتر.
            if scale < 0.999 {
                image = image.applyingFilter("CIUnsharpMask", parameters: [
                    kCIInputRadiusKey: 1.2,
                    kCIInputIntensityKey: 0.22
                ]).cropped(to: renderRect)
            }
            if let title {
                image = title.composited(over: image).cropped(to: renderRect)
            }
            return image
        }

        do {
            var reading = true
            while reading {
                // تحرير كل إطار ووسائط Core Image فورًا بدل تراكمها في الذاكرة
                // حتى نهاية الحلقة (سبب رئيسي لقتْل النظام للتطبيق عند التصدير).
                try autoreleasepool {
                    guard let sample = videoOutput.copyNextSampleBuffer() else {
                        reading = false
                        return
                    }
                    if writer.status == .failed || writer.status == .cancelled {
                        reading = false
                        return
                    }
                    let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    guard pts.isFinite, pts >= 0 else { return }
                    guard let image = process(sample) else { return }
                    while nextOutTime < pts - frameStep * 0.5, let last = lastImage {
                        try appendFrame(last, at: nextOutTime)
                        nextOutTime += frameStep
                    }
                    if nextOutTime <= pts + frameStep * 0.5 {
                        try appendFrame(image, at: nextOutTime)
                        nextOutTime += frameStep
                    }
                    lastImage = image
                }
            }
            while nextOutTime < outputDuration, let last = lastImage {
                try autoreleasepool {
                    try appendFrame(last, at: nextOutTime)
                }
                nextOutTime += frameStep
            }
        } catch {
            lastImage = nil
            reader.cancelReading()
            writer.cancelWriting()
            group.wait()
            try? FileManager.default.removeItem(at: outURL)
            throw error
        }
        lastImage = nil
        videoInput.markAsFinished()
        group.wait()

        if writer.status == .writing {
            let finishSemaphore = DispatchSemaphore(value: 0)
            writer.finishWriting { finishSemaphore.signal() }
            finishSemaphore.wait()
        }
        progress(1)

        if writer.status == .failed || writer.status == .cancelled {
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.writerFailed(writer.error?.localizedDescription ?? "خطأ غير معروف")
        }
        if reader.status == .failed {
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.readerFailed(reader.error?.localizedDescription ?? "خطأ غير معروف")
        }
        guard frameIndex > 0 else {
            try? FileManager.default.removeItem(at: outURL)
            throw ExportError.readerFailed("لم تُقرأ أي إطارات من الفيديو.")
        }
        return outURL
    }

    // MARK: - بناء التركيبة والمزج الصوتي

    private static func buildComposition(settings: ExportSettings,
                                         source: AVURLAsset) async throws
        -> (AVMutableComposition, AVMutableAudioMix?, CGAffineTransform) {
        let composition = AVMutableComposition()
        let sourceDuration = CMTimeGetSeconds(try await source.load(.duration))
        let maxEnd = sourceDuration.isFinite && sourceDuration > 0 ? sourceDuration : settings.trimEnd
        let trimStart = min(max(0, settings.trimStart.isFinite ? settings.trimStart : 0),
                            max(0, maxEnd - 0.1))
        let trimEnd = min(max(trimStart + 0.1, settings.trimEnd.isFinite ? settings.trimEnd : maxEnd),
                          maxEnd)
        let trimDuration = max(0.1, trimEnd - trimStart)
        let range = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                duration: CMTime(seconds: trimDuration, preferredTimescale: 600))
        let outputDuration = trimDuration / (settings.speed.isFinite ? min(max(settings.speed, 0.1), 4) : 1)

        guard let sourceVideo = try await source.loadTracks(withMediaType: .video).first,
              let compVideo = composition.addMutableTrack(withMediaType: .video,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ExportError.noVideoTrack }
        try compVideo.insertTimeRange(range, of: sourceVideo, at: .zero)
        if let transform = try? await sourceVideo.load(.preferredTransform) {
            compVideo.preferredTransform = transform
        }

        var mixParams: [AVMutableAudioMixInputParameters] = []

        if !settings.muteOriginal,
           let sourceAudio = try await source.loadTracks(withMediaType: .audio).first,
           let compAudio = composition.addMutableTrack(withMediaType: .audio,
                                                       preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compAudio.insertTimeRange(range, of: sourceAudio, at: .zero)
            let params = AVMutableAudioMixInputParameters(track: compAudio)
            params.setVolume(1.0, at: .zero)
            mixParams.append(params)
        }

        // تسريع/إبطاء كل ما أُدرج حتى الآن (فيديو + صوت أصلي).
        if abs(settings.speed - 1.0) > 0.001 {
            composition.scaleTimeRange(
                CMTimeRange(start: .zero,
                            duration: CMTime(seconds: trimDuration, preferredTimescale: 600)),
                toDuration: CMTime(seconds: outputDuration, preferredTimescale: 600))
        }

        // الصوت الخارجي: يُكرَّر أو يُقصّ ليغطي مدة الإخراج، دون تغيير سرعته.
        if let audioURL = settings.audioURL {
            let audioAsset = AVURLAsset(url: audioURL)
            if let extTrack = try await audioAsset.loadTracks(withMediaType: .audio).first,
               let compExt = composition.addMutableTrack(withMediaType: .audio,
                                                         preferredTrackID: kCMPersistentTrackID_Invalid) {
                let extDuration = CMTimeGetSeconds(try await audioAsset.load(.duration))
                if extDuration.isFinite, extDuration > 0.05 {
                    var inserted = 0.0
                    while inserted < outputDuration - 0.01 {
                        let chunk = min(extDuration, outputDuration - inserted)
                        try compExt.insertTimeRange(
                            CMTimeRange(start: .zero,
                                        duration: CMTime(seconds: chunk, preferredTimescale: 600)),
                            of: extTrack,
                            at: CMTime(seconds: inserted, preferredTimescale: 600))
                        inserted += chunk
                    }
                    let params = AVMutableAudioMixInputParameters(track: compExt)
                    params.setVolume(Float(max(0, min(1.5, settings.audioVolume))), at: .zero)
                    mixParams.append(params)
                }
            }
        }

        var mix: AVMutableAudioMix?
        if !mixParams.isEmpty {
            let m = AVMutableAudioMix()
            m.inputParameters = mixParams
            mix = m
        }
        let transform = (try? await sourceVideo.load(.preferredTransform)) ?? .identity
        return (composition, mix, transform)
    }
}
