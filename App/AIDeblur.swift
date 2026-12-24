import Foundation
import CoreML
import CoreImage
import CryptoKit
import AppleArchive
import System

/// مساعد AI لإزالة الغواشة بنموذج DeblurPro (NAFNet width32،
/// أوزان GoPro) بنسخة Core ML ‏fp16 لـ iOS 17+.
///
/// النموذج مضمّن داخل الـIPA: خطوة في GitHub Actions تنزّل أرشيفه
/// ‏(.mlpackage.aar، حوالي 32MB) من مستودع
/// taipham1803/rustpdf-models على Hugging Face مع تحقق بصمة
/// SHA-256 والحجم، وتفكّه إلى App/Models/DeblurPro.mlpackage قبل
/// البناء، فيجمّعه Xcode إلى .mlmodelc داخل حزمة التطبيق ويُستخدم
/// مباشرة دون إنترنت. إن غاب من الحزمة لأي سبب، يبقى التنزيل أول
/// استخدام وفك الأرشيف بإطار AppleArchive fallback كما كان.
/// النموذج الأصلي NAFNet من megvii-research، رخصة MIT.
/// عقد النموذج: مدخل image ‏1×3×384×384 RGB بقيم 0...1،
/// ومخرج output بنفس الحجم (استعادة غواشة حركة، لا تكبير).
@MainActor
final class AIDeblurModelManager: NSObject, ObservableObject {

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)   // 0...1
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .notDownloaded

    private var cachedModel: MLModel?
    private var loadTask: Task<MLModel, Error>?
    private var downloadContinuation: CheckedContinuation<URL, Error>?

    /// ملف النموذج كما تحققنا منه عبر Hugging Face API وكتالوج
    /// المستودع (الحجم وبصمة LFS المنشوران).
    private static let archiveURL =
        "https://huggingface.co/taipham1803/rustpdf-models/resolve/main/deblur-pro/DeblurPro.mlpackage.aar"
    private static let archiveSize = 31_976_466
    private static let archiveSHA256 =
        "49739c0b0a04a79d90f705b3f82ce231faf81ab8b082184a2c5aa6d683614724"

    private var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AIDeblur", isDirectory: true)
    }

    private var archiveFileURL: URL {
        supportDir.appendingPathComponent("DeblurPro.mlpackage.aar")
    }

    private var extractDir: URL {
        supportDir.appendingPathComponent("extracted", isDirectory: true)
    }

    private var compiledURL: URL {
        supportDir.appendingPathComponent("DeblurPro.mlmodelc",
                                          isDirectory: true)
    }

    /// النموذج المجمّع المضمّن داخل حزمة التطبيق (يضعه البناء في
    /// App/Models فيجمّعه Xcode إلى .mlmodelc في جذر الحزمة).
    private var bundledCompiledURL: URL? {
        Bundle.main.url(forResource: "DeblurPro", withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "DeblurPro",
                               withExtension: "mlmodelc",
                               subdirectory: "Models")
    }

    /// حزمة النموذج الخام المضمّنة إن وُجدت دون تجميع Xcode لها.
    private var bundledPackageURL: URL? {
        Bundle.main.url(forResource: "DeblurPro", withExtension: "mlpackage")
            ?? Bundle.main.url(forResource: "DeblurPro",
                               withExtension: "mlpackage",
                               subdirectory: "Models")
    }

    /// أرشيف النموذج المضمّن إن وُجد بصيغته الأصلية .aar.
    private var bundledArchiveURL: URL? {
        Bundle.main.url(forResource: "DeblurPro.mlpackage",
                        withExtension: "aar")
            ?? Bundle.main.url(forResource: "DeblurPro.mlpackage",
                               withExtension: "aar",
                               subdirectory: "Models")
    }

    var isBundledModel: Bool {
        bundledCompiledURL != nil || bundledPackageURL != nil
            || bundledArchiveURL != nil
    }

    override init() {
        super.init()
        if isBundledModel
            || FileManager.default.fileExists(atPath: compiledURL.path) {
            state = .ready
        }
    }

    var isReady: Bool { state == .ready }

    /// يضمن وجود النموذج مجمّعًا ومحمّلًا، وينزّله عند الحاجة.
    /// آمن للاستدعاء المتكرر والمتزامن.
    func ensureModel() async throws -> MLModel {
        if let cachedModel { return cachedModel }
        if let loadTask { return try await loadTask.value }
        let task = Task<MLModel, Error> { [weak self] in
            guard let self else { throw AIDeblurError.cancelled }
            return try await self.loadOrDownload()
        }
        loadTask = task
        do {
            let model = try await task.value
            loadTask = nil
            return model
        } catch {
            loadTask = nil
            throw error
        }
    }

    private func loadOrDownload() async throws -> MLModel {
        do {
            // الأولوية للنموذج المضمّن داخل التطبيق: لا إنترنت ولا انتظار.
            let modelURL: URL
            if let bundled = bundledCompiledURL {
                modelURL = bundled
            } else {
                if !FileManager.default.fileExists(atPath: compiledURL.path) {
                    let package: URL
                    if let bundledPackage = bundledPackageURL {
                        package = bundledPackage
                    } else if let bundledArchive = bundledArchiveURL {
                        state = .downloading(0.96)
                        package = try extractPackage(from: bundledArchive)
                    } else {
                        try await downloadArchiveIfNeeded()
                        state = .downloading(0.96)
                        package = try extractPackage(from: archiveFileURL)
                    }
                    state = .downloading(0.98)
                    let compiled = try await MLModel.compileModel(at: package)
                    try? FileManager.default.removeItem(at: compiledURL)
                    try FileManager.default.moveItem(at: compiled, to: compiledURL)
                }
                modelURL = compiledURL
            }
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine   // ANE أولًا: أسرع لهذا النموذج وأقل منافسة مع GPU للمعالجة اللونية
            let model = try MLModel(contentsOf: modelURL, configuration: config)
            cachedModel = model
            state = .ready
            return model
        } catch {
            let message = (error as? AIDeblurError)?.errorDescription
                ?? "تعذّر تجهيز نموذج إزالة الغواشة: \(error.localizedDescription)"
            state = .failed(message)
            throw AIDeblurError.failed(message)
        }
    }

    private func downloadArchiveIfNeeded() async throws {
        // أرشيف سليم من محاولة سابقة؟ تخطَّ التنزيل.
        if let data = try? Data(contentsOf: archiveFileURL),
           verify(data: data) {
            state = .downloading(0.95)
            return
        }
        guard let url = URL(string: Self.archiveURL) else {
            throw AIDeblurError.failed("رابط تنزيل نموذج إزالة الغواشة غير صالح.")
        }
        state = .downloading(0)
        let tempURL = try await downloadWithProgress(from: url)
        let data = try Data(contentsOf: tempURL)
        guard verify(data: data) else {
            throw AIDeblurError.failed(
                "ملف نموذج إزالة الغواشة المنزَّل غير سليم (حجم/بصمة غير مطابقة). حاول مجددًا.")
        }
        try FileManager.default.createDirectory(at: supportDir,
                                                withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: archiveFileURL)
        try data.write(to: archiveFileURL, options: .atomic)
        state = .downloading(0.95)
    }

    private func verify(data: Data) -> Bool {
        guard data.count == Self.archiveSize else { return false }
        let digest = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        return digest == Self.archiveSHA256
    }

    /// تنزيل مع تقدم فعلي (الملف حوالي 32MB).
    private func downloadWithProgress(from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            downloadContinuation = continuation
            let session = URLSession(configuration: .default,
                                     delegate: self, delegateQueue: nil)
            session.downloadTask(with: url).resume()
        }
    }

    /// فك أرشيف Apple Archive وإيجاد مجلد .mlpackage بداخله
    /// (بحث متكرر، فلا نفترض بنية داخلية بعينها).
    private func extractPackage(from archive: URL) throws -> URL {
        try? FileManager.default.removeItem(at: extractDir)
        try FileManager.default.createDirectory(at: extractDir,
                                                withIntermediateDirectories: true)
        guard let readStream = ArchiveByteStream.fileStream(
                path: FilePath(archive.path),
                mode: .readOnly, options: [],
                permissions: FilePermissions(rawValue: 0o644)),
              let decompressStream = ArchiveByteStream.decompressionStream(
                readingFrom: readStream),
              let decodeStream = ArchiveStream.decodeStream(
                readingFrom: decompressStream),
              let extractStream = ArchiveStream.extractStream(
                extractingTo: FilePath(extractDir.path),
                flags: [.ignoreOperationNotPermitted])
        else {
            throw AIDeblurError.failed("تعذّر فتح أرشيف نموذج إزالة الغواشة.")
        }
        do {
            _ = try ArchiveStream.process(readingFrom: decodeStream,
                                          writingTo: extractStream)
            try extractStream.close()
        } catch {
            throw AIDeblurError.failed(
                "فشل فك أرشيف نموذج إزالة الغواشة: \(error.localizedDescription)")
        }
        guard let package = findMLPackage(in: extractDir) else {
            throw AIDeblurError.failed(
                "لم يُعثر على حزمة النموذج داخل الأرشيف المنزَّل.")
        }
        return package
    }

    private func findMLPackage(in dir: URL) -> URL? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        for case let url as URL in enumerator
        where url.pathExtension == "mlpackage" {
            return url
        }
        return nil
    }
}

