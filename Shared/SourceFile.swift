import Darwin
import Foundation

/// Worker-only access to the regular file opened for one document generation.
/// Positional reads own their bytes and never map the caller's mutable file.
/// A signature check detects ordinary edits, not an atomic filesystem snapshot.
final class SourceFile: Sendable {
    enum ReadError: LocalizedError {
        case notRegularFile
        case changed
        case invalidRange
        case systemCall(String, Int32)

        var errorDescription: String? {
            switch self {
            case .notRegularFile:
                return "The Markdown source is not a regular file."
            case .changed:
                return "The Markdown file changed while it was being read. Reopen or reload it to continue."
            case .invalidRange:
                return "The requested source range is outside the file or exceeds the read limit."
            case .systemCall(let operation, let code):
                return "Could not \(operation) the Markdown file: \(String(cString: strerror(code)))."
            }
        }
    }

    private struct Signature: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let length: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ value: stat) throws {
            guard value.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                throw ReadError.notRegularFile
            }
            guard let length = Int(exactly: value.st_size), length >= 0 else {
                throw ReadError.invalidRange
            }
            device = value.st_dev
            inode = value.st_ino
            self.length = length
            modifiedSeconds = value.st_mtimespec.tv_sec
            modifiedNanoseconds = value.st_mtimespec.tv_nsec
            changedSeconds = value.st_ctimespec.tv_sec
            changedNanoseconds = value.st_ctimespec.tv_nsec
        }
    }

    static let maximumReadBytes = 8 * 1024 * 1024
    private static let maximumReadChunk = 64 * 1024
    private struct DirectoryIdentity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t

        init?(_ fd: Int32) {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else { return nil }
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private let descriptor: Int32
    private let signature: Signature
    private let parentDescriptor: Int32
    var length: Int { signature.length }

    init(url: URL, captureParentIdentity: Bool = false) throws {
        try Task.checkCancellation()
        guard url.isFileURL else { throw ReadError.notRegularFile }
        // In the app only, bind the Markdown fd to its containing directory at
        // open. O_SEARCH requires traversal, not directory-listing privileges.
        // If unavailable, open normally; all linked images then stay alt text.
        let parent: Int32 = captureParentIdentity ? url.deletingLastPathComponent().withUnsafeFileSystemRepresentation { path in
            guard let path else { return Int32(-1) }
            return Darwin.open(path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        } : -1
        var keepParent = false
        defer { if parent >= 0 && !keepParent { Darwin.close(parent) } }
        var openedRelative = false
        let fd = try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw ReadError.systemCall("open", EINVAL) }
            // Avoid blocking on a FIFO before fstat can reject it. This does not
            // make regular-file I/O asynchronous or cancel an in-progress read.
            let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK
            if parent >= 0, let slash = strrchr(path, 47) {
                let candidate = Darwin.openat(parent, slash.advanced(by: 1), flags | O_NOFOLLOW)
                if candidate >= 0 {
                    openedRelative = true
                    return candidate
                }
            }
            while true {
                let fd = Darwin.open(path, flags)
                if fd >= 0 { return fd }
                let code = errno
                guard code == EINTR else { throw ReadError.systemCall("open", code) }
                try Task.checkCancellation()
            }
        }
        do {
            signature = try Self.statDescriptor(fd)
            try Task.checkCancellation()
            descriptor = fd
            parentDescriptor = openedRelative ? parent : -1
            keepParent = openedRelative
        } catch {
            _ = Darwin.close(fd)
            throw error
        }
    }

    deinit {
        Darwin.close(descriptor)
        if parentDescriptor >= 0 { Darwin.close(parentDescriptor) }
    }

    private static func statDescriptor(_ fd: Int32) throws -> Signature {
        var info = stat()
        while Darwin.fstat(fd, &info) == -1 {
            let code = errno
            guard code == EINTR else { throw ReadError.systemCall("inspect", code) }
            try Task.checkCancellation()
        }
        return try Signature(info)
    }

    func validateUnchanged() throws { try validateIdentity(of: descriptor) }

    func validateParentIdentity(of directory: Int32) throws {
        guard parentDescriptor >= 0, let original = DirectoryIdentity(parentDescriptor),
              DirectoryIdentity(directory) == original else { throw ReadError.changed }
    }

    /// A lazily opened image root must still contain the original Markdown
    /// file. A path string alone is not proof after a rename or replacement.
    func validateIdentity(of fd: Int32) throws {
        try Task.checkCancellation()
        guard try Self.statDescriptor(fd) == signature else { throw ReadError.changed }
    }

    /// Reads an exact bounded range at its original byte offsets. Short reads
    /// are retried; premature EOF is a change, never padded or exposed as data.
    func read(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= length,
              range.count <= Self.maximumReadBytes else { throw ReadError.invalidRange }
        try validateUnchanged()
        var data = Data(count: range.count)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var completed = 0
            while completed < bytes.count {
                try Task.checkCancellation()
                let count = min(bytes.count - completed, Self.maximumReadChunk)
                let result = Darwin.pread(descriptor, bytes.baseAddress!.advanced(by: completed),
                                          count, off_t(range.lowerBound + completed))
                if result < 0 {
                    let code = errno
                    guard code == EINTR else { throw ReadError.systemCall("read", code) }
                    continue
                }
                guard result > 0 else { throw ReadError.changed }
                completed += result
            }
        }
        try validateUnchanged()
        return data
    }

    /// A parser fragment owns its body and any earlier table schema it needs.
    func fragment(for block: Block) throws -> MarkdownSource {
        let data = try read(block.range)
        let header: MarkdownSource.Slice?
        if let range = block.tableHeader?.range,
           !(block.range.lowerBound <= range.lowerBound && range.upperBound <= block.range.upperBound) {
            header = MarkdownSource.Slice(data: try read(range), origin: range.lowerBound)
        } else {
            header = nil
        }
        return MarkdownSource(data: data, origin: block.range.lowerBound, header: header)
    }
}
