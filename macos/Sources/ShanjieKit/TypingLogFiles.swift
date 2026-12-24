// Not in a plain `make bundle` or a release: only scripts/spike-screen.sh sets the flag, and `swift test` builds debug.
#if SHANJIE_TYPING_LOG || DEBUG
import Foundation

/// The typing log's files: one per UTC day, one JSON object per line, in the input method's own container. The only code that touches
/// them. Everything runs on one background queue; a failure costs records, never typing. `log` gets a fixed word and a number.
public final class TypingLogFiles: TypingLogSink, @unchecked Sendable {
    /// scripts/build-app.sh looks for this name in the built app.
    public static let folder = "shanjie-typing-log"
    public static let capacity = 64 << 20
    static let days = 90, maxWaiting = 256
    private static let day = 86_400

    private struct Failure: Error { let code: Int32 }

    let queue = DispatchQueue(label: "com.nyanako.inputmethod.shanjie.typinglog", qos: .utility)
    private let directory: URL, capacity: Int, now: @Sendable () -> Date, log: @Sendable (StaticString, Int32) -> Void
    private var timer: DispatchSourceTimer?
    /// Queue only.
    private var checkedDay: Int?
    /// By file name. Queue only.
    private var files: [String: (count: Int, bytes: Int)] = [:]
    private let lock = NSLock()
    private var shared = TypingLogStatus(), waiting = 0

    public init(directory: URL, capacity: Int = TypingLogFiles.capacity, now: @escaping @Sendable () -> Date = { Date() },
                log: @escaping @Sendable (StaticString, Int32) -> Void = { _, _ in }) {
        (self.directory, self.capacity, self.now, self.log) = (directory, capacity, now, log)
        queue.async { [self] in
            load()
            expire()
        }
        // Without typing too, and with the switch off. Wall time: it counts a sleeping Mac's hours.
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(wallDeadline: .now() + 3600, repeating: 3600, leeway: .seconds(300))
        timer.setEventHandler { [weak self] in self?.expire() }
        timer.resume()
        self.timer = timer
    }

    deinit { timer?.cancel() }

