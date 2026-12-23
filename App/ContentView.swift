import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ContentView: View {
    @StateObject private var vm = EditorViewModel()
    @State private var pickerItem: PhotosPickerItem?
    @State private var showVideoImporter = false
    @State private var showAudioImporter = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    previewSection
                    importSection
                    if vm.sourceURL != nil {
                        timelineSection
                        presetSection
                        adjustmentsSection
                        templateSection
                        audioSection
                        exportSection
                    }
                    Text(vm.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }
                .padding()
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("محرر الفيديو الاحترافي")
            .navigationBarTitleDisplayMode(.inline)
        }
        .preferredColorScheme(.dark)
        .environment(\.layoutDirection, .rightToLeft)
        .onChange(of: pickerItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let movie = try? await newItem.loadTransferable(type: PickedMovie.self) {
                    vm.loadVideo(url: movie.url)
                } else {
                    vm.statusMessage = "تعذّر تحميل الفيديو من الصور."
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

    // MARK: - المعاينة

    private var previewSection: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color(white: 0.08))
                if let frame = vm.preview.frame {
                    Image(uiImage: frame)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "film")
                            .font(.system(size: 44))
                            .foregroundStyle(.secondary)
                        Text("معاينة الفيديو")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)

            if vm.sourceURL != nil {
                HStack(spacing: 16) {
                    Button {
                        vm.preview.playPause()
                    } label: {
                        Image(systemName: vm.preview.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 40))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(vm.sourceInfo.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "الموضع: %.1f / %.1f ثانية",
                                    vm.preview.currentTime, vm.sourceInfo.duration))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                Slider(value: Binding(
                    get: { min(vm.preview.currentTime, max(0.1, vm.sourceInfo.duration)) },
                    set: { vm.preview.seek(to: $0) }
                ), in: 0...max(0.1, vm.sourceInfo.duration))
            }
        }
    }

    // MARK: - الاستيراد

    private var importSection: some View {
        HStack(spacing: 12) {
            PhotosPicker(selection: $pickerItem, matching: .videos) {
                Label("من الصور", systemImage: "photo.on.rectangle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            Button {
                showVideoImporter = true
            } label: {
                Label("من الملفات", systemImage: "folder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    // MARK: - الخط الزمني

    private var timelineSection: some View {
        sectionCard(title: "الخط الزمني", icon: "timeline.selection") {
            sliderRow(title: "بداية القص", value: $vm.trimStart,
                      range: 0...max(0.1, vm.sourceInfo.duration),
                      format: "%.1f ث")
            sliderRow(title: "نهاية القص", value: $vm.trimEnd,
                      range: 0...max(0.1, vm.sourceInfo.duration),
                      format: "%.1f ث")
            sliderRow(title: "سرعة التشغيل", value: $vm.speed,
                      range: 0.25...3.0, format: "%.2f×")
            Text(String(format: "مدة الإخراج التقريبية: %.1f ثانية",
                        max(0, vm.trimEnd - vm.trimStart) / max(0.1, vm.speed)))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - البريسيتات والتعديلات

    private var presetSection: some View {
        sectionCard(title: "طابع الألوان", icon: "camera.filters") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(ColorPreset.all) { preset in
                        Button {
                            vm.preset = preset
                        } label: {
                            Text(preset.name)
                                .font(.subheadline.bold())
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                                .background(vm.preset.id == preset.id
                                            ? Color.accentColor
                                            : Color(white: 0.16))
                                .foregroundStyle(.white)
                                .clipShape(Capsule())
                        }
                    }
                }
            }
            Text("بريسيتات وصفية مستوحاة من طابع كاميرات احترافية: «أصيل» لألوان طبيعية عميقة، و«حيوي» لألوان مشبعة لافتة.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var adjustmentsSection: some View {
        sectionCard(title: "التعديلات الدقيقة", icon: "slider.horizontal.3") {
            sliderRow(title: "حدة إضافية", value: $vm.adjustments.sharpness, range: 0...1)
            sliderRow(title: "إزالة ضبابية", value: $vm.adjustments.dehaze, range: 0...1)
            sliderRow(title: "تباين دقيق", value: $vm.adjustments.microContrast, range: 0...1)
            sliderRow(title: "تشبع", value: $vm.adjustments.saturation, range: 0.5...1.5)
            sliderRow(title: "حرارة اللون", value: $vm.adjustments.temperature, range: -1...1)
            sliderRow(title: "الظلال", value: $vm.adjustments.shadows, range: -1...1)
            sliderRow(title: "الإضاءات", value: $vm.adjustments.highlights, range: -1...1)
            sliderRow(title: "تقليل تشويش", value: $vm.adjustments.denoise, range: 0...1)
            Button("إعادة تعيين التعديلات") {
                vm.adjustments = Adjustments()
            }
            .font(.caption)
        }
    }

    // MARK: - القوالب ونسبة الأبعاد

    private var templateSection: some View {
        sectionCard(title: "القوالب الجاهزة", icon: "square.grid.2x2") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(Template.all) { template in
                        Button {
                            vm.applyTemplate(template)
                        } label: {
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
            Picker("نسبة الأبعاد", selection: $vm.aspect) {
                ForEach(AspectChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            TextField("نص عنوان يُحرق في الفيديو (اختياري)", text: $vm.title)
                .textFieldStyle(.roundedBorder)
        }
    }

    // MARK: - الصوت

    private var audioSection: some View {
        sectionCard(title: "الصوت", icon: "music.note") {
            Button {
                showAudioImporter = true
            } label: {
                Label(vm.audioURL == nil ? "استيراد صوت من الملفات" : "تغيير الصوت المستورد",
                      systemImage: "square.and.arrow.down")
            }
            if vm.audioURL != nil {
                Text(vm.audioName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                sliderRow(title: "مستوى الصوت المستورد", value: $vm.audioVolume, range: 0...1.5)
                Button(role: .destructive) {
                    vm.audioURL = nil
                    vm.audioName = ""
                } label: {
                    Label("إزالة الصوت المستورد", systemImage: "trash")
                        .font(.caption)
                }
            }
            Toggle("كتم صوت الفيديو الأصلي", isOn: $vm.muteOriginal)
            Text("استورد أي ملف صوتي محفوظ على جهازك. الاستيراد المباشر من مكتبات تطبيقات أخرى غير متاح بسبب قيود الحقوق.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - التصدير

    private var exportSection: some View {
        sectionCard(title: "التصدير", icon: "square.and.arrow.up") {
            Picker("معدل الإطارات الثابت", selection: $vm.fps) {
                Text("30 fps").tag(30)
                Text("60 fps").tag(60)
                Text("120 fps").tag(120)
            }
            .pickerStyle(.segmented)
            Text("يُصدَّر HEVC بمعدل إطارات ثابت CFR. اختيار 120 لا يخلق حركة جديدة إن كان المصدر أقل؛ سيكرر الإطارات لملء المعدل.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            Toggle("حفاظ على الأصلي (Dolby Vision)", isOn: $vm.preserveOriginal)
            if vm.preserveOriginal {
                Text("ينسخ الفيديو كما هو دون فلاتر أو نص أو صوت خارجي، مع تطبيق القص فقط، للحفاظ على بيانات Dolby Vision. عند إيقافه وتطبيق الفلاتر يُصدَّر HEVC بخصائص HDR إن كان المصدر HDR، دون إعادة توليد بيانات Dolby Vision الديناميكية.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if vm.isExporting {
                ProgressView(value: vm.exportProgress) {
                    Text(String(format: "جارٍ التصدير… %.0f%%", vm.exportProgress * 100))
                        .font(.caption)
                }
            }

            Button {
                vm.export()
            } label: {
                Label("تصدير الفيديو", systemImage: "film.stack")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .disabled(vm.isExporting)

            if vm.exportedURL != nil {
                HStack(spacing: 12) {
                    Button {
                        vm.saveToPhotos()
                    } label: {
                        Label("حفظ في الصور", systemImage: "photo.badge.plus")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        vm.showShare = true
                    } label: {
                        Label("مشاركة", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - عناصر مساعدة

    private func sectionCard<Content: View>(title: String, icon: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: icon)
                .font(.headline)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(Color(white: 0.11))
        .clipShape(RoundedRectangle(cornerRadius: 16))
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
