import AppKit
import MermaidDiagrams
import SwiftMath

/// Worker output: no live view, lazy NSImage, or mutable typesetter crosses to the main actor.
struct RenderedGraphic: Sendable {
    let image: CGImage
    let size: CGSize
    let label: String
    let recipe: GraphicRecipe?

    init(image: CGImage, size: CGSize, label: String, recipe: GraphicRecipe? = nil) {
        self.image = image
        self.size = size
        self.label = label
        self.recipe = recipe
    }

    var rasterSize: GraphicRasterSize { GraphicRasterSize(width: image.width, height: image.height) }
}

/// Reuse the original layout inputs, not a rescaled bitmap or a lazy library object.
struct GraphicRecipe: Sendable {
    let source: String
    let kind: GraphicKind
    let width: CGFloat
    let fontSize: CGFloat
    let dark: Bool
    let inline: Bool
}

struct GraphicRasterSize: Hashable, Sendable {
    let width: Int
    let height: Int

    static let maximumSide = 4_096
    static let maximumPixels = 4_000_000
    private static let buckets = [256, 384, 512, 768, 1_024, 1_536, 2_048, 3_072, maximumSide]

    static func fitting(_ size: CGSize, preferredScale: CGFloat, sideLimit: Int = maximumSide,
                        pixelLimit: Int = maximumPixels) -> Self {
        let scale = min(preferredScale, CGFloat(sideLimit) / max(size.width, size.height),
                        sqrt(CGFloat(pixelLimit) / (size.width * size.height)))
        return Self(width: max(1, Int(size.width * scale)), height: max(1, Int(size.height * scale)))
    }

    static func previewTarget(logicalSize: CGSize, displayedSize: CGSize, backingScale: CGFloat,
                              baseline: Self) -> Self? {
        guard logicalSize.width.isFinite, logicalSize.height.isFinite,
              logicalSize.width > 0, logicalSize.height > 0,
              displayedSize.width.isFinite, displayedSize.height.isFinite,
              displayedSize.width > 0, displayedSize.height > 0,
              backingScale.isFinite, backingScale > 0 else { return nil }
        // Avoid allocating a new raster for a slightly undersampled image.
        guard baseline.sharpZoomLimit(fittedTo: displayedSize, backingScale: backingScale) < 1 / 1.1 else { return nil }
        let demand = max(displayedSize.width, displayedSize.height) * backingScale
        let side = buckets.first { CGFloat($0) >= demand } ?? maximumSide
        let target = fitting(logicalSize, preferredScale: CGFloat(side) / max(logicalSize.width, logicalSize.height))
        return target.improves(on: baseline) ? target : nil
    }

    /// Relative to Fit, the last geometric scale that has at least one raster pixel per device pixel.
    func sharpZoomLimit(fittedTo size: CGSize, backingScale: CGFloat) -> CGFloat {
        min(CGFloat(width) / size.width, CGFloat(height) / size.height) / backingScale
    }

    func improves(on other: Self) -> Bool {
        width >= other.width && height >= other.height && self != other
    }

    var fitsPreviewBudget: Bool {
        width > 0 && height > 0 && width <= Self.maximumSide && height <= Self.maximumSide
            && width * height <= Self.maximumPixels
    }
}

struct GraphicUpgradeKey: Hashable, Sendable {
    let overlay: UUID
    let target: GraphicRasterSize
}

struct GraphicUpgradeRequest: Sendable {
    let recipe: GraphicRecipe
    let logicalSize: CGSize
    let target: GraphicRasterSize
}

extension GraphicWorker {
    func renderUpgrade(_ request: GraphicUpgradeRequest) -> RenderedGraphic? {
        GraphicRenderer.renderUpgrade(request)
    }
}

/// The caller schedules this on the serial graphics worker. Keep the synchronous
/// libraries there through their last drawing pass, including any lazy layout.
enum GraphicRenderer {
    private static let diagramLimits = MermaidDiagramLimits(
        maximumSourceBytes: 32 * 1_024, maximumNodeCount: 200, maximumEdgeCount: 400,
        maximumLayoutPointCount: 4_000, maximumScheduledDayCount: 20_000,
        maximumDrawingSideLength: 4_096
    )
    static func render(_ source: String, kind: GraphicKind, width: CGFloat, fontSize: CGFloat,
                       dark: Bool, inline: Bool = false) -> RenderedGraphic? {
        guard width.isFinite, width > 0, fontSize.isFinite, fontSize > 0 else { return nil }
        let recipe = GraphicRecipe(source: source, kind: kind, width: width,
                                   fontSize: min(40, max(10, fontSize)), dark: dark, inline: inline)
        return render(recipe, upgrade: nil)
    }

