import CoreGraphics
import Foundation
import ImageIO

/// 图标资源回归测试：尺寸、透明通道、裁切边界与深浅色图形完整性。
/// MiniMax 深色版曾出现「蓝色图形被底板色吃掉」的缺口，这里用像素级断言守住。
@main
enum IconAssetsTestMain {
    static var checks = 0
    static var failures = 0

    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL: \(message)")
        }
    }

    struct Bitmap {
        let width: Int
        let height: Int
        let pixels: [UInt8]  // RGBA8

        func rgba(_ x: Int, _ y: Int) -> (Int, Int, Int, Int) {
            let i = (y * width + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]), Int(pixels[i + 3]))
        }
    }

    static func load(_ url: URL) -> Bitmap? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = image.width
        let h = image.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: w * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Bitmap(width: w, height: h, pixels: buf)
    }

    static func main() {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // tests/
            .deletingLastPathComponent()   // repo root
        let resources = root.appendingPathComponent("gui/Resources")
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: resources.path))?
            .filter { $0.hasPrefix("ide-") && $0.hasSuffix(".png") }
            .sorted() ?? []
        check(!names.isEmpty, "icon resources exist under gui/Resources")

        var bitmaps: [String: Bitmap] = [:]
        for name in names {
            let url = resources.appendingPathComponent(name)
            guard let bmp = load(url) else {
                check(false, "\(name) decodes as an image")
                continue
            }
            bitmaps[name] = bmp
            // 所有图标都必须是四通道；透明边距由 alpha 承载，不能丢。
            let hasAlpha = (0..<(bmp.width * bmp.height)).contains { bmp.rgba($0 % bmp.width, $0 / bmp.width).3 < 250 }
            check(hasAlpha, "\(name) keeps an alpha channel")
            check(bmp.width == bmp.height || name.contains("-trim"),
                  "\(name) keeps a square canvas unless trimmed")
            if !name.contains("-trim") {
                check(bmp.width == 128 && bmp.height == 128,
                      "\(name) is exported at 128x128")
            } else {
                check(bmp.width >= 80 && bmp.width <= 128 && bmp.height >= 80 && bmp.height <= 128,
                      "\(name) trim keeps a usable size")
                // 裁切后的图标每条边都要贴到内容；圆角与不规则 logo 允许部分透明。
                var edgeHits = [0, 0, 0, 0]
                for x in 0..<bmp.width {
                    if bmp.rgba(x, 0).3 > 0 { edgeHits[0] += 1 }
                    if bmp.rgba(x, bmp.height - 1).3 > 0 { edgeHits[1] += 1 }
                }
                for y in 0..<bmp.height {
                    if bmp.rgba(0, y).3 > 0 { edgeHits[2] += 1 }
                    if bmp.rgba(bmp.width - 1, y).3 > 0 { edgeHits[3] += 1 }
                }
                check(edgeHits.allSatisfy { $0 > 0 },
                      "\(name) is cropped to its content on all four edges")
            }
        }

        // 描述表驱动：每个声明的浅/深资源都必须在 gui/Resources 里真实存在。
        for name in IDEIconStyle.allResourceNames {
            let url = resources.appendingPathComponent("\(name).png")
            check(fm.fileExists(atPath: url.path),
                  "\(name).png exists for the declared descriptor")
        }
        // 目录里每个带品牌素材的 key，浅深两张都要能在盘上找到（缺一半会掉回占位图）。
        for entry in ClientCatalog.entries {
            let descriptor = IDEIconStyle.descriptor(for: entry.key)
            guard let light = descriptor.light, let dark = descriptor.dark else { continue }
            check(fm.fileExists(atPath: resources.appendingPathComponent("\(light).png").path),
                  "\(entry.key) light artwork exists")
            check(fm.fileExists(atPath: resources.appendingPathComponent("\(dark).png").path),
                  "\(entry.key) dark artwork exists")
        }

        // MiniMax：深色版必须保留蓝色图形的完整轮廓。
        // 旧缺陷是把浅蓝高光当成底板压成深灰，蓝色主体被咬出黑洞。
        if let light = bitmaps["ide-minimax.png"], let dark = bitmaps["ide-minimax-dark.png"] {
            check(light.width == dark.width && light.height == dark.height,
                  "minimax light/dark share the same canvas")
            var blue = 0
            var hole = 0
            for y in 0..<min(light.height, dark.height) {
                for x in 0..<min(light.width, dark.width) {
                    let l = light.rgba(x, y)
                    guard l.3 > 200, l.2 - l.0 > 20 else { continue }
                    blue += 1
                    let d = dark.rgba(x, y)
                    let isPlate = max(d.0, max(d.1, d.2)) < 70 && (d.2 - d.0) < 10
                    if d.3 > 200 && isPlate { hole += 1 }
                }
            }
            check(blue > 0, "minimax light icon contains a blue figure")
            check(hole * 100 <= blue * 3, "minimax dark icon keeps the blue figure (hole \(hole)/\(blue))")
        } else {
            check(false, "minimax light and dark assets are both present")
        }

        // ZCode：品牌标本体就是深色瓦片（黑底白 Z），深色模式不能给它做反色。
        // 反色后是浅底黑 Z，在暗色卡上读成一块白色占位图（2026-12-13 用户报告）。
        if let zcode = bitmaps["ide-zcode-dark-trim.png"] {
            var opaque = 0
            var plate = 0
            var bright = 0
            for y in 0..<zcode.height {
                for x in 0..<zcode.width {
                    let p = zcode.rgba(x, y)
                    guard p.3 > 200 else { continue }
                    opaque += 1
                    let luma = (p.0 * 299 + p.1 * 587 + p.2 * 114) / 1000
                    if luma < 70 { plate += 1 }
                    if luma > 200 { bright += 1 }
                }
            }
            check(opaque > 0, "zcode dark icon has opaque pixels")
            check(plate * 100 >= opaque * 30,
                  "zcode dark icon keeps the dark brand tile (plate \(plate)/\(opaque))")
            check(bright * 100 >= opaque * 5,
                  "zcode dark icon keeps the white Z stroke (bright \(bright)/\(opaque))")
        } else {
            check(false, "zcode dark artwork is present")
        }

        if failures == 0 {
            print("PASS icon assets: \(checks) checks")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
