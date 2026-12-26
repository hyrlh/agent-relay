import Darwin
import Foundation
import SQLite3

// Only these fixed identifiers, categories and numeric codes may reach the diagnostic log.
enum Store: String, Codable {
    case state = "state_5.sqlite"
    case history = "thread_history_1.sqlite"
    case queue = "queue_1.sqlite"
    case dsh = "session_projcache"
}

struct ReadFailure: Error, Codable, Equatable {
    enum Reason: String, Codable {
        case missing = "未找到数据文件"
        case permission = "没有读取权限"
        case busy = "数据库正忙"
        case changing = "数据库正在切换"
        case checkpoint = "无法安全读取离线数据库"
        case schema = "数据结构不兼容"
        case damaged = "数据库损坏或格式无效"
        case invalid = "会话数据格式异常"
        case io = "读取失败"
    }
    enum Domain: String, Codable { case sqlite, posix, cocoa }

    let store: Store
    let reason: Reason
    let code: Int
    var domain: Domain = .sqlite
    var message: String { "\(store.rawValue) · \(reason.rawValue)" }

    static func file(_ store: Store, _ code: Int32, fallback: Reason = .io) -> Self {
        let reason: Reason
        switch code {
        case ENOENT, ENOTDIR: reason = .missing
        case EACCES, EPERM: reason = .permission
        default: reason = fallback
        }
        return Self(store: store, reason: reason, code: Int(code), domain: .posix)
    }

    static func from(_ store: Store, _ error: Error) -> Self {
        let e = error as NSError
        if e.domain == NSPOSIXErrorDomain { return .file(store, Int32(e.code)) }
        let reason: Reason
        switch CocoaError.Code(rawValue: e.code) {
        case .fileReadNoSuchFile, .fileNoSuchFile: reason = .missing
        case .fileReadNoPermission: reason = .permission
        case .propertyListReadCorrupt: reason = .invalid
        default: reason = .io
        }
        return Self(store: store, reason: reason, code: e.code, domain: .cocoa)
    }

    static func dsh(_ error: Error) -> Self {
        from(.dsh, error)
    }
}

final class DB {
    private let store: Store
    private let file: URL
    private var db: OpaquePointer?
    private let original: stat
    private var scratch: URL?

    init(_ store: Store, in directory: URL) throws {
        self.store = store
        file = directory.appendingPathComponent(store.rawValue)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw ReadFailure.file(store, errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ReadFailure.file(store, EINVAL) }
        original = info
        if try !openCheckpointIfNeeded() {
            try connect(file.path, flags: SQLITE_OPEN_READONLY)
        }
        sqlite3_busy_timeout(db, 400)
    }
    deinit {
        sqlite3_close(db)
        if let scratch {
            unlink(scratch.path)
            rmdir(scratch.deletingLastPathComponent().path)
        }
    }

    private func connect(_ path: String, flags: Int32) throws {
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK else {
            let issue = failure(rc)
            sqlite3_close(db)
            db = nil
            throw issue
        }
    }

    private func failure(_ rc: Int32) -> ReadFailure {
        let reason: ReadFailure.Reason
        switch rc & 0xff {
        case SQLITE_BUSY, SQLITE_LOCKED: reason = .busy
        case SQLITE_AUTH, SQLITE_PERM, SQLITE_READONLY: reason = .permission
        case SQLITE_CORRUPT, SQLITE_NOTADB: reason = .damaged
        case SQLITE_SCHEMA: reason = .schema
        case SQLITE_ERROR:
            let text = String(cString: sqlite3_errmsg(db))
            reason = text.contains("no such table") || text.contains("no such column") ? .schema : .invalid
        case SQLITE_CANTOPEN:
            let underlying = sqlite3_system_errno(db)
            if underlying != 0 { return .file(store, underlying) }
            reason = .io
        default: reason = .io
        }
        let extended = sqlite3_extended_errcode(db)
        return ReadFailure(store: store, reason: reason, code: Int(extended == SQLITE_OK ? rc : extended))
    }

