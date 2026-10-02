// AudioRecorder.swift
// Mumble
//
// Audio recording engine using AVAudioEngine.
// Captures mono 16kHz PCM audio suitable for speech-to-text,
// exposes a live RMS audio level for waveform visualization,
// and returns WAV-formatted data on stop.

import AVFoundation
import Combine
import CoreAudio

// MARK: - Error Types

enum AudioRecorderError: LocalizedError {
    case engineStartFailed(underlying: Error)
    case inputNodeUnavailable
    case noAudioData
    case deviceSelectionFailed(uid: String)
    case formatConversionFailed
    case microphonePermissionDenied

    var errorDescription: String? {
        switch self {
        case .engineStartFailed(let underlying):
            return "Failed to start audio engine: \(underlying.localizedDescription)"
        case .inputNodeUnavailable:
            return "No audio input node available. Check that a microphone is connected."
        case .noAudioData:
            return "Recording produced no audio data."
        case .deviceSelectionFailed(let uid):
            return "Could not select audio device with UID: \(uid)"
        case .formatConversionFailed:
            return "Failed to create the required audio format for recording."
        case .microphonePermissionDenied:
            return "Microphone access is required. Grant permission in System Settings > Privacy & Security > Microphone."
        }
    }
}

// MARK: - AudioRecorder

@MainActor
final class AudioRecorder: ObservableObject {

    // MARK: Published State

    @Published private(set) var isRecording = false

    /// RMS audio level in 0.0 ... 1.0, updated from the tap block.
    /// Drive a waveform / level-meter visualisation from this value.
    @Published private(set) var audioLevel: Float = 0.0

    /// Peak audio level observed during the current (or most recent) recording session.
    /// Read this after `stopRecording()` to determine if the recording contained speech.
    private(set) var peakAudioLevel: Float = 0.0

    // MARK: Private Properties

    private let logger = STTLogger.shared

    private var audioEngine: AVAudioEngine?
    private var pcmBuffers: [Data] = []
    private var recordingFormat: AVAudioFormat?

    let inputDevices: AudioInputDeviceManager

    // Prevent queued tap callbacks from an old engine entering a later recording.
    private var recordingID: UUID?

    /// Smoothing factor for the audio-level EMA (exponential moving average).
    /// Closer to 1.0 = more responsive, closer to 0.0 = smoother.
    private let levelSmoothing: Float = 0.5

    // Target recording parameters
    private let targetSampleRate: Double = 16_000
    private let targetChannelCount: AVAudioChannelCount = 1

    // MARK: - Lifecycle

    init(inputDevices: AudioInputDeviceManager? = nil) {
        self.inputDevices = inputDevices ?? .shared
    }

    deinit {
        // Stop any remaining engine before releasing it.
        let engine = audioEngine
        audioEngine = nil
        engine?.stop()
    }

    // MARK: - Public API

    /// Select a specific input device by its UID.
    /// Pass `nil` to revert to the system default.
    func selectInputDevice(uid: String?) throws {
        try inputDevices.selectDevice(uid: uid ?? "")
    }

    /// Begin recording. Throws on failure.
    func startRecording() throws {
        guard !isRecording else { return }

        pcmBuffers.removeAll()
        peakAudioLevel = 0.0

        // Explicitly bind every new engine to the current route. AVAudioEngine's
        // implicit default can otherwise retain an old device after dock changes.
        let deviceID = try inputDevices.resolveInputDeviceID()
        let engine = AVAudioEngine()
        try setAudioEngineInputDevice(engine: engine, deviceID: deviceID)

        let inputNode = engine.inputNode

        // Determine the hardware format so we can install a tap that the
        // input node can actually service. AVAudioEngine requires the tap
        // format's channel count to match the input node's output bus.
        let hardwareFormat = inputNode.outputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw AudioRecorderError.inputNodeUnavailable
        }

