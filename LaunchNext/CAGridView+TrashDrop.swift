import AppKit
import QuartzCore

extension CAGridView {
    /// 拖拽移除区（废纸篓）的几何位置：容器层坐标（原点左下），不随翻页偏移。
    /// 必须待在网格下方留白里（y 不超过 contentInsets.bottom），否则会压住最后一行图标，
    /// 拖动最后一行时指针始终落在热区，排序预览被吞掉，表现为「图标拖不动」。
    /// 底部留白是否够放下热区。窗口化模式下留白为 0，热区会压在最后一行图标上，
    /// 拖动最后一行时指针始终在热区内，松手就变成误删，所以这种情况直接不提供。
    var isTrashDropEnabled: Bool {
        if contentInsets.bottom >= 48 { return true }
        // 全屏时网格视图下方还有分页指示器 + bottomPadding 的 SwiftUI 留白，
        // 指针拖到屏幕底部会落到视图之外（y < 0）；只要窗口贴着屏幕底就仍要提供热区。
        return isDockEdgeReachable
    }

    /// 窗口（或 app 全屏）是否贴着屏幕底部：只有这时屏幕底才是 Dock 废纸篓所在，
    /// 网格视图之外的那段底部留白也才算「移除区」。窗口化时窗口离屏幕底很远，保持不启用。
    var isDockEdgeReachable: Bool {
        guard let window else { return false }
        if window.styleMask.contains(.fullScreen) { return true }
        guard let screen = window.screen ?? NSScreen.main else { return false }
        let contentInScreen = window.convertToScreen(window.contentLayoutRect)
        return contentInScreen.minY <= screen.frame.minY + 2
    }

