import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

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

struct ContentView: View {
    @StateObject private var vm = EditorViewModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showVideoImporter = false
    @State private var showAudioImporter = false
    @State private var selectedTool: EditorTool = .edit
    /// موضع مسح مؤقت أثناء سحب شريط التشغيل، حتى لا نرسل seek مع كل تحديث.
    @State private var scrubTime: Double?

    var body: some View {
        // تخطيط ثابت بلا تمرير للصفحة كلها: المعاينة مثبتة في الأعلى دائمًا،
        // والتمرير (إن لزم) داخل لوحة الأدوات فقط، فلا يختفي الفيديو عند النزول.
        VStack(spacing: 0) {
            topBar
            previewArea
                .layoutPriority(1)
            if vm.sourceURL != nil {
                transportBar
                timelineStrip
                Divider().overlay(Color(white: 0.2))
                toolPanel
                    .frame(height: 218)
            } else {
                importArea
                Spacer(minLength: 0)
            }
            statusLine
            bottomToolbar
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
        HStack(spacing: 12) {
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Image(systemName: "plus.circle.fill").font(.title3)
            }
            Button { showVideoImporter = true } label: {
                Image(systemName: "folder").font(.title3)
            }
            Spacer()
            Text("محرر الفيديو").font(.headline)
            Spacer()
            Button {
                // يفتح لوحة التصدير لمراجعة الإعدادات قبل البدء.
                selectedTool = .export
            } label: {
                Text("تصدير")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 16).padding(.vertical, 7)
                    .background(vm.sourceURL == nil || vm.isExporting
                                ? Color(white: 0.25) : Color.accentColor)
                    .foregroundStyle(.white)
                    .clipShape(Capsule())
            }
            .disabled(vm.sourceURL == nil || vm.isExporting)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: - المعاينة المثبتة

    private var previewArea: some View {
        ZStack {
            Color(white: 0.05)
            if let frame = vm.preview.frame {
                Image(uiImage: frame)
                    .resizable()
                    .scaledToFit()
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "film")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text(vm.sourceURL == nil ? "اختر فيديو للبدء" : "جارٍ تحميل المعاينة…")
                        .foregroundStyle(.secondary)
                }
            }
            if vm.smartDolby {
                VStack {
                    HStack {
                        Text("Dolby Vision ذكي")
                            .font(.caption2.bold())
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(Color.black.opacity(0.55))
                            .foregroundStyle(.white)
                            .clipShape(Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var importArea: some View {
        HStack(spacing: 12) {
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Label("من الصور", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            Button { showVideoImporter = true } label: {
                Label("من الملفات", systemImage: "folder")
                    .frame(maxWidth: .infinity).padding(.vertical, 8)
            }
            .buttonStyle(.bordered)
        }
        .padding()
    }

    // MARK: - التشغيل والخط الزمني

    private var safeDuration: Double {
        let d = vm.sourceInfo.duration
        return d.isFinite && d > 0.1 ? d : 0.1
    }

    private var transportBar: some View {
        HStack(spacing: 12) {
            Button { vm.preview.playPause() } label: {
                Image(systemName: vm.preview.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 34))
            }
            Text(String(format: "%.1f / %.1f", scrubTime ?? vm.preview.currentTime, safeDuration))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Slider(value: Binding(
                get: { min(max(scrubTime ?? vm.preview.currentTime, 0), safeDuration) },
                set: { scrubTime = $0 }
            ), in: 0...safeDuration) { editing in
                if !editing, let t = scrubTime {
                    vm.preview.seek(to: t)
                    scrubTime = nil
                }
            }
            Text(vm.sourceInfo.summary)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
    }

    /// شريط قص مدمج أسفل المعاينة كما في CapCut.
    private var timelineStrip: some View {
        HStack(spacing: 10) {
            Image(systemName: "film.stack").foregroundStyle(.secondary)
            VStack(spacing: 0) {
                HStack {
                    Text(String(format: "قص: %.1f ← %.1f ث", vm.trimStart, vm.trimEnd))
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "الإخراج %.1f ث • %.2f×",
                                max(0, vm.trimEnd - vm.trimStart) / max(0.1, vm.speed), vm.speed))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                // مقبضا بداية/نهاية القص
                Slider(value: Binding(
                    get: { min(vm.trimStart, safeDuration) },
                    set: { vm.trimStart = min($0, max(0, vm.trimEnd - 0.2)) }
                ), in: 0...safeDuration)
                Slider(value: Binding(
                    get: { min(max(vm.trimEnd, 0), safeDuration) },
                    set: { vm.trimEnd = max($0, min(safeDuration, vm.trimStart + 0.2)) }
                ), in: 0...safeDuration)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(Color(white: 0.09))
    }

    // MARK: - لوحة الأدوات المتغيرة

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
        .background(Color(white: 0.07))
    }

    private var editPanel: some View {
        Group {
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
            Text("يظهر النص أسفل الإطار في الفيديو المصدَّر. اتركه فارغًا لعدم إضافة نص.")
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
                                            ? Color.accentColor : Color(white: 0.16))
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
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
            }

            Button { vm.export() } label: {
                Label("تصدير الفيديو", systemImage: "film.stack")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(vm.isExporting)

            if vm.exportedURL != nil {
                HStack(spacing: 12) {
                    Button { vm.saveToPhotos() } label: {
                        Label("حفظ في الصور", systemImage: "photo.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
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
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
    }

    private var bottomToolbar: some View {
        HStack(spacing: 0) {
            ForEach(EditorTool.allCases) { tool in
                Button {
                    selectedTool = tool
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: tool.icon).font(.system(size: 20))
                        Text(tool.rawValue).font(.caption2)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .foregroundStyle(selectedTool == tool ? Color.accentColor : Color.secondary)
                }
                .disabled(vm.sourceURL == nil && tool != .edit)
            }
        }
        .background(Color(white: 0.09))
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
