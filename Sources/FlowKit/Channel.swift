import Darwin
import Foundation

/// Each connection carries one length-prefixed request and one response.
public enum Channel {
    public static let path = "/var/run/cn.astation.mihomo.sock"
    private static let limit = 32 * 1024 * 1024

    enum Failure: LocalizedError {
        case unavailable, unauthorized, timeout, tooLarge

        var errorDescription: String? {
            switch self {
            case .unavailable: return "无法连接后台服务，请检查服务是否已安装并运行。"
            case .unauthorized: return "无法验证后台服务或当前用户的身份。"
            case .timeout: return "后台服务响应超时，请稍后重试。"
            case .tooLarge: return "数据超过 32 MB，请减少订阅后重试。"
            }
        }
    }

    public static func send(_ request: Data, path: String = Channel.path,
                            serverUID: uid_t = 0, timeout: Int = 15) throws -> Data {
        guard request.count <= limit else { throw Failure.tooLarge }
        let deadline = DispatchTime.now() + .seconds(max(0, min(timeout, 3600)))
        let fd = try makeSocket()
        defer { close(fd) }
        try configure(fd)
        try address(path) { address, length in
            if connect(fd, address, length) != 0 {
                guard errno == EINPROGRESS else { throw Failure.unavailable }
                try wait(fd, events: POLLOUT, until: deadline)
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout.size(ofValue: error))
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0
                else { throw Failure.unavailable }
            }
        }
        try checkPeer(fd, expected: serverUID)
        try writeFrame(request, to: fd, until: deadline)
        return try readFrame(from: fd, until: deadline)
    }

    public static func serve(path: String = Channel.path, clientUID: uid_t,
                             handler: @escaping @Sendable (Data) -> Data) throws -> Never {
        let listener = try listenAt(path, clientUID: clientUID)
        defer {
            close(listener)
            unlink(path)
        }
        let slots = DispatchSemaphore(value: 4)
        while true {
            slots.wait()
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else {
                let error = errno
                slots.signal()
                if error == EINTR || error == ECONNABORTED { continue }
                throw Failure.unavailable
            }
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    close(fd)
                    slots.signal()
                }
                // A failed or abandoned client must never tear down the service.
                try? respond(fd, clientUID: clientUID, handler: handler)
            }
        }
    }

    static func respond(_ fd: Int32, clientUID: uid_t, handler: (Data) -> Data) throws {
        try configure(fd)
        try checkPeer(fd, expected: clientUID)
        let request = try readFrame(from: fd, until: .now() + .seconds(15))
        try writeFrame(handler(request), to: fd, until: .now() + .seconds(15))
    }

    private static func address(_ path: String,
                                _ operation: (UnsafePointer<sockaddr>, socklen_t) throws -> Void) throws {
        var value = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              bytes.count <= MemoryLayout.size(ofValue: value.sun_path) else { throw Failure.unavailable }
        value.sun_family = sa_family_t(AF_UNIX)
        value.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &value.sun_path) { $0.copyBytes(from: bytes) }
        try withUnsafePointer(to: &value) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.unavailable }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    static func listenAt(_ path: String, clientUID: uid_t) throws -> Int32 {
        let listener = try makeSocket()
        do {
            try address(path) { address, length in
                // Only replace an old socket in a directory controlled by this service.
                let directory = (path as NSString).deletingLastPathComponent
                var info = stat()
                guard lstat(directory, &info) == 0, info.st_uid == geteuid(),
                      info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o002 == 0,
                      info.st_mode & 0o020 == 0 || directory == "/var/run"
                else { throw Failure.unauthorized }
                if lstat(path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0
                    else { throw Failure.unavailable }
                }
                guard bind(listener, address, length) == 0 else { throw Failure.unavailable }
                guard fchmodat(AT_FDCWD, path, 0o600, AT_SYMLINK_NOFOLLOW) == 0,
                      lchown(path, clientUID, gid_t.max) == 0,
                      listen(listener, 8) == 0 else {
                    unlink(path)
                    throw Failure.unavailable
                }
            }
            return listener
        } catch {
            close(listener)
            throw error
        }
    }

    private static func configure(_ fd: Int32) throws {
        var flag: Int32 = 1
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0
        else { throw Failure.unavailable }
    }

    private static func checkPeer(_ fd: Int32, expected: uid_t) throws {
        var uid = uid_t.max
        var gid = gid_t.max
        guard getpeereid(fd, &uid, &gid) == 0, uid == expected else { throw Failure.unauthorized }
    }

    private static func wait(_ fd: Int32, events: Int32, until deadline: DispatchTime) throws {
        var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw Failure.timeout }
            let millis = (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000
            let status = poll(&descriptor, 1, Int32(clamping: millis))
            if status > 0 { return }
            if status == 0 { throw Failure.timeout }
            if errno != EINTR { throw Failure.unavailable }
        }
    }

    private static func transfer(_ fd: Int32, count: Int, events: Int32, until deadline: DispatchTime,
                                 _ operation: (Int, Int) -> Int) throws {
        var offset = 0
        while offset < count {
            try wait(fd, events: events, until: deadline)
            let moved = operation(offset, count - offset)
            if moved < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard moved > 0 else { throw Failure.unavailable }
            offset += moved
        }
    }

    private static func writeFrame(_ data: Data, to fd: Int32, until deadline: DispatchTime) throws {
        guard data.count <= limit else { throw Failure.tooLarge }
        func writeAll(_ buffer: UnsafeRawBufferPointer) throws {
            guard let pointer = buffer.baseAddress else { return }
            try transfer(fd, count: buffer.count, events: POLLOUT, until: deadline) {
                Darwin.write(fd, pointer + $0, $1)
            }
        }
        try withUnsafeBytes(of: UInt32(data.count).bigEndian, writeAll)
        try data.withUnsafeBytes(writeAll)
    }

    private static func readFrame(from fd: Int32, until deadline: DispatchTime) throws -> Data {
        func readAll(_ buffer: UnsafeMutableRawBufferPointer) throws {
            guard let pointer = buffer.baseAddress else { return }
            try transfer(fd, count: buffer.count, events: POLLIN, until: deadline) {
                Darwin.read(fd, pointer + $0, $1)
            }
        }
        var length: UInt32 = 0
        try withUnsafeMutableBytes(of: &length, readAll)
        let count = Int(UInt32(bigEndian: length))
        guard count <= limit else { throw Failure.tooLarge }
        var result = Data(count: count)
        try result.withUnsafeMutableBytes(readAll)
        return result
    }
}
