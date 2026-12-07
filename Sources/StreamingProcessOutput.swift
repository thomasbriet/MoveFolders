import Cocoa
import Darwin
import NetFS
import ServiceManagement

final class StreamingProcessOutput: @unchecked Sendable {
    struct Snapshot {
        let data: Data
        let wasTruncated: Bool
    }

    private let lock = NSLock()
    private let captureLimit: Int
    private var capturedData = Data()
    private var recordBuffer = Data()
    private var wasTruncated = false
    private var finished = false

    init(captureLimit: Int) {
        self.captureLimit = max(1, captureLimit)
    }

    @discardableResult
    func readAvailable(from handle: FileHandle, onData: (() -> Void)? = nil, onRecord: (String) -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return false }
        let data = handle.availableData
        guard !data.isEmpty else { return false }
        onData?()
        consumeLocked(data, onRecord: onRecord)
        return true
    }

    func finishReading(from handle: FileHandle, onRecord: (String) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        finished = true
        consumeLocked(handle.readDataToEndOfFile(), onRecord: onRecord)
        if !recordBuffer.isEmpty {
            onRecord(String(decoding: recordBuffer, as: UTF8.self))
            recordBuffer.removeAll(keepingCapacity: false)
        }
        trimCapturedDataLocked()
    }

    func stopWithoutDraining() {
        lock.lock()
        finished = true
        lock.unlock()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(data: capturedData, wasTruncated: wasTruncated)
    }

    private func consumeLocked(_ data: Data, onRecord: (String) -> Void) {
        guard !data.isEmpty else { return }
        capturedData.append(data)
        let trimThreshold = captureLimit * 2
        if capturedData.count > trimThreshold {
            let removeCount = capturedData.count - captureLimit
            capturedData.removeSubrange(capturedData.startIndex..<capturedData.index(capturedData.startIndex, offsetBy: removeCount))
            wasTruncated = true
        }

        recordBuffer.append(data)
        var recordStart = recordBuffer.startIndex
        for index in recordBuffer.indices {
            let byte = recordBuffer[index]
            guard byte == 0x0A || byte == 0x0D else { continue }
            onRecord(String(decoding: recordBuffer[recordStart..<index], as: UTF8.self))
            recordStart = recordBuffer.index(after: index)
        }
        if recordStart != recordBuffer.startIndex {
            recordBuffer.removeSubrange(recordBuffer.startIndex..<recordStart)
        }
    }

    private func trimCapturedDataLocked() {
        guard capturedData.count > captureLimit else { return }
        let removeCount = capturedData.count - captureLimit
        capturedData.removeSubrange(capturedData.startIndex..<capturedData.index(capturedData.startIndex, offsetBy: removeCount))
        wasTruncated = true
    }
}