    var trashDropZoneFrame: CGRect {
        guard isTrashDropEnabled, bounds.width > 0, bounds.height > 0 else { return .zero }
        let bottomSpace = max(0, contentInsets.bottom)
        let height = min(52, max(26, bottomSpace - 8))
        let width = min(180, max(132, bounds.width * 0.18))
        let x = (bounds.width - width) / 2
        // 贴在网格下沿的底部留白（contentInsets.bottom）里，不与任何图标重叠；
        // 全屏时视图下方还有 SwiftUI 的指示器/留白，命中的延伸由 isPointInTrashDropZone 负责。
        let y = max(2, (bottomSpace - height) / 2)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// 命中判定用小宽容边，避免把最后一行的拖拽误吞成删除。
    func isPointInTrashDropZone(_ point: CGPoint) -> Bool {
        guard isTrashDropEnabled else { return false }
        let zone = trashDropZoneFrame
        guard zone.width > 0 else { return false }
        if zone.insetBy(dx: -6, dy: -6).contains(point) { return true }
        guard isDockEdgeReachable else { return false }
        // 指针可以继续往屏幕底拉（热区下方、视图之外），这一段同样属于移除区。
        return point.y <= zone.maxY && abs(point.x - zone.midX) <= zone.width / 2 + 6
    }

    func showTrashDropZone() {
        guard isTrashDropEnabled, trashDropZoneLayer == nil, bounds.width > 0 else { return }
        let zone = makeTrashDropZoneLayer()
        zone.frame = trashDropZoneFrame
        // 子层必须按最终尺寸排布：make 阶段 bounds 还是 .zero，不重排会导致文字宽度为 0
        layoutTrashDropZoneContents(zone)
        zone.zPosition = 900  // 高于图标层，低于拖拽层（1000）
        containerLayer.addSublayer(zone)
        trashDropZoneLayer = zone
        isTrashDropActive = false

        guard animationsEnabled else {
            zone.opacity = 1
            zone.transform = CATransform3DIdentity
            return
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zone.opacity = 1
        zone.transform = CATransform3DIdentity
        CATransaction.commit()

        let easeOut = CAMediaTimingFunction(name: .easeOut)
        let fadeIn = CABasicAnimation(keyPath: "opacity")
        fadeIn.fromValue = 0
        fadeIn.toValue = 1
        fadeIn.duration = 0.16
        fadeIn.timingFunction = easeOut
        zone.add(fadeIn, forKey: "trashZoneFadeIn")

        let scaleIn = CABasicAnimation(keyPath: "transform")
        scaleIn.fromValue = NSValue(caTransform3D: CATransform3DMakeScale(0.94, 0.94, 1))
        scaleIn.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        scaleIn.duration = 0.16
        scaleIn.timingFunction = easeOut
        zone.add(scaleIn, forKey: "trashZoneScaleIn")
    }

    func hideTrashDropZone() {
        isTrashDropActive = false
        guard let zone = trashDropZoneLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zone.removeFromSuperlayer()
        CATransaction.commit()
        trashDropZoneLayer = nil
    }

    func updateTrashDropZoneHighlight(_ active: Bool) {
        guard let zone = trashDropZoneLayer else { return }
        zone.removeAnimation(forKey: "trashZoneFadeIn")
        zone.removeAnimation(forKey: "trashZoneScaleIn")

        CATransaction.begin()
        if animationsEnabled {
            CATransaction.setAnimationDuration(0.14)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        zone.backgroundColor = active
            ? NSColor.systemRed.withAlphaComponent(0.45).cgColor
            : NSColor.black.withAlphaComponent(0.38).cgColor
        zone.borderColor = active
            ? NSColor.systemRed.withAlphaComponent(0.95).cgColor
            : NSColor.white.withAlphaComponent(0.3).cgColor
        zone.shadowOpacity = active ? 0.4 : 0.25
        zone.transform = active ? CATransform3DMakeScale(1.04, 1.04, 1) : CATransform3DIdentity
        CATransaction.commit()

        if let text = zone.sublayers?.first(where: { $0.name == "trashDropZoneTitle" }) as? CATextLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            text.foregroundColor = active
                ? NSColor.white.cgColor
                : NSColor.white.withAlphaComponent(0.9).cgColor
            CATransaction.commit()
        }
    }

    /// 窗口尺寸变化时重新定位（拖拽期间窗口一般不变，但布局变更也要跟住）。
    func refreshTrashDropZoneFrame() {
        guard let zone = trashDropZoneLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        zone.frame = trashDropZoneFrame
        layoutTrashDropZoneContents(zone)
        CATransaction.commit()
    }

    private func makeTrashDropZoneLayer() -> CALayer {
        // 跟随窗口所在屏幕的倍率，副屏/3x 屏上才不会按主屏倍率渲染发虚。
        let scale = window?.backingScaleFactor ?? layer?.contentsScale ?? 2
        let zone = CALayer()
        zone.name = "trashDropZone"
        zone.cornerRadius = 16
        zone.backgroundColor = NSColor.black.withAlphaComponent(0.38).cgColor
        zone.borderWidth = 1
        zone.borderColor = NSColor.white.withAlphaComponent(0.3).cgColor
        zone.shadowColor = NSColor.black.cgColor
        zone.shadowOpacity = 0.25
        zone.shadowRadius = 12
        zone.shadowOffset = CGSize(width: 0, height: -2)
        zone.masksToBounds = false

        let iconLayer = CALayer()
        iconLayer.name = "trashDropZoneIcon"
        iconLayer.contentsScale = scale
        iconLayer.contentsGravity = .resizeAspect
        iconLayer.contents = trashDropZoneSymbolImage()
        zone.addSublayer(iconLayer)

        let textLayer = CATextLayer()
        textLayer.name = "trashDropZoneTitle"
        textLayer.string = trashDropTitle
        textLayer.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        textLayer.fontSize = 12
        textLayer.foregroundColor = NSColor.white.withAlphaComponent(0.9).cgColor
        textLayer.alignmentMode = .left
        textLayer.truncationMode = .end
        textLayer.isWrapped = false
        textLayer.contentsScale = scale
        zone.addSublayer(textLayer)

        return zone
    }

    private func layoutTrashDropZoneContents(_ zone: CALayer) {
        let bounds = zone.bounds
        // 热区高度会随底部留白伸缩，图标与文字按可用高度自适应，避免贴边。
        let iconSide = min(26, max(14, bounds.height - 10))
        let iconX: CGFloat = 16
        let iconY = (bounds.height - iconSide) / 2

        if let iconLayer = zone.sublayers?.first(where: { $0.name == "trashDropZoneIcon" }) {
            iconLayer.frame = CGRect(x: iconX, y: iconY, width: iconSide, height: iconSide)
        }
        if let textLayer = zone.sublayers?.first(where: { $0.name == "trashDropZoneTitle" }) as? CATextLayer {
            let textX = iconX + iconSide + 10
            let textWidth = max(0, bounds.width - textX - 14)
            textLayer.frame = CGRect(x: textX, y: (bounds.height - 17) / 2, width: textWidth, height: 17)
        }
    }

    /// SF Symbol 渲染为白色位图（渲染失败时返回 nil，热区仍可用，只是没有图标）。
    private func trashDropZoneSymbolImage() -> CGImage? {
        guard let symbol = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 22, weight: .semibold)) else {
            return nil
        }
        let size = NSSize(width: 26, height: 26)
        let rendered = NSImage(size: size)
        rendered.lockFocus()
        NSColor.white.setFill()
        NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
        symbol.draw(in: NSRect(origin: .zero, size: size),
                    from: .zero,
                    operation: .destinationIn,
                    fraction: 1)
        rendered.unlockFocus()
        return rendered.cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
}
