// make_icon.swift — 生成 DuoCast 应用图标（1024x1024 PNG）
// 用法: swift make_icon.swift out.png
import AppKit

let S: CGFloat = 1024
let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"

let img = NSImage(size: NSSize(width: S, height: S))
img.lockFocus()
guard let ctx = NSGraphicsContext.current?.cgContext else { exit(1) }

// 背景圆角矩形 + 渐变
let bg = CGRect(x: 56, y: 56, width: 912, height: 912)
let bgPath = CGPath(roundedRect: bg, cornerWidth: 210, cornerHeight: 210, transform: nil)
ctx.saveGState()
ctx.addPath(bgPath)
ctx.clip()
let cs = CGColorSpaceCreateDeviceRGB()
let colors = [
    CGColor(colorSpace: cs, components: [0.13, 0.36, 0.96, 1.0])!,
    CGColor(colorSpace: cs, components: [0.50, 0.21, 0.92, 1.0])!,
] as CFArray
let grad = CGGradient(colorsSpace: cs, colors: colors, locations: [0.0, 1.0])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 120, y: S - 60), end: CGPoint(x: S - 120, y: 60), options: [])
ctx.restoreGState()

// 左：Mac 屏幕（笔记本）
let left = CGRect(x: 170, y: 400, width: 320, height: 230)
let leftPath = CGPath(roundedRect: left, cornerWidth: 26, cornerHeight: 26, transform: nil)
ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.96])!)
ctx.addPath(leftPath); ctx.fillPath()
// 笔记本底座
let base = CGRect(x: 130, y: 360, width: 400, height: 26)
let basePath = CGPath(roundedRect: base, cornerWidth: 13, cornerHeight: 13, transform: nil)
ctx.addPath(basePath); ctx.fillPath()

// 右：拯救者副屏（竖屏）
let right = CGRect(x: 590, y: 250, width: 280, height: 520)
let rightPath = CGPath(roundedRect: right, cornerWidth: 34, cornerHeight: 34, transform: nil)
ctx.setFillColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.96])!)
ctx.addPath(rightPath); ctx.fillPath()
// 副屏内画面
let inner = right.insetBy(dx: 22, dy: 22)
let innerPath = CGPath(roundedRect: inner, cornerWidth: 20, cornerHeight: 20, transform: nil)
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.13, 0.25, 0.72, 1.0])!)
ctx.addPath(innerPath); ctx.fillPath()
// 副屏里的两个色块（模拟画面）
let sq1 = CGRect(x: inner.minX + 28, y: inner.minY + 30, width: 80, height: 80)
ctx.setFillColor(CGColor(colorSpace: cs, components: [0.25, 0.95, 0.98, 1.0])!)
ctx.addPath(CGPath(roundedRect: sq1, cornerWidth: 14, cornerHeight: 14, transform: nil)); ctx.fillPath()
let sq2 = CGRect(x: inner.maxX - 130, y: inner.maxY - 110, width: 90, height: 70)
ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 0.62, 0.20, 1.0])!)
ctx.addPath(CGPath(roundedRect: sq2, cornerWidth: 14, cornerHeight: 14, transform: nil)); ctx.fillPath()

// 两台屏之间的连线箭头（两个小圆点 + 折线）
ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1, 1, 1, 0.95])!)
ctx.setLineWidth(18)
ctx.setLineCap(.round)
ctx.move(to: CGPoint(x: 500, y: 560))
ctx.addLine(to: CGPoint(x: 560, y: 560))
ctx.strokePath()
// 箭头头部
ctx.move(to: CGPoint(x: 536, y: 590)); ctx.addLine(to: CGPoint(x: 566, y: 560)); ctx.addLine(to: CGPoint(x: 536, y: 530))
ctx.strokePath()

img.unlockFocus()

guard let tiff = img.tiffRepresentation,
      let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else {
    fputs("failed to render icon\n", stderr)
    exit(1)
}
do {
    try png.write(to: URL(fileURLWithPath: outPath))
    print("icon written: \(outPath)")
} catch {
    fputs("write failed: \(error)\n", stderr)
    exit(1)
}