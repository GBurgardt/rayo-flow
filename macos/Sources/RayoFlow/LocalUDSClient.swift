import Foundation
import Darwin

/// Native POSIX AF_UNIX binary IPC client for local rayo-whisper-fast v9.0:
///   - Persistent SOCK_STREAM pool to /tmp/rayo-whisper-fast.sock (<0.4ms wire overhead)
///   - EINTR-safe, SO_NOSIGPIPE on all sockets, clean stale-pool flush
///   - 8-byte SOCK_DGRAM to /tmp/rayo-whisper-abort.sock (<50us speculative abort + Key-Down Metal GPU pre-wake)
final class LocalUDSClient {
    static let shared = LocalUDSClient()

    struct Result {
        let ok: Bool
        let aborted: Bool
        let whisperMs: Int
        let audioCtx: Int
        let text: String
    }

    private static let reqMagic: UInt32  = 0x52594639 // "RYF9"
    private static let respMagic: UInt32 = 0x52595239 // "RYR9"

    private let streamSockPath = "/tmp/rayo-whisper-fast.sock"
    private let dgramSockPath = "/tmp/rayo-whisper-abort.sock"
    private let dgramLock = NSLock()
    private var dgramFD: Int32 = -1
    private var dgramAddr = sockaddr_un()
    private var dgramAddrLen: socklen_t = 0

    private let poolLock = NSLock()
    private var idleFDs: [Int32] = []

    private init() {
        setupDgramSocket()
    }

    deinit {
        dgramLock.lock()
        if dgramFD >= 0 { Darwin.close(dgramFD); dgramFD = -1 }
        dgramLock.unlock()
        flushPool()
    }