    fileprivate static func renderUpgrade(_ request: GraphicUpgradeRequest) -> RenderedGraphic? {
        guard request.target.fitsPreviewBudget else { return nil }
        return render(request.recipe, upgrade: request)
    }

    private static func render(_ recipe: GraphicRecipe, upgrade: GraphicUpgradeRequest?) -> RenderedGraphic? {
        guard !Thread.isMainThread, !Task.isCancelled, !recipe.source.isEmpty else { return nil }
        return autoreleasepool {
            switch recipe.kind {
            case .mermaid: return diagram(recipe, upgrade: upgrade)
            case .math: return equation(recipe, upgrade: upgrade)
            }
        }
    }

    private static func diagram(_ recipe: GraphicRecipe, upgrade: GraphicUpgradeRequest?) -> RenderedGraphic? {
        let source = recipe.source
        guard source.utf8.count <= diagramLimits.maximumSourceBytes else { return nil }
        let column = max(64, recipe.width - 32)
        let typography = DiagramTypography(font: DiagramFont(postScriptName: nil, size: recipe.fontSize * 0.9))
        guard let prepared = try? MermaidDiagramPreparation.prepare(
            source: source, typography: typography, limits: diagramLimits, narrowestColumnWidth: column
        ), !Task.isCancelled else { return nil }
        // Requesting the narrow scene can itself lay out the diagram; don't hand
        // that scene (or the lazy accessibility summary) over to the reader.
        let scene = prepared.scene(inColumnWidth: column)
        guard !Task.isCancelled, scene.itemCount > 0, scene.itemCount <= 8_000 else { return nil }
        let palette = diagramPalette(dark: recipe.dark)
        let heading = String(prepared.accessibility.label.prefix(128))
        let detail = String(prepared.accessibility.value.prefix(512))
        let label = detail.isEmpty ? heading : "\(heading): \(detail)"
        return rasterize(size: scene.size, preferredScale: 3, label: label, recipe: recipe, upgrade: upgrade) { context in
            context.translateBy(x: 0, y: scene.size.height)
            context.scaleBy(x: 1, y: -1)
            DiagramSceneRenderer.draw(scene, in: context, palette: palette)
        }
    }

