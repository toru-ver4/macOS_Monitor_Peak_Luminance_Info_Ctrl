import CryptoKit
import Darwin
import Foundation

public func digest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

struct RecoveryRecord: Codable {
    enum Stage: String, Codable {
        case applying, applied, awaitingConfirmation, confirmed

        var setterSucceeded: Bool { self != .applying }
    }

    let token: UUID
    let boot: String
    let identity: DisplayIdentity
    let original: String
    let replacement: String
    let icc: String?
    let displayMode: String
    var displayID: UInt32?
    var stage: Stage = .applying
    var observedMode: String?
    var observedEDR: Double?
    var connectionInterrupted: Bool?
    // Absent in older journals. Never infer a missing-key session from current readings.
    var startedWithoutMode: Bool?
}

public final class RecoveryStore {
    public let root: URL
    public var backups: URL { root.appendingPathComponent("Backups", isDirectory: true) }
    private var journal: URL { root.appendingPathComponent("Recovery.json") }

    public static var standardRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/MonitorPeak", isDirectory: true)
    }

    public init(root: URL) throws {
        self.root = root
        try Self.directory(root)
    }

    init(readOnly root: URL) throws {
        self.root = root
        _ = try Self.validateDirectory(root, allowMissing: true)
    }

    static func directory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        _ = try validateDirectory(url)
    }

    static func validateDirectory(_ url: URL, allowMissing: Bool = false) throws -> Bool {
        var info = stat()
        let result = lstat(url.path, &info)
        if result == -1 && errno == ENOENT && allowMissing { return false }
        guard result == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o700 else {
            throw PeakError("保存ディレクトリの所有者または権限が不正です")
        }
        return true
    }

    func lock() throws -> ExclusiveLock {
        try ExclusiveLock(root.appendingPathComponent("Session.lock"))
    }

    func load() throws -> RecoveryRecord? {
        guard let data = try readPrivateIfPresent(journal) else { return nil }
        return try JSONDecoder().decode(RecoveryRecord.self, from: data)
    }

    public func hasRecoveryRecord() throws -> Bool { try load() != nil }

    static func recoveryRecord(at root: URL) throws -> RecoveryRecord? {
        try RecoveryStore(readOnly: root).load()
    }

    func save(_ record: RecoveryRecord) throws { try write(JSONEncoder().encode(record), to: journal) }

    func clear() throws {
        try FileManager.default.removeItem(at: journal)
        try syncDirectory(root)
    }

    private struct Backup: Codable {
        let sha256: String
        let source: String
        let model: String
        let date: Date
    }

    func backup(_ snapshot: DisplaySnapshot) throws -> URL {
        try Self.directory(backups)
        let data = snapshot.registryEDID
        let hash = digest(data)
        let fm = FileManager.default
        for file in try fm.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            where file.pathExtension == "bin" {
            let metadata = file.deletingPathExtension().appendingPathExtension("json")
            if let contents = try? readPrivate(file), contents == data,
               let info = try? JSONDecoder().decode(Backup.self, from: readPrivate(metadata)),
               info.sha256 == hash {
                return file
            }
        }
        let date = Date()
        let timestamp = ISO8601DateFormatter().string(from: date).replacingOccurrences(of: ":", with: "-")
        let stem = timestamp + "-" + UUID().uuidString.prefix(8)
        let file = backups.appendingPathComponent(stem).appendingPathExtension("bin")
        let metadata = file.deletingPathExtension().appendingPathExtension("json")
        try write(data, to: file, exclusive: true)
        try write(JSONEncoder().encode(Backup(sha256: hash, source: "IORegistry + IOAVService",
                                              model: snapshot.model, date: date)), to: metadata, exclusive: true)
        guard digest(try readPrivate(file)) == hash,
              try JSONDecoder().decode(Backup.self, from: readPrivate(metadata)).sha256 == hash else {
            throw PeakError("EDID バックアップの再照合に失敗しました")
        }
        return file
    }

    private func readPrivate(_ url: URL) throws -> Data {
        guard let data = try readPrivateIfPresent(url) else { throw CocoaError(.fileReadNoSuchFile) }
        return data
    }

    func readPrivateIfPresent(_ url: URL) throws -> Data? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if fd == -1 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw systemError("保存ファイルを開く操作") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == getuid(), info.st_mode & 0o777 == 0o600 else {
            throw PeakError("保存ファイルの権限を確認できません")
        }
        return try handle.readToEnd() ?? Data()
    }

    func write(_ data: Data, to url: URL, exclusive: Bool = false) throws {
        let directory = url.deletingLastPathComponent()
        let temp = directory.appendingPathComponent(UUID().uuidString + ".tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw systemError("保存ファイル作成") }
        defer { close(fd); unlink(temp.path) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count == -1 && errno == EINTR { continue }
                guard count > 0 else { throw systemError("保存ファイル書き込み") }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw systemError("保存ファイル同期") }
        let result = exclusive ? link(temp.path, url.path) : rename(temp.path, url.path)
        guard result == 0 else { throw systemError("保存ファイル確定") }
        try syncDirectory(directory)
    }
}

func systemError(_ operation: String) -> PeakError {
    PeakError("\(operation)に失敗しました (errno \(errno))")
}

private func syncDirectory(_ url: URL) throws {
    let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw systemError("ディレクトリを開く操作") }
    defer { close(fd) }
    guard fsync(fd) == 0 else { throw systemError("ディレクトリ同期") }
}

final class ExclusiveLock {
    private let fd: Int32
    init(_ url: URL) throws {
        let descriptor = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw systemError("排他ファイルを開く操作") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw BusyError()
        }
        fd = descriptor
    }
    deinit { close(fd) }
}

public struct BusyError: LocalizedError {
    public var errorDescription: String? { "同じユーザーの別セッションが動作中です" }
}

func bootSession() throws -> String {
    var size = 0
    guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, (2...128).contains(size) else {
        throw PeakError("起動セッションを識別できません")
    }
    var bytes = [CChar](repeating: 0, count: size)
    guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
          let id = UUID(uuidString: String(cString: bytes)) else {
        throw PeakError("起動セッションを識別できません")
    }
    return id.uuidString
}

extension RecoveryStore {
    private var bmdPortURL: URL { root.appendingPathComponent("BMDPort.json") }

    func bmdPort() throws -> UUID? {
        guard let bytes = try readPrivateIfPresent(bmdPortURL) else { return nil }
        return try JSONDecoder().decode(UUID.self, from: bytes)
    }

    // Use the EDID session lock so registration cannot change during recovery.
    public func setBMDPort(_ port: UUID?) throws {
        let lease = try lock()
        try withExtendedLifetime(lease) {
            guard try !hasRecoveryRecord() else { throw PeakError("復旧記録があります。先に stop / recover を実行してください") }
            if let port {
                if let existing = try bmdPort() {
                    guard existing == port else { throw PeakError("別の接続先を登録済みです。先に bmd-unregister を実行してください") }
                    return
                }
                try write(JSONEncoder().encode(port), to: bmdPortURL, exclusive: true)
            } else if try readPrivateIfPresent(bmdPortURL) != nil {
                try FileManager.default.removeItem(at: bmdPortURL)
                try syncDirectory(root)
            }
        }
    }
}
