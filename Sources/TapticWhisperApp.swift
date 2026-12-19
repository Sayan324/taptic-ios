import SwiftUI
import CoreHaptics
import UIKit

@main
struct TapticWhisperApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

private struct PollResponse: Decodable {
    let vibrate: Bool
    let intensity: Double?
    let sharpness: Double?
    let duration: Double?
}

@MainActor
final class CoreHapticsPlayer {
    private var engine: CHHapticEngine?

    var isSupported: Bool {
        CHHapticEngine.capabilitiesForHardware().supportsHaptics
    }

    init() {
        setupEngine()
    }

    func setupEngine() {
        guard isSupported else { return }
        do {
            let newEngine = try CHHapticEngine()
            newEngine.isAutoShutdownEnabled = false
            newEngine.playsHapticsOnly = true
            newEngine.resetHandler = { [weak self] in
                Task { @MainActor [weak self] in
                    try? self?.engine?.start()
                }
            }
            newEngine.stoppedHandler = { [weak self] reason in
                if reason == .audioSessionInterrupt || reason == .systemError || reason == .applicationSuspended {
                    Task { @MainActor [weak self] in
                        try? self?.engine?.start()
                    }
                }
            }
            try newEngine.start()
            engine = newEngine
        } catch {
            engine = nil
        }
    }

    func ensureStarted() {
        guard isSupported else { return }
        if engine == nil {
            setupEngine()
        } else {
            try? engine?.start()
        }
    }

    func play(intensity: Float, sharpness: Float, duration: Double, transient: Bool, smooth: Bool) {
        guard isSupported else { return }
        if engine == nil {
            setupEngine()
        }
        guard let engine = engine else { return }

        let safeIntensity = max(0.01, min(1.0, intensity))
        let safeSharpness = max(0.0, min(1.0, sharpness))
        let safeDuration = max(0.03, min(3.0, duration))

        do {
            try engine.start()

            let intensityParam = CHHapticEventParameter(
                parameterID: .hapticIntensity,
                value: safeIntensity
            )
            let sharpnessParam = CHHapticEventParameter(
                parameterID: .hapticSharpness,
                value: safeSharpness
            )

            let pattern: CHHapticPattern
            if transient {
                let event = CHHapticEvent(
                    eventType: .hapticTransient,
                    parameters: [intensityParam, sharpnessParam],
                    relativeTime: 0
                )
                pattern = try CHHapticPattern(events: [event], parameters: [])
            } else {
                let event = CHHapticEvent(
                    eventType: .hapticContinuous,
                    parameters: [intensityParam, sharpnessParam],
                    relativeTime: 0,
                    duration: safeDuration
                )
                if smooth {
                    let fade = min(0.06, safeDuration * 0.35)
                    let curve = CHHapticParameterCurve(
                        parameterID: .hapticIntensityControl,
                        controlPoints: [
                            CHHapticParameterCurve.ControlPoint(relativeTime: 0.0, value: 0.0),
                            CHHapticParameterCurve.ControlPoint(relativeTime: fade, value: 1.0),
                            CHHapticParameterCurve.ControlPoint(relativeTime: max(fade, safeDuration - fade), value: 1.0),
                            CHHapticParameterCurve.ControlPoint(relativeTime: safeDuration, value: 0.0)
                        ],
                        relativeTime: 0.0
                    )
                    pattern = try CHHapticPattern(events: [event], parameterCurves: [curve])
                } else {
                    pattern = try CHHapticPattern(events: [event], parameters: [])
                }
            }

            let player = try engine.makePlayer(with: pattern)
            try player.start(atTime: CHHapticTimeImmediate)
        } catch {
            setupEngine()
        }
    }
}

@MainActor
final class TapticViewModel: ObservableObject {
    private static func savedDouble(_ key: String, fallback: Double) -> Double {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.double(forKey: key)
    }

    private static func savedBool(_ key: String, fallback: Bool) -> Bool {
        UserDefaults.standard.object(forKey: key) == nil ? fallback : UserDefaults.standard.bool(forKey: key)
    }

    @Published var serverURL: String = UserDefaults.standard.string(forKey: "tw_server_url") ?? "https://remote-haptic.onrender.com" {
        didSet { UserDefaults.standard.set(serverURL, forKey: "tw_server_url") }
    }
    @Published var secretKey: String = UserDefaults.standard.string(forKey: "tw_secret_key") ?? "" {
        didSet { UserDefaults.standard.set(secretKey, forKey: "tw_secret_key") }
    }
    @Published var useLocalPreset: Bool = TapticViewModel.savedBool("tw_use_local", fallback: true) {
        didSet { UserDefaults.standard.set(useLocalPreset, forKey: "tw_use_local") }
    }
    @Published var localIntensity: Double = TapticViewModel.savedDouble("tw_intensity", fallback: 0.06) {
        didSet { UserDefaults.standard.set(localIntensity, forKey: "tw_intensity") }
    }
    @Published var localSharpness: Double = TapticViewModel.savedDouble("tw_sharpness", fallback: 0.0) {
        didSet { UserDefaults.standard.set(localSharpness, forKey: "tw_sharpness") }
    }
    @Published var localDuration: Double = TapticViewModel.savedDouble("tw_duration", fallback: 0.35) {
        didSet { UserDefaults.standard.set(localDuration, forKey: "tw_duration") }
    }
    @Published var useTransient: Bool = TapticViewModel.savedBool("tw_transient", fallback: false) {
        didSet { UserDefaults.standard.set(useTransient, forKey: "tw_transient") }
    }
    @Published var smoothEnvelope: Bool = TapticViewModel.savedBool("tw_smooth", fallback: true) {
        didSet { UserDefaults.standard.set(smoothEnvelope, forKey: "tw_smooth") }
    }

