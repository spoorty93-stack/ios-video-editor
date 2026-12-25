import Foundation
import CoreImage
import Metal
import UIKit


/// معاملات تحسين مشهد واحدة مشتقة من تحليل إضاءة الإطار.
/// القيم محايدة افتراضيًا، وتُضرب بقوة الوضع عند التطبيق.
struct SceneDolbyParams: Equatable {
    var exposureEV: Double = 0        // -0.4...0.5
    var shadowLift: Double = 0        // 0...0.8
    var highlightProtect: Double = 0  // 0...0.7
    var contrast: Double = 0          // -0.05...0.12 زيادة عن 1
    var saturationBoost: Double = 0   // -0.05...0.16
    var vibrance: Double = 0          // 0...0.35
    var clarity: Double = 0           // 0...0.35 تباين موضعي واسع

    func lerped(to other: SceneDolbyParams, alpha: Double) -> SceneDolbyParams {
        let a = min(max(alpha, 0), 1)
        func m(_ x: Double, _ y: Double) -> Double { x + (y - x) * a }
        return SceneDolbyParams(
            exposureEV: m(exposureEV, other.exposureEV),
            shadowLift: m(shadowLift, other.shadowLift),
            highlightProtect: m(highlightProtect, other.highlightProtect),
            contrast: m(contrast, other.contrast),
            saturationBoost: m(saturationBoost, other.saturationBoost),
            vibrance: m(vibrance, other.vibrance),
            clarity: m(clarity, other.clarity))
    }
}

/// محلّل مشاهد لوضع «Dolby Vision تحليل المشاهد»:
/// - يحلّل نسخة مصغرة (حتى 160px) بـ CIAreaHistogram، وبمعدل
///   مخفّض (كل 0.25 ثانية) حتى لا يبطئ المعاينة أو التصدير.
/// - يشتق معاملات إضاءة/ظلال/إضاءات/تشبع من توزيع الإضاءة
///   (متوسط ومئويات ونسب الظلال والقمم)، لكل مشهد على حدة.
/// - ينعّم المعاملات زمنيًا (ثابت زمني ~0.6 ثانية، وأسرع عند
///   قطع مشهد واضح) حتى لا يومض التحسين بين الإطارات.
/// هذا تحليل مشاهد على الجهاز بأسلوب Dolby Vision، وليس بيانات
/// Dolby Vision ديناميكية أصلية؛ التصدير HDR10/PQ.
final class SceneDolbyAnalyzer {
    private var smoothed: SceneDolbyParams?
    private var lastMean: Double = -1
    private var lastMedian: Double = -1
    private var lastAnalysisTime: Double = -1
    private var nextAnalysisTime: Double = 0

    func reset() {
        smoothed = nil
        lastMean = -1
        lastMedian = -1
        lastAnalysisTime = -1
        nextAnalysisTime = 0
    }

    /// معاملات المشهد الحالي؛ يعيد آخر معاملات منعمّة بين التحليلات.
    /// - Parameter time: زمن الإطار داخل الفيديو بالثواني.
    func params(for image: CIImage, at time: Double,
                context: CIContext) -> SceneDolbyParams {
        let t = time.isFinite ? max(0, time) : 0
        if let current = smoothed, t < nextAnalysisTime {
            return current
        }
        guard let stats = analyze(image, context: context) else {
            return smoothed ?? SceneDolbyParams()
        }
        let target = derive(from: stats)
        let result: SceneDolbyParams
        if let current = smoothed, lastAnalysisTime >= 0 {
            let dt = max(0.01, t - lastAnalysisTime)
            // قطع مشهد: قفزة كبيرة في المتوسط/الوسيط => تكيّف أسرع
            // لكن ليس فوريًا حتى لا يحدث وميض عند أول إطار.
            let cut = abs(stats.mean - lastMean) > 0.22
                || abs(stats.median - lastMedian) > 0.28
            let tau = cut ? 0.18 : 0.6
            let alpha = 1.0 - exp(-dt / tau)
            result = current.lerped(to: target, alpha: alpha)
        } else {
            result = target
        }
        smoothed = result
        lastMean = stats.mean
        lastMedian = stats.median
        lastAnalysisTime = t
        nextAnalysisTime = t + 0.25
        return result
    }

    private struct Stats {
        var mean: Double
        var p10: Double
        var median: Double
        var p90: Double
        var shadowFraction: Double
        var highlightFraction: Double
        var saturation: Double
    }

