import AppKit
import Foundation

// Generates the app icon and the bundled sample CBZ used by the local source.
// Run from the project root: swift scripts/generate_assets.swift

let projectRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let assets = projectRoot.appendingPathComponent("TachiyomiSY/Resources/Assets.xcassets")
let appIconDir = assets.appendingPathComponent("AppIcon.appiconset")
try FileManager.default.createDirectory(at: appIconDir, withIntermediateDirectories: true)

func makeImage(width: Int, height: Int, draw: (CGRect) -> Void) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGRect(x: 0, y: 0, width: width, height: height))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

// MARK: - App icon

let iconData = makeImage(width: 1024, height: 1024) { rect in
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.05, alpha: 1),
        NSColor(calibratedRed: 0.55, green: 0.12, blue: 0.05, alpha: 1),
    ])!
    gradient.draw(in: rect, angle: -60)

    let book = rect.insetBy(dx: 190, dy: 250)
    let bookPath = NSBezierPath(roundedRect: book, xRadius: 70, yRadius: 70)
    NSColor(calibratedWhite: 0.08, alpha: 0.88).setFill()
    bookPath.fill()

    var page = book.insetBy(dx: 60, dy: 55)
    page.origin.x += 15
    let pagePath = NSBezierPath(roundedRect: page, xRadius: 40, yRadius: 40)
    NSColor(calibratedWhite: 0.97, alpha: 1).setFill()
    pagePath.fill()

    let spine = NSBezierPath(roundedRect: NSRect(x: book.minX + 35, y: book.minY + 40, width: 26, height: book.height - 80), xRadius: 13, yRadius: 13)
    NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.05, alpha: 1).setFill()
    spine.fill()

    let style = NSMutableParagraphStyle()
    style.alignment = .center
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 300, weight: .black),
        .foregroundColor: NSColor(calibratedRed: 0.9, green: 0.28, blue: 0.02, alpha: 1),
        .paragraphStyle: style,
    ]
    let text = NSAttributedString(string: "SY", attributes: attributes)
    let size = text.size()
    text.draw(in: NSRect(x: page.midX - size.width / 2 + 10, y: page.midY - size.height / 2, width: size.width, height: size.height))
}
try iconData.write(to: appIconDir.appendingPathComponent("AppIcon.png"))

// MARK: - Sample manga pages

let pagesDir = FileManager.default.temporaryDirectory.appendingPathComponent("SampleMangaPages", isDirectory: true)
try? FileManager.default.removeItem(at: pagesDir)
try FileManager.default.createDirectory(at: pagesDir, withIntermediateDirectories: true)

let pageCount = 6
let palette: [NSColor] = [
    NSColor(calibratedRed: 1.0, green: 0.85, blue: 0.75, alpha: 1),
    NSColor(calibratedRed: 0.78, green: 0.88, blue: 1.0, alpha: 1),
    NSColor(calibratedRed: 0.85, green: 1.0, blue: 0.85, alpha: 1),
    NSColor(calibratedRed: 1.0, green: 0.93, blue: 0.7, alpha: 1),
]

for page in 0 ..< pageCount {
    let data = makeImage(width: 840, height: 1200) { rect in
        NSColor.white.setFill()
        rect.fill()

        // Header
        let title = NSAttributedString(string: "Sample Manga", attributes: [
            .font: NSFont.systemFont(ofSize: 34, weight: .bold),
            .foregroundColor: NSColor.black,
        ])
        title.draw(at: NSPoint(x: 40, y: rect.height - 70))

        // Panels
        let panelCount = 2 + (page % 3)
        var y = rect.height - 120
        let panelHeight = (y - 90) / CGFloat(panelCount)
        for panel in 0 ..< panelCount {
            let color = palette[(page + panel) % palette.count]
            let panelRect = NSRect(x: 40, y: y - panelHeight + 12, width: rect.width - 80, height: panelHeight - 24)
            let path = NSBezierPath(roundedRect: panelRect, xRadius: 16, yRadius: 16)
            color.setFill()
            path.fill()
            NSColor.black.setStroke()
            path.lineWidth = 4
            path.stroke()

            // Speech bubble
            let bubble = NSBezierPath(ovalIn: NSRect(x: panelRect.minX + 40, y: panelRect.midY - 30, width: 300, height: 90))
            NSColor.white.setFill()
            bubble.fill()
            NSColor.black.setStroke()
            bubble.lineWidth = 3
            bubble.stroke()
            let line = NSAttributedString(string: "Panel \(panel + 1), page \(page + 1)", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .medium),
                .foregroundColor: NSColor.black,
            ])
            line.draw(at: NSPoint(x: panelRect.minX + 60, y: panelRect.midY - 5))
            y -= panelHeight
        }

        // Big page number
        let number = NSAttributedString(string: "\(page + 1)", attributes: [
            .font: NSFont.systemFont(ofSize: 64, weight: .black),
            .foregroundColor: NSColor.black.withAlphaComponent(0.85),
        ])
        number.draw(at: NSPoint(x: rect.width - 90, y: 24))

        let footer = NSAttributedString(string: "Page \(page + 1) of \(pageCount) · generated sample", attributes: [
            .font: NSFont.systemFont(ofSize: 18),
            .foregroundColor: NSColor.gray,
        ])
        footer.draw(at: NSPoint(x: 40, y: 30))
    }
    try data.write(to: pagesDir.appendingPathComponent(String(format: "page_%02d.png", page + 1)))
}

let resources = projectRoot.appendingPathComponent("TachiyomiSY/Resources")
try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
let cbz = resources.appendingPathComponent("SampleManga.cbz")
try? FileManager.default.removeItem(at: cbz)

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
process.currentDirectoryURL = pagesDir
process.arguments = ["-q", "-X", cbz.path] + (1 ... pageCount).map { String(format: "page_%02d.png", $0) }
try process.run()
process.waitUntilExit()
print("Generated icon and \(cbz.path)")
