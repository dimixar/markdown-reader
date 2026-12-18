import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers
import zlib

@MainActor
func testLocalImages(_ fixtureBase: URL) async throws {
    try testLocalImagePaths()
    try testSharedGraphicCache()

    let directory = fixtureBase.resolvingSymlinksInPath().appendingPathComponent("local-images-\(UUID().uuidString)")
    let fm = FileManager.default
    try fm.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: directory) }
    let document = directory.appendingPathComponent("input.md")
    try Data("# Original document\n".utf8).write(to: document)
    let source = try SourceFile(url: document, captureParentIdentity: true)
    let root = LocalImageRoot(documentURL: document, source: source)
    let unscoped = LocalImageRoot(documentURL: document, source: try SourceFile(url: document))
    let images = directory.appendingPathComponent("images")
    try fm.createDirectory(at: images, withIntermediateDirectories: false)
    let png = images.appendingPathComponent("image 1.png")
    let jpeg = directory.appendingPathComponent("image2.jpg")
    let png2 = directory.appendingPathComponent("image3.png")
    let context = CGContext(data: nil, width: 384, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(NSColor.systemBlue.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 384, height: 128))
    let bitmap = context.makeImage()!
    writeTestImage(bitmap, to: png, type: .png)
    writeTestImage(bitmap, to: jpeg, type: .jpeg)
    writeTestImage(bitmap, to: png2, type: .png)

    let nestedLink = directory.appendingPathComponent("linked-dir")
    let leafLink = directory.appendingPathComponent("linked.png")
    try fm.createSymbolicLink(at: nestedLink, withDestinationURL: images)
    try fm.createSymbolicLink(at: leafLink, withDestinationURL: png)
    let fifo = directory.appendingPathComponent("pipe.png")
    precondition(fifo.withUnsafeFileSystemRepresentation { mkfifo($0!, 0o600) } == 0)
    let notImage = directory.appendingPathComponent("malformed.png")
    try Data("This is not a PNG.".utf8).write(to: notImage)
    let wrongType = directory.appendingPathComponent("jpeg-as.png")
    try fm.copyItem(at: jpeg, to: wrongType)
    let oversized = directory.appendingPathComponent("too-many-bytes.png")
    try Data([0]).write(to: oversized)
    let handle = try FileHandle(forWritingTo: oversized)
    try handle.truncate(atOffset: UInt64(LocalImageFile.maximumFileBytes) + 1)
    try handle.close()
    let hugeHeader = directory.appendingPathComponent("too-many-pixels.png")
    var encoded = try Data(contentsOf: png)
    encoded.replaceSubrange(16..<24, with: [0, 0, 32, 0, 0, 0, 16, 0]) // 8192 × 4096
    try encoded.write(to: hugeHeader)
    let lateJPEGMetadata = directory.appendingPathComponent("jpeg-metadata.jpg")
    let jpegData = try Data(contentsOf: jpeg)
    var lateMetadata = Data(jpegData.dropLast(2))
    for _ in 0..<5 {
        lateMetadata.append(contentsOf: [0xFF, 0xFE, 0xFF, 0xFF]) // COM after the entropy scan
        lateMetadata.append(Data(count: 65_533))
    }
    lateMetadata.append(contentsOf: [0xFF, 0xD9])
    try lateMetadata.write(to: lateJPEGMetadata)
    let oversizedProfile = directory.appendingPathComponent("png-profile.png")
    try pngWithOversizedProfile(Data(contentsOf: png)).write(to: oversizedProfile)

    try await Task.detached {
        let fit = LocalImageFit(bounds: CGSize(width: 132, height: 132), backingScale: 1)
        for path in ["./images/image%201.png", "image2.jpg"] {
            let value = try root.openImage(path).decode(fit: fit)
            precondition(value.image.width <= 192 && value.image.height < value.image.width)
            let label = value.graphic(label: "Figure")
            precondition(label.size == CGSize(width: 384, height: 128) && label.label == "Figure")
        }
        expectLocalFailure(.changed) { _ = try unscoped.openImage("image2.jpg") }
        for path in ["linked-dir/image%201.png", "linked.png", "pipe.png"] {
            expectLocalFailure(.inaccessible) { _ = try root.openImage(path) }
        }
        for path in ["absent.png", "absent-folder/image.png"] {
            expectLocalFailure(.missingAsset) { _ = try root.openImage(path) }
        }
        expectLocalFailure(.budget) { _ = try root.openImage("too-many-bytes.png") }
        for path in ["too-many-pixels.png", "jpeg-metadata.jpg", "png-profile.png"] {
            expectLocalFailure(.budget) { _ = try root.openImage(path).decode(fit: fit) }
        }
        for path in ["malformed.png", "jpeg-as.png"] {
            expectLocalFailure(.malformed) { _ = try root.openImage(path).decode(fit: fit) }
        }
    }.value

    // A caller bypassing the worker must never get as far as file I/O or
    // ImageIO on the UI thread, even with a valid path and thumbnail size.
    await MainActor.run {
        precondition(Thread.isMainThread)
        expectLocalFailure(.inaccessible) { _ = try root.openImage("image2.jpg") }
        precondition(GraphicRenderer.render("x", kind: .math, width: 400, fontSize: 17, dark: false) == nil)
        precondition(GraphicRenderer.render("graph LR; A-->B", kind: .mermaid, width: 400, fontSize: 17, dark: false) == nil)
    }
    let cache = GraphicCache.shared
    cache.purgeForMemoryPressure()
    let first = GraphicPipeline(), second = GraphicPipeline()
    defer { first.endDocument(); second.endDocument(); cache.purgeForMemoryPressure() }
    let originalHitCount = cache.snapshot.localHitCount
    await scheduleLocal(first, index: 0, root: root, destination: "images/image%201.png", alt: "First alt")
    await scheduleLocal(first, index: 1, root: root, destination: "image2.jpg", alt: "JPEG alt")
    // Two pending results may finish before the text worker adopts either view.
    guard case .local(let staged) = first.result(0), case .local = first.result(1) else {
        preconditionFailure("Adjacent results must not overwrite one another's installation receipts")
    }
    precondition(first.canInstall(staged, at: 0))
    first.didInstall(0)
    precondition(!first.canInstall(staged, at: 0))
    await scheduleLocal(second, index: 0, root: root, destination: "./images/image%201.png", alt: "Other alt")
    guard case .local(let alias) = second.result(0) else { preconditionFailure("Missing shared image") }
    precondition(alias.graphic.image === staged.graphic.image && alias.graphic.label == "Other alt")
    precondition(cache.snapshot.localHitCount == originalHitCount + 1)
    let pinnedBytes = cache.snapshot.liveLocalBytes
    precondition(pinnedBytes > 0)
    first.endDocument()
    precondition(cache.snapshot.localBytes > 0, "Closing one image host must not clear the other host's LRU")
    second.endDocument()
    precondition(cache.snapshot.localBytes == 0, "Closing the last image host shrinks the cache")
    withExtendedLifetime((alias, staged)) { precondition(cache.snapshot.liveLocalBytes == pinnedBytes) }

    let epoch = cache.pressureEpoch
    await withCheckedContinuation { (complete: CheckedContinuation<Void, Never>) in
        first.startLocal(2, root: root, destination: "image3.png", label: "Pressure",
                         displayBounds: CGSize(width: 132, height: 132), backingScale: 1) { complete.resume() }
        cache.purgeForMemoryPressure()
    }
    precondition(cache.pressureEpoch != epoch && !first.hasResult(2) && cache.snapshot.localBytes == 0)
    await scheduleLocal(first, index: 2, root: root, destination: "image3.png", alt: "Pressure")
    guard case .local(let stale) = first.result(2) else { preconditionFailure("Revisit must decode after pressure") }
    cache.purgeForMemoryPressure()
    precondition(!first.canInstall(stale, at: 2) && cache.snapshot.liveLocalBytes > 0)
    withExtendedLifetime(stale) {}
    await testLocalMissingRetryPolicy(root)

    // Replacing a directory with a different one cannot change the lazy base,
    // even if the replacement contains a hardlink to the original document.
    try await Task.detached {
        let lazy = LocalImageRoot(documentURL: document, source: source)
        let parent = directory.appendingPathComponent("replaceable")
        let moved = directory.appendingPathComponent("old-parent")
        try fm.createDirectory(at: parent, withIntermediateDirectories: false)
        let original = parent.appendingPathComponent("guide.md")
        try Data("original".utf8).write(to: original)
        let replacement = directory.appendingPathComponent("replacement")
        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        try fm.linkItem(at: original, to: replacement.appendingPathComponent("guide.md"))
        try fm.copyItem(at: png2, to: replacement.appendingPathComponent("image.png"))
        let scoped = try SourceFile(url: original, captureParentIdentity: true)
        let replacedRoot = LocalImageRoot(documentURL: original, source: scoped)
        try fm.moveItem(at: parent, to: moved)
        try fm.moveItem(at: replacement, to: parent)
        expectLocalFailure(.changed) { _ = try replacedRoot.openImage("image.png") }

        // Size and mtime can be restored. A changed file remains a new
        // version, so an LRU hit from the original generation cannot hide it.
        let originalAsset = try root.openImage("image3.png")
        let oldAttributes = try fm.attributesOfItem(atPath: png2.path)
        let file = try FileHandle(forUpdating: png2)
        try file.seek(toOffset: 0)
        try file.write(contentsOf: Data([0]))
        try file.close()
        try fm.setAttributes([.modificationDate: oldAttributes[.modificationDate]!], ofItemAtPath: png2.path)
        expectLocalFailure(.changed) { try originalAsset.validateUnchanged() }
        try Data("# Replaced\n".utf8).write(to: document, options: .atomic)
        expectLocalFailure(.changed) { _ = try lazy.openImage("image2.jpg") }
        expectLocalFailure(.changed) { _ = try root.openImage("image2.jpg") }
        try fm.removeItem(at: document)
        // Missing document is never a retryable asset failure.
        expectLocalFailure(.inaccessible) { _ = try root.openImage("image2.jpg") }
    }.value
}