    private func sidecar(_ suffix: String) throws -> Bool {
        var info = stat()
        if lstat(file.path + suffix, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw ReadFailure.file(store, errno)
    }

    // Last-writer close can checkpoint the database and remove both WAL sidecars.
    // Never assert immutable=1 on the live store, even if it looks idle.
    private func openCheckpointIfNeeded() throws -> Bool {
        if try sidecar("-wal") {
            guard try sidecar("-shm") else { throw ReadFailure.file(store, ESTALE, fallback: .changing) }
            return false
        }
        let fd = Darwin.open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw ReadFailure.file(store, errno) }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ReadFailure.file(store, errno) }
        guard info.st_dev == original.st_dev && info.st_ino == original.st_ino else {
            throw ReadFailure.file(store, ESTALE, fallback: .changing)
        }
        var header = [UInt8](repeating: 0, count: 20)
        let n = header.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
        guard n >= 0 else { throw ReadFailure.file(store, errno) }
        // The SQLite header's write and read versions (bytes 18 and 19) are both 2 in WAL mode.
        guard n == 20, header.starts(with: "SQLite format 3\0".utf8), header[18] == 2, header[19] == 2
        else { return false }
        try validateCheckpoint(info)

        // Keep the private copy-on-write clone only until sqlite3_close. Unlinking
        // an open SQLite database on macOS can invalidate reads (SQLITE_IOERR_VNODE).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-" + UUID().uuidString)
        guard mkdir(dir.path, 0o700) == 0 else { throw ReadFailure.file(store, errno, fallback: .checkpoint) }
        let clone = dir.appendingPathComponent("checkpoint.sqlite")
        scratch = clone
        guard fclonefileat(fd, AT_FDCWD, clone.path, UInt32(CLONE_NOOWNERCOPY)) == 0 else {
            throw ReadFailure.file(store, errno, fallback: .checkpoint)
        }
        try connect(clone.absoluteString + "?immutable=1", flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI)
        try validate()
        return true
    }

    // Reject a writer restart, file replacement or a new checkpoint during the scan.
    func validate() throws {
        var live = stat()
        guard lstat(file.path, &live) == 0, original.st_dev == live.st_dev, original.st_ino == live.st_ino
        else { throw ReadFailure.file(store, ESTALE, fallback: .changing) }
        if scratch != nil { try validateCheckpoint(live) }
    }

    private func validateCheckpoint(_ live: stat) throws {
        guard original.st_size == live.st_size,
            original.st_mtimespec.tv_sec == live.st_mtimespec.tv_sec,
            original.st_mtimespec.tv_nsec == live.st_mtimespec.tv_nsec,
            original.st_ctimespec.tv_sec == live.st_ctimespec.tv_sec,
            original.st_ctimespec.tv_nsec == live.st_ctimespec.tv_nsec,
            try !sidecar("-wal"), try !sidecar("-shm"), try !sidecar("-journal")
        else { throw ReadFailure.file(store, ESTALE, fallback: .changing) }
    }

    func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        let prepared = sqlite3_prepare_v2(db, sql, -1, &st, nil)
        guard prepared == SQLITE_OK else { throw failure(prepared) }
        for (n, a) in args.enumerated() {
            let rc = sqlite3_bind_text(
                st, Int32(n + 1), a, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard rc == SQLITE_OK else { throw failure(rc) }
        }
        var result = [[String]]()
        while true {
            let step = sqlite3_step(st)
            switch step {
            case SQLITE_ROW:
                result.append(
                    (0..<sqlite3_column_count(st)).map { index in
                        sqlite3_column_text(st, index).map { String(cString: $0) } ?? ""
                    })
            case SQLITE_DONE: return result
            default: throw failure(step)
            }
        }
    }
}
