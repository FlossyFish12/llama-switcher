import Darwin
import Foundation

public protocol ProcessMemoryReading: Sendable {
    func llamaServerRSSBytes() -> UInt64?
}

public struct DarwinProcessMemoryReader: ProcessMemoryReading {
    public init() {}

    public func llamaServerRSSBytes() -> UInt64? {
        let estimatedBytes = proc_listallpids(nil, 0)
        guard estimatedBytes > 0 else { return nil }

        let count = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 64
        var pids = [pid_t](repeating: 0, count: count)
        let actualBytes = pids.withUnsafeMutableBytes { buf in
            proc_listallpids(buf.baseAddress, Int32(buf.count))
        }
        guard actualBytes > 0 else { return nil }

        let pidCount = Int(actualBytes) / MemoryLayout<pid_t>.stride
        let pathCapacity = Int(MAXPATHLEN) * 4
        var pathBuffer = [CChar](repeating: 0, count: pathCapacity)
        var totalRSS: UInt64 = 0
        var matched = false

        for index in 0..<min(pidCount, pids.count) {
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
            guard (rawPath as NSString).lastPathComponent == "llama-server" else { continue }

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
