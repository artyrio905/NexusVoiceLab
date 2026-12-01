import SwiftUI
import AVFoundation
import Accessibility
import UniformTypeIdentifiers
import Combine

@main
struct LabApp: App {
    var body: some Scene { WindowGroup { LabView() } }
}

struct ExportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.wav, .plainText, .data] }
    var data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
final class Lab: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var permission = ""
    @Published var available: Bool?
    @Published var enabled = false
    @Published var events: [String] = []
    @Published var busy = false
    private let speech = AVSpeechSynthesizer()
    private var player: AVAudioPlayer?
    private let session = AVAudioSession.sharedInstance()
    let experiment = Experiment()

    func log(_ value: String) {
        events.append("\(Date.now.ISO8601Format())  \(value)")
        if events.count > 300 { events.removeFirst() }
    }
    func refresh() {
        switch AVAudioApplication.shared.microphoneInjectionPermission {
        case .serviceDisabled: permission = "Служба выключена"
        case .undetermined: permission = "Требуется запрос"
        case .denied: permission = "Доступ отклонён"
        case .granted: permission = "Разрешено"
        @unknown default: permission = "Неизвестное состояние"
        }
    }
    func enable() async {
        do {
            if AVAudioApplication.shared.microphoneInjectionPermission == .undetermined {
                _ = await AVAudioApplication.requestMicrophoneInjectionPermission()
            }
            refresh()
            guard AVAudioApplication.shared.microphoneInjectionPermission == .granted else {
                throw LabError(permission)
            }
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            try session.setPreferredMicrophoneInjectionMode(.spokenAudio)
            enabled = true
            log("Запрошен режим spokenAudio")
        } catch { stop(); log(error.localizedDescription) }
    }
    func stop() {
        player?.stop(); player = nil
        speech.stopSpeaking(at: .immediate)
        enabled = false
        do { try session.setPreferredMicrophoneInjectionMode(.none) }
        catch { log(error.localizedDescription) }
        do { try session.setActive(false, options: [.notifyOthersOnDeactivation]) }
        catch { log(error.localizedDescription) }
    }
    func checkOutput() throws {
        guard enabled, available != false,
              AVAudioApplication.shared.microphoneInjectionPermission == .granted else {
            throw LabError("Проверьте доступ и активный звонок")
        }
        guard player?.isPlaying != true, !speech.isSpeaking else {
            throw LabError("Дождитесь конца предыдущего сигнала")
        }
    }
    func speak() {
        do {
            try checkOutput()
            speech.speak(AVSpeechUtterance(string: "Nexus voice test. One two three."))
            log("Запрошен речевой контроль")
        } catch { log(error.localizedDescription) }
    }
    func play(_ audio: AVAudioPlayer, label: String, control: Bool = false) throws {
        if control {
            guard !enabled, player?.isPlaying != true, !speech.isSpeaking else {
                throw LabError("Сначала остановите активный вывод")
            }
            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            try session.setPreferredMicrophoneInjectionMode(.none)
        } else {
            try checkOutput()
        }
        audio.delegate = self
        guard audio.play() else { throw LabError("Плеер не начал воспроизведение") }
        player = audio
        log("Начато локальное воспроизведение: \(label), \(String(format:"%.2f",audio.duration)) с")
    }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.log(flag ? "Локальное воспроизведение завершено" : "Локальное воспроизведение оборвалось")
        }
    }
}

struct LabView: View {
    @StateObject private var lab = Lab()
    @Environment(\.scenePhase) private var phase
    @State private var rate = 100
    @State private var code = String(UInt32.random(in: 1...UInt32.max))
    @State private var channel = 0
    @State private var onset = ""
    @State private var phone = ""
    @Environment(\.openURL) private var openURL
    @State private var importing = false
    @State private var playFile = false
    @State private var exporting = false
    @State private var export = ExportFile(Data())
    @State private var filename = "Nexus-log.txt"
    @State private var exportType = UTType.plainText
    private var trial: Trial? { UInt32(code).map { Trial(rate: rate, run: $0) } }