extension AIDeblurModelManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didWriteData bytesWritten: Int64,
                                totalBytesWritten: Int64,
                                totalBytesExpectedToWrite: Int64) {
        let total = totalBytesExpectedToWrite > 0
            ? Double(totalBytesExpectedToWrite)
            : Double(31_976_466)
        let fraction = min(0.95, Double(totalBytesWritten) / total)
        Task { @MainActor [weak self] in
            self?.state = .downloading(fraction)
        }
    }

    nonisolated func urlSession(_ session: URLSession,
                                downloadTask: URLSessionDownloadTask,
                                didFinishDownloadingTo location: URL) {
        // الملف المؤقت يُحذف بعد عودة هذه الدالة؛ انسخه فورًا.
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("deblur-download-\(UUID().uuidString).aar")
        do {
            try FileManager.default.copyItem(at: location, to: copy)
            Task { @MainActor [weak self] in
                self?.downloadContinuation?.resume(returning: copy)
                self?.downloadContinuation = nil
            }
        } catch {
            Task { @MainActor [weak self] in
                self?.downloadContinuation?.resume(throwing: error)
                self?.downloadContinuation = nil
            }
        }
        session.finishTasksAndInvalidate()
    }

    nonisolated func urlSession(_ session: URLSession,
                                task: URLSessionTask,
                                didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor [weak self] in
            self?.downloadContinuation?.resume(throwing: error)
            self?.downloadContinuation = nil
        }
        session.finishTasksAndInvalidate()
    }
}