    public static func defaultURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent(folder, isDirectory: true)
    }

    public var status: TypingLogStatus { lock.withLock { shared } }

    public func append(_ record: TypingRecord) {
        let room = lock.withLock { waiting < Self.maxWaiting ? { waiting += 1; return true }() : false }
        guard room else { return }
        queue.async { [self] in
            defer { lock.withLock { waiting -= 1 } }
            do {
                try write(record)
                publish { $0.writeFailed = false }
            } catch {
                log("write", Self.code(error))
                publish { $0.writeFailed = true }
            }
        }
    }

    public func clear(_ done: @escaping @MainActor @Sendable () -> Void) {
        queue.async { [self] in
            var code: Int32 = 0
            do {
                try inFolder { dir in for name in try Self.names(dir) { do { try remove(name, dir) } catch { code = Self.code(error) } } }
            } catch { code = Self.code(error) }
            if code != 0 { log("clear", code) }
            publish { $0.clearFailed = code != 0; if code == 0 { $0.writeFailed = false } }
            DispatchQueue.main.async { done() }
        }
    }

    // MARK: on the queue

    private func publish(_ change: (inout TypingLogStatus) -> Void) {
        let count = files.values.reduce(0) { $0 + $1.count }, bytes = files.values.reduce(0) { $0 + $1.bytes }
        lock.withLock { (shared.count, shared.bytes) = (count, bytes); change(&shared) }
    }

    private var today: Int { Int((now().timeIntervalSince1970 / Double(Self.day)).rounded(.down)) }

    private static func formatter() -> DateFormatter {
        let f = DateFormatter()
        (f.locale, f.timeZone, f.dateFormat, f.isLenient) = (Locale(identifier: "en_US_POSIX"), TimeZone(identifier: "UTC"), "yyyy-MM-dd", false)
        return f
    }
    static func name(day: Int) -> String { formatter().string(from: Date(timeIntervalSince1970: Double(day * Self.day))) + ".jsonl" }
    static func day(name: String) -> Int? {
        guard name.hasSuffix(".jsonl"), let d = formatter().date(from: String(name.dropLast(6))) else { return nil }
        return Int(d.timeIntervalSince1970) / Self.day
    }

    private static func code(_ error: Error) -> Int32 { (error as? Failure)?.code ?? -1 }

    /// Runs `body` with the folder itself, never a link to another one; everything in it is reached through this descriptor. Not run,
    /// and nil, when there is no folder yet and `create` is off.
    @discardableResult private func inFolder<T>(create: Bool = false, _ body: (Int32) throws -> T) throws -> T? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var dir = Darwin.open(directory.path, flags)
        if dir < 0, errno == ENOENT {
            guard create else { return nil }
            try? FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard mkdir(directory.path, 0o700) == 0 else { throw Failure(code: errno) }
            dir = Darwin.open(directory.path, flags)
        }
        guard dir >= 0 else { throw Failure(code: errno) }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid() else { throw Failure(code: EPERM) }
        return try body(dir)
    }

    private static func names(_ dir: Int32) throws -> [String] {
        // Its own descriptor: closedir closes it, and the position is not shared.
        let fd = openat(dir, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure(code: errno) }
        guard let stream = fdopendir(fd) else { let code = errno; close(fd); throw Failure(code: code) }
        defer { closedir(stream) }
        var out: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw Failure(code: errno) }
                return out
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name != ".", name != ".." { out.append(name) }
        }
    }

    private func load() {
        _ = try? inFolder { dir in
            for name in try Self.names(dir) where Self.day(name: name) != nil {
                guard let fd = try? Self.open(name, dir, create: false) else { continue }
                defer { close(fd) }
                files[name] = Self.count(fd)
            }
        }
        publish { _ in }
    }

    /// The lines and the bytes of a file.
    private static func count(_ fd: Int32) -> (count: Int, bytes: Int) {
        var buffer = [UInt8](repeating: 0, count: 1 << 16), count = 0, bytes = 0
        while true {
            let n = pread(fd, &buffer, buffer.count, off_t(bytes))
            guard n > 0 else { return (count, bytes) }
            count += buffer[..<n].reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
            bytes += n
        }
    }

    /// Every file that is 90 days old, and those of a later day than today, which a clock that jumped left and which would stay too long.
    private func expire() {
        let today = today
        checkedDay = today
        do {
            try inFolder { dir in
                for name in try Self.names(dir) {
                    guard let d = Self.day(name: name), d <= today - Self.days || d > today else { continue }
                    do { try remove(name, dir) } catch { log("expire", Self.code(error)); checkedDay = nil }
                }
            }
        } catch { log("expire", Self.code(error)); checkedDay = nil }
        publish { _ in }
    }

    /// The contents first: gone even where something still holds the file open.
    private func remove(_ name: String, _ dir: Int32) throws {
        var info = stat(), code: Int32 = 0
        if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
            let fd = openat(dir, name, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 { code = errno } else {
                defer { close(fd) }
                // The opened file itself: the name may lead to another one by now.
                if fstat(fd, &info) != 0 || info.st_mode & S_IFMT != S_IFREG || info.st_uid != geteuid() || info.st_nlink != 1 { code = EPERM }
                else if ftruncate(fd, 0) != 0 { code = errno }
            }
        }
        guard unlinkat(dir, name, 0) == 0 || errno == ENOENT else { throw Failure(code: errno) }
        files[name] = nil
        if code != 0 { throw Failure(code: code) }
    }

    private func prepare(_ dir: Int32) throws {
        guard fchmod(dir, 0o700) == 0 else { throw Failure(code: errno) }
        // No backup flag, no writing.
        var url = URL(fileURLWithPath: directory.path, isDirectory: true), values = URLResourceValues()
        if try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }

    private static func open(_ name: String, _ dir: Int32, create: Bool) throws -> Int32 {
        let fd = openat(dir, name, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (create ? O_CREAT : 0), 0o600)
        guard fd >= 0 else { throw Failure(code: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o777 == 0o600 || fchmod(fd, 0o600) == 0 else { close(fd); throw Failure(code: EPERM) }
        return fd
    }

    private func write(_ record: TypingRecord) throws {
        // By the record's own day: one that waited past midnight must not live a day longer.
        let day = record.t / Self.day
        if checkedDay != today { expire() }
        guard day > today - Self.days, day <= today else { return }
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let line = try e.encode(record) + Data([0x0A])
        try inFolder(create: true) { try write(line, to: Self.name(day: day), $0) }
    }

    private func write(_ line: Data, to name: String, _ dir: Int32) throws {
        var total = files.values.reduce(0) { $0 + $1.bytes }
        for old in files.keys.sorted() where total + line.count > capacity && old < name {
            let bytes = files[old]?.bytes ?? 0
            try remove(old, dir)
            total -= bytes
        }
        guard total + line.count <= capacity else { throw Failure(code: ENOSPC) }
        try prepare(dir)
        let fd = try Self.open(name, dir, create: true)
        defer { close(fd) }
        let end = try Self.lastLineEnd(fd)
        let written = line.withUnsafeBytes { b -> Int in
            var n = 0
            while n < b.count {
                let k = pwrite(fd, b.baseAddress! + n, b.count - n, end + off_t(n))
                if k < 0, errno == EINTR { continue }
                guard k > 0 else { break }
                n += k
            }
            return n
        }
        guard written == line.count else {
            let code = errno
            ftruncate(fd, end)
            throw Failure(code: code)
        }
        files[name] = files[name].map { ($0.count + 1, Int(end) + line.count) } ?? Self.count(fd)
    }

    /// Where the next line goes. A last line without its line break was cut off by a crash: it is dropped.
    private static func lastLineEnd(_ fd: Int32) throws -> off_t {
        let size = lseek(fd, 0, SEEK_END)
        guard size >= 0 else { throw Failure(code: errno) }
        var at = size, byte: UInt8 = 0
        while at > 0 {
            guard pread(fd, &byte, 1, at - 1) == 1 else { throw Failure(code: errno) }
            if byte == 0x0A { break }
            at -= 1
        }
        if at < size, ftruncate(fd, at) != 0 { throw Failure(code: errno) }
        return at
    }
}
#endif