@MainActor
private func testLocalMissingRetryPolicy(_ root: LocalImageRoot) async {
    let pipeline = GraphicPipeline()
    defer { pipeline.endDocument() }
    let beforeMiss = ContinuousClock.now
    await scheduleLocal(pipeline, index: 0, root: root, destination: "absent.png", alt: "Missing")
    let afterCooldown = ContinuousClock.now.advanced(by: GraphicPipeline.localMissingRetryDelay)
    precondition(pipeline.hasLocalMiss(0) && pipeline.hasResult(0) && pipeline.localImageOpenAttempts == 1)
    pipeline.invalidateReferenceMath()
    pipeline.reset()
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(pipeline.hasResult(0), "A presentation reset or remount without retirement must not retry")
    pipeline.localImageRetired(0)
    pipeline.localImageRemounted(0, now: beforeMiss)
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(pipeline.hasResult(0), "An early remount requires another retirement before retrying")
    pipeline.localImageRetired(0)
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(!pipeline.hasResult(0))
    pipeline.startLocal(0, root: root, destination: "absent.png", label: "Missing",
                        displayBounds: CGSize(width: 132, height: 132), backingScale: 1) {
        preconditionFailure("A retry canceled before lane admission must not publish")
    }
    precondition(pipeline.activeIndex == 0)
    pipeline.cancelActive() // Same main-actor turn, before the queued job can acquire the lane.
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(pipeline.hasLocalMiss(0) && pipeline.hasResult(0) && pipeline.localImageOpenAttempts == 1)
    pipeline.localImageRetired(0)
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(!pipeline.hasResult(0))
    await scheduleLocal(pipeline, index: 0, root: root, destination: "absent.png", alt: "Missing")
    pipeline.localImageRetired(0)
    pipeline.localImageRemounted(0, now: afterCooldown)
    precondition(!pipeline.hasLocalMiss(0) && pipeline.hasResult(0) && pipeline.localImageOpenAttempts == 2)

    await scheduleLocal(pipeline, index: 1, root: root, destination: "linked.png", alt: "Denied")
    pipeline.localImageRetired(1)
    pipeline.localImageRemounted(1, now: afterCooldown)
    precondition(!pipeline.hasLocalMiss(1) && pipeline.hasResult(1) && pipeline.localImageOpenAttempts == 3)
    pipeline.endDocument()
    precondition(!pipeline.hasResult(0) && !pipeline.hasResult(1))
}

