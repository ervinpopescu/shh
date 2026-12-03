import Foundation
import XCTest

@testable import ShhCore
@testable import ShhVoice

final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    var value: T {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }

    init(_ value: T) {
        self._value = value
    }
}

func makeTempWavHandle(duration: TimeInterval = 0.5) throws -> AudioRecordingHandle {
    let handle = try AudioRecordingHandle.createTemporary(fileExtension: "wav")
    let wavData = VoiceAudioFormat.createSyntheticWavData(duration: duration)
    try wavData.write(to: handle.url)
    return handle
}

extension XCTestCase {
    func assertTranscriptionError(
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: () async throws -> some Any,
        verify: (TranscriptionError) -> Void
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected TranscriptionError", file: file, line: line)
        } catch let error as TranscriptionError {
            verify(error)
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }
}
