import Foundation
import CoreGraphics

/// وصف مصدر الفيديو بعد فحصه.
struct SourceInfo {
    var width: Int = 0
    var height: Int = 0
    var fps: Double = 0
    var duration: Double = 0
    var isHDR: Bool = false
    var isDolbyVision: Bool = false
    var codec: String = "—"
    var transferFunction: String = "SDR"

    var summary: String {
        let fpsText = fps > 0 ? String(format: "%.0f fps", fps) : "fps غير معروف"
        let hdrText = isDolbyVision ? "Dolby Vision" : (isHDR ? "HDR" : "SDR")
        return "\(width)×\(height) • \(fpsText) • \(codec) • \(hdrText)"
    }
}

/// بريسيت لوني وصفي، مستوحى من طابع كاميرات احترافية دون استخدام علامات تجارية.
struct ColorPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let saturation: Double
    let contrast: Double
    let brightness: Double
    let temperature: Double   // -1...1
    let vibrance: Double
    let sharpness: Double
    let dehaze: Double

    static let all: [ColorPreset] = [
        ColorPreset(id: "authentic", name: "أصيل", saturation: 0.92, contrast: 1.08, brightness: -0.01, temperature: 0.08, vibrance: 0.05, sharpness: 0.45, dehaze: 0.35),
        ColorPreset(id: "vivid", name: "حيوي", saturation: 1.18, contrast: 1.10, brightness: 0.01, temperature: 0.04, vibrance: 0.35, sharpness: 0.55, dehaze: 0.45),
        ColorPreset(id: "cinematic", name: "سينمائي", saturation: 0.85, contrast: 1.14, brightness: -0.02, temperature: -0.06, vibrance: 0.02, sharpness: 0.35, dehaze: 0.25),
        ColorPreset(id: "night", name: "ليلي", saturation: 1.02, contrast: 1.06, brightness: 0.03, temperature: -0.10, vibrance: 0.12, sharpness: 0.40, dehaze: 0.55),
        ColorPreset(id: "portrait", name: "بورتريه", saturation: 0.98, contrast: 1.03, brightness: 0.02, temperature: 0.10, vibrance: 0.08, sharpness: 0.25, dehaze: 0.15),
        ColorPreset(id: "natural", name: "طبيعي", saturation: 1.00, contrast: 1.00, brightness: 0.00, temperature: 0.00, vibrance: 0.00, sharpness: 0.30, dehaze: 0.10)
    ]
}

/// تعديلات يدوية فوق البريسيت. القيم الافتراضية محايدة تقريبًا.
struct Adjustments: Equatable {
    var sharpness: Double = 0.0      // 0...1 إضافية
    var dehaze: Double = 0.0         // 0...1 إضافية
    var microContrast: Double = 0.3  // 0...1
    var saturation: Double = 1.0     // 0.5...1.5 مضاعف
    var temperature: Double = 0.0    // -1...1
    var shadows: Double = 0.0        // -1...1
    var highlights: Double = 0.0     // -1...1
    var denoise: Double = 0.25       // 0...1
}

enum AspectChoice: String, CaseIterable, Identifiable {
    case original = "أصلي"
    case vertical = "9:16"
    case wide = "16:9"
    case square = "1:1"
    var id: String { rawValue }

    /// نسبة العرض إلى الارتفاع، nil للأصلي.
    var ratio: CGFloat? {
        switch self {
        case .original: return nil
        case .vertical: return 9.0 / 16.0
        case .wide: return 16.0 / 9.0
        case .square: return 1.0
        }
    }
}

/// قالب جاهز: بريسيت + نسبة أبعاد + عنوان مقترح.
struct Template: Identifiable {
    let id: String
    let name: String
    let presetID: String
    let aspect: AspectChoice
    let suggestedTitle: String

    static let all: [Template] = [
        Template(id: "reels-vivid", name: "ريلز حيوي", presetID: "vivid", aspect: .vertical, suggestedTitle: "لحظة تستحق المشاهدة"),
        Template(id: "cinema-wide", name: "فيلم قصير", presetID: "cinematic", aspect: .wide, suggestedTitle: "مشهد من يومي"),
        Template(id: "night-city", name: "مدينة ليلية", presetID: "night", aspect: .vertical, suggestedTitle: "أضواء المدينة"),
        Template(id: "portrait-soft", name: "بورتريه ناعم", presetID: "portrait", aspect: .vertical, suggestedTitle: ""),
        Template(id: "authentic-square", name: "أصيل مربع", presetID: "authentic", aspect: .square, suggestedTitle: "على طبيعته")
    ]
}

/// دقة التصدير المفلتر. الافتراضي 1080p آمن للذاكرة على أجهزة مثل
/// iPhone 11 Pro Max؛ الأصلية متاحة بحذر وبحدود حسب معدل الإطارات.
enum ExportQuality: String, CaseIterable, Identifiable {
    case hd720 = "720p"
    case fullHD = "1080p"
    case original = "الأصلية"
    var id: String { rawValue }
    var maxSide: CGFloat {
        switch self {
        case .hd720: return 1280
        case .fullHD: return 1920
        case .original: return 3840
        }
    }
}
