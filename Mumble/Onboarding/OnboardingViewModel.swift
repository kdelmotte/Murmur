import Foundation
import AppKit
import SwiftUI
import Combine

// MARK: - Key Test Result

enum KeyTestResult: Equatable {
    case success
    case failure(String)

    static func == (lhs: KeyTestResult, rhs: KeyTestResult) -> Bool {
        switch (lhs, rhs) {
        case (.success, .success):
            return true
        case (.failure(let a), .failure(let b)):
            return a == b
        default:
            return false
        }
    }
}

// MARK: - OnboardingViewModel

@MainActor
final class OnboardingViewModel: ObservableObject {

    // MARK: - Published State

    @Published var currentStep: Int = 0
    @Published var apiKey: String = ""
    @Published var isTestingKey: Bool = false
    @Published var keyTestResult: KeyTestResult?
    @Published var launchAtLogin: Bool = true
    @Published var transcriptionConfig: TranscriptionProviderConfig = .load()

    // MARK: - Shortcut State

    @Published var currentShortcut: ShortcutBinding = .load()

    // MARK: - Shortcut Recording

    private let shortcutRecorder = ShortcutRecorder()

    // MARK: - Tone Config State

    @Published var toneMappingConfig: ToneMappingConfig = .load()

    // MARK: - Microphone State

    var selectedMicUID: String {
        get { inputDevices.selectedUID }
        set { selectMicDevice(uid: newValue) }
    }
    var availableMicDevices: [AudioInputDevice] { inputDevices.devices }

    // MARK: - Demo State

    @Published var demoText: String = ""
    @Published var isDemoRecording: Bool = false
    @Published var isDemoTranscribing: Bool = false
    @Published var demoAudioLevel: Float = 0.0

    private var demoShortcutMonitor: ShortcutMonitor?
    private var demoAudioRecorder: AudioRecorder?
    private var demoAudioLevelCancellable: AnyCancellable?

    // MARK: - Dependencies

    let permissionManager: PermissionManager
    let keychainManager: KeychainManager
    let loginItemManager: LoginItemManager
    private let inputDevices: AudioInputDeviceManager

    private let logger = STTLogger.shared
    private var permissionCancellable: AnyCancellable?
    private var apiKeyCancellable: AnyCancellable?
    private var inputDevicesCancellable: AnyCancellable?
    private var validationTask: Task<Void, Never>?

    static let totalSteps = 7

    // MARK: - Init

    init(
        permissionManager: PermissionManager? = nil,
        keychainManager: KeychainManager = .shared,
        loginItemManager: LoginItemManager = LoginItemManager(),
        inputDevices: AudioInputDeviceManager? = nil
    ) {
        self.permissionManager = permissionManager ?? PermissionManager()
        self.keychainManager = keychainManager
        self.loginItemManager = loginItemManager
        self.inputDevices = inputDevices ?? .shared

        inputDevicesCancellable = self.inputDevices.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }

        shortcutRecorder.onRecorded = { [weak self] binding in
            self?.currentShortcut = binding
        }

