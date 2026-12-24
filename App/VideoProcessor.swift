import Foundation
import CoreImage
import Metal
import UIKit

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

    /// إعادة بناء تفاصيل متقدمة عند التصدير فقط (أبطأ، وتُسمّى في
    /// الواجهة بصدق «توضيح متقدم» لا نموذج ذكاء اصطناعي):
    /// تكبير Lanczos داخلي 1.5×، ثم توضيح زوم متعدد المقاييس ومرور
    /// فكّ التفاف تقريبي (deconvolution) ثانٍ على الدقة الأعلى، ثم
    /// تصغير Lanczos إلى دقة الإخراج وحدة أخيرة خفيفة. العمل على دقة
    /// أعلى يجعل الحدة أنظف وبهالات أقل من التوضيح المباشر، لكنه لا
    /// يخترع تفاصيل حقيقية لم تلتقطها الكاميرا.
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
        work = zoomClarifyChain(work, strength: s, radiusScale: Double(factor))
        // مرور فكّ التفاف تقريبي ثانٍ بأنصاف أقطار صغيرة على الدقة
        // الأعلى: يعاكس انتشار الغواشة دون دفع الهالات بقوة.
        work = apply("CIUnsharpMask", to: work, [
            kCIInputRadiusKey: 1.3 * Double(factor),
            kCIInputIntensityKey: 0.40 * s
        ]).cropped(to: work.extent)
        work = apply("CISharpenLuminance", to: work, [
            kCIInputSharpnessKey: 0.35 * s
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
        // حدة أخيرة خفيفة بعد التصغير لتعويض تنعيم Lanczos.
        work = apply("CIUnsharpMask", to: work, [
            kCIInputRadiusKey: 1.0,
            kCIInputIntensityKey: 0.20 * s
        ])
        return work.cropped(to: extent)
    }

    /// - Parameter smartDolby: معالجة ذكية بأسلوب Dolby Vision (توسيع مدى ديناميكي
    ///   ورفع ظلال وحماية إضاءات). لا تولّد بيانات Dolby Vision ديناميكية حقيقية؛
    ///   التصدير عندها يكون HDR10/PQ (انظر Exporter).
    /// - Parameter dolbyIntensity: قوة المعالجة الذكية 0...1.
    static func filtered(_ input: CIImage, preset: ColorPreset, adj: Adjustments,
                         smartDolby: Bool = false, dolbyIntensity: Double = 0.7,
                         presetIntensity: Double = 1.0) -> CIImage {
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
        if smartDolby {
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