        // Match the hardware channels as well as its sample rate. Convert to
        // mono afterwards so stereo USB interfaces use a valid tap format.
        let tapFormat = hardwareFormat

        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: targetChannelCount,
            interleaved: false
        ) else {
            throw AudioRecorderError.formatConversionFailed
        }

        let converter = AVAudioConverter(from: tapFormat, to: outputFormat)
        guard let converter else {
            throw AudioRecorderError.formatConversionFailed
        }
        converter.downmix = true

        self.recordingFormat = outputFormat

        // Buffer size: ~100ms of audio at the hardware sample rate.
        let bufferSize: AVAudioFrameCount = AVAudioFrameCount(hardwareFormat.sampleRate * 0.1)

        let recordingID = UUID()
        self.recordingID = recordingID
        let ratio = outputFormat.sampleRate / tapFormat.sampleRate
        inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: tapFormat) {
            [weak self] (buffer, _) in

            // --- Sample-rate conversion to 16 kHz ---
            let outputFrameCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1

            guard let convertedBuffer = AVAudioPCMBuffer(
                pcmFormat: outputFormat,
                frameCapacity: outputFrameCapacity
            ) else { return }

            var error: NSError?
            var allConsumed = false
            converter.convert(to: convertedBuffer, error: &error) { _, outStatus in
                if allConsumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                allConsumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard error == nil, convertedBuffer.frameLength > 0 else { return }
            let level = Self.rmsLevel(from: convertedBuffer)

            // Append raw Float32 PCM bytes.
            if let channelData = convertedBuffer.floatChannelData?[0] {
                let byteCount = Int(convertedBuffer.frameLength) * MemoryLayout<Float>.size
                let data = Data(bytes: channelData, count: byteCount)

                Task { @MainActor [weak self] in
                    guard let self, self.recordingID == recordingID, self.isRecording else { return }
                    self.pcmBuffers.append(data)
                    self.peakAudioLevel = max(self.peakAudioLevel, level)
                    self.audioLevel = self.audioLevel * (1 - self.levelSmoothing)
                        + level * self.levelSmoothing
                }
            }
        }

        do {
            engine.prepare()
            try engine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            self.recordingID = nil
            throw AudioRecorderError.engineStartFailed(underlying: error)
        }

        audioEngine = engine
        isRecording = true
        logger.info("Recording started (device ID: \(deviceID), selection: \(self.inputDevices.selectedUID))")
    }

    /// Stop recording and return the captured audio as WAV-formatted `Data`.
    /// Returns `nil` when there is nothing to return (no audio was captured).
    @discardableResult
    func stopRecording() -> Data? {
        guard isRecording, let engine = audioEngine else { return nil }

        recordingID = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        audioEngine = nil
        isRecording = false
        audioLevel = 0.0

        logger.info("Recording stopped, buffer count: \(self.pcmBuffers.count)")

        guard !pcmBuffers.isEmpty, let format = recordingFormat else {
            return nil
        }

        let rawPCM = combineBuffers(pcmBuffers)
        pcmBuffers.removeAll()

        guard !rawPCM.isEmpty else { return nil }

        // Convert Float32 PCM to Int16 PCM and wrap in a WAV container.
        let int16Data = Self.float32ToInt16(rawPCM)
        let wav = wavData(from: int16Data, sampleRate: UInt32(format.sampleRate), channels: UInt16(format.channelCount))
        return wav
    }

    // MARK: - Device Selection (CoreAudio HAL)

    /// Point an AVAudioEngine's input node at a specific hardware device.
    private nonisolated func setAudioEngineInputDevice(engine: AVAudioEngine, deviceID: AudioDeviceID) throws {
        // Set the device on the engine's input node's underlying audio unit.
        let inputNode = engine.inputNode
        guard let audioUnit = inputNode.audioUnit else {
            throw AudioRecorderError.inputNodeUnavailable
        }
        var devID = deviceID
        let setStatus = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard setStatus == noErr else {
            throw AudioRecorderError.engineStartFailed(underlying: NSError(domain: NSOSStatusErrorDomain, code: Int(setStatus)))
        }
    }

    // MARK: - Audio Level

    /// Compute the RMS level of a buffer and return a normalised 0...1 value.
    private nonisolated static func rmsLevel(from buffer: AVAudioPCMBuffer) -> Float {
        guard let channelData = buffer.floatChannelData, buffer.frameLength > 0 else {
            return 0.0
        }
        let samples = channelData[0]
        let count = Int(buffer.frameLength)

        var sumOfSquares: Float = 0
        for i in 0..<count {
            let sample = samples[i]
            sumOfSquares += sample * sample
        }
        let rms = sqrtf(sumOfSquares / Float(count))

        // Map RMS to a 0...1 range. Speech typically peaks around -12 dB
        // (RMS ~0.25). We use a gentle curve so quiet speech still registers.
        let normalized = min(rms * 5.0, 1.0)
        return normalized
    }

    // MARK: - PCM / WAV Helpers

    private func combineBuffers(_ buffers: [Data]) -> Data {
        var combined = Data()
        combined.reserveCapacity(buffers.reduce(0) { $0 + $1.count })
        for buffer in buffers {
            combined.append(buffer)
        }
        return combined
    }

    /// Convert Float32 sample data to Int16 (little-endian).
    nonisolated static func float32ToInt16(_ float32Data: Data) -> Data {
        let sampleCount = float32Data.count / MemoryLayout<Float>.size
        var int16Data = Data(count: sampleCount * MemoryLayout<Int16>.size)

        float32Data.withUnsafeBytes { source in
            int16Data.withUnsafeMutableBytes { destination in
                for i in 0..<sampleCount {
                    let value = source.loadUnaligned(fromByteOffset: i * MemoryLayout<Float>.size, as: Float.self)
                    let clamped = max(-1.0, min(1.0, value))
                    let sample = Int16(clamped * Float(Int16.max)).littleEndian
                    destination.storeBytes(of: sample, toByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                }
            }
        }
        return int16Data
    }

    /// Build a complete WAV file (RIFF header + PCM 16-bit data).
    private func wavData(from pcmData: Data, sampleRate: UInt32, channels: UInt16) -> Data {
        let bitsPerSample: UInt16 = 16
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize  // 36 bytes of header fields before data

        var header = Data(capacity: 44)

        // RIFF chunk descriptor
        header.append(contentsOf: "RIFF".utf8)                          // ChunkID
        header.append(littleEndian: chunkSize)                           // ChunkSize
        header.append(contentsOf: "WAVE".utf8)                          // Format

        // "fmt " sub-chunk
        header.append(contentsOf: "fmt ".utf8)                          // Subchunk1ID
        header.append(littleEndian: UInt32(16))                          // Subchunk1Size (PCM)
        header.append(littleEndian: UInt16(1))                           // AudioFormat (1 = PCM)
        header.append(littleEndian: channels)                            // NumChannels
        header.append(littleEndian: sampleRate)                          // SampleRate
        header.append(littleEndian: byteRate)                            // ByteRate
        header.append(littleEndian: blockAlign)                          // BlockAlign
        header.append(littleEndian: bitsPerSample)                       // BitsPerSample

        // "data" sub-chunk
        header.append(contentsOf: "data".utf8)                          // Subchunk2ID
        header.append(littleEndian: dataSize)                            // Subchunk2Size

        var wav = header
        wav.append(pcmData)
        return wav
    }
}

// MARK: - Data + Little Endian Helpers

private extension Data {
    mutating func append(littleEndian value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func append(littleEndian value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