    private func analyze(_ image: CIImage, context: CIContext) -> Stats? {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width > 4, extent.height > 4 else { return nil }
        // نسخة صغيرة للتحليل فقط؛ لا تمسّ إطار العرض/التصدير.
        let small = VideoProcessor.downscaled(image, maxSide: 160)
        let w = max(2, Int(small.extent.width.rounded()))
        let h = max(2, Int(small.extent.height.rounded()))
        let count = 64
        guard let filter = CIFilter(name: "CIAreaHistogram") else { return nil }
        filter.setValue(small, forKey: kCIInputImageKey)
        filter.setValue(CIVector(x: small.extent.origin.x,
                                 y: small.extent.origin.y,
                                 z: small.extent.width,
                                 w: small.extent.height),
                        forKey: "inputExtent")
        filter.setValue(count, forKey: "inputCount")
        // مقياس يجعل أكبر خانة ضمن 255 عند التصيير RGBA8.
        filter.setValue(255.0 / Double(w * h), forKey: "inputScale")
        guard let hist = filter.outputImage else { return nil }
        var pixels = [UInt8](repeating: 0, count: count * 4)
        context.render(hist, toBitmap: &pixels, rowBytes: count * 4,
                       bounds: CGRect(x: 0, y: 0, width: count, height: 1),
                       format: .RGBA8,
                       colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
                           ?? CGColorSpaceCreateDeviceRGB())
        // توزيع إضاءة تقريبي من قنوات RGB بأوزان Rec.709،
        // ومتوسطات قنوات لتقدير التشبع. التطبيع بمجموع الخانات
        // يجعل النتيجة مستقلة عن مقياس الفلتر.
        var lumaBins = [Double](repeating: 0, count: count)
        var channelTotals = [Double](repeating: 0, count: 3)
        var channelWeighted = [Double](repeating: 0, count: 3)
        let weights = [0.2126, 0.7152, 0.0722]
        for bin in 0..<count {
            let center = (Double(bin) + 0.5) / Double(count)
            for ch in 0..<3 {
                let v = Double(pixels[bin * 4 + ch])
                lumaBins[bin] += v * weights[ch]
                channelTotals[ch] += v
                channelWeighted[ch] += v * center
            }
        }
        let total = lumaBins.reduce(0, +)
        guard total > 0 else { return nil }
        func percentile(_ q: Double) -> Double {
            var acc = 0.0
            for bin in 0..<count {
                acc += lumaBins[bin]
                if acc / total >= q {
                    return (Double(bin) + 0.5) / Double(count)
                }
            }
            return 1
        }
        var mean = 0.0, shadow = 0.0, highlight = 0.0
        for bin in 0..<count {
            let center = (Double(bin) + 0.5) / Double(count)
            let frac = lumaBins[bin] / total
            mean += center * frac
            if center < 0.10 { shadow += frac }
            if center > 0.90 { highlight += frac }
        }
        let means = (0..<3).map { ch in
            channelTotals[ch] > 0 ? channelWeighted[ch] / channelTotals[ch] : mean
        }
        let maxC = means.max() ?? mean
        let minC = means.min() ?? mean
        let saturation = maxC > 0.01 ? (maxC - minC) / maxC : 0
        return Stats(mean: mean, p10: percentile(0.10),
                     median: percentile(0.50), p90: percentile(0.90),
                     shadowFraction: shadow, highlightFraction: highlight,
                     saturation: saturation)
    }

    private func derive(from s: Stats) -> SceneDolbyParams {
        func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
            min(max(v, lo), hi)
        }
        var p = SceneDolbyParams()
        // تعريض تكيفي نحو وسيط مستهدف ~0.42، محدود حتى لا يغسل
        // المشاهد الليلية المقصودة أو يحرق النهارية.
        p.exposureEV = clamp((0.42 - s.median) * 0.9, -0.35, 0.45)
        // رفع ظلال بقدر عمقها ونسبتها.
        p.shadowLift = clamp((0.16 - s.p10) * 1.6 + s.shadowFraction * 0.45,
                             0, 0.8)
        // حماية قمم بقدر قرب p90 من الاحتراق ونسبة الإضاءات العالية.
        p.highlightProtect = clamp((s.p90 - 0.78) * 1.4
                                   + s.highlightFraction * 0.8, 0, 0.7)
        // مشهد مسطّح (مدى ضيق) يحتاج تباينًا؛ واسع المدى يحتاج أقل.
        let range = max(0.05, s.p90 - s.p10)
        p.contrast = clamp((0.62 - range) * 0.22, -0.03, 0.12)
        // تشبع: تعزيز الباهت، وتهدئة المشبّع أصلًا.
        p.saturationBoost = clamp((0.28 - s.saturation) * 0.45, -0.05, 0.16)
        p.vibrance = clamp(0.12 + (0.28 - s.saturation) * 0.5, 0.05, 0.35)
        // وضوح موضعي خفيف يزيد في المشاهد المسطّحة/المغسولة.
        p.clarity = clamp(0.14 + (0.62 - range) * 0.3, 0.08, 0.35)
        return p
    }
}

