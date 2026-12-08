import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private func posixRead(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    read(descriptor, buffer, count)
}

extension FileHandle {
    // `read(upToCount:)` blocks on a pipe until `count` bytes or EOF, which deadlocks a
    // request/response peer; this returns what one read(2) yields: empty at EOF, nil if
    // nothing is ready yet.
    func readAvailable(upToCount count: Int) throws -> Data? {
        var buffer = Data(count: count)
        while true {
            let bytesRead = buffer.withUnsafeMutableBytes { raw in
                posixRead(fileDescriptor, raw.baseAddress, count)
            }
            if bytesRead >= 0 {
                buffer.count = bytesRead
                return buffer
            }
            let code = errno
            if code == EINTR { continue }
            if code == EAGAIN || code == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }
}
