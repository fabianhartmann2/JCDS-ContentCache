import Darwin
import Foundation

struct StatusSocket: Sendable {
    struct Listener: Sendable {
        fileprivate let socketFD: Int32
        fileprivate let lockFD: Int32
    }

    let directory: String
    private var path: String { "\(directory)/health.sock" }

    private static let request = Data("GET /health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".utf8)
    private static let response = Data("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK".utf8)

    func makeListener() throws -> Listener {
        guard mkdir(directory, 0o700) == 0 || errno == EEXIST else { throw posixError() }
        var info = stat()
        guard lstat(directory, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), (info.st_mode & 0o077) == 0 else {
            throw POSIXError(.EACCES)
        }
        let lock = open("\(directory)/listener.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw posixError() }
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw posixError() }
            // An earlier process can leave its socket pathname after an unclean exit.
            if lstat(path, &info) == 0 {
                guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == geteuid() else {
                    throw POSIXError(.EACCES)
                }
                guard unlink(path) == 0 else { throw posixError() }
            } else if errno != ENOENT {
                throw posixError()
            }
            let socketFD = try makeSocket()
            do {
                guard try withAddress({ bind(socketFD, $0, $1) }) == 0 else { throw posixError() }
                guard chmod(path, 0o600) == 0, listen(socketFD, 4) == 0 else { throw posixError() }
                return Listener(socketFD: socketFD, lockFD: lock)
            } catch {
                close(socketFD)
                throw error
            }
        } catch {
            close(lock)
            throw error
        }
    }

    func serve(_ listener: Listener) {
        defer {
            close(listener.socketFD)
            unlink(path)
            close(listener.lockFD)
        }
        while true {
            let accepted = accept(listener.socketFD, nil, nil)
            if accepted < 0 {
                if errno == EINTR { continue }
                return
            }
            defer { close(accepted) }
            guard matchesEffectiveUser(accepted), (try? configure(accepted)) != nil,
                  readExactly(Self.request.count, from: accepted) == Self.request else { continue }
            _ = writeAll(Self.response, to: accepted)
        }
    }

    func isResponsive() -> Bool {
        do {
            let socketFD = try makeSocket()
            defer { close(socketFD) }
            guard try withAddress({ connect(socketFD, $0, $1) }) == 0,
                  matchesEffectiveUser(socketFD), writeAll(Self.request, to: socketFD) else { return false }
            return readExactly(Self.response.count, from: socketFD) == Self.response
        } catch {
            return false
        }
    }

    private func matchesEffectiveUser(_ socketFD: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(socketFD, &uid, &gid) == 0 && uid == geteuid()
    }

    private func makeSocket() throws -> Int32 {
        let socketFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketFD >= 0 else { throw posixError() }
        do {
            try configure(socketFD)
            return socketFD
        } catch {
            close(socketFD)
            throw error
        }
    }

    private func configure(_ socketFD: Int32) throws {
        var one: Int32 = 1
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        guard setsockopt(socketFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0,
              setsockopt(socketFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0,
              setsockopt(socketFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw posixError()
        }
    }

    private func withAddress<T>(_ use: (UnsafePointer<sockaddr>, socklen_t) -> T) throws -> T {
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard !path.utf8.contains(0), bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw POSIXError(.ENAMETOOLONG)
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            for (index, byte) in bytes.enumerated() { buffer[index] = UInt8(bitPattern: byte) }
        }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                use($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private func readExactly(_ count: Int, from socketFD: Int32) -> Data? {
        var buffer = Data(count: count)
        let complete = buffer.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                guard let base = bytes.baseAddress else { return false }
                let received = recv(socketFD, base.advanced(by: offset), count - offset, 0)
                guard received > 0 else { return false }
                offset += received
            }
            return true
        }
        return complete ? buffer : nil
    }

    private func writeAll(_ data: Data, to socketFD: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                guard let base = bytes.baseAddress else { return false }
                let written = send(socketFD, base.advanced(by: offset), bytes.count - offset, 0)
                guard written > 0 else { return false }
                offset += written
            }
            return true
        }
    }

    private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