    @Published var isRunning = false
    @Published var isConnected = false
    @Published var stealthMode = false
    @Published var statusText = "Остановлен"
    @Published var lastSignalText = "—"
    @Published var receivedCount = 0

    let haptics = CoreHapticsPlayer()
    private var pollTask: Task<Void, Never>?
    private let session: URLSession
    private let timeFormatter: DateFormatter

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 70
        config.timeoutIntervalForResource = 75
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)

        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        self.timeFormatter = df
    }

    func playLocalTest() {
        haptics.play(
            intensity: Float(localIntensity),
            sharpness: Float(localSharpness),
            duration: localDuration,
            transient: useTransient,
            smooth: smoothEnvelope
        )
    }

    func applyPreset(intensity: Double, sharpness: Double, duration: Double, transient: Bool) {
        localIntensity = intensity
        localSharpness = sharpness
        localDuration = duration
        useTransient = transient
        playLocalTest()
    }

    func start() {
        guard !isRunning else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)

        let cleanURL = serverURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        let cleanToken = secretKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let url = URL(string: "\(cleanURL)/poll"),
              let scheme = url.scheme,
              scheme == "https" || scheme == "http" else {
            statusText = "Проверь URL сервера"
            return
        }
        guard !cleanToken.isEmpty else {
            statusText = "Введи SECRET_KEY"
            return
        }

        serverURL = cleanURL
        secretKey = cleanToken
        isRunning = true
        isConnected = false
        statusText = "Подключение к Render..."
        UIApplication.shared.isIdleTimerDisabled = true
        haptics.ensureStarted()

        pollTask = Task { [weak self] in
            guard let self = self else { return }
            while !Task.isCancelled && self.isRunning {
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.setValue(cleanToken, forHTTPHeaderField: "X-Token")
                request.timeoutInterval = 70
                request.cachePolicy = .reloadIgnoringLocalCacheData

                do {
                    let (data, response) = try await self.session.data(for: request)
                    if Task.isCancelled || !self.isRunning { break }

                    guard let http = response as? HTTPURLResponse else {
                        self.isConnected = false
                        self.statusText = "Нет HTTP-ответа..."
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        continue
                    }

                    if http.statusCode == 403 {
                        self.stop(message: "Ошибка 403: неверный SECRET_KEY")
                        break
                    }

                    guard (200...299).contains(http.statusCode) else {
                        self.isConnected = false
                        self.statusText = "Сервер: HTTP \(http.statusCode) (жду...)"
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        continue
                    }

                    self.isConnected = true
                    self.statusText = "Слушаю сервер..."

                    let decoded = try JSONDecoder().decode(PollResponse.self, from: data)
                    if decoded.vibrate && self.isRunning {
                        self.handleIncoming(decoded)
                    }
                } catch is CancellationError {
                    break
                } catch let urlErr as URLError where urlErr.code == .cancelled {
                    break
                } catch {
                    if Task.isCancelled || !self.isRunning { break }
                    self.isConnected = false
                    self.statusText = "Переподключение..."
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
        }
    }

    func stop(message: String = "Остановлен") {
        pollTask?.cancel()
        pollTask = nil
        isRunning = false
        isConnected = false
        stealthMode = false
        statusText = message
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func handleSceneActive() {
        if isRunning {
            UIApplication.shared.isIdleTimerDisabled = true
            haptics.ensureStarted()
        }
    }

    func exitStealth() {
        stealthMode = false
        haptics.play(intensity: 0.08, sharpness: 0.0, duration: 0.08, transient: true, smooth: false)
    }

    private func handleIncoming(_ decoded: PollResponse) {
        let i = useLocalPreset ? localIntensity : (decoded.intensity ?? localIntensity)
        let s = useLocalPreset ? localSharpness : (decoded.sharpness ?? localSharpness)
        let d = useLocalPreset ? localDuration : (decoded.duration ?? localDuration)

        receivedCount += 1
        let ts = timeFormatter.string(from: Date())
        lastSignalText = String(format: "%@ • i=%.2f s=%.2f d=%.2fс", ts, i, s, d)

        haptics.play(
            intensity: Float(i),
            sharpness: Float(s),
            duration: d,
            transient: useTransient,
            smooth: smoothEnvelope
        )
    }
}

struct ContentView: View {
    @StateObject private var vm = TapticViewModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Color(red: 0.06, green: 0.07, blue: 0.09)
                .ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerCard
                    connectionCard
                    calibrationCard
                    actionsCard
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .opacity(vm.stealthMode ? 0 : 1)
            .allowsHitTesting(!vm.stealthMode)

            if vm.stealthMode {
                Color.black
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onLongPressGesture(minimumDuration: 1.5) {
                        vm.exitStealth()
                    }
            }
        }
        .statusBarHidden(vm.stealthMode)
        .persistentSystemOverlays(vm.stealthMode ? .hidden : .automatic)
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                vm.handleSceneActive()
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle()
                    .fill(vm.isConnected ? Color.green : (vm.isRunning ? Color.orange : Color.gray))
                    .frame(width: 10, height: 10)
                Text("Taptic Whisper")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                Spacer()
                Text("#\(vm.receivedCount)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(vm.statusText)
                .font(.subheadline)
                .foregroundStyle(vm.isConnected ? Color.green : Color.secondary)

            Text("Последний сигнал: \(vm.lastSignalText)")
                .font(.caption)
                .foregroundStyle(.secondary)

            if !vm.haptics.isSupported {
                Text("Core Haptics не поддерживается на этом устройстве")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Подключение к Render")
                .font(.headline)
                .foregroundStyle(.white)

            TextField("https://remote-haptic.onrender.com", text: $vm.serverURL)
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .keyboardType(.URL)
                .disabled(vm.isRunning)
                .padding(10)
                .background(inputBackground)

            SecureField("SECRET_KEY", text: $vm.secretKey)
                .foregroundStyle(.white)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .disabled(vm.isRunning)
                .padding(10)
                .background(inputBackground)
        }
        .padding(16)
        .background(cardBackground)
    }

    private var calibrationCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Калибровка тишины (Core Haptics)")
                .font(.headline)
                .foregroundStyle(.white)

            Toggle("Всегда мой тихий пресет", isOn: $vm.useLocalPreset)
                .font(.subheadline)
                .tint(.blue)

            Toggle("Плавный вход/выход (без щелчка)", isOn: $vm.smoothEnvelope)
                .font(.subheadline)
                .tint(.blue)
                .disabled(vm.useTransient)

            Toggle("Одиночный микро-тап вместо гула", isOn: $vm.useTransient)
                .font(.subheadline)
                .tint(.blue)

            HStack(spacing: 8) {
                presetButton("Шёпот", i: 0.05, s: 0.0, d: 0.30, t: false)
                presetButton("Кожа", i: 0.09, s: 0.0, d: 0.40, t: false)
                presetButton("Тап", i: 0.08, s: 0.0, d: 0.06, t: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "Сила (Intensity): %.2f", vm.localIntensity))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: $vm.localIntensity, in: 0.01...1.0, step: 0.01)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(String(format: "Резкость (Sharpness): %.2f", vm.localSharpness))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: $vm.localSharpness, in: 0.0...1.0, step: 0.01)
            }

            if !vm.useTransient {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(format: "Длительность: %.2f с", vm.localDuration))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Slider(value: $vm.localDuration, in: 0.05...2.0, step: 0.05)
                }
            }

            Button {
                vm.playLocalTest()
            } label: {
                Text("Протестировать вибрацию")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color(white: 0.18))
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(16)
        .background(cardBackground)
    }

    private var actionsCard: some View {
        VStack(spacing: 10) {
            Button {
                if vm.isRunning {
                    vm.stop()
                } else {
                    vm.start()
                }
            } label: {
                Text(vm.isRunning ? "Остановить" : "Запустить прослушку")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(vm.isRunning ? Color.red.opacity(0.85) : Color.blue)
                    .foregroundStyle(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Button {
                if !vm.isRunning {
                    vm.start()
                }
                if vm.isRunning {
                    vm.stealthMode = true
                }
            } label: {
                Text("Чёрный OLED-экран")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.black)
                    .foregroundStyle(.white)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(Color.white.opacity(0.25), lineWidth: 1)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            }

            Text("Выход из чёрного экрана: зажми палец в любом месте на 1.5 сек")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .background(cardBackground)
    }

    private func presetButton(_ title: String, i: Double, s: Double, d: Double, t: Bool) -> some View {
        Button {
            vm.applyPreset(intensity: i, sharpness: s, duration: d, transient: t)
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color(white: 0.16))
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }

    private var cardBackground: some View {
        RoundedRectangle(cornerRadius: 14)
            .fill(Color(red: 0.10, green: 0.11, blue: 0.14))
            .overlay(
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
            )
    }

    private var inputBackground: some View {
        RoundedRectangle(cornerRadius: 10)
            .fill(Color(red: 0.05, green: 0.06, blue: 0.08))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
            )
    }
}