    private func setupDgramSocket() {
        let fd = Darwin.socket(AF_UNIX, SOCK_DGRAM, 0)
        guard fd >= 0 else { return }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { cstr in
                _ = strlcpy(cstr, dgramSockPath, 104)
            }
        }
        dgramLock.lock()
        dgramFD = fd
        dgramAddr = addr
        dgramAddrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        dgramLock.unlock()
    }

    /// Returns true if datagram was delivered; false triggers HTTP fallback for abortSpec.
    @discardableResult
    func sendDgram(_ value: UInt64) -> Bool {
        dgramLock.lock()
        defer { dgramLock.unlock() }
        guard dgramFD >= 0 else { return false }
        var v = value.littleEndian
        var addrCopy = dgramAddr
        var sentBytes: ssize_t = -1
        withUnsafePointer(to: &addrCopy) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                sentBytes = withUnsafeBytes(of: &v) { raw in
                    Darwin.sendto(dgramFD, raw.baseAddress, raw.count, MSG_DONTWAIT, sa, dgramAddrLen)
                }
            }
        }
        return sentBytes == MemoryLayout<UInt64>.size
    }

    func wakeGPU() {
        _ = sendDgram(0)
    }

    @discardableResult
    func abortSpec(id: UInt64) -> Bool {
        guard id != 0 else { return true }
        return sendDgram(id)
    }

    private func checkoutFD() -> (fd: Int32, fromPool: Bool)? {
        poolLock.lock()
        if let fd = idleFDs.popLast() {
            poolLock.unlock()
            return (fd, true)
        }
        poolLock.unlock()
        guard let fresh = connectNewFD() else { return nil }
        return (fresh, false)
    }

    private func flushPool() {
        poolLock.lock()
        let old = idleFDs
        idleFDs.removeAll()
        poolLock.unlock()
        for fd in old { Darwin.close(fd) }
    }

    private func checkinFD(_ fd: Int32) {
        poolLock.lock()
        if idleFDs.count < 4 {
            idleFDs.append(fd)
            poolLock.unlock()
        } else {
            poolLock.unlock()
            Darwin.close(fd)
        }
    }

    private func connectNewFD() -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: 104) { cstr in
                _ = strlcpy(cstr, streamSockPath, 104)
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    private func sendAll(fd: Int32, bytes: UnsafeRawPointer, count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = Darwin.send(fd, bytes.advanced(by: sent), count - sent, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            sent += n
        }
        return true
    }

    private func recvAll(fd: Int32, dst: UnsafeMutableRawPointer, count: Int) -> Bool {
        var got = 0
        while got < count {
            let n = Darwin.recv(fd, dst.advanced(by: got), count - got, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { return false }
            got += n
        }
        return true
    }

    func inferSync(
        audioData: Data,
        isRawPCM: Bool,
        language: String,
        prompt: String,
        specId: UInt64,
        abortSpecId: UInt64
    ) -> Result? {
        let langData = Data(language.utf8).prefix(64)
        let promptData = Data(prompt.utf8).prefix(8192)

        // Combine 32B header + lang + prompt into 1 compact buffer (zero copy of audioData)
        var preamble = Data(capacity: 32 + langData.count + promptData.count)
        func appendLE<T: FixedWidthInteger>(_ val: T) {
            var v = val.littleEndian
            withUnsafeBytes(of: &v) { preamble.append(contentsOf: $0) }
        }
        appendLE(Self.reqMagic)
        appendLE(UInt32(isRawPCM ? 1 : 0))
        appendLE(specId)
        appendLE(abortSpecId)
        appendLE(UInt16(langData.count))
        appendLE(UInt16(promptData.count))
        appendLE(UInt32(audioData.count))
        preamble.append(langData)
        preamble.append(promptData)

        // Retry ONLY if failure came from a stale pooled FD (never double-retry a 30s timeout on a fresh FD)
        for attempt in 0..<2 {
            let checked: (fd: Int32, fromPool: Bool)
            if attempt == 0 {
                guard let c = checkoutFD() else { return nil }
                checked = c
            } else {
                guard let fresh = connectNewFD() else { return nil }
                checked = (fresh, false)
            }
            let fd = checked.fd

            let sent = preamble.withUnsafeBytes { pRaw in
                sendAll(fd: fd, bytes: pRaw.baseAddress!, count: pRaw.count)
            } && (audioData.isEmpty || audioData.withUnsafeBytes { aRaw in
                sendAll(fd: fd, bytes: aRaw.baseAddress!, count: aRaw.count)
            })

            if !sent {
                Darwin.close(fd)
                if checked.fromPool {
                    flushPool()
                    continue
                }
                return nil
            }

            var respHdr = [UInt8](repeating: 0, count: 24)
            let gotHdr = respHdr.withUnsafeMutableBytes { recvAll(fd: fd, dst: $0.baseAddress!, count: 24) }
            if !gotHdr {
                Darwin.close(fd)
                if checked.fromPool {
                    flushPool()
                    continue
                }
                return nil
            }

            let magic: UInt32 = respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
            guard magic == Self.respMagic else {
                Darwin.close(fd)
                return nil
            }
            let ok = respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt16.self).littleEndian } != 0
            let aborted = respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self).littleEndian } != 0
            let whisperMs = Int(respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian })
            let audioCtx = Int(respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian })
            let textBytes = Int(respHdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self).littleEndian })

            guard textBytes >= 0 && textBytes < 2_000_000 else {
                Darwin.close(fd)
                return nil
            }

            var text = ""
            if textBytes > 0 {
                var textBuf = [UInt8](repeating: 0, count: textBytes)
                let gotText = textBuf.withUnsafeMutableBytes { recvAll(fd: fd, dst: $0.baseAddress!, count: textBytes) }
                if !gotText {
                    Darwin.close(fd)
                    return nil
                }
                text = String(decoding: textBuf, as: UTF8.self)
            }

            checkinFD(fd)
            return Result(ok: ok, aborted: aborted, whisperMs: whisperMs, audioCtx: audioCtx, text: text)
        }
        return nil
    }
}
