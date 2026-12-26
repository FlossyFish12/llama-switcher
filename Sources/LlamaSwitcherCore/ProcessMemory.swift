import Darwin
import Foundation

public protocol ProcessMemoryReading: Sendable {
    func llamaServerRSSBytes() -> UInt64?
}

public struct DarwinProcessMemoryReader: ProcessMemoryReading {
    public let processName: String

    public init(processName: String = "llama-server") {
        self.processName = processName
    }

    public func llamaServerRSSBytes() -> UInt64? {
        // proc_listallpids returns the NUMBER of PIDs (not bytes), while its
        // second parameter expects the buffer size in bytes.
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return nil }

        let capacity = Int(estimatedCount) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard actualCount > 0 else { return nil }

        let pidCount = min(Int(actualCount), pids.count)
        let pathCapacity = Int(MAXPATHLEN) * 4
        var pathBuffer = [CChar](repeating: 0, count: pathCapacity)
        var totalRSS: UInt64 = 0
        var matched = false

        for index in 0..<pidCount {
            let pid = pids[index]
            guard pid > 0 else { continue }

            let pathLen = pathBuffer.withUnsafeMutableBufferPointer { buf in
                proc_pidpath(pid, buf.baseAddress, UInt32(buf.count))
            }
            guard pathLen > 0 else { continue }

            let rawPath = pathBuffer.withUnsafeBufferPointer { buf -> String in
                let bytes = buf.prefix(Int(pathLen)).map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
            guard (rawPath as NSString).lastPathComponent == processName else { continue }

            var taskInfo = proc_taskinfo()
            let infoSize = Int32(MemoryLayout<proc_taskinfo>.stride)
            let readSize = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, infoSize)
            if readSize == infoSize {
                totalRSS += UInt64(taskInfo.pti_resident_size)
                matched = true
            }
        }

        return matched ? totalRSS : nil
    }
}