enum AIDeblurError: LocalizedError {
    case failed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .failed(let m): return m
        case .cancelled: return "أُلغي تجهيز نموذج إزالة الغواشة."
        }
    }
}

/// معالجة إطار واحد بنموذج إزالة الغواشة عبر مربعات 384×384
/// متداخلة وخياطة بدمج متدرج، ثم مزج محدود مع الأصلي بقوة
/// يضبطها المستخدم حتى لا تُفرض حدة أو مظهر مصطنع.
///
/// عمليًا يُعالج الإطار بسقف 1080 للضلع الطويل (نفس عدد المربعات
/// تقريبًا كسقف 960 عند 1080×1920، لكن بتفاصيل أوضح)
/// ثم يُعاد إلى دقة الإخراج Lanczos ويُمزج؛ معالجة 1080×1920
/// كاملة بالمربعات أثقل بكثير على A13، خصوصًا مع AI Upscale.
final class AIDeblurrer: @unchecked Sendable {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let context: CIContext

    private static let tile = 384
    private static let overlap = 32

    init(model: MLModel, context: CIContext) {
        self.model = model
        self.context = context
        // أسماء المنافذ من وصف النموذج نفسه (المتوقع image/output).
        self.inputName = model.modelDescription.inputDescriptionsByName.keys.first
            ?? "image"
        self.outputName = model.modelDescription.outputDescriptionsByName.keys.first
            ?? "output"
    }

