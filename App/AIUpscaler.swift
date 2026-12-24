import Foundation
import CoreML
import CoreImage
import CryptoKit
import UIKit

/// AI Upscale حقيقي بنموذج Real-ESRGAN General x4v3 (Core ML).
///
/// النموذج مضمّن داخل الـIPA: خطوة في GitHub Actions تنزّله من
/// مستودعه الرسمي على Hugging Face
/// ‏(singletonstudio/RealESRGAN-General-x4v3-CoreML) مع تحقق بصمات
/// SHA-256 إلى App/Models قبل البناء، فيجمّعه Xcode إلى .mlmodelc
/// داخل حزمة التطبيق ويُستخدم مباشرة دون إنترنت. إن غاب من الحزمة
/// لأي سبب، يبقى التنزيل أول استخدام fallback كما كان.
/// النموذج الأصلي Real-ESRGAN من xinntao وآخرين، رخصة BSD-3-Clause.
/// مدخل النموذج MultiArray ‏1×3×256×256 RGB بقيم 0...1،
/// والمخرج 1×3×1024×1024 (تكبير 4×).
@MainActor
final class AIUpscaleModelManager: ObservableObject {

    enum State: Equatable {
        case notDownloaded
        case downloading(Double)   // 0...1
        case ready
        case failed(String)
    }

    @Published private(set) var state: State = .notDownloaded

    private var cachedModel: MLModel?
    private var downloadTask: Task<MLModel, Error>?

    private struct ModelFile {
        let relativePath: String
        let size: Int
        let sha256: String?   // nil لملف Manifest الصغير (يُتحقق حجمه فقط)
    }

    /// بنية .mlpackage كما تحققنا منها عبر Hugging Face API
    /// (أحجام وبصمات LFS المنشورة في المستودع).
    private static let files: [ModelFile] = [
        ModelFile(relativePath: "RealESRGANGeneralX4v3.mlpackage/Manifest.json",
                  size: 617, sha256: nil),
        ModelFile(relativePath: "RealESRGANGeneralX4v3.mlpackage/Data/com.apple.CoreML/model.mlmodel",
                  size: 57_937,
                  sha256: "6beee0d2bf8aaa4f16a0b1ae9cade1ce6d82cdf7eaa45d8ae7d353ae684755b6"),
        ModelFile(relativePath: "RealESRGANGeneralX4v3.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
                  size: 2_437_344,
                  sha256: "7a6088b2ee537938f380b9049fae2b85dad57b251d047ab8f5afd256417838ec")
    ]

    private static let baseURL =
        "https://huggingface.co/singletonstudio/RealESRGAN-General-x4v3-CoreML/resolve/main/"