/// معالجة الألوان والحدة بـ Core Image. تُستخدم نفس الدالة في المعاينة والتصدير
/// حتى يطابق ما يراه المستخدم ما يخرج في الملف.
enum VideoProcessor {

    static let ciContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false])
        }
        return CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    }()

    /// سياق مستقل للتصدير حتى لا يتنافس مع معاينة متوقفة/محرَّرة،
    /// وبلا تخزين وسائط لتقليل ذروة الذاكرة.
    static let exportContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .priorityRequestLow: true
            ])
        }
        return CIContext(options: [.useSoftwareRenderer: false, .cacheIntermediates: false])
    }()

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), hi)
    }

    private static func apply(_ name: String, to image: CIImage, _ values: [String: Any]) -> CIImage {
        guard let filter = CIFilter(name: name) else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        for (key, value) in values { filter.setValue(value, forKey: key) }
        return filter.outputImage ?? image
    }

    /// تطبيق اتجاه المصدر (preferredTransform) على CIImage بشكل صحيح.
    ///
    /// preferredTransform معرّف بإحداثيات AVFoundation/UIKit حيث Y لأسفل،
    /// بينما CIImage إحداثياتها Y لأعلى. تطبيق التحويل مباشرة على CIImage
    /// يقلب الفيديو العمودي رأسًا على عقب (وهو ما حدث في المعاينة المفلترة
    /// والتصدير)، بينما AVPlayerLayer يطبّقه صحيحًا. الحل اقتران التحويل
    /// بانعكاس Y: ‏T' = F · T · F حيث F = scale(1,-1)، أي قلب إشارتي
    /// b و c و ty، ثم تطبيع الأصل إلى صفر.
    static func oriented(_ image: CIImage, preferredTransform t: CGAffineTransform) -> CIImage {
        guard t != .identity else { return image }
        let ciTransform = CGAffineTransform(a: t.a, b: -t.b, c: -t.c, d: t.d,
                                            tx: t.tx, ty: -t.ty)
        var result = image.transformed(by: ciTransform)
        if result.extent.origin != .zero {
            result = result.transformed(by: CGAffineTransform(
                translationX: -result.extent.origin.x,
                y: -result.extent.origin.y))
        }
        return result
    }

    /// تصغير عالي الجودة بـ Lanczos (أوضح من التحويل الأفيني) عند الحاجة فقط.
    static func downscaled(_ image: CIImage, maxSide: CGFloat) -> CIImage {
        let longest = max(image.extent.width, image.extent.height)
        guard longest > maxSide, longest.isFinite, maxSide > 0 else { return image }
        let scale = maxSide / longest
        return apply("CILanczosScaleTransform", to: image, [
            kCIInputScaleKey: scale,
            kCIInputAspectRatioKey: 1.0
        ]).cropped(to: CGRect(x: 0, y: 0,
                              width: (image.extent.width * scale).rounded(),
                              height: (image.extent.height * scale).rounded()))
    }

    /// سلسلة توضيح غواشة الزوم الرقمي: تستهدف فقدان الحدة والتفاصيل
    /// الناتج عن قصّ الصورة وتكبيرها أثناء التصوير، لا التنعيم.
    /// - تباين موضعي واسع يعيد فصل الطبقات والملمس.
    /// - حدة متوسطة ودقيقة على الإضاءة فقط (Luminance) حتى لا تُضخَّم
    ///   ضجيج الألوان، وبشدة مضبوطة لتقليل الهالات حول الحواف.
    /// - إزالة ضباب خفيفة (تباين/تشبع) لأن الزوم يغسل التباين عادة.
    /// لا يوجد أي denoise منعم هنا؛ تقليل التشويش خيار مستقل بيد المستخدم.
    /// - Parameter radiusScale: مضاعف أنصاف الأقطار عند العمل على
    ///   دقة داخلية أعلى (إعادة البناء المتقدمة عند التصدير).
    static func zoomClarifyChain(_ input: CIImage, strength: Double,
                                 radiusScale: Double = 1.0) -> CIImage {
        let s = clamp(strength, 0, 1)
        guard s > 0.01 else { return input }
        let extent = input.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else { return input }
        var image = input
        // 1) إزالة ضباب خفيفة: استعادة تباين وتشبع غسلهما الزوم.
        image = apply("CIColorControls", to: image, [
            kCIInputContrastKey: 1.0 + 0.10 * s,
            kCIInputSaturationKey: 1.0 + 0.06 * s,
            kCIInputBrightnessKey: -0.008 * s
        ])
        // 2) تباين موضعي واسع (وضوح/ملمس) بقناع غير حاد كبير وخفيف.
        image = apply("CIUnsharpMask", to: image, [
            kCIInputRadiusKey: 9.0 * radiusScale,
            kCIInputIntensityKey: 0.38 * s
        ])
        // 3) حدة متوسطة تستعيد حواف التفاصيل المفقودة بالتكبير.
        image = apply("CIUnsharpMask", to: image, [
            kCIInputRadiusKey: 2.4 * radiusScale,
            kCIInputIntensityKey: 0.65 * s
        ])
        // 4) حدة دقيقة على الإضاءة فقط: تفاصيل بلا تضخيم ضجيج لوني
        //    وبهالات أقل من حدة RGB كاملة.
        image = apply("CISharpenLuminance", to: image, [
            kCIInputSharpnessKey: 0.55 * s
        ])
        return image.cropped(to: extent)
    }

    /// توضيح زوم طبيعي عند التصدير فقط (أبطأ، ويُسمّى في الواجهة
    /// بصدق «توضيح طبيعي» لا نموذج ذكاء اصطناعي): تكبير Lanczos
    /// داخلي 1.5×، ثم استرجاع لطيف للتباين/الألوان المغسولة من
    /// الزوم وتباين موضعي واسع جدًا وخفيف، ثم تصغير Lanczos إلى
    /// دقة الإخراج. بطلب المستخدم لا توجد مرورات حدة حواف
    /// (Unsharp صغير النصف قطر أو SharpenLuminance) ولا حدة
    /// أخيرة، حتى لا تزيد الحدة ولا تظهر هالات/حواف مصطنعة؛
    /// المظهر يبقى طبيعيًا وناعمًا. لا يخترع تفاصيل حقيقية.
    /// - Parameter image: إطار بدقة الإخراج النهائية وأصله صفر.
    static func advancedZoomReconstruct(_ image: CIImage, strength: Double) -> CIImage {
        let extent = image.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else { return image }
        let s = clamp(strength, 0, 1)
        guard s > 0.01 else { return image }
        let pixels = extent.width * extent.height
        // سقف ذاكرة/حرارة: 1.5× حتى ~2.6MP (1080p)، و1.25× للأكبر،
        // وبلا تكبير داخلي عند 4K كاملة حتى لا يُقتل التطبيق.
        let factor: CGFloat = pixels <= 2_600_000 ? 1.5
            : (pixels <= 6_000_000 ? 1.25 : 1.0)
        var work = image
        if factor > 1.01 {
            work = apply("CILanczosScaleTransform", to: work, [
                kCIInputScaleKey: factor,
                kCIInputAspectRatioKey: 1.0
            ])
            work = work.transformed(by: CGAffineTransform(
                translationX: -work.extent.origin.x,
                y: -work.extent.origin.y))
            work = work.cropped(to: CGRect(
                x: 0, y: 0,
                width: (extent.width * factor).rounded(),
                height: (extent.height * factor).rounded()))
        }
        // استرجاع لطيف على الدقة الأعلى دون أي حدة حواف:
        // الزوم الرقمي يغسل التباين والتشبع، فنعيدهما بقدر صغير،
        // مع تباين موضعي واسع جدًا (نصف قطر كبير) وشدة ضئيلة
        // يفصل الطبقات دون رسم حواف أو هالات حول التفاصيل.
        work = apply("CIColorControls", to: work, [
            kCIInputContrastKey: 1.0 + 0.05 * s,
            kCIInputSaturationKey: 1.0 + 0.04 * s,
            kCIInputBrightnessKey: -0.004 * s
        ])
        work = apply("CIUnsharpMask", to: work, [
            kCIInputRadiusKey: 14.0 * Double(factor),
            kCIInputIntensityKey: 0.10 * s
        ]).cropped(to: work.extent)
        if factor > 1.01 {
            // تصغير Lanczos إلى أبعاد الإخراج بالضبط (لا تقريب قد
            // يترك حافة شفافة ببكسل واحد عند القصّ النهائي).
            let scaleX = extent.width / work.extent.width
            let scaleY = extent.height / work.extent.height
            work = apply("CILanczosScaleTransform", to: work, [
                kCIInputScaleKey: scaleX,
                kCIInputAspectRatioKey: scaleY / scaleX
            ])
            work = work.transformed(by: CGAffineTransform(
                translationX: -work.extent.origin.x,
                y: -work.extent.origin.y))
            work = work.cropped(to: extent)
        }
        // لا حدة أخيرة بعد التصغير بطلب المستخدم: الإخراج يبقى
        // بالمظهر الطبيعي الناعم دون حواف مصطنعة.
        return work.cropped(to: extent)
    }

    /// - Parameter smartDolby: معالجة ذكية بأسلوب Dolby Vision (توسيع مدى ديناميكي
    ///   ورفع ظلال وحماية إضاءات). لا تولّد بيانات Dolby Vision ديناميكية حقيقية؛
    ///   التصدير عندها يكون HDR10/PQ (انظر Exporter).
    /// - Parameter dolbyIntensity: قوة المعالجة الذكية 0...1.
    static func filtered(_ input: CIImage, preset: ColorPreset, adj: Adjustments,
                         smartDolby: Bool = false, dolbyIntensity: Double = 0.7,
                         presetIntensity: Double = 1.0,
                         sceneParams: SceneDolbyParams? = nil,
                         sceneIntensity: Double = 0.8) -> CIImage {
        // حماية من امتدادات فارغة/لانهائية قد تُسقط التصيير.
        let inputExtent = input.extent
        guard inputExtent.width.isFinite, inputExtent.height.isFinite,
              inputExtent.width > 0, inputExtent.height > 0 else { return input }
        var image = input
        // مزج الفلتر مع الأصل حسب قوة الفلتر (0 = بلا أثر، 1 = كامل).
        let pi = clamp(presetIntensity, 0, 1)
        func mix(_ neutral: Double, _ value: Double) -> Double {
            neutral + (value - neutral) * pi
        }
        let pSaturation = mix(1, preset.saturation)
        let pContrast = mix(1, preset.contrast)
        let pBrightness = mix(0, preset.brightness)
        let pTemperature = preset.temperature * pi
        let pVibrance = preset.vibrance * pi
        let pSharpness = preset.sharpness * pi
        let pDehaze = preset.dehaze * pi

        // 1) تقليل التشويش أولًا حتى لا تُضخّم الحدةُ التشويش.
        if adj.denoise > 0.01 {
            image = apply("CINoiseReduction", to: image, [
                "inputNoiseLevel": clamp(adj.denoise * 0.06, 0, 0.1),
                "inputSharpness": 0.35
            ])
        }

        // 2) حرارة اللون: قيمة موجبة = أدفأ.
        let temp = clamp(pTemperature + adj.temperature, -1, 1)
        if abs(temp) > 0.01 {
            let neutral = 6500.0 - temp * 1800.0
            image = apply("CITemperatureAndTint", to: image, [
                "inputNeutral": CIVector(x: neutral, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }

        // 3) إزالة ضبابية تقريبية: رفع التباين العام وخفض السواد قليلًا ورفع التشبع.
        let dehaze = clamp(pDehaze + adj.dehaze, 0, 1.5)
        if dehaze > 0.01 {
            image = apply("CIColorControls", to: image, [
                kCIInputContrastKey: 1.0 + dehaze * 0.16,
                kCIInputSaturationKey: 1.0 + dehaze * 0.10,
                kCIInputBrightnessKey: -dehaze * 0.015
            ])
        }

        // 4) ألوان البريسيت + تشبع المستخدم.
        image = apply("CIColorControls", to: image, [
            kCIInputSaturationKey: clamp(pSaturation * adj.saturation, 0, 2),
            kCIInputContrastKey: clamp(pContrast, 0.5, 1.6),
            kCIInputBrightnessKey: clamp(pBrightness, -0.3, 0.3)
        ])

        if abs(pVibrance) > 0.01 {
            image = apply("CIVibrance", to: image, ["inputAmount": clamp(pVibrance, -1, 1)])
        }

        // 5) ظلال وإضاءات (الفلتر + تعديل المستخدم).
        let totalShadows = clamp(preset.shadows * pi + adj.shadows, -1, 1)
        let totalHighlights = clamp(preset.highlights * pi + adj.highlights, -1, 1)
        if abs(totalShadows) > 0.01 || abs(totalHighlights) > 0.01 {
            image = apply("CIHighlightShadowAdjust", to: image, [
                "inputShadowAmount": totalShadows,
                "inputHighlightAmount": clamp(1.0 + totalHighlights, 0, 2)
            ])
        }

        // 5ب) Fade سينمائي: رفع نقطة السواد.
        let fade = clamp(preset.fade * pi, 0, 1)
        if fade > 0.01 {
            image = apply("CIToneCurve", to: image, [
                "inputPoint0": CIVector(x: 0, y: 0.10 * fade),
                "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.04 * fade),
                "inputPoint2": CIVector(x: 0.5, y: 0.5),
                "inputPoint3": CIVector(x: 0.75, y: 0.75),
                "inputPoint4": CIVector(x: 1, y: 1)
            ])
        }

        // 6) تباين دقيق (Micro-contrast) بقناع غير حاد واسع خفيف.
        if adj.microContrast > 0.01 {
            image = apply("CIUnsharpMask", to: image, [
                kCIInputRadiusKey: 6.0,
                kCIInputIntensityKey: clamp(adj.microContrast * 0.55, 0, 1)
            ])
        }

        // 7) حدة ذكية أخيرًا، بشدة معتدلة لتجنب الهالات.
        let sharp = clamp(pSharpness + adj.sharpness, 0, 1.6) // لا حدة أساسية مضافة؛ الأصلي يبقى كما هو
        if sharp > 0.01 {
            image = apply("CISharpenLuminance", to: image, [
                kCIInputSharpnessKey: clamp(sharp * 0.8, 0, 1.2)
            ])
            image = apply("CIUnsharpMask", to: image, [
                kCIInputRadiusKey: 1.6,
                kCIInputIntensityKey: clamp(sharp * 0.45, 0, 0.9)
            ])
        }

        // 8) معالجة Dolby Vision الذكية: منحنى إضاءة يرفع الظلال ويحمي
        //    الإضاءات العالية، مع تعزيز مدروس للتشبع والحيوية، لمحاكاة
        //    «التصوير الذكي» واسع المدى الديناميكي.
        if smartDolby, sceneParams == nil {
            let i = clamp(dolbyIntensity, 0, 1)
            if i > 0.01 {
                // منحنى S ناعم: رفع الأسود/الظلال وضغط القمم.
                image = apply("CIToneCurve", to: image, [
                    "inputPoint0": CIVector(x: 0, y: 0.02 * i),
                    "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.10 * i),
                    "inputPoint2": CIVector(x: 0.5, y: 0.5 + 0.04 * i),
                    "inputPoint3": CIVector(x: 0.75, y: 0.75 - 0.03 * i),
                    "inputPoint4": CIVector(x: 1, y: 1 - 0.04 * i)
                ])
                image = apply("CIHighlightShadowAdjust", to: image, [
                    "inputShadowAmount": 0.45 * i,
                    "inputHighlightAmount": 1.0 - 0.35 * i,
                    "inputRadius": 0.0
                ])
                image = apply("CIExposureAdjust", to: image, [
                    kCIInputEVKey: 0.18 * i
                ])
                image = apply("CIVibrance", to: image, [
                    "inputAmount": 0.30 * i
                ])
                image = apply("CIColorControls", to: image, [
                    kCIInputSaturationKey: 1.0 + 0.10 * i,
                    kCIInputContrastKey: 1.0 + 0.05 * i,
                    kCIInputBrightnessKey: 0.0
                ])
                // تباين موضعي (وضوح) واسع وخفيف يعطي إحساس المدى الديناميكي
                // دون هالات، ثم حدة أخيرة خفيفة تعوّض إعادة الترميز.
                image = apply("CIUnsharpMask", to: image, [
                    kCIInputRadiusKey: 12.0,
                    kCIInputIntensityKey: 0.30 * i
                ])
                image = apply("CISharpenLuminance", to: image, [
                    kCIInputSharpnessKey: 0.35 * i
                ])
            }
        }

        // 8أ) تحليل المشاهد التكيفي: معاملات مشتقة من إضاءة هذا
        //     المشهد تحديدًا (منعمّة زمنيًا في SceneDolbyAnalyzer).
        //     عند حضورها تحلّ محل منحنى Dolby الذكي الثابت أعلاه
        //     فلا تتضاعف المعالجة؛ انظر شرط smartDolby.
        if let sp = sceneParams {
            let i = clamp(sceneIntensity, 0, 1)
            if i > 0.01 {
                let lift = sp.shadowLift * i
                let protect = sp.highlightProtect * i
                image = apply("CIToneCurve", to: image, [
                    "inputPoint0": CIVector(x: 0, y: 0.03 * lift),
                    "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.12 * lift),
                    "inputPoint2": CIVector(x: 0.5, y: 0.5 + 0.03 * i),
                    "inputPoint3": CIVector(x: 0.75, y: 0.75 - 0.04 * protect),
                    "inputPoint4": CIVector(x: 1, y: 1 - 0.05 * protect)
                ])
                image = apply("CIHighlightShadowAdjust", to: image, [
                    "inputShadowAmount": clamp(0.55 * lift, 0, 1),
                    "inputHighlightAmount": clamp(1.0 - 0.45 * protect, 0, 2),
                    "inputRadius": 0.0
                ])
                if abs(sp.exposureEV) > 0.01 {
                    image = apply("CIExposureAdjust", to: image, [
                        kCIInputEVKey: sp.exposureEV * i
                    ])
                }
                image = apply("CIVibrance", to: image, [
                    "inputAmount": clamp(sp.vibrance * i, -1, 1)
                ])
                image = apply("CIColorControls", to: image, [
                    kCIInputSaturationKey: clamp(1.0 + sp.saturationBoost * i, 0, 2),
                    kCIInputContrastKey: clamp(1.0 + sp.contrast * i, 0.5, 1.6),
                    kCIInputBrightnessKey: 0.0
                ])
                if sp.clarity > 0.01 {
                    image = apply("CIUnsharpMask", to: image, [
                        kCIInputRadiusKey: 12.0,
                        kCIInputIntensityKey: clamp(sp.clarity * i, 0, 1)
                    ])
                }
            }
        }

        // 8ب) توضيح الزوم الذي اختاره المستخدم بنفسه (افتراضي صفر،
        //     فلا يمسّ المعاينة الأصلية). بعد الألوان وDolby وقبل
        //     الحبيبات حتى لا تُحدَّ الحبيبات نفسها.
        if adj.zoomClarify > 0.01 {
            image = zoomClarifyChain(image, strength: adj.zoomClarify)
        }

        // 9) فينييت وحبيبات فيلم حسب الفلتر.
        let vignette = clamp(preset.vignette * pi, 0, 1)
        if vignette > 0.01 {
            image = apply("CIVignette", to: image, [
                kCIInputIntensityKey: vignette * 1.1,
                kCIInputRadiusKey: 1.6
            ])
        }
        let grain = clamp(preset.grain * pi, 0, 1)
        if grain > 0.01, let noise = CIFilter(name: "CIRandomGenerator")?.outputImage {
            var noiseImage = noise.cropped(to: inputExtent)
            noiseImage = apply("CIColorMonochrome", to: noiseImage, [
                kCIInputColorKey: CIColor(red: 0.5, green: 0.5, blue: 0.5),
                kCIInputIntensityKey: 1.0
            ])
            noiseImage = apply("CIColorMatrix", to: noiseImage, [
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: grain * 0.10)
            ])
            image = noiseImage.composited(over: image)
        }

        // بعض الفلاتر توسّع الامتداد (أو تجعله لانهائيًا)؛ القصّ لامتداد
        // الإدخال يمنع تصييرًا ضخمًا/فاشلًا في المعاينة والتصدير.
        return image.cropped(to: inputExtent)
    }

    /// تضمين الإضاءة والألوان في SDR Rec.709 لنسخة تيك توك وكاب كت:
    /// تلك التطبيقات تحوّل HDR/PQ إلى SDR فتخفض السطوع، لذا نطبّق
    /// التحويل بأنفسنا هنا (tone mapping + تعويض سطوع مدروس) ونصدّر
    /// SDR موسومًا 709، فتثبت الإضاءة عند النشر قريبًا مما بالاستديو.
    /// - Parameter sourceIsHDR: إن كان المصدر HDR حقيقيًا نضغط مداه
    ///   أولًا بـ CIToneMapHeadroom (iOS 18+، وبديل يدوي قبله)؛ أما
    ///   المعالجة الذكية من مصدر SDR فمداها ضمن SDR أصلًا، وضغطه
    ///   سيُظلمه، فيكفي تعويض السطوع.
    /// - Parameter intensity: قوة المعالجة الذكية/تحليل المشاهد 0...1.
    static func bakedSocialSDR(_ input: CIImage, intensity: Double,
                               sourceIsHDR: Bool) -> CIImage {
        let extent = input.extent
        guard extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0 else { return input }
        let i = clamp(intensity, 0.35, 1)
        var image = input
        if sourceIsHDR {
            if CIFilter(name: "CIToneMapHeadroom") != nil {
                // مدى مصدر تقريبي لفيديو آيفون HDR/Dolby Vision
                // (قمة ~4 أضعاف أبيض SDR) يُضغط إلى هدف SDR ‏1.0
                // بمنحنى آبل نفسه بدل قصّ القمم أو إظلام الوسطيات.
                image = apply("CIToneMapHeadroom", to: image, [
                    "inputSourceHeadroom": 4.0,
                    "inputTargetHeadroom": 1.0
                ])
            } else {
                // بديل iOS 17: ضغط قمم ورفع ظلال يدويًا.
                image = apply("CIHighlightShadowAdjust", to: image, [
                    "inputShadowAmount": 0.35,
                    "inputHighlightAmount": 0.55,
                    "inputRadius": 0.0
                ])
            }
        }
        // تعويض سطوع: رفع وسطيات بمنحنى ناعم مع انحدار قمم
        // (rolloff) حتى لا تحترق الإضاءات العالية، وتعريض خفيف،
        // وحيوية/تشبع بسيطان يعوّضان بهتان تحويل المنصات.
        image = apply("CIToneCurve", to: image, [
            "inputPoint0": CIVector(x: 0, y: 0.008 * i),
            "inputPoint1": CIVector(x: 0.25, y: 0.25 + 0.045 * i),
            "inputPoint2": CIVector(x: 0.5, y: 0.5 + 0.05 * i),
            "inputPoint3": CIVector(x: 0.75, y: 0.75 + 0.028 * i),
            "inputPoint4": CIVector(x: 1, y: 1 - 0.015 * i)
        ])
        image = apply("CIExposureAdjust", to: image, [
            kCIInputEVKey: 0.10 + 0.12 * i
        ])
        image = apply("CIHighlightShadowAdjust", to: image, [
            "inputShadowAmount": 0.18 * i,
            "inputHighlightAmount": 1.0 - 0.18 * i,
            "inputRadius": 0.0
        ])
        image = apply("CIVibrance", to: image, ["inputAmount": 0.12 * i])
        image = apply("CIColorControls", to: image, [
            kCIInputSaturationKey: 1.0 + 0.03 * i,
            kCIInputContrastKey: 1.0 + 0.02 * i,
            kCIInputBrightnessKey: 0.0
        ])
        // وضوح طبيعي خفيف جدًا (سطوع فقط، بلا تنعيم وبلا حدة
        // مصطنعة أو هالات) يعوّض ما يبتلعه ضغط المنصات عند النشر.
        image = apply("CISharpenLuminance", to: image, [
            "inputSharpness": 0.15
        ])
        return image.cropped(to: extent)
    }

    /// تصيير عنوان نصي كصورة شفافة بحجم الإطار ليُدمج فوق الفيديو عند التصدير.
    static func titleImage(text: String, size: CGSize) -> CIImage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, size.width.isFinite, size.height.isFinite,
              size.width > 10, size.height > 10,
              size.width <= 4096, size.height <= 4096 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let uiImage = renderer.image { _ in
            let fontSize = max(28, size.width * 0.045)
            let font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph,
                .shadow: {
                    let s = NSShadow()
                    s.shadowColor = UIColor.black.withAlphaComponent(0.75)
                    s.shadowBlurRadius = 8
                    s.shadowOffset = CGSize(width: 0, height: 2)
                    return s
                }()
            ]
            let textHeight = fontSize * 2.6
            let rect = CGRect(x: size.width * 0.06,
                              y: size.height - textHeight - size.height * 0.05,
                              width: size.width * 0.88,
                              height: textHeight)
            (trimmed as NSString).draw(in: rect, withAttributes: attrs)
        }
        guard let cg = uiImage.cgImage else { return nil }
        return CIImage(cgImage: cg)
    }
}
