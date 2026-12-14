import Cocoa

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift generate_icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let iconsetPath = args[1]
let fm = FileManager.default
try? fm.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

func renderIcon(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx

    let s = CGFloat(pixelSize)
    let inset = s * 0.08
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225

    // Background gradient (deep slate -> indigo blue)
    let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.12, green: 0.15, blue: 0.24, alpha: 1.0),
        NSColor(calibratedRed: 0.20, green: 0.34, blue: 0.62, alpha: 1.0)
    ])
    gradient?.draw(in: path, angle: -65)

    // Subtle keycap border
    NSColor(calibratedWhite: 1.0, alpha: 0.22).setStroke()
    path.lineWidth = max(1.0, s * 0.015)
    path.stroke()

    let para = NSMutableParagraphStyle()
    para.alignment = .center

    // Top "⌘" symbol
    let cmdFont = NSFont.systemFont(ofSize: s * 0.34, weight: .semibold)
    let cmdAttrs: [NSAttributedString.Key: Any] = [
        .font: cmdFont,
        .foregroundColor: NSColor.white,
        .paragraphStyle: para
    ]
    let cmdStr = NSString(string: "⌘")
    let cmdSize = cmdStr.size(withAttributes: cmdAttrs)
    cmdStr.draw(
        in: NSRect(x: 0, y: s * 0.43, width: s, height: cmdSize.height),
        withAttributes: cmdAttrs
    )

    // Bottom "英 かな" label
    let subFont = NSFont.systemFont(ofSize: s * 0.145, weight: .bold)
    let subAttrs: [NSAttributedString.Key: Any] = [
        .font: subFont,
        .foregroundColor: NSColor(calibratedRed: 0.78, green: 0.89, blue: 1.0, alpha: 0.96),
        .paragraphStyle: para
    ]
    let subStr = NSString(string: "英｜かな")
    let subSize = subStr.size(withAttributes: subAttrs)
    subStr.draw(
        in: NSRect(x: 0, y: s * 0.20, width: s, height: subSize.height),
        withAttributes: subAttrs
    )

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

for (name, px) in specs {
    if let data = renderIcon(pixelSize: px) {
        let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(name)
        try data.write(to: outURL)
    }
}
