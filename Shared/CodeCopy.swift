import Foundation

/// Worker-only extraction. The caller must check fence-index completeness and
/// document generation before committing the returned text to the pasteboard.
enum CodeCopy {
    static let maximumBytes = SourceFile.maximumReadBytes

    enum CopyError: LocalizedError {
        case invalidUTF8
        var errorDescription: String? {
            "This code block contains invalid UTF-8 and cannot be copied as text without changing it."
        }
    }

    static func text(source: SourceFile, bodyRange: Range<Int>) throws -> String {
        let data = try source.read(bodyRange)
        try Task.checkCancellation()
        // Validate strictly, then decode as Unicode rather than using a
        // BOM-aware text-file decoder: a leading U+FEFF is part of the body.
        guard String(data: data, encoding: .utf8) != nil else { throw CopyError.invalidUTF8 }
        let text = String(decoding: data, as: UTF8.self)
        try Task.checkCancellation()
        return text
    }
}
