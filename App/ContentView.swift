import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import AVFoundation
import UIKit

/// أدوات الشريط السفلي على طراز CapCut.
enum EditorTool: String, CaseIterable, Identifiable {
    case edit = "تحرير"
    case audio = "صوت"
    case text = "نص"
    case filters = "فلاتر"
    case templates = "قالب"
    case export = "تصدير"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .edit: return "scissors"
        case .audio: return "music.note"
        case .text: return "textformat"
        case .filters: return "camera.filters"
        case .templates: return "square.grid.2x2"
        case .export: return "square.and.arrow.up"
        }
    }
}

/// طبقة المشغّل الأساسية: تعرض الفيديو دائمًا بالاتجاه الصحيح،
/// حتى لو تأخر/فشل استخراج الإطار المفلتر فوقها.
struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer?
    var gravity: AVLayerVideoGravity = .resizeAspect

    final class PlayerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer {
            // layerClass مضمون أعلاه.
            return layer as! AVPlayerLayer
        }
        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
            playerLayer.backgroundColor = UIColor.black.cgColor
        }
        required init?(coder: NSCoder) {
            super.init(coder: coder)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspect
        }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let view = PlayerUIView()
        view.playerLayer.player = player
        return view
    }

    func updateUIView(_ view: PlayerUIView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
        view.playerLayer.videoGravity = gravity
    }
}

struct ContentView: View {
    @StateObject private var vm = EditorViewModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showVideoImporter = false
    @State private var showAudioImporter = false
    @State private var selectedTool: EditorTool = .edit
    @State private var scrubTime: Double?
    @State private var showWelcome = true
    @Environment(\.openURL) private var openURL

    private let accent = Color(red: 0.0, green: 0.83, blue: 0.72)
    private let panelColor = Color(red: 0.07, green: 0.07, blue: 0.09)
    private let barColor = Color(red: 0.05, green: 0.05, blue: 0.07)

