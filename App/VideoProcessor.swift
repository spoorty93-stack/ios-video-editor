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

    private static func clamp(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
        min(max(v, lo), hi)
    }

    private static func apply(_ name: String, to image: CIImage, _ values: [String: Any]) -> CIImage {
        guard let filter = CIFilter(name: name) else { return image }
        filter.setValue(image, forKey: kCIInputImageKey)
        for (key, value) in values { filter.setValue(value, forKey: key) }
        return filter.outputImage ?? image
    }

    static func filtered(_ input: CIImage, preset: ColorPreset, adj: Adjustments) -> CIImage {
        var image = input

        // 1) تقليل التشويش أولًا حتى لا تُضخّم الحدةُ التشويش.
        if adj.denoise > 0.01 {
            image = apply("CINoiseReduction", to: image, [
                "inputNoiseLevel": clamp(adj.denoise * 0.06, 0, 0.1),
                "inputSharpness": 0.35
            ])
        }

        // 2) حرارة اللون: قيمة موجبة = أدفأ.
        let temp = clamp(preset.temperature + adj.temperature, -1, 1)
        if abs(temp) > 0.01 {
            let neutral = 6500.0 - temp * 1800.0
            image = apply("CITemperatureAndTint", to: image, [
                "inputNeutral": CIVector(x: neutral, y: 0),
                "inputTargetNeutral": CIVector(x: 6500, y: 0)
            ])
        }

        // 3) إزالة ضبابية تقريبية: رفع التباين العام وخفض السواد قليلًا ورفع التشبع.
        let dehaze = clamp(preset.dehaze + adj.dehaze, 0, 1.5)
        if dehaze > 0.01 {
            image = apply("CIColorControls", to: image, [
                kCIInputContrastKey: 1.0 + dehaze * 0.16,
                kCIInputSaturationKey: 1.0 + dehaze * 0.10,
                kCIInputBrightnessKey: -dehaze * 0.015
            ])
        }

        // 4) ألوان البريسيت + تشبع المستخدم.
        image = apply("CIColorControls", to: image, [
            kCIInputSaturationKey: clamp(preset.saturation * adj.saturation, 0, 2),
            kCIInputContrastKey: clamp(preset.contrast, 0.5, 1.6),
            kCIInputBrightnessKey: clamp(preset.brightness, -0.3, 0.3)
        ])

        if abs(preset.vibrance) > 0.01 {
            image = apply("CIVibrance", to: image, ["inputAmount": clamp(preset.vibrance, -1, 1)])
        }

        // 5) ظلال وإضاءات.
        if abs(adj.shadows) > 0.01 || abs(adj.highlights) > 0.01 {
            image = apply("CIHighlightShadowAdjust", to: image, [
                "inputShadowAmount": clamp(adj.shadows, -1, 1),
                "inputHighlightAmount": clamp(1.0 + adj.highlights, 0, 2)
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
        let sharp = clamp(preset.sharpness + adj.sharpness, 0, 1.6)
        if sharp > 0.01 {
            image = apply("CISharpenLuminance", to: image, [
                kCIInputSharpnessKey: clamp(sharp * 0.8, 0, 1.2)
            ])
            image = apply("CIUnsharpMask", to: image, [
                kCIInputRadiusKey: 1.6,
                kCIInputIntensityKey: clamp(sharp * 0.45, 0, 0.9)
            ])
        }

        return image
    }

    /// تصيير عنوان نصي كصورة شفافة بحجم الإطار ليُدمج فوق الفيديو عند التصدير.
    static func titleImage(text: String, size: CGSize) -> CIImage? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, size.width > 10, size.height > 10 else { return nil }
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
