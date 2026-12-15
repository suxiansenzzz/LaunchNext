import Foundation
import AppKit

nonisolated struct IconTintSpec: Equatable {
    var enabled: Bool
    var red: Double
    var green: Double
    var blue: Double

    static let disabled = IconTintSpec(enabled: false, red: 0, green: 0, blue: 0)

    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: 1)
    }
}

final class IconStore: @unchecked Sendable {
    static let shared = IconStore()

    private let cache = NSCache<NSString, NSImage>()
    private let tintedCache = NSCache<NSString, NSImage>()
    private let prewarmQueue = DispatchQueue(label: "com.roversx.launchnext.icon-prewarm", qos: .utility)
    private let tintLock = NSLock()
    private var tintSpec: IconTintSpec = .disabled

    private init() {
        cache.countLimit = 200
        // 一屏图标加相邻页就有上百个，容量太小会让翻页时反复重新解码合成。
        tintedCache.countLimit = 256
        tintedCache.totalCostLimit = 64 * 1024 * 1024
    }

    /// 着色缓存按「路径 + 位图来源 + 渲染倍率」区分。同一路径可能来自 NSWorkspace
    /// 图标或 AppInfo 的解码图标，清晰度与像素尺寸不同，共用一个 key 会互相覆盖。
    private func tintKey(_ path: String, source: String, scale: CGFloat) -> NSString {
        "\(path)#\(source)@\(Int((scale * 100).rounded()))" as NSString
    }

    /// 取当前屏幕倍率。后台线程不碰 AppKit 的 UI 接口，退回 2x。
    private func currentBackingScale() -> CGFloat {
        if Thread.isMainThread {
            return max(1, NSScreen.main?.backingScaleFactor ?? 2)
        }
        return 2
    }

    func icon(for app: AppInfo) -> NSImage {
        if PerformanceMode.current == .full, app.icon !== AppInfo.transparentPlaceholderIcon {
            return applyingTint(to: app.icon, path: app.url.path)
        }
        return icon(forPath: app.url.path)
    }

    func icon(forPath path: String) -> NSImage {
        let spec = currentTint()
        let scale = currentBackingScale()
        // 着色开启时只保留一份着色结果，避免主缓存与着色缓存重复持有位图。
        if spec.enabled {
            let tintedKey = tintKey(path, source: "workspace", scale: scale)
            if let tinted = tintedCache.object(forKey: tintedKey) {
                return tinted
            }
            let base = NSWorkspace.shared.icon(forFile: path)
            let icon = IconTintRenderer.tinted(base, color: spec.nsColor, backingScale: scale)
            tintedCache.setObject(icon, forKey: tintedKey, cost: tintCost(icon))
            return icon
        }
        let key = path as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let icon = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(icon, forKey: key)
        return icon
    }

    /// 供外部缓存（如 AppCacheManager 的解码结果）复用同一套着色与去重缓存。
    func applyingTint(to icon: NSImage, path: String) -> NSImage {
        let spec = currentTint()
        guard spec.enabled else { return icon }
        let scale = currentBackingScale()
        let key = tintKey(path, source: "app", scale: scale)
        if let cached = tintedCache.object(forKey: key) {
            return cached
        }
        let tinted = IconTintRenderer.tinted(icon, color: spec.nsColor, backingScale: scale)
        tintedCache.setObject(tinted, forKey: key, cost: tintCost(tinted))
        return tinted
    }

    private func tintCost(_ image: NSImage) -> Int {
        // 着色位图按像素计成本：NSImage.size 可能被声明为 Retina 点数，直接乘会低估 4 倍。
        let rep = image.representations.first
        let width = rep?.pixelsWide ?? Int(image.size.width)
        let height = rep?.pixelsHigh ?? Int(image.size.height)
        return max(1, width * height * 4)
    }

    /// 着色配置变化时整体失效：原图缓存与着色缓存都要重建。
    func updateTint(_ spec: IconTintSpec) {
        tintLock.lock()
        let changed = tintSpec != spec
        tintSpec = spec
        tintLock.unlock()
        guard changed else { return }
        cache.removeAllObjects()
        tintedCache.removeAllObjects()
        FolderIconBitmapCache.shared.clear()
    }

    private func currentTint() -> IconTintSpec {
        tintLock.lock()
        defer { tintLock.unlock() }
        return tintSpec
    }

    /// 后台预热图标，避免首次翻页时在调用线程上同步取图。
    /// 只填充缓存，不改变 icon(forPath:) 的语义：命中就返回，未命中仍同步取。
    func prewarm(paths: [String]) {
        // full 模式下图标随 AppInfo 一起加载，这里没有可补的部分
        guard PerformanceMode.current != .full else { return }
        let spec = currentTint()
        // 倍率必须在调用线程（通常是主线程）取，预热队列里读 NSScreen 会碰到 UI API。
        let scale = currentBackingScale()
        let missing = paths.filter {
            if spec.enabled {
                return tintedCache.object(forKey: tintKey($0, source: "workspace", scale: scale)) == nil
            }
            return cache.object(forKey: $0 as NSString) == nil
        }
        guard !missing.isEmpty else { return }
        prewarmQueue.async { [weak self] in
            guard let self else { return }
            // 着色开启时单张图标解码 + 合成的瞬时占用更高，用更小的批次并在批次间留间隔，
            // 把内存峰值摊开，避免与启动阶段的其他解码叠加成尖峰。
            let batchSize = spec.enabled ? 2 : 8
            // 分批并逐批释放，避免一次性堆起大量解码后的位图
            for start in stride(from: 0, to: missing.count, by: batchSize) {
                autoreleasepool {
                    let end = min(start + batchSize, missing.count)
                    for path in missing[start..<end] {
                        if spec.enabled {
                            // 着色配置在预热过程中变化时立即停止，避免把旧颜色写进新缓存。
                            guard self.currentTint() == spec else { break }
                            let key = self.tintKey(path, source: "workspace", scale: scale)
                            if self.tintedCache.object(forKey: key) != nil { continue }
                            // 着色开启：把着色结果放进缓存，绘制时直接命中，
                            // 避免在 CA 主线程或 SwiftUI body 里同步解码 + 合成。
                            let base = NSWorkspace.shared.icon(forFile: path)
                            let icon = IconTintRenderer.tinted(base, color: spec.nsColor, backingScale: scale)
                            self.tintedCache.setObject(icon, forKey: key, cost: self.tintCost(icon))
                        } else {
                            // 只让图标服务预先解析 icns，不进应用缓存；
                            // 常驻应用以内存优先，首次绘制时仍按需从图标服务取图。
                            _ = NSWorkspace.shared.icon(forFile: path)
                        }
                    }
                }
                if spec.enabled {
                    Thread.sleep(forTimeInterval: 0.03)
                }
            }
        }
    }