    var body: some View {
        GeometryReader { geo in
            // تخطيط ملء الشاشة محسوب من حجم الشاشة الفعلي.
            // بطلب المستخدم المعاينة أصغر ومرفوعة للأعلى، ولوحة
            // الأدوات أطول حتى تظهر خيارات أكثر بالأسفل دون تمرير.
            // المعاينة تبقى بنسبة الإخراج الفعلية مع شارة الأبعاد.
            let panelHeight = min(248, max(196, geo.size.height * 0.28))
            let chromeHeight: CGFloat = 44 + 80 + panelHeight + 20 + 58
            let previewHeight = vm.sourceURL == nil
                ? max(260, geo.size.height - 44 - 20 - 58)
                : max(220, geo.size.height - chromeHeight)

            VStack(spacing: 0) {
                topBar
                    .frame(height: 44)
                previewArea
                    .frame(width: geo.size.width, height: previewHeight)
                if vm.sourceURL != nil {
                    transportAndTimeline
                        .frame(height: 80)
                    toolPanel
                        .frame(height: panelHeight)
                }
                statusLine
                    .frame(height: 20)
                bottomToolbar
                    .frame(height: 58)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .overlay {
            if showWelcome { welcomeOverlay }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .environment(\.layoutDirection, .rightToLeft)
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let movie = try? await newItem.loadTransferable(type: PickedMovie.self) {
                    vm.loadVideo(url: movie.url)
                } else {
                    vm.statusMessage = "تعذّر تحميل الفيديو من الصور. قد يكون في iCloud؛ جرّب تنزيله أولًا أو استورده من الملفات."
                }
            }
        }
        .fileImporter(isPresented: $showVideoImporter,
                      allowedContentTypes: [.movie, .video]) { result in
            handleImport(result) { vm.loadVideo(url: $0) }
        }
        .fileImporter(isPresented: $showAudioImporter,
                      allowedContentTypes: [.audio]) { result in
            handleImport(result) { vm.loadAudio(url: $0) }
        }
        .sheet(isPresented: $vm.showShare) {
            if let url = vm.exportedURL {
                ShareSheet(items: [url])
            }
        }
    }

    /// واجهة ترحيب احترافية عند فتح التطبيق، قابلة للإغلاق فورًا،
    /// مع رابط تليكرام للاستفسار.
    private var welcomeOverlay: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.02, green: 0.05, blue: 0.08),
                                    Color(red: 0.0, green: 0.16, blue: 0.15),
                                    Color.black],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                Spacer()
                Image(systemName: "film.stack.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(accent)
                Text("محرر الفيديو الاحترافي")
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                Text("مونتاج عربي بجودة سينمائية: فلاتر احترافية، Dolby Vision ذكي، وتوضيح زوم بالذكاء الاصطناعي")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
                Spacer()
                VStack(spacing: 12) {
                    Text("للاستفسار عن التطبيق أكثر يرجى مراسلتي على التليكرام")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    Button {
                        if let url = URL(string: "https://t.me/dr_spoorty") {
                            openURL(url)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "paperplane.fill")
                            Text("@dr_spoorty")
                                .font(.headline)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color(red: 0.16, green: 0.65, blue: 0.95))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                    }
                    Button {
                        withAnimation(.easeOut(duration: 0.25)) {
                            showWelcome = false
                        }
                    } label: {
                        Text("ابدأ التحرير")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(accent)
                            .foregroundStyle(.black)
                            .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 36)
            }
        }
        .environment(\.layoutDirection, .rightToLeft)
        .transition(.opacity)
    }

    private func handleImport(_ result: Result<URL, Error>, action: (URL) -> Void) {
        switch result {
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("import-\(UUID().uuidString)-\(url.lastPathComponent)")
            do {
                try FileManager.default.copyItem(at: url, to: dest)
                action(dest)
            } catch {
                vm.statusMessage = "تعذّر استيراد الملف: \(error.localizedDescription)"
            }
        case .failure(let error):
            vm.statusMessage = "أُلغي الاستيراد أو فشل: \(error.localizedDescription)"
        }
    }

    // MARK: - الشريط العلوي

    private var topBar: some View {
        HStack(spacing: 14) {
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(accent)
            }
            Button { showVideoImporter = true } label: {
                Image(systemName: "folder")
                    .font(.system(size: 20))
                    .foregroundStyle(.white)
            }
            Spacer()
            VStack(spacing: 0) {
                Text("محرر الفيديو").font(.headline)
                if vm.sourceURL != nil {
                    Text(vm.sourceInfo.summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button { selectedTool = .export } label: {
                Text("تصدير")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 18).padding(.vertical, 8)
                    .background(vm.sourceURL == nil || vm.isExporting
                                ? Color(white: 0.25) : accent)
                    .foregroundStyle(.black)
                    .clipShape(Capsule())
            }
            .disabled(vm.sourceURL == nil || vm.isExporting)
        }
        .padding(.horizontal, 14)
        .background(barColor)
    }

    // MARK: - المعاينة

    /// الإطار المفلتر يُعرض فقط إن كان حديثًا؛ وإلا تظهر طبقة المشغّل الأساسية.
    private var filteredFrameIsFresh: Bool {
        guard vm.preview.frame != nil, vm.preview.frameTime >= 0 else { return false }
        if vm.isExporting { return true }
        if vm.preview.isPlaying {
            return abs(vm.preview.frameTime - vm.preview.currentTime) < 0.5
        }
        return abs(vm.preview.frameTime - vm.preview.currentTime) < 0.75
    }

    /// نسبة إطار المعاينة = نسبة الإخراج الفعلية، فما يراه المستخدم
    /// هو ما سيُحفظ (أصلي افتراضيًا، لا مربع).
    private var previewRatio: CGFloat {
        if let ratio = vm.aspect.ratio { return ratio }
        guard vm.sourceInfo.width > 0, vm.sourceInfo.height > 0 else { return 9.0 / 16.0 }
        return CGFloat(vm.sourceInfo.width) / CGFloat(vm.sourceInfo.height)
    }

    private var previewArea: some View {
        GeometryReader { geo in
            let ratio = previewRatio
            let innerW = min(geo.size.width, geo.size.height * ratio)
            let innerH = innerW / ratio
            // المعاينة ملتصقة بالأعلى داخل منطقتها الأصغر.
            ZStack(alignment: .top) {
                Color.black
                // الأساس: الفيديو الأصلي كما هو عبر AVPlayerLayer،
                // داخل إطار بنسبة الإخراج. عند نسبة مقصوصة يملأ الإطار
                // (قصّ مركزي مطابق للتصدير)، وعند الأصلي يعرض كاملًا.
                PlayerLayerView(player: vm.preview.player,
                                gravity: vm.aspect == .original
                                    ? .resizeAspect : .resizeAspectFill)
                    .frame(width: innerW, height: innerH)
                    .clipped()
                    .overlay(
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(Color.white.opacity(0.18), lineWidth: 1)
                            .frame(width: innerW, height: innerH)
                    )
                // إطار الفلتر فقط عند اختيار المستخدم تعديلًا فعليًا.
                if filteredFrameIsFresh, let frame = vm.preview.frame {
                    Image(uiImage: frame)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .frame(width: innerW, height: innerH)
                        .clipped()
                }
                if vm.sourceURL == nil {
                    emptyState
                        .frame(width: geo.size.width, height: geo.size.height)
                } else if vm.preview.player == nil, !vm.isExporting, vm.preview.frame == nil {
                    VStack(spacing: 8) {
                        ProgressView()
                        Text("جارٍ تحميل المعاينة…").foregroundStyle(.secondary)
                    }
                    .frame(width: innerW, height: innerH)
                }
                VStack {
                    HStack(spacing: 8) {
                        if vm.sceneDolby {
                            chip("Dolby Vision تحليل المشاهد", color: accent)
                        }
                        if vm.smartDolby {
                            chip("Dolby Vision ذكي", color: accent)
                        }
                        if vm.socialSDRExport {
                            chip("تيك توك وكاب كت SDR", color: accent)
                        }
                        if vm.preserveOriginal {
                            chip("حفاظ على الأصلي", color: .orange)
                        }
                        if vm.adjustments.zoomClarify > 0.01 {
                            chip("توضيح زوم", color: accent)
                        }
                        Spacer()
                        if vm.sourceURL != nil, !vm.exportResolutionText.isEmpty {
                            chip(vm.exportResolutionText, color: .white)
                        }
                    }
                    Spacer()
                    if !vm.title.trimmingCharacters(in: .whitespaces).isEmpty, !vm.isExporting {
                        Text(vm.title)
                            .font(.headline.bold())
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.8), radius: 6, y: 2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 14)
                    }
                }
                .padding(10)
                .frame(width: geo.size.width, height: innerH)
                if vm.isExporting {
                    Color.black.opacity(0.45)
                    VStack(spacing: 10) {
                        Spacer()
                        ProgressView(value: min(max(vm.exportProgress, 0), 1))
                            .progressViewStyle(.circular)
                            .tint(accent)
                            .scaleEffect(1.4)
                        Text(String(format: "جارٍ التصدير… %.0f%%", vm.exportProgress * 100))
                            .font(.subheadline.bold())
                        Text("يمكنك الخروج؛ سيحاول إكمال التصدير بالخلفية وإشعارك")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .clipped()
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.black.opacity(0.55))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "film.stack")
                .font(.system(size: 52))
                .foregroundStyle(accent)
            Text("اختر فيديو للبدء")
                .font(.title3.bold())
            Text("معاينة كاملة الشاشة، ألوان احترافية،\nوتصدير بمعدل إطارات ثابت")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack(spacing: 12) {
                PhotosPicker(selection: $pickerItem, matching: .videos) {
                    Label("من الصور", systemImage: "photo.on.rectangle")
                        .font(.headline)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(accent)
                        .foregroundStyle(.black)
                        .clipShape(Capsule())
                }
                Button { showVideoImporter = true } label: {
                    Label("من الملفات", systemImage: "folder")
                        .font(.headline)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(Color(white: 0.16))
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
            }
        }
        .padding(24)
    }

    // MARK: - التشغيل والقص

    private var safeDuration: Double {
        let d = vm.sourceInfo.duration
        return d.isFinite && d > 0.1 ? d : 0.1
    }

    private var transportAndTimeline: some View {
        VStack(spacing: 2) {
            HStack(spacing: 10) {
                Button { vm.preview.playPause() } label: {
                    Image(systemName: vm.preview.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 36))
                        .foregroundStyle(accent)
                }
                .disabled(vm.isExporting)
                Text(String(format: "%.1f", scrubTime ?? vm.preview.currentTime))
                    .font(.caption.monospacedDigit())
                    .frame(width: 36)
                Slider(value: Binding(
                    get: { min(max(scrubTime ?? vm.preview.currentTime, 0), safeDuration) },
                    set: { scrubTime = $0 }
                ), in: 0...safeDuration) { editing in
                    if !editing, let t = scrubTime {
                        vm.preview.seek(to: t)
                        scrubTime = nil
                    }
                }
                .tint(accent)
                Text(String(format: "%.1f", safeDuration))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 36)
            }
            HStack(spacing: 10) {
                Text("البداية").font(.caption2).foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { min(vm.trimStart, safeDuration) },
                    set: { vm.trimStart = min($0, max(0, vm.trimEnd - 0.2)) }
                ), in: 0...safeDuration)
                .tint(.white)
                Text("النهاية").font(.caption2).foregroundStyle(.secondary)
                Slider(value: Binding(
                    get: { min(max(vm.trimEnd, 0), safeDuration) },
                    set: { vm.trimEnd = max($0, min(safeDuration, vm.trimStart + 0.2)) }
                ), in: 0...safeDuration)
                .tint(.white)
            }
            HStack {
                Text(String(format: "قص %.1f ← %.1f ث", vm.trimStart, vm.trimEnd))
                Spacer()
                Text(String(format: "الإخراج %.1f ث • %.2f×",
                            max(0, vm.trimEnd - vm.trimStart) / max(0.1, vm.speed), vm.speed))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(barColor)
    }

    // MARK: - لوحة الأدوات

    @ViewBuilder
    private var toolPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                switch selectedTool {
                case .edit: editPanel
                case .audio: audioPanel
                case .text: textPanel
                case .filters: filtersPanel
                case .templates: templatesPanel
                case .export: exportPanel
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .background(panelColor)
    }

    private var editPanel: some View {
        Group {
            sliderRow(title: "توضيح الزوم", value: $vm.adjustments.zoomClarify, range: 0...1)
            Text("يعالج غواشة الزوم الرقمي أثناء التصوير: حدة متعددة المقاييس وتباين دقيق وإزالة ضباب، دون تنعيم. صفر = الفيديو الأصلي كما هو. ولتوضيح طبيعي دون حدة زائدة فعّل «توضيح زوم طبيعي عند التصدير» من لوحة التصدير.")
                .font(.caption2).foregroundStyle(.secondary)
            sliderRow(title: "سرعة التشغيل", value: $vm.speed, range: 0.25...3.0, format: "%.2f×")
            Text("نسبة الأبعاد").font(.subheadline)
            Picker("نسبة الأبعاد", selection: $vm.aspect) {
                ForEach(AspectChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            Text("قصّ البداية والنهاية من الشريط أسفل المعاينة مباشرة.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var audioPanel: some View {
        Group {
            Button { showAudioImporter = true } label: {
                Label(vm.audioURL == nil ? "استيراد صوت من الملفات" : "تغيير الصوت المستورد",
                      systemImage: "square.and.arrow.down")
            }
            if vm.audioURL != nil {
                Text(vm.audioName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                sliderRow(title: "مستوى الصوت المستورد", value: $vm.audioVolume, range: 0...1.5)
                Button(role: .destructive) {
                    vm.audioURL = nil
                    vm.audioName = ""
                } label: {
                    Label("إزالة الصوت المستورد", systemImage: "trash").font(.caption)
                }
            }
            Toggle("كتم صوت الفيديو الأصلي", isOn: $vm.muteOriginal)
            Text("استورد أي ملف صوتي محفوظ على جهازك. الاستيراد المباشر من مكتبات تطبيقات أخرى غير متاح بسبب قيود الحقوق.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var textPanel: some View {
        Group {
            TextField("نص عنوان يُحرق في الفيديو (اختياري)", text: $vm.title)
                .textFieldStyle(.roundedBorder)
            Text("يظهر النص أسفل الإطار في المعاينة والفيديو المصدَّر. اتركه فارغًا لعدم إضافة نص.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var filtersPanel: some View {
        Group {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ColorPreset.all) { preset in
                        Button { vm.preset = preset } label: {
                            Text(preset.name)
                                .font(.subheadline.bold())
                                .padding(.horizontal, 18).padding(.vertical, 10)
                                .background(vm.preset.id == preset.id
                                            ? accent : Color(white: 0.16))
                                .foregroundStyle(vm.preset.id == preset.id ? .black : .white)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
            sliderRow(title: "قوة الفلتر", value: $vm.presetIntensity, range: 0...1)
            sliderRow(title: "حدة إضافية", value: $vm.adjustments.sharpness, range: 0...1)
            sliderRow(title: "إزالة ضبابية", value: $vm.adjustments.dehaze, range: 0...1)
            sliderRow(title: "تباين دقيق", value: $vm.adjustments.microContrast, range: 0...1)
            sliderRow(title: "تشبع", value: $vm.adjustments.saturation, range: 0.5...1.5)
            sliderRow(title: "حرارة اللون", value: $vm.adjustments.temperature, range: -1...1)
            sliderRow(title: "الظلال", value: $vm.adjustments.shadows, range: -1...1)
            sliderRow(title: "الإضاءات", value: $vm.adjustments.highlights, range: -1...1)
            sliderRow(title: "تقليل تشويش", value: $vm.adjustments.denoise, range: 0...1)
            Button("إعادة تعيين التعديلات") { vm.adjustments = Adjustments() }
                .font(.caption)
        }
    }

    private var templatesPanel: some View {
        Group {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Template.all) { template in
                        Button { vm.applyTemplate(template) } label: {
                            VStack(spacing: 4) {
                                Image(systemName: "wand.and.stars")
                                Text(template.name).font(.caption.bold())
                                Text(template.aspect.rawValue).font(.caption2)
                            }
                            .padding(12)
                            .background(Color(white: 0.16))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
            }
            Text("القالب يطبّق طابع الألوان ونسبة الأبعاد وعنوانًا مقترحًا دفعة واحدة، ويمكنك تعديلها بعدها.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var exportPanel: some View {
        Group {
            Text("الدقة").font(.subheadline)
            Picker("الدقة", selection: $vm.exportQuality) {
                ForEach(ExportQuality.allCases) { quality in
                    Text(quality.rawValue).tag(quality)
                }
            }
            .pickerStyle(.segmented)
            Text("الافتراضي 1080p بمعدل 60 إطارًا ثابتًا، وهو الأنسب لمصدر 4K: تصغير عالي الجودة وبتريت عالٍ وحفظ تلقائي في الاستديو. «الأصلية» تحافظ على الدقة كاملة (حتى 4K) لكنها أثقل وأبطأ، و720p لملف أصغر. عند 120 إطارًا تُحدّ الدقة تلقائيًا لحماية الذاكرة.")
                .font(.caption2).foregroundStyle(.secondary)
            if !vm.exportResolutionText.isEmpty {
                Text(vm.exportResolutionText)
                    .font(.caption.bold()).foregroundStyle(accent)
            }

            Text("معدل الإطارات الثابت").font(.subheadline)
            Picker("معدل الإطارات الثابت", selection: $vm.fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
                Text("120 fps").tag(120)
            }
            .pickerStyle(.segmented)
            Text("يُصدَّر HEVC بمعدل إطارات ثابت CFR. اختيار 120 لا يخلق حركة جديدة إن كان المصدر أقل؛ سيكرر الإطارات لملء المعدل.")
                .font(.caption2).foregroundStyle(.secondary)

            Toggle("Dolby Vision ذكي (HDR)", isOn: $vm.smartDolby)
            if vm.smartDolby {
                sliderRow(title: "قوة المعالجة الذكية", value: $vm.dolbyIntensity, range: 0...1)
                Text("معالجة ذكية بأسلوب Dolby Vision: رفع الظلال، حماية الإضاءات، وتوسيع المدى الديناميكي والألوان، ثم تصدير HDR10 بصيغة HEVC Main10 ‏BT.2020/PQ حتى لو كان المصدر SDR. هذه ليست بيانات Dolby Vision ديناميكية أصلية؛ فتوليدها غير متاح عبر أدوات آبل للمطورين.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            // زر مستقل واضح لتحليل المشاهد التكيفي.
            Button {
                vm.sceneDolby.toggle()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: vm.sceneDolby
                          ? "checkmark.circle.fill" : "wand.and.stars")
                        .font(.system(size: 20))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Dolby Vision تحليل المشاهد")
                            .font(.headline)
                        Text(vm.sceneDolby
                             ? "مفعّل: يحلّل إضاءة كل مشهد ويحسّنه تكيفيًا"
                             : "يحلّل إضاءة كل مشهد ويحسّنه تكيفيًا")
                            .font(.caption2)
                            .foregroundStyle(vm.sceneDolby ? .black.opacity(0.7) : .secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 14).padding(.vertical, 12)
                .background(vm.sceneDolby ? accent : Color(white: 0.16))
                .foregroundStyle(vm.sceneDolby ? .black : .white)
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            if vm.sceneDolby {
                sliderRow(title: "قوة تحليل المشاهد", value: $vm.sceneIntensity, range: 0...1)
                Text("يحلّل توزيع إضاءة كل مشهد (ظلال ووسيط وقمم وتشبع) ويشتق منحنى إضاءة خاصًا به: رفع ظلال وحماية قمم وتعريض تكيفي، مع تنعيم زمني حتى لا يومض بين المشاهد. يظهر في المعاينة ويُصدَّر HDR10 بصيغة HEVC Main10 ‏BT.2020/PQ. هذا تحليل مشاهد على الجهاز بأسلوب Dolby Vision، وليس بيانات Dolby Vision ديناميكية أصلية.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            Toggle("نسخة تيك توك وكاب كت (إضاءة ثابتة)", isOn: $vm.socialSDRExport)
            Text("HDR للاستديو والشاشات الداعمة، ونسخة تيك توك للإضاءة الثابتة بالنشر: تيك توك وكاب كت يحوّلان HDR إلى SDR فينخفض السطوع، فهذه النسخة تضمّن الإضاءة والألوان في SDR Rec.709 قبل التصدير وتبقى قريبة مما تراه هنا، وبتريت أعلى ووضوح طبيعي خفيف حتى يصمد الوضوح بعد ضغط المنصة. تعمل مع Dolby الذكي وتحليل المشاهد والفلاتر وAI، والمعاينة تعرض نتيجتها تقريبًا. نصيحة: فعّل «الرفع عالي الجودة» في إعدادات تيك توك قبل النشر حتى لا يضغط الفيديو أكثر.")
                .font(.caption2).foregroundStyle(vm.socialSDRExport ? .orange : .secondary)

            Toggle("توضيح زوم طبيعي عند التصدير (بدون حدة زائدة)", isOn: $vm.advancedZoomExport)
            if vm.advancedZoomExport {
                Text("معالجة لطيفة لإطارات الزوم المغوّشة: تكبير عالي الجودة واسترجاع تباين/ألوان مغسولة ثم تصغير نظيف إلى دقة الإخراج، دون مرورات حدة ودون هالات أو حواف مصطنعة، فيبقى المظهر طبيعيًا. التصدير أبطأ ويسخّن الجهاز أكثر، خصوصًا عند 60 إطارًا. ليست نموذج ذكاء اصطناعي ولا تخترع تفاصيل حقيقية لم تلتقطها الكاميرا.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            Toggle("AI Upscale (Real-ESRGAN)", isOn: $vm.aiUpscale)
            if vm.aiUpscale {
                switch vm.aiModelManager.state {
                case .notDownloaded:
                    Text("النموذج مضمّن داخل التطبيق؛ إن غاب من النسخة سيُنزَّل أول مرة (حوالي 2.5MB).")
                        .font(.caption2).foregroundStyle(.secondary)
                case .downloading(let fraction):
                    ProgressView(value: min(max(fraction, 0), 1)) {
                        Text(String(format: "جارٍ تنزيل نموذج AI Upscale… %.0f%%",
                                    fraction * 100))
                            .font(.caption)
                    }
                    .tint(accent)
                case .ready:
                    Label(vm.aiModelManager.isBundledModel
                          ? "نموذج AI Upscale مضمّن داخل التطبيق وجاهز"
                          : "نموذج AI Upscale جاهز على الجهاز",
                          systemImage: "checkmark.circle.fill")
                        .font(.caption.bold()).foregroundStyle(accent)
                case .failed(let message):
                    Text(message)
                        .font(.caption2).foregroundStyle(.red)
                    Button { vm.prepareAIModel() } label: {
                        Label("إعادة محاولة تنزيل النموذج",
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
                Text("رفع دقة حقيقي بالذكاء الاصطناعي يعيد بناء تفاصيل الزوم المغوّشة، مع مساعد تحليل يقيس غواشة كل إطار ويضبط قوة المزج تلقائيًا، ودون حدة زائدة ودون تنعيم. تحذير: بطيء جدًا عند 60 إطارًا ويسخّن الجهاز ويستهلك البطارية؛ المقاطع القصيرة أنسب، و30 إطارًا أخف. النموذج Real-ESRGAN General x4v3 برخصة BSD-3-Clause.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            Toggle("مساعد AI إزالة الغواشة (NAFNet)", isOn: $vm.aiDeblur)
            if vm.aiDeblur {
                sliderRow(title: "قوة إزالة الغواشة", value: $vm.aiDeblurStrength, range: 0...1)
                switch vm.deblurModelManager.state {
                case .notDownloaded:
                    Text("النموذج مضمّن داخل التطبيق؛ إن غاب من النسخة سيُنزَّل أول مرة (حوالي 32MB).")
                        .font(.caption2).foregroundStyle(.secondary)
                case .downloading(let fraction):
                    ProgressView(value: min(max(fraction, 0), 1)) {
                        Text(String(format: "جارٍ تنزيل نموذج إزالة الغواشة… %.0f%%",
                                    fraction * 100))
                            .font(.caption)
                    }
                    .tint(accent)
                case .ready:
                    Label(vm.deblurModelManager.isBundledModel
                          ? "نموذج إزالة الغواشة مضمّن داخل التطبيق وجاهز"
                          : "نموذج إزالة الغواشة جاهز على الجهاز",
                          systemImage: "checkmark.circle.fill")
                        .font(.caption.bold()).foregroundStyle(accent)
                case .failed(let message):
                    Text(message)
                        .font(.caption2).foregroundStyle(.red)
                    Button { vm.prepareDeblurModel() } label: {
                        Label("إعادة محاولة تنزيل النموذج",
                              systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.bordered)
                }
                Text("نموذج ثانٍ مساعد يستعيد غواشة الحركة/الزوم طبيعيًا قبل AI Upscale، بمزج محدود بقوة السلايدر فلا تُفرض حدة زائدة ولا تنعيم. تحذير: بطيء ويسخّن الجهاز، وجمعه مع AI Upscale أبطأ بكثير خصوصًا عند 60 إطارًا؛ المقاطع القصيرة و30 إطارًا أنسب. النموذج DeblurPro ‏(NAFNet width32) برخصة MIT.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            Toggle("حفاظ على الأصلي (نسخ دون معالجة)", isOn: $vm.preserveOriginal)
            if vm.preserveOriginal {
                Text("ينسخ الفيديو كما هو دون فلاتر أو نص أو صوت خارجي، مع تطبيق القص فقط، للحفاظ على بيانات Dolby Vision الأصلية إن وُجدت.")
                    .font(.caption2).foregroundStyle(.orange)
            }

            if vm.isExporting {
                ProgressView(value: min(max(vm.exportProgress, 0), 1)) {
                    Text(String(format: "جارٍ التصدير… %.0f%%", vm.exportProgress * 100))
                        .font(.caption)
                }
                .tint(accent)
            }

            Text("بعد اكتمال التصدير يُحفظ الفيديو في الاستديو تلقائيًا. يمكنك الخروج من التطبيق أثناء التصدير؛ سيحاول إكماله بالخلفية وإشعارك عند الانتهاء، لكن iOS قد يعلّق التصديرات الطويلة جدًا حتى تعود للتطبيق أو يُشحن الجهاز.")
                .font(.caption2).foregroundStyle(.secondary)
            Button { vm.export() } label: {
                Label("تصدير وحفظ في الاستديو", systemImage: "film.stack")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background(vm.isExporting ? Color(white: 0.25) : accent)
                    .foregroundStyle(.black)
                    .clipShape(Capsule())
            }
            .disabled(vm.isExporting)

            if vm.exportedURL != nil {
                if vm.savedToPhotos {
                    Label("حُفظ في الاستديو ✅", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.bold()).foregroundStyle(accent)
                }
                HStack(spacing: 12) {
                    if !vm.savedToPhotos {
                        Button { vm.saveToPhotos() } label: {
                            Label("إعادة محاولة الحفظ", systemImage: "photo.badge.plus")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                    Button { vm.showShare = true } label: {
                        Label("مشاركة", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - الأسفل

    private var statusLine: some View {
        Text(vm.statusMessage)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .background(barColor)
    }

    private var bottomToolbar: some View {
        HStack(spacing: 4) {
            ForEach(EditorTool.allCases) { tool in
                Button {
                    selectedTool = tool
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tool.icon).font(.system(size: 20))
                        Text(tool.rawValue).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(selectedTool == tool
                                ? accent.opacity(0.16) : Color.clear)
                    .foregroundStyle(selectedTool == tool ? accent : Color.secondary)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .disabled(vm.sourceURL == nil && tool != .edit)
            }
        }
        .padding(.horizontal, 8)
        .background(barColor)
    }

    private func sliderRow(title: String, value: Binding<Double>,
                           range: ClosedRange<Double>, format: String = "%.2f") -> some View {
        VStack(spacing: 2) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(String(format: format, value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(accent)
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
