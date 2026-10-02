import CoreAudio
import XCTest
@testable import Mumble

@MainActor
final class AudioInputDeviceManagerTests: XCTestCase {
    private let builtIn = AudioInputDevice(id: 1, name: "Built-in Microphone", uid: "built-in")
    private let usb = AudioInputDevice(id: 2, name: "USB Microphone", uid: "usb")
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var hardware: TestAudioInputHardware!

    override func setUp() {
        super.setUp()
        suiteName = "AudioInputDeviceManagerTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        hardware = TestAudioInputHardware(devices: [builtIn], defaultID: builtIn.id)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        hardware = nil
        super.tearDown()
    }

    func testSystemDefaultFollowsDockAndUndockWithoutOpeningSettings() throws {
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        let recorder = AudioRecorder(inputDevices: manager)
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), builtIn.id)

        hardware.devices = [builtIn, usb]
        hardware.defaultID = usb.id
        hardware.onChange?()
        XCTAssertEqual(manager.devices, [builtIn, usb])
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), usb.id)
        XCTAssertEqual(manager.selectedUID, "")

        hardware.devices = [builtIn]
        hardware.defaultID = builtIn.id
        hardware.onChange?()
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), builtIn.id)
    }

    func testDefaultChangeIsResolvedEvenBeforeNotificationArrives() throws {
        hardware.devices = [builtIn, usb]
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        hardware.defaultID = usb.id
        XCTAssertEqual(try manager.resolveInputDeviceID(), usb.id)
        XCTAssertEqual(manager.defaultDeviceID, usb.id)
    }

    func testSelectedDeviceDisconnectUpdatesRecorderSettingsAndPersistenceTogether() throws {
        hardware.devices = [builtIn, usb]
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        let recorder = AudioRecorder(inputDevices: manager)
        let settings = SettingsViewModel(
            loginItemManager: LoginItemManager(), audioRecorder: recorder,
            soundPlayer: SoundPlayer(), loadPersistedAPIKeysOnInit: false
        )
        settings.selectDevice(uid: usb.uid)
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), usb.id)

        hardware.devices = [builtIn]
        hardware.onChange?()
        XCTAssertEqual(settings.selectedMicUID, "")
        XCTAssertEqual(settings.availableDevices, [builtIn])
        XCTAssertEqual(defaults.string(forKey: AudioInputDeviceManager.selectionKey), "")
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), builtIn.id)
    }

    func testMissingSelectedDeviceFallsBackWithoutNotification() throws {
        hardware.devices = [builtIn, usb]
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        try manager.selectDevice(uid: usb.uid)
        hardware.devices = [builtIn]
        XCTAssertEqual(try manager.resolveInputDeviceID(), builtIn.id)
        XCTAssertEqual(manager.selectedUID, "")
    }

    func testPersistedSelectionWorksBeforeSettingsIsCreated() throws {
        hardware.devices = [builtIn, usb]
        defaults.set(usb.uid, forKey: AudioInputDeviceManager.selectionKey)
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        let recorder = AudioRecorder(inputDevices: manager)
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), usb.id)
    }

    func testUnavailablePersistedSelectionFallsBackAtLaunch() throws {
        defaults.set(usb.uid, forKey: AudioInputDeviceManager.selectionKey)
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        XCTAssertEqual(manager.selectedUID, "")
        XCTAssertEqual(try manager.resolveInputDeviceID(), builtIn.id)
    }

    func testExplicitSelectionSurvivesSystemDefaultChangeWhileConnected() throws {
        hardware.devices = [builtIn, usb]
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        try manager.selectDevice(uid: builtIn.uid)
        hardware.defaultID = usb.id
        hardware.onChange?()
        XCTAssertEqual(try manager.resolveInputDeviceID(), builtIn.id)
        try manager.selectDevice(uid: "")
        XCTAssertEqual(try manager.resolveInputDeviceID(), usb.id)
    }

    func testReconnectedDeviceUsesItsNewHardwareID() throws {
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        let reconnected = AudioInputDevice(id: 42, name: usb.name, uid: usb.uid)
        hardware.devices = [builtIn, reconnected]
        hardware.defaultID = reconnected.id
        hardware.onChange?()
        XCTAssertEqual(try manager.resolveInputDeviceID(), reconnected.id)
    }

    func testNoDefaultInputFailsCleanlyThenRecovers() throws {
        hardware.devices = []
        hardware.defaultID = kAudioObjectUnknown
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        XCTAssertThrowsError(try manager.resolveInputDeviceID())
        hardware.devices = [builtIn]
        hardware.defaultID = builtIn.id
        XCTAssertEqual(try manager.resolveInputDeviceID(), builtIn.id)
    }

    func testInvalidChoiceDoesNotReplaceWorkingSelection() throws {
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        try manager.selectDevice(uid: builtIn.uid)
        XCTAssertThrowsError(try manager.selectDevice(uid: "missing"))
        XCTAssertEqual(manager.selectedUID, builtIn.uid)
        XCTAssertEqual(try manager.resolveInputDeviceID(), builtIn.id)
    }

    func testOnboardingSelectionIsImmediatelyAvailableToRecorder() throws {
        hardware.devices = [builtIn, usb]
        let manager = AudioInputDeviceManager(hardware: hardware, defaults: defaults)
        let onboarding = OnboardingViewModel(inputDevices: manager)
        let recorder = AudioRecorder(inputDevices: manager)
        onboarding.selectMicDevice(uid: usb.uid)
        XCTAssertEqual(try recorder.inputDevices.resolveInputDeviceID(), usb.id)
        XCTAssertEqual(onboarding.microphoneSummaryValue, usb.name)

        hardware.devices = [builtIn]
        hardware.onChange?()
        XCTAssertEqual(onboarding.selectedMicUID, "")
        XCTAssertEqual(onboarding.availableMicDevices, [builtIn])
    }
}

@MainActor
private final class TestAudioInputHardware: AudioInputHardware {
    var onChange: (() -> Void)?
    var devices: [AudioInputDevice]
    var defaultID: AudioDeviceID

    init(devices: [AudioInputDevice], defaultID: AudioDeviceID) {
        self.devices = devices
        self.defaultID = defaultID
    }

    func inputDevices() -> [AudioInputDevice] { devices }
    func defaultInputDeviceID() -> AudioDeviceID { defaultID }
}