    private var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("AIUpscale", isDirectory: true)
    }

    private var packageURL: URL {
        supportDir.appendingPathComponent("RealESRGANGeneralX4v3.mlpackage",
                                          isDirectory: true)
    }

    private var compiledURL: URL {
        supportDir.appendingPathComponent("RealESRGANGeneralX4v3.mlmodelc",
                                          isDirectory: true)
    }

    /// النموذج المجمّع المضمّن داخل حزمة التطبيق (يضعه البناء في
    /// App/Models فيجمّعه Xcode إلى .mlmodelc في جذر الحزمة).
    private var bundledCompiledURL: URL? {
        Bundle.main.url(forResource: "RealESRGANGeneralX4v3",
                        withExtension: "mlmodelc")
            ?? Bundle.main.url(forResource: "RealESRGANGeneralX4v3",
                               withExtension: "mlmodelc",
                               subdirectory: "Models")
    }

    /// حزمة النموذج الخام المضمّنة إن وُجدت دون تجميع Xcode لها.
    private var bundledPackageURL: URL? {
        Bundle.main.url(forResource: "RealESRGANGeneralX4v3",
                        withExtension: "mlpackage")
            ?? Bundle.main.url(forResource: "RealESRGANGeneralX4v3",
                               withExtension: "mlpackage",
                               subdirectory: "Models")
    }

    var isBundledModel: Bool {
        bundledCompiledURL != nil || bundledPackageURL != nil
    }

    init() {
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
        if let downloadTask { return try await downloadTask.value }
        let task = Task<MLModel, Error> { [weak self] in
            guard let self else { throw AIUpscaleError.cancelled }
            return try await self.loadOrDownload()
        }
        downloadTask = task
        do {
            let model = try await task.value
            downloadTask = nil
            return model
        } catch {
            downloadTask = nil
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
                    let sourcePackage: URL
                    if let bundledPackage = bundledPackageURL {
                        sourcePackage = bundledPackage
                    } else {
                        try await downloadPackage()
                        sourcePackage = packageURL
                    }
                    state = .downloading(0.97)
                    let compiled = try await MLModel.compileModel(at: sourcePackage)
                    try? FileManager.default.removeItem(at: compiledURL)
                    try FileManager.default.moveItem(at: compiled, to: compiledURL)
                }
                modelURL = compiledURL
            }
            let config = MLModelConfiguration()
            config.computeUnits = .all   // Neural Engine + GPU + CPU
            let model = try MLModel(contentsOf: modelURL, configuration: config)
            cachedModel = model
            state = .ready
            return model
        } catch {
            let message = (error as? AIUpscaleError)?.errorDescription
                ?? "تعذّر تجهيز نموذج AI Upscale: \(error.localizedDescription)"
            state = .failed(message)
            throw AIUpscaleError.failed(message)
        }
    }

    private func downloadPackage() async throws {
        let totalBytes = Double(Self.files.reduce(0) { $0 + $1.size })
        var doneBytes = 0.0
        state = .downloading(0)
        for file in Self.files {
            let destination = supportDir.appendingPathComponent(file.relativePath)
            // ملف موجود وسليم من محاولة سابقة؟ تخطَّه.
            if let data = try? Data(contentsOf: destination),
               verify(data: data, file: file) {
                doneBytes += Double(file.size)
                state = .downloading(min(0.95, doneBytes / totalBytes))
                continue
            }
            guard let url = URL(string: Self.baseURL + file.relativePath) else {
                throw AIUpscaleError.failed("رابط تنزيل النموذج غير صالح.")
            }
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw AIUpscaleError.failed(
                    "فشل تنزيل النموذج (رمز \(http.statusCode)). تحقق من الاتصال وحاول مجددًا.")
            }
            guard verify(data: data, file: file) else {
                throw AIUpscaleError.failed(
                    "ملف النموذج المنزَّل غير سليم (حجم/بصمة غير مطابقة). حاول مجددًا.")
            }
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try data.write(to: destination, options: .atomic)
            doneBytes += Double(file.size)
            state = .downloading(min(0.95, doneBytes / totalBytes))
        }
    }

    private func verify(data: Data, file: ModelFile) -> Bool {
        guard data.count == file.size else { return false }
        guard let expected = file.sha256 else { return true }
        let digest = SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
        return digest == expected
    }
}

enum AIUpscaleError: LocalizedError {
    case failed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .failed(let m): return m
        case .cancelled: return "أُلغي تجهيز نموذج AI Upscale."
        }
    }
}

/// معالجة إطار واحد بالنموذج عبر مربعات 256×256 متداخلة وخياطة
/// بدمج متدرج (feather) حتى لا تظهر فواصل.
///
/// عمليًا: يُصغَّر إطار الإخراج إلى الثلث أولًا، فيكبّره النموذج 4×
/// إلى 4/3 من الإخراج، ثم يُصغَّر Lanczos إلى الإخراج بالضبط.
/// هكذا يعيد النموذج بناء تفاصيل الزوم المغوّشة دون معالجة إطار
/// 1080p كاملًا بالمربعات (بطء وحرارة مفرطان على A13)، ودون أي
/// حدة إضافية بعد النموذج.
final class AIUpscaler: @unchecked Sendable {
    private let model: MLModel
    private let inputName: String
    private let outputName: String
    private let context: CIContext

    private static let tile = 256
    private static let overlap = 16
    private static let scale = 4

    init(model: MLModel, context: CIContext) {
        self.model = model
        self.context = context
        // أسماء المنافذ من وصف النموذج نفسه (المتوقع image/output).
        self.inputName = model.modelDescription.inputDescriptionsByName.keys.first
            ?? "image"
        self.outputName = model.modelDescription.outputDescriptionsByName.keys.first
            ?? "output"
    }