private func testLocalImagePaths() throws {
    let valid = try LocalImageFile.components(of: "./images/photo%20one.JPEG")
    precondition(valid == ["images", "photo one.JPEG"])
    for path in ["", "/etc/p.png", "//host/p.jpg", "https://example.org/p.png", "file:///x.png",
                 "data:image/png;base64,p.png", "file:p.png", "a//b.png", "a/", "a/./b.png", "././x.png",
                 "../x.png", "a/../b.png", "%2e/a.png", "%2e%2e/a.png", "a/%2Ex/../p.png", "x%2fp.png",
                 "x%2F%CC%81p.png", "x%5c%CC%81p.png", "x/%252f.jpg", "x%00.png", "x%3a.png", "x%GG.png",
                 "x.png?arg", "x.png#frag", #"C:\dir\image.png"#, "a.svg", "/\u{301}/p.png"] {
        expectLocalFailure(.destination) { _ = try LocalImageFile.components(of: path) }
    }
    let combiningName = try LocalImageFile.components(of: "./\u{301}/p.png")
    precondition(combiningName == ["\u{301}", "p.png"], "Literal ./ must not interfere with a legal Unicode name")
}

private func expectLocalFailure(_ expected: LocalImageError, _ operation: () throws -> Void) {
    do { try operation(); preconditionFailure("Expected local image rejection: \(expected)") }
    catch { precondition(error as? LocalImageError == expected, "Expected \(expected); got \(error)") }
}

