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
    var fade: Double = 0       // 0...1 رفع السواد (طابع فيلم)
    var vignette: Double = 0   // 0...1 تعتيم الحواف
    var grain: Double = 0      // 0...1 حبيبات فيلم
    var shadows: Double = 0    // -1...1
    var highlights: Double = 0 // -1...1

    static let all: [ColorPreset] = [
        ColorPreset(id: "none", name: "بدون فلتر", saturation: 1.00, contrast: 1.00, brightness: 0.00, temperature: 0.00, vibrance: 0.00, sharpness: 0.00, dehaze: 0.00),
        ColorPreset(id: "authentic", name: "أصيل", saturation: 0.92, contrast: 1.10, brightness: -0.01, temperature: 0.06, vibrance: 0.04, sharpness: 0.50, dehaze: 0.35, vignette: 0.25),
        ColorPreset(id: "vivid-pro", name: "حيوي احترافي", saturation: 1.16, contrast: 1.12, brightness: 0.01, temperature: 0.03, vibrance: 0.38, sharpness: 0.60, dehaze: 0.50),
        ColorPreset(id: "vivid", name: "حيوي", saturation: 1.18, contrast: 1.10, brightness: 0.01, temperature: 0.04, vibrance: 0.35, sharpness: 0.55, dehaze: 0.45),
        ColorPreset(id: "cinematic", name: "سينمائي", saturation: 0.84, contrast: 1.16, brightness: -0.02, temperature: -0.05, vibrance: 0.02, sharpness: 0.38, dehaze: 0.25, fade: 0.18, vignette: 0.45, grain: 0.25, shadows: 0.10, highlights: -0.15),
        ColorPreset(id: "teal-orange", name: "أزرق وبرتقالي", saturation: 1.05, contrast: 1.14, brightness: 0.00, temperature: -0.14, vibrance: 0.22, sharpness: 0.45, dehaze: 0.35, vignette: 0.35, shadows: 0.08, highlights: -0.10),
        ColorPreset(id: "portrait", name: "بورتريه وبشرة", saturation: 0.97, contrast: 1.02, brightness: 0.025, temperature: 0.10, vibrance: 0.06, sharpness: 0.22, dehaze: 0.12, fade: 0.10, shadows: 0.18, highlights: -0.12),
        ColorPreset(id: "soft", name: "ناعم حالم", saturation: 0.94, contrast: 0.98, brightness: 0.035, temperature: 0.08, vibrance: 0.05, sharpness: 0.15, dehaze: 0.05, fade: 0.30, shadows: 0.22, highlights: -0.18),
        ColorPreset(id: "nature", name: "طبيعة", saturation: 1.14, contrast: 1.10, brightness: 0.01, temperature: -0.03, vibrance: 0.42, sharpness: 0.60, dehaze: 0.55),
        ColorPreset(id: "travel", name: "سفر", saturation: 1.12, contrast: 1.08, brightness: 0.02, temperature: 0.02, vibrance: 0.34, sharpness: 0.55, dehaze: 0.60),
        ColorPreset(id: "food", name: "طعام", saturation: 1.15, contrast: 1.07, brightness: 0.02, temperature: 0.14, vibrance: 0.30, sharpness: 0.55, dehaze: 0.30),
        ColorPreset(id: "warm", name: "غروب دافئ", saturation: 1.10, contrast: 1.06, brightness: 0.015, temperature: 0.32, vibrance: 0.25, sharpness: 0.40, dehaze: 0.25, fade: 0.12, vignette: 0.30),
        ColorPreset(id: "cool", name: "بارد", saturation: 0.96, contrast: 1.08, brightness: 0.01, temperature: -0.30, vibrance: 0.10, sharpness: 0.45, dehaze: 0.40),
        ColorPreset(id: "night", name: "ليلي", saturation: 1.04, contrast: 1.08, brightness: 0.035, temperature: -0.10, vibrance: 0.14, sharpness: 0.42, dehaze: 0.55, shadows: 0.30, highlights: -0.25),
        ColorPreset(id: "vintage", name: "فينتاج", saturation: 0.82, contrast: 1.02, brightness: 0.02, temperature: 0.20, vibrance: -0.05, sharpness: 0.25, dehaze: 0.05, fade: 0.45, vignette: 0.50, grain: 0.55),
        ColorPreset(id: "mono", name: "أبيض وأسود", saturation: 0.00, contrast: 1.18, brightness: 0.00, temperature: 0.00, vibrance: 0.00, sharpness: 0.50, dehaze: 0.35, fade: 0.10, vignette: 0.40, grain: 0.30),
        ColorPreset(id: "natural", name: "طبيعي", saturation: 1.00, contrast: 1.00, brightness: 0.00, temperature: 0.00, vibrance: 0.00, sharpness: 0.32, dehaze: 0.10)
    ]
}

/// تعديلات يدوية فوق البريسيت. القيم الافتراضية محايدة تقريبًا.
struct Adjustments: Equatable {
    var sharpness: Double = 0.0      // 0...1 إضافية
    var dehaze: Double = 0.0         // 0...1 إضافية
    var microContrast: Double = 0.0  // 0...1
    var saturation: Double = 1.0     // 0.5...1.5 مضاعف
    var temperature: Double = 0.0    // -1...1
    var shadows: Double = 0.0        // -1...1
    var highlights: Double = 0.0     // -1...1
    var denoise: Double = 0.0       // 0...1
    /// توضيح غواشة الزوم الرقمي 0...1. افتراضي صفر: المعاينة أصلية
    /// كما هي، ولا يظهر أثره إلا إذا حرّكه المستخدم بنفسه.
    var zoomClarify: Double = 0.0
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

/// دقة التصدير المفلتر. الافتراضي 1080p (مسار المستخدم: مصدر 4K
/// يُصدَّر 1080p60)، مع بقاء الأصلية و720p خيارين، وحدود ذكية حسب
/// معدل الإطارات عند الضرورة لحماية الذاكرة.
enum ExportQuality: String, CaseIterable, Identifiable {
    case original = "الأصلية"
    case fullHD = "1080p"
    case hd720 = "720p"
    var id: String { rawValue }
    var maxSide: CGFloat {
        switch self {
        case .hd720: return 1280
        case .fullHD: return 1920
        case .original: return 3840
        }
    }
    /// سقف عدد البكسلات حتى تخرج النسب المقصوصة (9:16/1:1) بدقة
    /// كاملة مثل 1080×1920 و1440×1440 بدل أبعاد صغيرة مغوّشة.
    var maxPixels: CGFloat {
        switch self {
        case .hd720: return 921_600
        case .fullHD: return 2_073_600
        case .original: return 8_294_400
        }
    }
}