        // Forward PermissionManager changes so SwiftUI views that observe
        // this view model also re-render when permissions change.
        self.permissionCancellable = self.permissionManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }

        // Track initial step view (goToNextStep isn't called for step 0).
        Analytics.send(.onboardingStepViewed, parameters: [
            "step": "0",
            "stepName": Self.stepName(for: 0)
        ])
        Analytics.lastOnboardingStepSeen = 0

        // Auto-validate API key with debounce
        self.apiKeyCancellable = $apiKey
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(600), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.handleAPIKeyChange()
            }
    }

    // MARK: - Navigation

    var canGoBack: Bool {
        currentStep > 0
    }

    var canGoForward: Bool {
        currentStep < OnboardingViewModel.totalSteps - 1
    }

    var isLastStep: Bool {
        currentStep == OnboardingViewModel.totalSteps - 1
    }

    func goToNextStep() {
        guard canGoForward else { return }
        currentStep += 1

        Analytics.send(.onboardingStepViewed, parameters: [
            "step": String(currentStep),
            "stepName": Self.stepName(for: currentStep)
        ])
        Analytics.lastOnboardingStepSeen = currentStep
    }

    func goToPreviousStep() {
        guard canGoBack else { return }
        currentStep -= 1
    }

    // MARK: - Step Validation

    func canProceedFromStep(_ step: Int) -> Bool {
        switch step {
        case 0:
            // Permissions step: both permissions required to continue
            return permissionManager.microphoneGranted && permissionManager.accessibilityGranted
        case 1:
            // API key step: require successful key test
            return keyTestResult == .success
        case 2:
            // Microphone selection: optional, always allowed
            return true
        case 3:
            // Shortcut setup: optional config, always allowed
            return true
        case 4:
            // Tone setup: optional config, always allowed
            return true
        case 5:
            // Startup preferences: always allowed
            return true
        case 6:
            // Complete: always allowed
            return true
        default:
            return false
        }
    }

    // MARK: - Permissions

    func requestMicPermission() {
        permissionManager.requestMicrophonePermission()
    }

    func requestAccessibilityPermission() {
        permissionManager.requestAccessibilityPermission()
    }

    // MARK: - API Key

    var selectedProvider: TranscriptionProvider {
        transcriptionConfig.selectedProvider
    }

    var selectedModel: TranscriptionModelOption {
        transcriptionConfig.selectedModel(for: selectedProvider)
    }

    var availableModels: [TranscriptionModelOption] {
        selectedProvider.models
    }

    func selectProvider(_ provider: TranscriptionProvider) {
        guard provider != selectedProvider else { return }

        var config = transcriptionConfig
        config.selectedProvider = provider
        transcriptionConfig = config
        transcriptionConfig.save()

        resetKeyValidationState(clearAPIKey: true)
    }

    func selectModel(_ modelID: String) {
        guard modelID != selectedModel.id else { return }

        var config = transcriptionConfig
        config.selectModel(modelID, for: selectedProvider)
        transcriptionConfig = config
        transcriptionConfig.save()

        resetKeyValidationState(clearAPIKey: false)
        if !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            handleAPIKeyChange()
        }
    }

    private func hasValidKeyFormat(_ key: String) -> Bool {
        key.count >= selectedProvider.minimumKeyLength
    }

    private func handleAPIKeyChange() {
        resetKeyValidationState(clearAPIKey: false)

        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !trimmed.isEmpty else { return }

        if let prefix = selectedProvider.suggestedKeyPrefix,
           trimmed.count >= prefix.count,
           !trimmed.hasPrefix(prefix) {
            keyTestResult = .failure("\(selectedProvider.displayName) API keys start with \(prefix)")
            return
        }

        guard hasValidKeyFormat(trimmed) else { return }

        isTestingKey = true
        let provider = selectedProvider
        let model = selectedModel
        validationTask = Task {
            await performValidation(trimmed, provider: provider, model: model)
        }
    }

    private func performValidation(
        _ key: String,
        provider: TranscriptionProvider,
        model: TranscriptionModelOption
    ) async {
        let service = TranscriptionServiceFactory.service(for: provider)

        do {
            try await service.validateAPIKey(key, model: model)
            guard !Task.isCancelled else { return }
            keyTestResult = .success
            saveAPIKey(for: provider)
            logger.info("\(provider.displayName) API key validated and saved during onboarding")
        } catch let error as TranscriptionError {
            guard !Task.isCancelled else { return }
            switch error {
            case .invalidAPIKey:
                keyTestResult = .failure("Invalid API key. Please check and try again.")
            case .networkError:
                keyTestResult = .failure("Network error. Please check your connection.")
            case .timeout:
                keyTestResult = .failure("Request timed out. Please try again.")
            case .rateLimited:
                keyTestResult = .failure("Rate limited. Please wait a moment and try again.")
            case .accessDenied:
                if provider == .groq {
                    keyTestResult = .failure("Access denied — Groq may be blocking your VPN or proxy. Try disconnecting it.")
                } else {
                    keyTestResult = .failure("Access denied by \(provider.displayName). Please check the key and try again.")
                }
            default:
                keyTestResult = .failure(error.localizedDescription)
            }
            logger.warning("\(provider.displayName) API key validation failed during onboarding: \(error.localizedDescription)")
        } catch {
            guard !Task.isCancelled else { return }
            keyTestResult = .failure("An unexpected error occurred.")
            logger.error("Unexpected error validating API key: \(error.localizedDescription)")
        }

        guard !Task.isCancelled else { return }
        isTestingKey = false
    }

    func testAPIKey() async {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            keyTestResult = .failure("Please enter an API key.")
            return
        }

        isTestingKey = true
        keyTestResult = nil
        await performValidation(trimmedKey, provider: selectedProvider, model: selectedModel)
    }

    func saveAPIKey(for provider: TranscriptionProvider? = nil) {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return }

        do {
            try keychainManager.saveAPIKey(trimmedKey, for: provider ?? selectedProvider)
        } catch {
            logger.error("Failed to save API key during onboarding: \(error.localizedDescription)")
        }
    }

    // MARK: - Complete Onboarding

    func completeOnboarding() {
        // Persist shortcut and tone settings
        currentShortcut.save()
        toneMappingConfig.save()

        // Stop the demo monitor if still running
        stopDemoListening()

        // Apply launch-at-login preference
        if launchAtLogin {
            loginItemManager.enable()
        } else {
            loginItemManager.disable()
        }

        // Mark onboarding as complete
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")

        Analytics.send(.onboardingCompleted, parameters: [
            "launchAtLogin": String(launchAtLogin)
        ])

        // Notify the app (AppDelegate and OnboardingContainerView listen for this)
        NotificationCenter.default.post(name: .onboardingDidComplete, object: nil)

        logger.info("Onboarding completed successfully")
    }

    // MARK: - Step Names

    static func stepName(for step: Int) -> String {
        switch step {
        case 0: return "Permissions"
        case 1: return "APIKey"
        case 2: return "Microphone"
        case 3: return "Shortcut"
        case 4: return "Tone"
        case 5: return "Startup"
        case 6: return "Complete"
        default: return "Unknown"
        }
    }

    // MARK: - Microphone Selection

    /// Re-enumerates available audio input devices and validates the stored UID.
    func refreshMicDevices() {
        inputDevices.refreshDevices()
    }

    /// Updates the selected microphone UID.
    func selectMicDevice(uid: String) {
        do {
            try inputDevices.selectDevice(uid: uid)
        } catch {
            logger.warning("Failed to select microphone: \(error.localizedDescription)")
        }
    }

    /// Human-readable name of the selected mic for the summary screen.
    var microphoneSummaryValue: String {
        if selectedMicUID.isEmpty {
            return "System Default"
        }
        return availableMicDevices.first(where: { $0.uid == selectedMicUID })?.name ?? "System Default"
    }

    // MARK: - Helpers

    /// Whether at least one permission is missing, used to show a warning on the permissions step.
    var hasPermissionWarning: Bool {
        !permissionManager.microphoneGranted || !permissionManager.accessibilityGranted
    }

    // MARK: - Shortcut Recording

    func startRecordingShortcut(completion: @escaping () -> Void) {
        shortcutRecorder.startRecording(completion: completion)
    }

    func cancelRecordingShortcut() {
        shortcutRecorder.cancelRecording()
    }

    func resetShortcutToDefault() {
        ShortcutBinding.resetToDefault()
        currentShortcut = .defaultFnKey
    }

    // MARK: - Tone Config

    func toneBinding(for group: AppGroup) -> Binding<ToneProfile> {
        ToneMappingConfig.toneBinding(
            for: group,
            get: { [weak self] in self?.toneMappingConfig },
            set: { [weak self] newTone, group in
                self?.toneMappingConfig.setTone(newTone, for: group)
                self?.toneMappingConfig.save()
            }
        )
    }

    // MARK: - Demo (Try It Here)

    func startDemoListening() {
        stopDemoListening()

        let monitor = ShortcutMonitor(shortcut: currentShortcut)
        demoShortcutMonitor = monitor

        monitor.onShortcutDown = { [weak self] in
            Task { @MainActor in
                self?.startDemoRecording()
            }
        }

        monitor.onShortcutUp = { [weak self] in
            Task { @MainActor in
                self?.stopDemoRecording()
            }
        }

        monitor.startMonitoring()
    }

    func stopDemoListening() {
        demoShortcutMonitor?.stopMonitoring()
        demoShortcutMonitor = nil
        demoAudioLevelCancellable?.cancel()
        demoAudioLevelCancellable = nil
        demoAudioRecorder = nil
        isDemoRecording = false
        isDemoTranscribing = false
    }

    func pauseDemoForRecording() {
        demoShortcutMonitor?.stopMonitoring()
    }

    func resumeDemoAfterRecording() {
        demoShortcutMonitor?.shortcut = currentShortcut
        demoShortcutMonitor?.startMonitoring()
    }

    private func startDemoRecording() {
        let recorder = AudioRecorder(inputDevices: inputDevices)
        demoAudioRecorder = recorder

        demoAudioLevelCancellable = recorder.$audioLevel
            .receive(on: RunLoop.main)
            .sink { [weak self] level in
                self?.demoAudioLevel = level
            }

        do {
            try recorder.startRecording()
            isDemoRecording = true
        } catch {
            logger.warning("Demo recording failed to start: \(error.localizedDescription)")
            demoAudioRecorder = nil
            demoAudioLevelCancellable = nil
        }
    }

    private func stopDemoRecording() {
        guard let recorder = demoAudioRecorder else { return }
        isDemoRecording = false
        demoAudioLevel = 0.0
        demoAudioLevelCancellable?.cancel()
        demoAudioLevelCancellable = nil

        guard let audioData = recorder.stopRecording() else {
            demoAudioRecorder = nil
            return
        }
        demoAudioRecorder = nil

        let provider = selectedProvider
        let model = selectedModel

        guard let apiKey = keychainManager.getAPIKey(for: provider), !apiKey.isEmpty else {
            demoText = "(No API key configured)"
            return
        }

        isDemoTranscribing = true
        Task {
            do {
                let service = TranscriptionServiceFactory.service(for: provider)
                let text = try await service.transcribe(
                    audioData: audioData,
                    apiKey: apiKey,
                    model: model,
                    prompt: nil
                )
                demoText = String(text.prefix(280))
            } catch {
                demoText = "(Transcription failed: \(error.localizedDescription))"
                logger.warning("Demo transcription failed: \(error.localizedDescription)")
            }
            isDemoTranscribing = false
        }
    }

    private func resetKeyValidationState(clearAPIKey: Bool) {
        validationTask?.cancel()
        validationTask = nil
        keyTestResult = nil
        isTestingKey = false

        if clearAPIKey {
            apiKey = ""
        }
    }

}