    private static func equation(_ recipe: GraphicRecipe, upgrade: GraphicUpgradeRequest?) -> RenderedGraphic? {
        let source = recipe.source
        let inline = recipe.inline
        guard acceptsTeX(source), !Task.isCancelled, hasMathResources else { return nil }
        let color = recipe.dark ? NSColor(srgbRed: 0.94, green: 0.95, blue: 0.97, alpha: 1)
                                : NSColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 1)
        var equation = MathImage(latex: source, fontSize: inline ? recipe.fontSize : recipe.fontSize * 1.18,
                                 textColor: color, labelMode: inline ? .text : .display)
        let (error, image, _) = equation.asImage()
        guard error == nil, let image, image.size.width.isFinite, image.size.height.isFinite,
              image.size.width > 0, image.size.height > 0, !Task.isCancelled else { return nil }
        // For an upgrade, draw the vector handler directly into the new bitmap, not an NSImage cache.
        if upgrade != nil { image.cacheMode = .never }
        // Display math can be enlarged considerably in the preview. Inline
        // math remains at text scale and uses a much smaller pixel budget.
        let scale = inline ? 3 : max(3, min(48, 1_500 / max(image.size.width, image.size.height)))
        let content = source.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let label = "Equation: " + String(content.prefix(512))
        return rasterize(size: image.size, preferredScale: scale, label: label, recipe: recipe, upgrade: upgrade) { context in
            // SwiftMath's macOS NSImage invokes its drawing handler on demand.
            // Supply a local, unflipped bitmap context and force painting here.
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: CGRect(origin: .zero, size: image.size), from: .zero,
                       operation: .sourceOver, fraction: 1)
        }
    }

    private static func rasterize(size: CGSize, preferredScale: CGFloat, label: String, recipe: GraphicRecipe,
                                  upgrade: GraphicUpgradeRequest?, draw: (CGContext) -> Void) -> RenderedGraphic? {
        let inline = recipe.kind == .math && recipe.inline
        let padding: CGFloat = inline ? 1 : 2
        guard !Task.isCancelled, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0, max(size.width, size.height) <= 4_096,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let padded = CGSize(width: ceil(size.width + padding * 2), height: ceil(size.height + padding * 2))
        let pixels: GraphicRasterSize
        if let upgrade {
            guard padded == upgrade.logicalSize else { return nil }
            pixels = upgrade.target
        } else {
            pixels = .fitting(padded, preferredScale: preferredScale,
                              sideLimit: inline ? 800 : GraphicRasterSize.maximumSide,
                              pixelLimit: inline ? 500_000 : GraphicRasterSize.maximumPixels)
        }
        let (width, height) = (pixels.width, pixels.height)
        guard pixels.fitsPreviewBudget, width * height <= (inline && upgrade == nil ? 500_000 : GraphicRasterSize.maximumPixels),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: CGFloat(width) / padded.width, y: CGFloat(height) / padded.height)
        context.translateBy(x: padding, y: padding)
        draw(context)
        guard !Task.isCancelled, let image = context.makeImage() else { return nil }
        return RenderedGraphic(image: image, size: padded, label: label, recipe: upgrade == nil ? recipe : nil)
    }

    private static func diagramPalette(dark: Bool) -> DiagramPalette {
        var paper = rgb(dark ? 0x1E1E1E : 0xFFFFFF)
        NSAppearance(named: dark ? .darkAqua : .aqua)?.performAsCurrentDrawingAppearance {
            // Only use paper color for e.g. edge label patches in the library,
            // not as a bitmap background; the surrounding view's paper shows.
            paper = NSColor.textBackgroundColor.usingColorSpace(.sRGB)?.cgColor ?? paper
        }
        return DiagramPalette(
            background: paper, foreground: rgb(dark ? 0xF0F2F7 : 0x1F2531),
            line: rgb(dark ? 0xC0C9D8 : 0x485569), surface: rgb(dark ? 0x29354A : 0xEEF4FF),
            border: rgb(dark ? 0x84A8E5 : 0x426CA9), accent: rgb(dark ? 0x8CB6FF : 0x4768C4)
        )
    }

    private static func rgb(_ hex: Int) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    /// Guard SwiftMath's recursive parser and typesetter before entering either.
    /// A token limit also covers chains of commands without any braces.
    private static func acceptsTeX(_ source: String) -> Bool {
        guard source.utf8.count <= 8 * 1_024 else { return false }
        var bytes = source.utf8.makeIterator()
        var depth = 0, controls = 0, scripts = 0, separators = 0
        var hasContent = false
        while let byte = bytes.next() {
            switch byte {
            case 92: // Backslash: don't count escaped braces as groups.
                controls += 1
                guard controls <= 256, let escaped = bytes.next() else { return false }
                if escaped == 92 { separators += 1 }
                hasContent = true
            case 123: depth += 1
            case 125:
                depth -= 1
                guard depth >= 0 else { return false }
            case 94, 95: scripts += 1
            case 38: separators += 1
            case 9...13, 32: break
            default: hasContent = true
            }
            guard depth <= 40, scripts <= 128, separators <= 256 else { return false }
        }
        return hasContent && depth == 0
    }

    // SwiftMath's Bundle.module is internal, and a missing packaged font causes
    // a fatal error in its loader. Check both Xcode (Resources) and SwiftPM test
    // executable (adjacent bundle) locations before asking it for the font.
    private final class BundleAnchor: NSObject {}
    private static let hasMathResources: Bool = {
        let name = "SwiftMath_SwiftMath.bundle"
        let hosts = [Bundle(for: BundleAnchor.self), Bundle.main]
        let locations = hosts.flatMap { host in
            [host.resourceURL, host.bundleURL, host.executableURL?.deletingLastPathComponent()].compactMap { $0 }
        }
        for location in locations {
            guard let resources = Bundle(url: location.appendingPathComponent(name)),
                  let fontURL = resources.url(forResource: "mathFonts", withExtension: "bundle"),
                  let fonts = Bundle(url: fontURL),
                  let otf = fonts.url(forResource: "latinmodern-math", withExtension: "otf"),
                  let plist = fonts.url(forResource: "latinmodern-math", withExtension: "plist"),
                  let provider = CGDataProvider(url: otf as CFURL), CGFont(provider) != nil,
                  let data = try? Data(contentsOf: plist),
                  let table = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  table["version"] as? String == "1.3" else { continue }
            return true
        }
        return false
    }()
}