    /// يزيل غواشة إطار بدقة الإخراج ويعيده بنفس الأبعاد، ممزوجًا
    /// مع الأصلي بنسبة strength ‏(0...1). عند أي فشل يعيد nil.
    func deblur(_ image: CIImage, targetSize: CGSize,
                strength: Double) -> CIImage? {
        let mix = min(max(strength, 0), 1)
        guard mix > 0.01 else { return image }
        let longSide = max(targetSize.width, targetSize.height)
        let workScale = min(1, 1080 / max(1, longSide))
        let workW = max(16, Int((targetSize.width * workScale).rounded()))
        let workH = max(16, Int((targetSize.height * workScale).rounded()))

        let normalized = image.transformed(by: CGAffineTransform(
            translationX: -image.extent.origin.x,
            y: -image.extent.origin.y))
        var work = normalized
        if abs(workScale - 1) > 0.001 {
            work = work.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: workScale,
                kCIInputAspectRatioKey: 1.0
            ])
        }
        work = work.cropped(to: CGRect(x: 0, y: 0, width: workW, height: workH))
        guard let pixels = renderBGRA(work, width: workW, height: workH)
        else { return nil }

        var accum = [Float](repeating: 0, count: workW * workH * 3)
        var weights = [Float](repeating: 0, count: workW * workH)
        for ty in Self.tilePositions(length: workH) {
            for tx in Self.tilePositions(length: workW) {
                guard let tileOut = predictTile(pixels: pixels, width: workW,
                                                height: workH, originX: tx,
                                                originY: ty)
                else { return nil }
                Self.blend(tile: tileOut, into: &accum, weights: &weights,
                           outW: workW, outH: workH, originX: tx, originY: ty)
            }
        }
        guard let outBuffer = Self.makeBGRABuffer(width: workW, height: workH,
                                                  accum: accum,
                                                  weights: weights)
        else { return nil }
        var restored = CIImage(cvPixelBuffer: outBuffer, options: [
            .colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
        ])
        let fit = targetSize.width / CGFloat(workW)
        if abs(fit - 1) > 0.001 {
            restored = restored.applyingFilter("CILanczosScaleTransform",
                                               parameters: [
                                                kCIInputScaleKey: fit,
                                                kCIInputAspectRatioKey: 1.0
                                               ])
        }
        restored = restored.transformed(by: CGAffineTransform(
            translationX: -restored.extent.origin.x,
            y: -restored.extent.origin.y))
        restored = restored.cropped(to: CGRect(origin: .zero, size: targetSize))

        // مزج محدود مع الأصلي: قوة المستخدم هي السقف، فلا حدة مفروضة.
        let original = normalized.cropped(to: CGRect(origin: .zero,
                                                     size: targetSize))
        let faded = restored.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(mix))
        ])
        return faded.composited(over: original)
            .cropped(to: CGRect(origin: .zero, size: targetSize))
    }

    private func predictTile(pixels: [UInt8], width: Int, height: Int,
                             originX: Int, originY: Int) -> [Float]? {
        let t = Self.tile
        guard let array = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: t), NSNumber(value: t)],
            dataType: .float32) else { return nil }
        let strides = array.strides.map { $0.intValue }
        let ptr = array.dataPointer.bindMemory(to: Float.self,
                                               capacity: array.count)
        for y in 0..<t {
            let sy = Self.reflect(originY + y, length: height)
            for x in 0..<t {
                let sx = Self.reflect(originX + x, length: width)
                let p = (sy * width + sx) * 4
                for c in 0..<3 {
                    ptr[c * strides[1] + y * strides[2] + x * strides[3]] =
                        Float(pixels[p + (2 - c)]) / 255.0
                }
            }
        }
        guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
                inputName: MLFeatureValue(multiArray: array)]),
              let prediction = try? model.prediction(from: provider),
              let out = prediction.featureValue(for: outputName)?.multiArrayValue
        else { return nil }
        let oStrides = out.strides.map { $0.intValue }
        let oPtr = out.dataPointer.bindMemory(to: Float.self,
                                              capacity: out.count)
        var result = [Float](repeating: 0, count: t * t * 3)
        for y in 0..<t {
            for x in 0..<t {
                for c in 0..<3 {
                    result[(y * t + x) * 3 + c] =
                        oPtr[c * oStrides[1] + y * oStrides[2] + x * oStrides[3]]
                }
            }
        }
        return result
    }

    private static func tilePositions(length: Int) -> [Int] {
        if length <= tile { return [0] }
        let step = tile - overlap
        var positions: [Int] = []
        var p = 0
        while p + tile < length {
            positions.append(p)
            p += step
        }
        let last = length - tile
        if positions.last != last { positions.append(last) }
        return positions
    }

    private static func reflect(_ v: Int, length: Int) -> Int {
        if length <= 1 { return 0 }
        var x = v
        while x < 0 || x >= length {
            if x < 0 { x = -x }
            if x >= length { x = 2 * (length - 1) - x }
        }
        return x
    }

    /// نافذة جيبية (Hann) كاملة على المربع: وزن كل مربع يتلاشى
    /// بسلاسة نحو حوافه، فلا حدود مرئية مهما كان التداخل الفعلي
    /// بين المربعات (آخر مربع ملتصق بالحافة يتداخل كثيرًا مع سابقه،
    /// والوزن الخطي القصير السابق كان يترك مربعات خفيفة واضحة).
    private static let window: [Float] = (0..<tile).map { i in
        let phase = Float.pi * (Float(i) + 0.5) / Float(tile)
        let v = sin(phase)
        return max(v * v, 1e-6)
    }

    private static func blend(tile tileData: [Float], into accum: inout [Float],
                              weights: inout [Float],
                              outW: Int, outH: Int,
                              originX: Int, originY: Int) {
        let o = Self.tile
        let win = Self.window
        accum.withUnsafeMutableBufferPointer { acc in
            weights.withUnsafeMutableBufferPointer { wts in
                tileData.withUnsafeBufferPointer { src in
                    for y in 0..<o {
                        let gy = originY + y
                        if gy < 0 || gy >= outH { continue }
                        let wy = win[y]
                        let rowBase = gy * outW
                        let srcRow = y * o * 3
                        for x in 0..<o {
                            let gx = originX + x
                            if gx < 0 || gx >= outW { continue }
                            let w = win[x] * wy
                            let gi = rowBase + gx
                            wts[gi] += w
                            let ti = srcRow + x * 3
                            acc[gi * 3] += src[ti] * w
                            acc[gi * 3 + 1] += src[ti + 1] * w
                            acc[gi * 3 + 2] += src[ti + 2] * w
                        }
                    }
                }
            }
        }
    }

    private func renderBGRA(_ image: CIImage, width: Int,
                            height: Int) -> [UInt8]? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        guard CVPixelBufferCreate(nil, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        context.render(image, to: buffer,
                       bounds: CGRect(x: 0, y: 0, width: width, height: height),
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
                           ?? CGColorSpaceCreateDeviceRGB())
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { dst in
            guard let dstBase = dst.baseAddress else { return }
            for y in 0..<height {
                memcpy(dstBase.advanced(by: y * width * 4),
                       base.advanced(by: y * rowBytes), width * 4)
            }
        }
        return pixels
    }

    private static func makeBGRABuffer(width: Int, height: Int,
                                       accum: [Float],
                                       weights: [Float]) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        guard CVPixelBufferCreate(nil, width, height,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let ptr = base.bindMemory(to: UInt8.self, capacity: rowBytes * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let w = max(weights[i], 0.0001)
                let p = y * rowBytes + x * 4
                ptr[p] = UInt8(min(255, max(0, (accum[i * 3 + 2] / w * 255).rounded())))
                ptr[p + 1] = UInt8(min(255, max(0, (accum[i * 3 + 1] / w * 255).rounded())))
                ptr[p + 2] = UInt8(min(255, max(0, (accum[i * 3] / w * 255).rounded())))
                ptr[p + 3] = 255
            }
        }
        return buffer
    }
}
