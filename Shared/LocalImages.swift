import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

/// Local resources are optional. Rejection, file errors and decoder limits
/// all become selectable alternative text, but are distinct at this boundary.
enum LocalImageError: Error, Equatable {
    case destination, inaccessible, missingAsset, changed, budget, malformed
}

/// The app verifies paths against the parent pinned by SourceFile. A reader
/// without image candidates never resolves any assets. Quick Look has no root.
final class LocalImageRoot: @unchecked Sendable {
    private let documentURL: URL
    private let source: SourceFile
    private let lock = NSLock()
    private var directory: Int32?

    init(documentURL: URL, source: SourceFile) {
        self.documentURL = documentURL
        self.source = source
    }

    deinit { if let directory { Darwin.close(directory) } }

    func openImage(_ destination: String) throws -> LocalImageFile {
        guard !Thread.isMainThread else { throw LocalImageError.inaccessible }
        let components = try LocalImageFile.components(of: destination)
        try Task.checkCancellation()
        let root = try lock.withLock {
            if let directory { return directory }
            let host = documentURL.host?.lowercased() ?? ""
            guard documentURL.isFileURL, host.isEmpty || host == "localhost" else { throw LocalImageError.inaccessible }
            return try pinDirectory()
        }
        try validateDocument(in: root)
        var parent = root
        defer { if parent != root { Darwin.close(parent) } }
        for component in components.dropLast() {
            try Task.checkCancellation()
            let next = try LocalImageFile.openDirectory(in: parent, name: component, missingAsset: true)
            if parent != root { Darwin.close(parent) }
            parent = next
        }
        guard let leaf = components.last else { throw LocalImageError.destination }
        let descriptor = try LocalImageFile.openRegular(in: parent, name: leaf, missingAsset: true)
        do {
            let signature = try LocalImageFile.inspect(descriptor)
            let format: LocalImageFile.Format = leaf.lowercased().hasSuffix(".png") ? .png : .jpeg
            return LocalImageFile(descriptor: descriptor, signature: signature, format: format)
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    /// Check the document again before publishing a result. The directory fd
    /// never silently switches to the replacement at the original path.
    func validateDocument() throws {
        try Task.checkCancellation()
        guard let parent = lock.withLock({ self.directory }) else { throw LocalImageError.inaccessible }
        try validateDocument(in: parent)
    }

    private func validateDocument(in directory: Int32) throws {
        try Task.checkCancellation()
        let document = try LocalImageFile.openRegular(in: directory, name: documentURL.lastPathComponent)
        defer { Darwin.close(document) }
        do {
            try source.validateParentIdentity(of: directory)
            try source.validateIdentity(of: document)
        } catch is CancellationError { throw CancellationError() }
        catch { throw LocalImageError.changed }
    }

    // Called with lock held. Walk the authorized absolute URL from / as well,
    // so a replacement symlink above the document cannot change the base.
    private func pinDirectory() throws -> Int32 {
        let path = documentURL.deletingLastPathComponent().path(percentEncoded: false)
        guard path.hasPrefix("/") else { throw LocalImageError.inaccessible }
        var parent = try LocalImageFile.openDirectory(in: AT_FDCWD, name: "/")
        do {
            for bytes in path.utf8.split(separator: 47) {
                try Task.checkCancellation()
                let component = String(decoding: bytes, as: UTF8.self)
                guard component != ".", component != ".." else { throw LocalImageError.inaccessible }
                let next = try LocalImageFile.openDirectory(in: parent, name: component)
                Darwin.close(parent)
                parent = next
            }
            try validateDocument(in: parent)
            directory = parent
            return parent
        } catch {
            Darwin.close(parent)
            throw error
        }
    }
}

final class LocalImageFile {
    enum Format: Hashable, Sendable { case png, jpeg }

    struct Signature: Hashable, Sendable {
        let device: dev_t
        let inode: ino_t
        let length: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
    }

    static let maximumFileBytes = 16 * 1024 * 1024
    static let maximumSourcePixels = 20_000_000
    private static let maximumSourceSide = 8_192
    private static let maximumMetadataBytes = 256 * 1024
    private static let maximumICCBytes = 16 * 1024
    private static let maximumOutputPixels = 4_000_000
    private let descriptor: Int32
    let signature: Signature
    let format: Format

    fileprivate init(descriptor: Int32, signature: Signature, format: Format) {
        self.descriptor = descriptor
        self.signature = signature
        self.format = format
    }

    deinit { Darwin.close(descriptor) }

    /// Interpret Markdown destination bytes, not a standardized URL. Split
    /// before decoding and decode once, so encoded separators cannot create
    /// components; percent remaining after decoding is deliberately rejected.
    static func components(of destination: String) throws -> [String] {
        guard !destination.isEmpty, destination.utf8.count <= 4_096 else { throw LocalImageError.destination }
        // Exactly one literal leading ./ is ordinary document-relative syntax.
        let bytes = destination.utf8
        let path = bytes.starts(with: [46, 47]) ? bytes.dropFirst(2) : bytes[...]
        let raw = path.split(separator: 47, omittingEmptySubsequences: false)
        guard !raw.isEmpty, raw.count <= 32 else { throw LocalImageError.destination }
        let components = try raw.map { part -> String in
            guard let name = String(decoding: part, as: UTF8.self).removingPercentEncoding,
                  !name.isEmpty, name.utf8.count <= 255, name != ".", name != "..",
                  !name.utf8.contains(where: Self.forbiddenByte) else { throw LocalImageError.destination }
            return name
        }
        guard let leaf = components.last?.lowercased(),
              leaf.hasSuffix(".png") || leaf.hasSuffix(".jpg") || leaf.hasSuffix(".jpeg") else {
            throw LocalImageError.destination
        }
        return components
    }

    private static let baseFlags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK

    private static func forbiddenByte(_ byte: UInt8) -> Bool {
        switch byte {
        case 0...31, 127, 35, 37, 47, 58, 63, 92: return true // # % / : ? \
        default: return false
        }
    }

    private static func openEntry(in parent: Int32, name: String, flags: Int32,
                                  missingAsset: Bool = false) throws -> Int32 {
        // Defense in depth: no OS component call may re-interpret a slash or NUL.
        guard (parent == AT_FDCWD && name == "/") || !name.utf8.contains(where: { $0 == 0 || $0 == 47 }) else {
            throw LocalImageError.destination
        }
        return try name.withCString { path in
            while true {
                try Task.checkCancellation()
                let fd = Darwin.openat(parent, path, flags)
                if fd >= 0 { return fd }
                let error = errno
                if missingAsset && error == ENOENT { throw LocalImageError.missingAsset }
                if error != EINTR { throw LocalImageError.inaccessible }
            }
        }
    }

    fileprivate static func openDirectory(in parent: Int32, name: String,
                                          missingAsset: Bool = false) throws -> Int32 {
        let fd = try openEntry(in: parent, name: name, flags: baseFlags | O_DIRECTORY, missingAsset: missingAsset)
        var filesystem = statfs()
        guard Darwin.fstatfs(fd, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_LOCAL) != 0 else {
            Darwin.close(fd)
            throw LocalImageError.inaccessible
        }
        return fd
    }

    fileprivate static func openRegular(in parent: Int32, name: String,
                                        missingAsset: Bool = false) throws -> Int32 {
        guard !name.utf8.contains(where: { $0 == 0 || $0 == 47 }) else { throw LocalImageError.destination }
        var info = stat()
        // Only initial ENOENT on the authorized asset path is retryable. An
        // unavailable document, denied path or raced replacement is not.
        if name.withCString({ Darwin.fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }) != 0 {
            if missingAsset && errno == ENOENT { throw LocalImageError.missingAsset }
            throw LocalImageError.inaccessible
        }
        // Do not open known pipes, devices, symlinks or cloud placeholders.
        // Check the opened fd again to handle replacements between the calls.
        guard isLocalRegular(info) else { throw LocalImageError.inaccessible }
        let fd = try openEntry(in: parent, name: name, flags: baseFlags)
        var opened = stat()
        guard Darwin.fstat(fd, &opened) == 0, isLocalRegular(opened),
              info.st_dev == opened.st_dev, info.st_ino == opened.st_ino else {
            Darwin.close(fd)
            throw LocalImageError.inaccessible
        }
        return fd
    }

    private static func isLocalRegular(_ info: stat) -> Bool {
        info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_flags & UInt32(SF_DATALESS) == 0
    }

    fileprivate static func inspect(_ fd: Int32) throws -> Signature {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, isLocalRegular(info) else { throw LocalImageError.inaccessible }
        guard info.st_size > 0, info.st_size <= maximumFileBytes else { throw LocalImageError.budget }
        return Signature(device: info.st_dev, inode: info.st_ino, length: Int(info.st_size),
                         modifiedSeconds: info.st_mtimespec.tv_sec, modifiedNanoseconds: info.st_mtimespec.tv_nsec,
                         changedSeconds: info.st_ctimespec.tv_sec, changedNanoseconds: info.st_ctimespec.tv_nsec)
    }

    func validateUnchanged() throws {
        try Task.checkCancellation()
        guard try Self.inspect(descriptor) == signature else { throw LocalImageError.changed }
    }

    private func read() throws -> Data {
        try validateUnchanged()
        var data = Data(count: signature.length)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                try Task.checkCancellation()
                let count = min(bytes.count - offset, 64 * 1024)
                let result = Darwin.pread(descriptor, bytes.baseAddress!.advanced(by: offset), count, off_t(offset))
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw LocalImageError.changed }
                offset += result
            }
        }
        try validateUnchanged()
        return data
    }

    func decode(fit: LocalImageFit) throws -> LocalImageBitmap {
        // Fail closed on a scheduling mistake, before reading or decoding.
        guard !Thread.isMainThread else { throw LocalImageError.inaccessible }
        let data = try read()
        try data.withUnsafeBytes { bytes in
            switch format {
            case .png: try Self.checkPNG(bytes)
            case .jpeg: try Self.checkJPEG(bytes)
            }
        }
        try Task.checkCancellation()
        let expected = format == .png ? UTType.png.identifier : UTType.jpeg.identifier
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source), CFEqual(type, expected as CFString),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { throw LocalImageError.malformed }
        try Self.checkPixels(width, height)
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let rotated = (5...8).contains(orientation)
        let orientedWidth = rotated ? height : width
        let orientedHeight = rotated ? width : height
        let scale = min(1, Double(fit.width) / Double(orientedWidth), Double(fit.height) / Double(orientedHeight))
        let maxPixelSize = max(1, Int(ceil(scale * Double(max(width, height)))))
        let thumbnail: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldAllowFloat: false
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0).rawValue == 0 else { throw LocalImageError.malformed }
        guard image.height > 0, image.width > 0, image.width <= maxPixelSize, image.height <= maxPixelSize,
              image.width <= Self.maximumOutputPixels / image.height,
              image.bitsPerComponent <= 8,
              image.bytesPerRow <= (16 * 1024 * 1024) / image.height else { throw LocalImageError.budget }
        try validateUnchanged()
        return LocalImageBitmap(image: image, pixelWidth: orientedWidth, pixelHeight: orientedHeight)
    }

    private static func checkPixels(_ width: Int, _ height: Int) throws {
        guard width > 0, height > 0, width <= maximumSourceSide, height <= maximumSourceSide,
              width <= maximumSourcePixels / height else { throw LocalImageError.budget }
    }

    private static func checkPNG(_ bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count >= 33, bytes.prefix(8).elementsEqual([137, 80, 78, 71, 13, 10, 26, 10]),
              uint32(bytes, 8) == 13, uint32(bytes, 12) == 0x49484452 else { throw LocalImageError.malformed }
        try checkPixels(uint32(bytes, 16), uint32(bytes, 20))
        // Bound native decoder scratch for high bit depths and keep compressed
        // text out of ImageIO. Permit one small standard compressed ICC profile.
        guard bytes[24] <= 8 else { throw LocalImageError.budget }
        let base = bytes.bindMemory(to: UInt8.self).baseAddress!
        guard crc32(0, base + 12, 17) == uLong(uint32(bytes, 29)) else { throw LocalImageError.malformed }
        var cursor = 33, metadata = 0, count = 0
        var sawImage = false, sawProfile = false
        while cursor <= bytes.count - 12 {
            if count.isMultiple(of: 64) { try Task.checkCancellation() }
            let length = uint32(bytes, cursor), type = uint32(bytes, cursor + 4)
            guard length <= bytes.count - cursor - 12 else { throw LocalImageError.malformed }
            count += 1
            guard count <= 4_096 else { throw LocalImageError.budget }
            let start = cursor + 8
            guard crc32(0, base + cursor + 4, uInt(length + 4)) == uLong(uint32(bytes, start + length)) else {
                throw LocalImageError.malformed
            }
            cursor += 12 + length
            switch type {
            case 0x49444154: sawImage = true // IDAT
            case 0x49454E44: // IEND
                guard sawImage, length == 0, cursor == bytes.count else { throw LocalImageError.malformed }
                return
            case 0x6163544C, 0x6663544C, 0x66644154, 0x49484452: // APNG or another IHDR
                throw LocalImageError.malformed
            case 0x7A545874, 0x69545874: // zTXt and iTXt (may expand on decode)
                throw LocalImageError.budget
            case 0x69434350: // iCCP
                guard !sawProfile, length <= maximumICCBytes else { throw LocalImageError.budget }
                sawProfile = true
                metadata += try checkICC(bytes, range: start..<(start + length), limit: maximumMetadataBytes - metadata)
            default:
                metadata += length
            }
            guard metadata <= maximumMetadataBytes else { throw LocalImageError.budget }
        }
        throw LocalImageError.malformed
    }

    private static func checkICC(_ bytes: UnsafeRawBufferPointer, range: Range<Int>, limit: Int) throws -> Int {
        guard let zero = range.prefix(80).first(where: { bytes[$0] == 0 }), zero > range.lowerBound,
              zero + 2 < range.upperBound, bytes[zero + 1] == 0 else { throw LocalImageError.malformed }
        guard limit > 0 else { throw LocalImageError.budget }
        let base = bytes.bindMemory(to: UInt8.self).baseAddress!
        var profile = [UInt8](repeating: 0, count: limit)
        var output = uLongf(limit)
        let encoded = uLong(range.upperBound - zero - 2)
        var input = encoded
        let status = profile.withUnsafeMutableBufferPointer {
            uncompress2($0.baseAddress, &output, base + zero + 2, &input)
        }
        guard status != Z_BUF_ERROR else { throw LocalImageError.budget }
        guard status == Z_OK, input == encoded, output >= 128 else { throw LocalImageError.malformed }
        return Int(output)
    }

    private static func checkJPEG(_ bytes: UnsafeRawBufferPointer) throws {
        guard bytes.count >= 8, bytes[0] == 0xFF, bytes[1] == 0xD8 else { throw LocalImageError.malformed }
        let base = bytes.baseAddress!
        var cursor = 2, metadata = 0, scans = 0
        var sawFrame = false, inScan = false
        while cursor < bytes.count - 1 {
            try Task.checkCancellation()
            if inScan {
                // Skip entropy runs cheaply, but still include metadata markers
                // between progressive scans in the same admission budget.
                guard let next = memchr(base + cursor, 0xFF, bytes.count - cursor) else { break }
                cursor = base.distance(to: UnsafeRawPointer(next))
            }
            guard bytes[cursor] == 0xFF else { throw LocalImageError.malformed }
            repeat { cursor += 1 } while cursor < bytes.count && bytes[cursor] == 0xFF
            guard cursor < bytes.count else { throw LocalImageError.malformed }
            let type = bytes[cursor]
            cursor += 1
            if inScan, type == 0 || (0xD0...0xD7).contains(type) { continue } // stuffed byte or restart
            inScan = false
            if type == 0xD9 {
                guard scans > 0, cursor == bytes.count else { throw LocalImageError.malformed }
                return
            }
            guard cursor <= bytes.count - 2 else { throw LocalImageError.malformed }
            let length = uint16(bytes, cursor)
            guard length >= 2, length <= bytes.count - cursor else { throw LocalImageError.malformed }
            metadata += length + 2
            guard metadata <= maximumMetadataBytes else { throw LocalImageError.budget }
            switch type {
            case 0xC0, 0xC1, 0xC2:
                guard !sawFrame, length >= 11, bytes[cursor + 2] == 8 else { throw LocalImageError.malformed }
                try checkPixels(uint16(bytes, cursor + 5), uint16(bytes, cursor + 3))
                sawFrame = true
            case 0xDA: // start of scan
                guard sawFrame else { throw LocalImageError.malformed }
                scans += 1
                guard scans <= 64 else { throw LocalImageError.budget }
                inScan = true
            case 0xC4, 0xDB, 0xDD, 0xE0...0xEF, 0xFE: break // Huffman, quantization, restart interval, metadata
            default: throw LocalImageError.malformed
            }
            cursor += length
        }
        throw LocalImageError.malformed
    }

    private static func uint16(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Int {
        (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
    }

    private static func uint32(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Int {
        (uint16(bytes, offset) << 16) | uint16(bytes, offset + 2)
    }
}

struct LocalImageFit: Hashable, Sendable {
    let width: Int
    let height: Int

    init(bounds: CGSize, backingScale: CGFloat) {
        // Bucket pixels to avoid generating a new rendition for every point
        // of a resize. The reader caps display height at 420 pt.
        let scale = backingScale.isFinite ? min(3, max(1, backingScale)) : 1
        func bucket(_ points: CGFloat, cap: CGFloat) -> Int {
            let bounded = points.isFinite ? min(cap, max(1, points)) : 1
            return Int(ceil(bounded * scale / 64)) * 64
        }
        width = bucket(bounds.width, cap: 740)
        height = bucket(bounds.height, cap: 420)
    }
}

struct LocalImageBitmap: Sendable {
    let image: CGImage
    let pixelWidth: Int
    let pixelHeight: Int

    func graphic(label: String) -> RenderedGraphic {
        // Backing scale changes pixel sampling only, never document geometry.
        RenderedGraphic(image: image, size: CGSize(width: CGFloat(pixelWidth), height: CGFloat(pixelHeight)),
                        label: label.isEmpty ? "Image" : label)
    }
}