    /// يرفع إطارًا بدقة الإخراج ويعيده بنفس أبعاد الإخراج.
    /// عند أي فشل يعيد nil فيبقى الإطار الأصلي (لا كراش).
    func upscale(_ image: CIImage, targetSize: CGSize) -> CIImage? {
        let inW = max(16, Int((targetSize.width / 3).rounded()))
        let inH = max(16, Int((targetSize.height / 3).rounded()))
        let outW = inW * Self.scale
        let outH = inH * Self.scale

        // تصغير الإطار إلى دخل النموذج ورسمه RGBA8 في sRGB.
        let downScale = CGFloat(inW) / max(1, image.extent.width)
        let small = image
            .transformed(by: CGAffineTransform(
                translationX: -image.extent.origin.x,
                y: -image.extent.origin.y))
            .applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: downScale,
                kCIInputAspectRatioKey: 1.0
            ])
            .cropped(to: CGRect(x: 0, y: 0, width: inW, height: inH))
        // رسم إلى CVPixelBuffer وقراءة صفوفه، وبناء الخرج بنفس
        // الاصطلاح، حتى يبقى الاتجاه مطابقًا للإطار الأصلي تمامًا.
        guard let pixels = renderBGRA(small, width: inW, height: inH)
        else { return nil }

        // تجميع مخرج 4x بدمج متدرج في مناطق التداخل.
        var accum = [Float](repeating: 0, count: outW * outH * 3)
        var weights = [Float](repeating: 0, count: outW * outH)
        let xs = Self.tilePositions(length: inW)
        let ys = Self.tilePositions(length: inH)
        for ty in ys {
            for tx in xs {
                guard let tileOut = predictTile(pixels: pixels, width: inW,
                                                height: inH, originX: tx,
                                                originY: ty)
                else { return nil }
                Self.blend(tile: tileOut, into: &accum, weights: &weights,
                           outW: outW, outH: outH,
                           originX: tx * Self.scale, originY: ty * Self.scale)
            }
        }

        // تحويل التجميع إلى CVPixelBuffer بنفس اصطلاح صفوف الدخل.
        guard let outBuffer = Self.makeBGRABuffer(width: outW, height: outH,
                                                  accum: accum,
                                                  weights: weights)
        else { return nil }
        var result = CIImage(cvPixelBuffer: outBuffer, options: [
            .colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
                ?? CGColorSpaceCreateDeviceRGB()
        ])
        let fit = targetSize.width / CGFloat(outW)
        if abs(fit - 1) > 0.001 {
            result = result.applyingFilter("CILanczosScaleTransform",
                                           parameters: [
                                            kCIInputScaleKey: fit,
                                            kCIInputAspectRatioKey: 1.0
                                           ])
        }
        result = result.transformed(by: CGAffineTransform(
            translationX: -result.extent.origin.x,
            y: -result.extent.origin.y))
        result = result.cropped(to: CGRect(origin: .zero, size: targetSize))

        // مساعد تحليل (ليس نموذجًا ثانيًا): قياس طاقة حواف الإطار
        // لتقدير غواشته، ثم مزج ناتج AI مع الأصلي بقدر الحاجة فقط.
        // الإطار المغوّش يأخذ إعادة بناء أقوى، والحاد أصلًا يبقى
        // أقرب لطبيعته، دون حدة مضافة ودون تنعيم denoise.
        let mix = Self.assistantMix(pixels: pixels, width: inW, height: inH)
        let original = image
            .transformed(by: CGAffineTransform(
                translationX: -image.extent.origin.x,
                y: -image.extent.origin.y))
            .cropped(to: CGRect(origin: .zero, size: targetSize))
        let faded = result.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(mix))
        ])
        return faded.composited(over: original)
            .cropped(to: CGRect(origin: .zero, size: targetSize))
    }

    /// تقدير غواشة من متوسط تدرّج الإضاءة: كلما قلّت الحواف زادت
    /// نسبة مزج ناتج AI ‏(0.55...0.90).
    private static func assistantMix(pixels: [UInt8], width: Int,
                                     height: Int) -> Double {
        guard width > 2, height > 2 else { return 0.75 }
        var sum = 0.0
        var count = 0
        let step = 2
        var y = 0
        while y < height - step {
            var x = 0
            while x < width - step {
                let i = (y * width + x) * 4
                let j = (y * width + x + step) * 4
                let k = ((y + step) * width + x) * 4
                // BGRA: إضاءة تقريبية من القنوات الثلاث.
                let l0 = Double(pixels[i]) + Double(pixels[i + 1]) + Double(pixels[i + 2])
                let l1 = Double(pixels[j]) + Double(pixels[j + 1]) + Double(pixels[j + 2])
                let l2 = Double(pixels[k]) + Double(pixels[k + 1]) + Double(pixels[k + 2])
                sum += (abs(l1 - l0) + abs(l2 - l0)) / (3 * 255)
                count += 1
                x += step
            }
            y += step
        }
        guard count > 0 else { return 0.75 }
        let gradient = sum / Double(count)   // ~0.01 مغوّش ... ~0.08 حاد
        let t = min(1, max(0, (gradient - 0.01) / 0.07))
        return 0.90 - 0.35 * t
    }

    // MARK: - مربع واحد

    private func predictTile(pixels: [UInt8], width: Int, height: Int,
                             originX: Int, originY: Int) -> [Float]? {
        let t = Self.tile
        guard let array = try? MLMultiArray(
            shape: [1, 3, NSNumber(value: t), NSNumber(value: t)],
            dataType: .float32) else { return nil }
        let strides = array.strides.map { $0.intValue }
        let ptr = array.dataPointer.bindMemory(to: Float.self,
                                               capacity: array.count)
        // ملء NCHW بقيم 0...1، مع انعكاس الحواف عند تجاوز الحدود
        // (إطار أصغر من مربع أو آخر مربع) بدل قصّ أسود.
        for y in 0..<t {
            let sy = Self.reflect(originY + y, length: height)
            for x in 0..<t {
                let sx = Self.reflect(originX + x, length: width)
                let p = (sy * width + sx) * 4
                // البكسلات BGRA والنموذج يريد RGB.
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
        let o = t * Self.scale
        let oStrides = out.strides.map { $0.intValue }
        let oPtr = out.dataPointer.bindMemory(to: Float.self,
                                              capacity: out.count)
        var result = [Float](repeating: 0, count: o * o * 3)
        for y in 0..<o {
            for x in 0..<o {
                for c in 0..<3 {
                    result[(y * o + x) * 3 + c] =
                        oPtr[c * oStrides[1] + y * oStrides[2] + x * oStrides[3]]
                }
            }
        }
        return result
    }

    /// مواضع مربعات تغطي الطول بتداخل، وآخر مربع ملتصق بالحافة.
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

    /// دمج مربع مخرج 1024×1024 بوزن متدرج عند الحواف المتداخلة.
    private static func blend(tile tileData: [Float], into accum: inout [Float],
                              weights: inout [Float],
                              outW: Int, outH: Int,
                              originX: Int, originY: Int) {
        let o = tile * scale
        let feather = overlap * scale
        for y in 0..<o {
            let gy = originY + y
            if gy < 0 || gy >= outH { continue }
            let wy = edgeWeight(position: y, size: o, feather: feather,
                                atStart: originY == 0,
                                atEnd: originY + o >= outH)
            for x in 0..<o {
                let gx = originX + x
                if gx < 0 || gx >= outW { continue }
                let wx = edgeWeight(position: x, size: o, feather: feather,
                                    atStart: originX == 0,
                                    atEnd: originX + o >= outW)
                let w = wx * wy
                if w <= 0 { continue }
                let gi = gy * outW + gx
                weights[gi] += w
                let ti = (y * o + x) * 3
                accum[gi * 3] += tileData[ti] * w
                accum[gi * 3 + 1] += tileData[ti + 1] * w
                accum[gi * 3 + 2] += tileData[ti + 2] * w
            }
        }
    }

    private static func edgeWeight(position: Int, size: Int, feather: Int,
                                   atStart: Bool, atEnd: Bool) -> Float {
        var w: Float = 1
        if !atStart, position < feather {
            w = min(w, Float(position + 1) / Float(feather + 1))
        }
        if !atEnd, position >= size - feather {
            w = min(w, Float(size - position) / Float(feather + 1))
        }
        return max(w, 0.001)
    }

    /// رسم CIImage إلى بكسلات BGRA صفًا صفًا (صف 0 = أعلى الإطار).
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

    /// بناء CVPixelBuffer ‏BGRA من تجميع RGB المدمج.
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
                // accum بترتيب RGB والبفر BGRA.
                ptr[p] = UInt8(min(255, max(0, (accum[i * 3 + 2] / w * 255).rounded())))
                ptr[p + 1] = UInt8(min(255, max(0, (accum[i * 3 + 1] / w * 255).rounded())))
                ptr[p + 2] = UInt8(min(255, max(0, (accum[i * 3] / w * 255).rounded())))
                ptr[p + 3] = 255
            }
        }
        return buffer
    }
}