private func writeTestImage(_ image: CGImage, to url: URL, type: UTType) {
    let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, image, nil)
    precondition(CGImageDestinationFinalize(destination))
}

private func pngWithOversizedProfile(_ base: Data) -> Data {
    func networkBytes(_ value: UInt32) -> [UInt8] {
        [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
    }
    let profile = [UInt8](repeating: 0, count: 300 * 1024)
    var length = compressBound(uLong(profile.count))
    var compressed = [UInt8](repeating: 0, count: Int(length))
    let status = compressed.withUnsafeMutableBufferPointer { output in
        profile.withUnsafeBufferPointer { input in
            compress2(output.baseAddress, &length, input.baseAddress, uLong(input.count), Z_DEFAULT_COMPRESSION)
        }
    }
    precondition(status == Z_OK)
    var chunk = Array("iCCP".utf8) + Array("Test profile".utf8) + [0, 0]
    chunk.append(contentsOf: compressed.prefix(Int(length)))
    let crc = chunk.withUnsafeBufferPointer { crc32(0, $0.baseAddress, uInt($0.count)) }
    var result = Data(base.prefix(33))
    result.append(contentsOf: networkBytes(UInt32(chunk.count - 4)))
    result.append(contentsOf: chunk)
    result.append(contentsOf: networkBytes(UInt32(crc)))
    result.append(contentsOf: base.dropFirst(33))
    return result
}

@MainActor
private func scheduleLocal(_ pipeline: GraphicPipeline, index: Int, root: LocalImageRoot,
                           destination: String, alt: String) async {
    await withCheckedContinuation { (complete: CheckedContinuation<Void, Never>) in
        pipeline.startLocal(index, root: root, destination: destination, label: alt,
                            displayBounds: CGSize(width: 132, height: 132), backingScale: 1) { complete.resume() }
    }
}

@MainActor
private func testSharedGraphicCache() throws {
    func graphic() -> RenderedGraphic {
        let context = CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        return RenderedGraphic(image: context.makeImage()!, size: CGSize(width: 8, height: 8), label: "Test")
    }
    let a = graphic(), b = graphic(), c = graphic(), d = graphic()
    let bytes = GraphicCache.cost(of: a.image)!
    let cache = GraphicCache(nativeLimit: 2 * bytes, combinedLimit: 3 * bytes)
    let left = UUID(), right = UUID()
    precondition(cache.cache(.display(a), index: 1, namespace: left))
    precondition(cache.cache(.inline(["x": a, "y": a]), index: 1, namespace: right))
    precondition(cache.snapshot.nativeBytes == bytes && cache.snapshot.entryCount == 2)
    precondition(cache.cache(.display(b), index: 2, namespace: left))
    _ = cache.result(1, namespace: left)
    _ = cache.result(1, namespace: right)
    let key = LocalImageCacheKey(signature: .init(device: 0, inode: 1, length: 1, modifiedSeconds: 0,
                                                   modifiedNanoseconds: 0, changedSeconds: 0, changedNanoseconds: 0),
                                 fit: .init(bounds: CGSize(width: 8, height: 8), backingScale: 1), format: .png)
    precondition(cache.cacheLocal(.init(image: c.image, pixelWidth: 8, pixelHeight: 8), for: key))
    precondition(cache.snapshot.nativeBytes == 2 * bytes && cache.snapshot.localBytes == bytes)
    precondition(cache.cache(.display(d), index: 2, namespace: right))
    precondition(!cache.hasResult(2, namespace: left) && cache.hasLocal(key))
    precondition(cache.snapshot.nativeBytes == 2 * bytes && cache.snapshot.localBytes == bytes)
    let current = GraphicCache.shared.snapshot.liveNativeBytes
    let one = GraphicCache.pinNative(.display(a))
    let alias = GraphicCache.pinNative(.inline(["a": a, "alias": a]))
    precondition(one != nil && alias != nil)
    let epoch = cache.pressureEpoch
    cache.purgeForMemoryPressure()
    precondition(cache.pressureEpoch != epoch && cache.snapshot.entryCount == 0 && cache.snapshot.nativeBytes == 0)
    withExtendedLifetime((one, alias)) { precondition(GraphicCache.shared.snapshot.liveNativeBytes == current + bytes) }
}
