#!/usr/bin/env swift

import AppKit

guard CommandLine.arguments.count == 2 || CommandLine.arguments.count == 3 else {
    fputs("usage: render-dmg-background.swift <output.png> [1|2]\n", stderr)
    exit(2)
}

let canvasSize = NSSize(width: 660, height: 420)
let pixelScale = CommandLine.arguments.count == 3
    ? Int(CommandLine.arguments[2]) ?? 0
    : 1

guard pixelScale == 1 || pixelScale == 2 else {
    fputs("pixel scale must be 1 or 2\n", stderr)
    exit(2)
}
guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(canvasSize.width) * pixelScale,
    pixelsHigh: Int(canvasSize.height) * pixelScale,
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
) else {
    fputs("failed to create bitmap\n", stderr)
    exit(1)
}

bitmap.size = canvasSize
guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fputs("failed to create graphics context\n", stderr)
    exit(1)
}

func drawCenteredText(
    _ text: String,
    in rect: NSRect,
    font: NSFont,
    color: NSColor
) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center
    (text as NSString).draw(
        in: rect,
        withAttributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ]
    )
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high

let canvas = NSRect(origin: .zero, size: canvasSize)
let background = NSGradient(
    starting: NSColor(calibratedRed: 0.035, green: 0.055, blue: 0.105, alpha: 1),
    ending: NSColor(calibratedRed: 0.105, green: 0.145, blue: 0.245, alpha: 1)
)
background?.draw(in: canvas, angle: 90)

NSColor(calibratedRed: 0.18, green: 0.72, blue: 1.0, alpha: 0.08).setFill()
NSBezierPath(ovalIn: NSRect(x: -80, y: 215, width: 340, height: 340)).fill()
NSColor(calibratedRed: 0.46, green: 0.35, blue: 1.0, alpha: 0.08).setFill()
NSBezierPath(ovalIn: NSRect(x: 420, y: -120, width: 350, height: 350)).fill()

let cardFill = NSColor(calibratedWhite: 1, alpha: 0.62)
let cardStroke = NSColor(calibratedWhite: 1, alpha: 0.34)
for card in [
    NSRect(x: 91, y: 103, width: 158, height: 176),
    NSRect(x: 411, y: 103, width: 158, height: 176),
] {
    let path = NSBezierPath(roundedRect: card, xRadius: 22, yRadius: 22)
    cardFill.setFill()
    path.fill()
    cardStroke.setStroke()
    path.lineWidth = 1
    path.stroke()
}

drawCenteredText(
    "PABar",
    in: NSRect(x: 0, y: 347, width: canvasSize.width, height: 38),
    font: .systemFont(ofSize: 28, weight: .semibold),
    color: .white
)
drawCenteredText(
    "拖动 PABar 到 Applications 完成安装",
    in: NSRect(x: 0, y: 314, width: canvasSize.width, height: 28),
    font: .systemFont(ofSize: 15, weight: .medium),
    color: NSColor(calibratedWhite: 1, alpha: 0.72)
)

let arrowColor = NSColor(calibratedRed: 0.32, green: 0.78, blue: 1.0, alpha: 0.96)
let arrow = NSBezierPath()
arrow.move(to: NSPoint(x: 278, y: 191))
arrow.curve(
    to: NSPoint(x: 382, y: 191),
    controlPoint1: NSPoint(x: 308, y: 219),
    controlPoint2: NSPoint(x: 352, y: 219)
)
arrowColor.setStroke()
arrow.lineWidth = 7
arrow.lineCapStyle = .round
arrow.stroke()

let arrowHead = NSBezierPath()
arrowHead.move(to: NSPoint(x: 366, y: 211))
arrowHead.line(to: NSPoint(x: 389, y: 191))
arrowHead.line(to: NSPoint(x: 366, y: 171))
arrowHead.lineCapStyle = .round
arrowHead.lineJoinStyle = .round
arrowHead.lineWidth = 7
arrowColor.setStroke()
arrowHead.stroke()

drawCenteredText(
    "首次打开若被拦截，请前往“系统设置 → 隐私与安全性 → 仍要打开”",
    in: NSRect(x: 36, y: 68, width: canvasSize.width - 72, height: 24),
    font: .systemFont(ofSize: 12, weight: .regular),
    color: NSColor(calibratedWhite: 1, alpha: 0.68)
)

NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fputs("failed to encode PNG\n", stderr)
    exit(1)
}

do {
    try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]), options: .atomic)
} catch {
    fputs("failed to write PNG: \(error)\n", stderr)
    exit(1)
}