    var body: some View {
        NavigationStack {
            Form {
                Section("Обычный звонок") {
                    TextField("Номер собеседника", text: $phone).keyboardType(.phonePad)
                    Button("Позвонить через Телефон") {
                        let digits = phone.filter { "0123456789".contains($0) }
                        let number = phone.hasPrefix("+") ? "+" + digits : digits
                        if !digits.isEmpty, let url = URL(string: "tel:" + number) { openURL(url) }
                    }.disabled(phone.isEmpty)
                    LabeledContent("Разрешение", value: lab.permission)
                    LabeledContent("Сигнал iOS", value: lab.available.map { $0 ? "Доступно" : "Недоступно" } ?? "Ожидается изменение")
                    Button("Настройки добавления аудио") {
                        Task {
                            do { try await AccessibilitySettings.openSettings(for: .allowAppsToAddAudioToCalls) }
                            catch { lab.log(error.localizedDescription) }
                        }
                    }
                    Button(lab.enabled ? "Отключить и остановить" : "Разрешить и включить") {
                        if lab.enabled { lab.stop() } else { Task { await lab.enable() } }
                    }
                    Button("Произнести контрольную фразу") { lab.speak() }.disabled(!lab.enabled)
                }
                Section("Серия из трёх пакетов") {
                    TextField("Номер серии", text: $code).keyboardType(.numberPad)
                    Picker("Скорость модуляции", selection: $rate) {
                        ForEach([20,100,300,600,1200,2400], id: \.self) { Text("\($0) бит/с").tag($0) }
                    }
                    Button("Передать тестовый сигнал") { generate(play: true) }
                        .disabled(!lab.enabled || trial == nil)
                    Button("Контроль с выключенной инъекцией") { generate(play: true, control: true) }
                        .disabled(lab.enabled || trial == nil)
                    Button("Экспортировать эталон WAV") { generate(play: false) }.disabled(trial == nil)
                    Button("Воспроизвести подготовленный аудиофайл") { playFile = true; importing = true }
                        .disabled(!lab.enabled)
                }.disabled(lab.busy)
                Section("Анализ записи") {
                    Picker("Канал файла", selection: $channel) { Text("1").tag(0); Text("2").tag(1) }
                    TextField("Начало первого сигнала в записи, с (необязательно)", text: $onset)
                        .keyboardType(.decimalPad)
                    Button("Выбрать запись в Файлах") { playFile = false; importing = true }
                        .disabled(lab.busy || trial == nil)
                    Text("Введите номер серии и скорость отправителя. Для оценки PER запись должна охватывать все три пакета.")
                        .font(.footnote)
                }
                Section("Журнал") {
                    Button("Экспортировать журнал") {
                        save(Data(lab.events.joined(separator:"\n").utf8), "Nexus-log.txt", .plainText)
                    }
                    ForEach(Array(lab.events.enumerated().reversed()), id: \.offset) { item in
                        Text(item.element).font(.caption.monospacedDigit()).textSelection(.enabled)
                    }
                }
            }.navigationTitle("Nexus Voice Lab")
        }
        .onAppear { lab.refresh() }
        .onChange(of: phase) { _, new in
            if new == .active { lab.refresh() }
            lab.log("Состояние приложения: \(new)")
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.microphoneInjectionCapabilitiesChangeNotification)
            .receive(on: RunLoop.main)) { n in
            lab.available = n.userInfo?[AVAudioSessionMicrophoneInjectionIsAvailableKey] as? Bool
            lab.log("Сигнал доступности: \(String(describing: lab.available))")
            if lab.available == false && lab.enabled { lab.stop() }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)
            .receive(on: RunLoop.main)) { n in
            if let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
               raw == AVAudioSession.InterruptionType.began.rawValue, lab.enabled {
                lab.stop(); lab.log("Аудиосессия прервана")
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            do {
                let url = try result.get()
                if playFile {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                    guard size <= 16*1024*1024 else { throw LabError("Лимит файла для передачи — 16 МиБ") }
                    try lab.play(AVAudioPlayer(data: Data(contentsOf: url)), label: "выбранный файл")
                } else if let trial {
                    let ch = channel
                    let origin = Double(onset.replacingOccurrences(of: ",", with: "."))
                    if !onset.isEmpty && origin.map({ $0 >= 0 && $0.isFinite }) != true {
                        throw LabError("Укажите время начала первого сигнала в секундах")
                    }
                    lab.busy = true
                    Task {
                        defer { lab.busy = false }
                        do { lab.log(try await lab.experiment.analyze(url, trial: trial, channel: ch, onset: origin)) }
                        catch { lab.log(error.localizedDescription) }
                    }
                }
            } catch { lab.log(error.localizedDescription) }
        }
        .fileExporter(isPresented: $exporting, document: export, contentType: exportType,
                      defaultFilename: filename) { result in
            if case .failure(let e) = result { lab.log(e.localizedDescription) }
        }
    }

    private func save(_ data: Data, _ name: String, _ type: UTType) {
        export = ExportFile(data); filename = name; exportType = type; exporting = true
    }
    private func generate(play: Bool, control: Bool = false) {
        guard let trial else { return }
        lab.busy = true
        Task {
            defer { lab.busy = false }
            do {
                let data = try await lab.experiment.makeWave(trial)
                let label = "NX-\(trial.run)-\(trial.rate)"
                if play { try lab.play(AVAudioPlayer(data: data), label: control ? "контроль без инъекции " + label : label, control: control) }
                else { save(data, label + ".wav", .wav) }
            } catch { lab.log(error.localizedDescription) }
        }
    }
}
