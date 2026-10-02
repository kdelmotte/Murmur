import Combine
import CoreAudio
import Foundation

struct AudioInputDevice: Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String
}

@MainActor
protocol AudioInputHardware: AnyObject {
    var onChange: (() -> Void)? { get set }
    func inputDevices() -> [AudioInputDevice]
    func defaultInputDeviceID() -> AudioDeviceID
}

/// Owns microphone selection for both recording and UI, even with all windows closed.
@MainActor
final class AudioInputDeviceManager: ObservableObject {
    static let shared = AudioInputDeviceManager()
    static let selectionKey = "selectedMicrophoneUID"

    @Published private(set) var devices: [AudioInputDevice] = []
    @Published private(set) var selectedUID: String
    @Published private(set) var defaultDeviceID: AudioDeviceID = kAudioObjectUnknown

    private let hardware: AudioInputHardware
    private let defaults: UserDefaults

    init(hardware: AudioInputHardware? = nil, defaults: UserDefaults = .standard) {
        self.hardware = hardware ?? CoreAudioInputHardware()
        self.defaults = defaults
        selectedUID = defaults.string(forKey: Self.selectionKey) ?? ""
        self.hardware.onChange = { [weak self] in
            self?.refreshDevices()
        }
        refreshDevices()
    }

    func refreshDevices() {
        let currentDevices = hardware.inputDevices()
        if devices != currentDevices {
            devices = currentDevices
        }
        let currentDefault = hardware.defaultInputDeviceID()
        if defaultDeviceID != currentDefault {
            defaultDeviceID = currentDefault
        }

        // Clear both the persisted choice and the recorder's choice together.
        if !selectedUID.isEmpty, !devices.contains(where: { $0.uid == selectedUID }) {
            setSelection("")
        }
    }

    func selectDevice(uid: String) throws {
        refreshDevices()
        guard uid.isEmpty || devices.contains(where: { $0.uid == uid }) else {
            throw AudioRecorderError.deviceSelectionFailed(uid: uid)
        }
        setSelection(uid)
    }

    /// Resolve again on every recording, including when a HAL notification is still pending.
    func resolveInputDeviceID() throws -> AudioDeviceID {
        refreshDevices()
        if let selected = devices.first(where: { $0.uid == selectedUID }) {
            return selected.id
        }
        guard defaultDeviceID != kAudioObjectUnknown else {
            throw AudioRecorderError.inputNodeUnavailable
        }
        return defaultDeviceID
    }

    private func setSelection(_ uid: String) {
        guard selectedUID != uid else { return }
        selectedUID = uid
        defaults.set(uid, forKey: Self.selectionKey)
    }
}

/// Listens to HAL events instead of polling or relying on a settings window refresh.
@MainActor
private final class CoreAudioInputHardware: AudioInputHardware {
    var onChange: (() -> Void)?
    private var listener: AudioObjectPropertyListenerBlock?
    private var observedAddresses: [AudioObjectPropertyAddress] = []

    init() {
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.onChange?()
            }
        }
        self.listener = listener
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
            if status == noErr {
                observedAddresses.append(address)
            } else {
                STTLogger.shared.warning("Could not observe audio input changes: \(status)")
            }
        }
    }

    deinit {
        guard let listener else { return }
        for var address in observedAddresses {
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, .main, listener
            )
        }
    }

    func defaultInputDeviceID() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    /// Returns the available audio input devices with their current hardware IDs.
    /// Uses the CoreAudio HAL to enumerate devices.
    func inputDevices() -> [AudioInputDevice] {
        var propertySize: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        // Ask how many devices exist.
        var status = AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propertySize
        )
        guard status == noErr else { return [] }

        let deviceCount = Int(propertySize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: deviceCount)

        status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &propertySize,
            &deviceIDs
        )
        guard status == noErr else { return [] }

        var results: [AudioInputDevice] = []

        for deviceID in deviceIDs {
            // Check the device has input channels.
            var inputAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var bufferListSize: UInt32 = 0
            status = AudioObjectGetPropertyDataSize(deviceID, &inputAddress, 0, nil, &bufferListSize)
            guard status == noErr, bufferListSize > 0 else { continue }

            let bufferListRaw = UnsafeMutableRawPointer.allocate(
                byteCount: Int(bufferListSize),
                alignment: MemoryLayout<AudioBufferList>.alignment
            )
            defer { bufferListRaw.deallocate() }
            let bufferListPointer = bufferListRaw.bindMemory(to: AudioBufferList.self, capacity: 1)
            status = AudioObjectGetPropertyData(deviceID, &inputAddress, 0, nil, &bufferListSize, bufferListPointer)
            guard status == noErr else { continue }

            let bufferList = UnsafeMutableAudioBufferListPointer(bufferListPointer)
            let inputChannels = bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
            guard inputChannels > 0 else { continue }

            // Device name.
            var nameAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceNameCFString,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var name: CFString?
            var nameSize = UInt32(MemoryLayout<CFString?>.size)
            status = withUnsafeMutableBytes(of: &name) { nameBytes in
                AudioObjectGetPropertyData(
                    deviceID,
                    &nameAddress,
                    0,
                    nil,
                    &nameSize,
                    nameBytes.baseAddress!
                )
            }
            guard status == noErr, let name else { continue }

            // Device UID.
            var uidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uid: CFString?
            var uidSize = UInt32(MemoryLayout<CFString?>.size)
            status = withUnsafeMutableBytes(of: &uid) { uidBytes in
                AudioObjectGetPropertyData(
                    deviceID,
                    &uidAddress,
                    0,
                    nil,
                    &uidSize,
                    uidBytes.baseAddress!
                )
            }
            guard status == noErr, let uid else { continue }

            results.append(AudioInputDevice(id: deviceID, name: name as String, uid: uid as String))
        }

        return results
    }

}
