import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { exit(1) }

// Nền xanh
let bg = [CGColor(red: 0.16, green: 0.58, blue: 1.0, alpha: 1),
          CGColor(red: 0.05, green: 0.30, blue: 0.82, alpha: 1)] as CFArray
let grad = CGGradient(colorsSpace: cs, colors: bg, locations: [0, 1])!
ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: 1024), end: CGPoint(x: 1024, y: 0), options: [])

func rounded(_ r: CGRect, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: r, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

// Thư mục (gốc toạ độ ở dưới-trái)
ctx.setFillColor(CGColor(red: 1.0, green: 0.80, blue: 0.30, alpha: 1))
ctx.addPath(rounded(CGRect(x: 190, y: 640, width: 300, height: 120), 40)); ctx.fillPath()
ctx.addPath(rounded(CGRect(x: 190, y: 250, width: 644, height: 460), 56)); ctx.fillPath()

ctx.setFillColor(CGColor(red: 1.0, green: 0.86, blue: 0.42, alpha: 1))
ctx.addPath(rounded(CGRect(x: 190, y: 250, width: 644, height: 400), 56)); ctx.fillPath()

// Khoá kéo
ctx.setFillColor(CGColor(red: 0.30, green: 0.24, blue: 0.16, alpha: 1))
for i in 0..<6 {
    let y = CGFloat(600 - i * 44)
    let x: CGFloat = i % 2 == 0 ? 478 : 512
    ctx.addPath(rounded(CGRect(x: x, y: y, width: 34, height: 26), 6)); ctx.fillPath()
}
ctx.addPath(rounded(CGRect(x: 470, y: 300, width: 84, height: 70), 16)); ctx.fillPath()
ctx.setFillColor(CGColor(red: 1.0, green: 0.86, blue: 0.42, alpha: 1))
ctx.addPath(rounded(CGRect(x: 494, y: 318, width: 36, height: 30), 8)); ctx.fillPath()

guard let img = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL,
                                                 UTType.png.identifier as CFString, 1, nil) else { exit(1) }
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)
print("Icon saved to \(out)")
