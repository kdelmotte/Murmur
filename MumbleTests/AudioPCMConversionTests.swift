import XCTest
@testable import Mumble

final class AudioPCMConversionTests: XCTestCase {
    func testClippingAndLittleEndianEncoding() {
        let samples: [Float] = [-2, -1, -0.5, 0, 0.5, 1, 2]
        let input = samples.withUnsafeBytes { Data($0) }
        XCTAssertEqual(AudioRecorder.float32ToInt16(input), Data([
            0x01, 0x80, 0x01, 0x80, 0x01, 0xC0, 0x00, 0x00,
            0xFF, 0x3F, 0xFF, 0x7F, 0xFF, 0x7F
        ]))
    }

    func testEmptyInput() {
        XCTAssertEqual(AudioRecorder.float32ToInt16(Data()), Data())
    }

    func testMatchesPreviousConversionForRepresentativeAudio() {
        let samples = (0..<32_000).map { Float(sin(Double($0) * 0.1) * 1.2) }
        let input = samples.withUnsafeBytes { Data($0) }
        var expected = Data()
        for value in samples {
            var sample = Int16(max(-1.0, min(1.0, value)) * Float(Int16.max)).littleEndian
            withUnsafeBytes(of: &sample) { expected.append(contentsOf: $0) }
        }
        XCTAssertEqual(AudioRecorder.float32ToInt16(input), expected)
    }
}