    func clear() {
        cache.removeAllObjects()
        tintedCache.removeAllObjects()
        FolderIconBitmapCache.shared.clear()
    }
}

private enum IconTintRenderer {
    /// 目标位图上限：网格图标最大可显示到约 150pt，2x 屏需要 300px；留些余量避免放大发糊。
    private static let maxSide: CGFloat = 320
    /// 源表示的解码上限，避开 icns 里的 1024/2048 大图。
    private static let sourcePixelLimit: CGFloat = 512
    private static let blendStrength: CGFloat = 0.42

    static func tinted(_ icon: NSImage, color: NSColor, backingScale: CGFloat = 2) -> NSImage {
        // 只取尺寸合适的位图表示：直接绘制 NSImage 会解码 1024/2048 的大图，
        // 在整页图标一起着色时会造成明显的内存峰值。
        guard let sourceRep = preferredRepresentation(for: icon) else { return icon }
        let pixelWidth = max(1, sourceRep.pixelsWide)
        let pixelHeight = max(1, sourceRep.pixelsHigh)
        let longest = CGFloat(max(pixelWidth, pixelHeight))
        let scale = longest > maxSide ? maxSide / longest : 1
        let outputWidth = max(1, Int((CGFloat(pixelWidth) * scale).rounded(.up)))
        let outputHeight = max(1, Int((CGFloat(pixelHeight) * scale).rounded(.up)))
        let pixelSize = NSSize(width: CGFloat(outputWidth), height: CGFloat(outputHeight))
        let rep = makeBitmap(pixelWidth: outputWidth, pixelHeight: outputHeight)
        guard let rep, let canvas = makeCanvas(rep: rep, size: pixelSize) else { return icon }
        let rect = NSRect(origin: .zero, size: pixelSize)
        canvas.imageInterpolation = .high
        canvas.shouldAntialias = true
        sourceRep.draw(in: rect)
        // 一次性合成：省掉中间蒙版位图与第二次整图重绘，避免两次插值叠加导致发糊。
        // 必须用 sourceAtop：.color 会把整块矩形填色，图标圆角外的透明区会变成方形色块。
        color.withAlphaComponent(blendStrength).setFill()
        rect.fill(using: .sourceAtop)
        NSGraphicsContext.restoreGraphicsState()
        // 声明为 Retina 表示（像素 = point × backing），下游绘制时按 1:1 命中像素，
        // 不再被缩到 128pt 再放大，这是上次着色调优后仍然模糊的原因。
        let backing = max(1, backingScale)
        rep.size = NSSize(width: pixelSize.width / backing, height: pixelSize.height / backing)
        let output = NSImage(size: rep.size)
        output.addRepresentation(rep)
        return output
    }

    /// 优先取不小于目标尺寸的最小表示：避免挑到 128px 再放大发糊。
    private static func preferredRepresentation(for icon: NSImage) -> NSImageRep? {
        let candidates = icon.representations.filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
        guard !candidates.isEmpty else { return nil }
        let ordered = candidates.sorted {
            max($0.pixelsWide, $0.pixelsHigh) < max($1.pixelsWide, $1.pixelsHigh)
        }
        let allowed = ordered.filter { max($0.pixelsWide, $0.pixelsHigh) <= Int(sourcePixelLimit) }
        let pool = allowed.isEmpty ? ordered : allowed
        let target = Int(maxSide)
        return pool.first { max($0.pixelsWide, $0.pixelsHigh) >= target } ?? pool.last
    }

    private static func makeBitmap(pixelWidth: Int, pixelHeight: Int) -> NSBitmapImageRep? {
        NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelWidth,
            pixelsHigh: pixelHeight,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )
    }

    private static func makeCanvas(rep: NSBitmapImageRep, size: NSSize) -> NSGraphicsContext? {
        rep.size = size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        return context
    }
}

final class FolderPreviewCache {
    static let shared = FolderPreviewCache()

    private let cache = NSCache<NSString, NSImage>()

    private init() {
        cache.countLimit = 120
        // 文件夹九宫格预览按像素计算成本，避免大尺寸预览长期占满内存。
        cache.totalCostLimit = 12 * 1024 * 1024
    }

    func image(forKey key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    func store(_ image: NSImage, forKey key: String) {
        let rep = image.representations.max {
            max($0.pixelsWide, $0.pixelsHigh) < max($1.pixelsWide, $1.pixelsHigh)
        }
        let width = rep?.pixelsWide ?? Int(image.size.width)
        let height = rep?.pixelsHigh ?? Int(image.size.height)
        cache.setObject(image, forKey: key as NSString, cost: max(1, width * height * 4))
    }

    func clear() {
        cache.removeAllObjects()
    }
}
