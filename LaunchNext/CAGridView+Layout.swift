import AppKit
import QuartzCore

extension LaunchpadItem {
    // Equatable compares IDs only; reuse must also preserve rendered content.
    func hasSameGridContent(as other: LaunchpadItem) -> Bool {
        func sameApp(_ lhs: AppInfo, _ rhs: AppInfo) -> Bool {
            lhs.url == rhs.url && lhs.name == rhs.name && lhs.icon === rhs.icon
        }
        switch (self, other) {
        case (.app(let lhs), .app(let rhs)):
            return sameApp(lhs, rhs)
        case (.folder(let lhs), .folder(let rhs)):
            return lhs.id == rhs.id && lhs.name == rhs.name
                && lhs.pinnedAppPaths == rhs.pinnedAppPaths
                && lhs.apps.count == rhs.apps.count
                && zip(lhs.apps, rhs.apps).allSatisfy { sameApp($0.0, $0.1) }
        case (.empty(let lhs), .empty(let rhs)):
            return lhs == rhs
        case (.missingApp(let lhs), .missingApp(let rhs)):
            // The placeholder's icon is shared; its value also covers the
            // displayed name, path and removable-source metadata.
            return lhs == rhs
        default:
            return false
        }
    }
}

extension CAGridView {
    // MARK: - Layer Management

    func rebuildLayers(reusing previousItems: [LaunchpadItem]? = nil) {
        if preserveFolderDissolveLayers(previousItems: previousItems) { return }
        if let previousItems, reuseLayersDuringLanding(previousItems: previousItems) { return }
        let previousCreationHighlight = folderCreationHighlight
        removeFolderCreationHighlight(sync: false)
        captureFolderMergeNeighbors(previousItems: previousItems)
        // Keep the last rendered folder bitmap until its updated contents are
        // ready. This temporary handoff adds no persistent image cache.
        var previousFolderImages: [String: Any] = [:]
        for (item, container) in zip(previousItems ?? items, iconLayers.flatMap({ $0 })) {
            if case .folder = item,
               let image = container.sublayers?.first(where: { $0.name == "icon" })?.contents {
                previousFolderImages[item.id] = image
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if dragLanding != nil, let draggingLayer {
            folderGlassOverlay?.resetPageGlass(keeping: draggingLayer, alsoKeeping: folderMergeLanding?.container)
        } else {
            resetFolderGlass()
        }

        // 清除旧层
        for pageLayers in iconLayers {
            for layer in pageLayers {
                layer.removeFromSuperlayer()
            }
        }
        iconLayers.removeAll()
        // 新建的图层会重新取图标位图，空闲回收标记随之失效。
        hasReleasedIconBitmaps = false

        guard !items.isEmpty else {
            restoreMergePreviewAfterRebuild(previousCreationHighlight: nil)
            CATransaction.commit()
            // print("⚠️ [CAGrid] rebuildLayers: no items")
            return
        }

        // 为每页创建图层
        let totalPages = pageCount
        // print("🔧 [CAGrid] rebuildLayers: \(items.count) items, \(totalPages) pages, \(itemsPerPage) per page")

        for pageIndex in 0..<totalPages {
            var pageLayers: [CALayer] = []
            let startIndex = pageIndex * itemsPerPage
            let endIndex = min(startIndex + itemsPerPage, items.count)

            for i in startIndex..<endIndex {
                let localIndex = i - startIndex
                let layer = createIconLayer(for: items[i], localIndex: localIndex, pageIndex: pageIndex)
                if let icon = layer.sublayers?.first(where: { $0.name == "icon" }), icon.contents == nil,
                   let previousImage = previousFolderImages[items[i].id] {
                    icon.contents = previousImage
                }
                if items[i].id == dragLanding?.itemID || isFolderMergeDestination(items[i]) { layer.opacity = 0 }
                if case let .folder(folder) = items[i], folder.id == presentedFolderID { layer.opacity = 0 }
                pageContainerLayer.addSublayer(layer)
                pageLayers.append(layer)
            }

            iconLayers.append(pageLayers)
        }

        CATransaction.commit()

        // Update layout if bounds are ready, otherwise layout() will handle it later
        if bounds.width > 0 && bounds.height > 0 {
            updateLayout()
        }

        // Navigate to current page (will be handled by layout() if bounds not ready)
        navigateToPage(currentPage, animated: false)
        restoreMergePreviewAfterRebuild(previousCreationHighlight: previousCreationHighlight)
        animateFolderMergeNeighbors()
        startFolderDissolveIfReady()
    }

    // Track if layout needs refresh after bounds become valid

    func createIconLayer(for item: LaunchpadItem, localIndex: Int, pageIndex: Int) -> CALayer {
        _ = localIndex
        _ = pageIndex
        let containerLayer = CALayer()
        containerLayer.masksToBounds = false
        containerLayer.drawsAsynchronously = true

        // For folders, add a glass background layer
        if case .folder = item {
            let glassLayer = CALayer()
            glassLayer.name = "glass"
            let glassStyle = currentFolderGlassStyle()
            glassLayer.backgroundColor = glassStyle.background.cgColor
            glassLayer.borderColor = glassStyle.border.cgColor
            glassLayer.borderWidth = 0.5
            glassLayer.masksToBounds = false
            // Subtle shadow
            glassLayer.shadowColor = NSColor.black.cgColor
            glassLayer.shadowOffset = glassStyle.shadowOffset
            glassLayer.shadowRadius = glassStyle.shadowRadius
            glassLayer.shadowOpacity = glassStyle.shadowOpacity
            containerLayer.addSublayer(glassLayer)
        }

        // Icon layer
        let iconLayer = CALayer()
        iconLayer.name = "icon"
        // .resize 让位图精确铺满 bounds：.resizeAspect 会按比例居中，位图尺寸与
        // bounds 差一点点就会二次插值，图标边缘发虚。
        iconLayer.contentsGravity = .resize
        iconLayer.contentsScale = iconRenderScale
        iconLayer.masksToBounds = false
        // 内容本身就是静态 CGImage，栅格化只会多一次重采样并额外占内存。
        iconLayer.shouldRasterize = false
        iconLayer.rasterizationScale = iconRenderScale
        iconLayer.drawsAsynchronously = true
        iconLayer.shadowOpacity = 0

        containerLayer.addSublayer(iconLayer)

        // 文字标签层 - 匹配原 SwiftUI 样式
        let textLayer = CATextLayer()
        textLayer.name = "label"
        textLayer.contentsScale = iconRenderScale
        textLayer.fontSize = labelFontSize
        textLayer.font = NSFont.systemFont(ofSize: labelFontSize, weight: labelFontWeight)
        textLayer.isHidden = !showLabels
        textLayer.alignmentMode = .center
        textLayer.truncationMode = .end
        textLayer.isWrapped = false

        // 性能优化：栅格化文字层
        textLayer.shouldRasterize = true
        textLayer.rasterizationScale = iconRenderScale

        // Match system label color for light/dark
        textLayer.foregroundColor = currentLabelColor().cgColor
        BackgroundLabelContrast.applyLabelShadow(to: textLayer, style: backgroundLabelShadow)

        // 设置文字内容
        switch item {
        case .app(let app):
            textLayer.string = app.name
        case .folder(let folder):
            textLayer.string = folder.name
        case .missingApp(let placeholder):
            textLayer.string = placeholder.displayName
        case .empty:
            textLayer.string = ""
        }

        containerLayer.addSublayer(textLayer)

        // 设置图标
        setIcon(for: iconLayer, item: item)

        if case .app = item {
            let checkboxLayer = CALayer()
            checkboxLayer.name = "batchSelectionCheckbox"
            checkboxLayer.isHidden = true
            checkboxLayer.cornerRadius = 8
            checkboxLayer.borderWidth = 1.25
            checkboxLayer.zPosition = 20
            checkboxLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0

            let markLayer = CAShapeLayer()
            markLayer.name = "batchSelectionCheckboxMark"
            markLayer.fillColor = NSColor.clear.cgColor
            markLayer.strokeColor = NSColor.white.cgColor
            markLayer.lineCap = .round
            markLayer.lineJoin = .round
            markLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
            checkboxLayer.addSublayer(markLayer)
            containerLayer.addSublayer(checkboxLayer)
        }

        return containerLayer
    }

    func setIcon(for layer: CALayer, item: LaunchpadItem) {
        switch item {
        case .app(let app):
            let path = app.url.path
            layer.setValue(path, forKey: "iconPath")
            if let cgImage = getCachedIcon(for: app.url.path) {
                layer.contents = cgImage
            } else {
                // 异步加载 - 直接从系统获取图标
                DispatchQueue.global(qos: .userInitiated).async { [weak self, weak layer] in
                    guard let self = self, let layer = layer else { return }
                    guard layer.value(forKey: "iconPath") as? String == path else { return }
                    // 使用 IconStore 获取图标（CA 模式走 Next Engine 逻辑）
                    let icon = IconStore.shared.icon(forPath: path)
                    if let cgImage = self.loadIcon(for: path, icon: icon) {
                        DispatchQueue.main.async {
                            guard layer.value(forKey: "iconPath") as? String == path else { return }
                            CATransaction.begin()
                            CATransaction.setDisableActions(true)
                            layer.contents = cgImage
                            CATransaction.commit()
                        }
                    }
                }
            }
        case .folder(let folder):
            let folderIconSize = iconSize
            let previewScale = folderPreviewScale
            // Reordering usually changes only position. Reuse the existing
            // preview synchronously so rebuilt layers never start blank.
            if let cached = folder.cachedIcon(of: folderIconSize, scale: previewScale),
               let cgImage = cached.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                layer.contents = cgImage
                layer.setValue(true, forKey: "folderPreviewReady")
                folderGlassOverlay?.updatePreviewContents(for: layer)
                return
            }
            DispatchQueue.global(qos: .userInitiated).async { [weak self, weak layer] in
                let icon = folder.icon(of: folderIconSize, scale: previewScale)
                if let cgImage = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                    DispatchQueue.main.async {
                        guard let self, let layer,
                              layer.superlayer?.superlayer === self.pageContainerLayer else { return }
                        CATransaction.begin()
                        CATransaction.setDisableActions(true)
                        layer.contents = cgImage
                        layer.setValue(true, forKey: "folderPreviewReady")
                        self.folderGlassOverlay?.updatePreviewContents(for: layer)
                        CATransaction.commit()
                    }
                }
            }
        case .missingApp(let placeholder):
            if let cgImage = placeholder.icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                layer.contents = cgImage
            }
        case .empty:
            layer.contents = nil
        }
    }

    /// 图标位图的像素边长（整数），图层与位图都必须按它对齐。
    var iconPixelSide: Int {
        max(1, Int((iconSize * iconRenderScale).rounded(.up)))
    }

    /// 图层的点边长：像素数正好是 iconPixelSide，避免非整数缩放。
    var effectiveIconSize: CGFloat {
        CGFloat(iconPixelSide) / iconRenderScale
    }

    /// 渲染倍率必须跟随窗口所在屏幕：用 NSScreen.main 在副屏时会拿到另一块屏的倍率，
    /// 图层与位图倍率不匹配，图标就会被缩放采样发糊。
    func syncIconRenderScale() {
        let backing = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        guard abs(backing - iconRenderScale) > 0.01 else { return }
        iconRenderScale = backing
        iconCacheLock.lock()
        iconCache.removeAll()
        iconCacheCost = 0
        iconCacheLock.unlock()
        for pageLayers in iconLayers {
            for container in pageLayers {
                for sub in container.sublayers ?? [] where sub.name == "icon" || sub.name == "label" {
                    sub.contentsScale = backing
                    sub.rasterizationScale = backing
                }
                // 位图本身是按旧倍率生成的，只改 contentsScale 会让它被拉伸采样、持续发糊。
                // 缓存已经清空，这里按新倍率重新取一次图。
                guard let iconLayer = container.sublayers?.first(where: { $0.name == "icon" }),
                      let path = iconLayer.value(forKey: "iconPath") as? String else { continue }
                reloadIconLayer(iconLayer, path: path)
            }
        }
    }

    private func reloadIconLayer(_ layer: CALayer, path: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self, weak layer] in
            guard let self, let layer else { return }
            guard layer.value(forKey: "iconPath") as? String == path else { return }
            let icon = IconStore.shared.icon(forPath: path)
            guard let cgImage = self.loadIcon(for: path, icon: icon) else { return }
            DispatchQueue.main.async {
                guard layer.value(forKey: "iconPath") as? String == path else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                layer.contents = cgImage
                CATransaction.commit()
            }
        }
    }

    func getCachedIcon(for path: String) -> CGImage? {
        let key = iconCacheKey(for: path, pixelSide: currentRenderMetrics().pixelSide)
        iconCacheLock.lock()
        defer { iconCacheLock.unlock() }
        return iconCache[key]
    }

    /// 位图内容与「路径 + 渲染像素尺寸」强绑定：窗口换到不同倍率的屏幕后，
    /// 旧位图被拉伸就会明显发糊，必须按像素尺寸重新生成。
    /// 像素尺寸由调用方传入，避免后台线程回头去读主线程的布局属性。
    private func iconCacheKey(for path: String, pixelSide: Int) -> String {
        "\(path)|\(pixelSide)"
    }

    func loadIcon(for path: String, icon: NSImage) -> CGImage? {
        // 显式按「显示像素」建立位图，避免之后再被任何一层缩放：
        // 位图尺寸 = iconSize × 屏幕倍率，图层按 1:1 铺满。
        let metrics = currentRenderMetrics()
        let scale = metrics.scale
        let pixelSide = metrics.pixelSide
        let key = iconCacheKey(for: path, pixelSide: pixelSide)
        iconCacheLock.lock()
        if let cached = iconCache[key] {
            iconCacheLock.unlock()
            return cached
        }
        iconCacheLock.unlock()

        // 关键：源图必须超采样。
        // icns 里通常有 128/256/512/1024 多档表示。若直接取「刚好够用」的 256px
        // 缩到 170px，边缘过渡带会从 2px 变成 3px、梯度峰值掉约 30%，肉眼就是「糊」。
        // 这里强制取「像素数 ≥ 目标 × 2」的最小表示，做一次高质量下采样。
        let desiredSourcePixels = pixelSide * 2
        let reps = icon.representations.filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
        let sortedReps = reps.sorted {
            max($0.pixelsWide, $0.pixelsHigh) < max($1.pixelsWide, $1.pixelsHigh)
        }
        let sourceRep = sortedReps.first {
            max($0.pixelsWide, $0.pixelsHigh) >= desiredSourcePixels
        } ?? sortedReps.last

        guard let source = sourceRep?.cgImage(forProposedRect: nil, context: nil, hints: nil)
                ?? icon.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: pixelSide, height: pixelSide,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: pixelSide, height: pixelSide))

        guard let cgImage = ctx.makeImage() else { return nil }

        iconCacheLock.lock()
        // 位图缓存必须有上限：图层已持有 contents，清空不会闪屏，下次刷新重新生成。
        // 同时按字节数封顶，图标放大后单张接近 1MB，只按条数限制会堆到几百 MB。
        let cost = pixelSide * pixelSide * 4
        if iconCache.count >= 400 || iconCacheCost + cost > Self.iconCacheByteLimit {
            iconCache.removeAll()
            iconCacheCost = 0
        }
        iconCache[key] = cgImage
        iconCacheCost += cost
        iconCacheLock.unlock()

        return cgImage
    }

    func preloadIcons() {
        guard enableIconPreload else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            for item in self.items {
                if case .app(let app) = item {
                    let icon = IconStore.shared.icon(forPath: app.url.path)
                    _ = self.loadIcon(for: app.url.path, icon: icon)
                }
            }
            // print("✅ [CAGrid] Icons preloaded")
        }
    }

    // MARK: - Idle Memory Reclaim

    /// 面板隐藏后延迟回收图标位图。启动台绝大多数时间是不可见的，
    /// 一份全分辨率的图标位图常驻没有意义；快速开关面板不会触发回收，
    /// 只有长时间不用才需要付这两份内存。
    func scheduleIdleIconRelease() {
        idleIconReleaseWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.performIdleIconRelease()
        }
        idleIconReleaseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    func cancelIdleIconRelease() {
        idleIconReleaseWorkItem?.cancel()
        idleIconReleaseWorkItem = nil
    }

    private func performIdleIconRelease() {
        idleIconReleaseWorkItem = nil
        // 拖拽或翻页动画进行中不要抽走位图，等这轮结束再试。
        guard !isDragging, !isScrollAnimating, !isPageDragging, !isBatchDragging,
              dragLanding == nil, folderDissolveTransition == nil else {
            scheduleIdleIconRelease()
            return
        }

        iconCacheLock.lock()
        iconCache.removeAll()
        iconCacheCost = 0
        iconCacheLock.unlock()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for pageLayers in iconLayers {
            for container in pageLayers {
                guard let iconLayer = container.sublayers?.first(where: { $0.name == "icon" }),
                      iconLayer.contents != nil,
                      iconLayer.value(forKey: "iconPath") is String else { continue }
                iconLayer.contents = nil
                iconLayer.setValue(true, forKey: "iconContentsReleased")
            }
        }
        CATransaction.commit()

        hasReleasedIconBitmaps = true
        IconStore.shared.clear()
        FolderPreviewCache.shared.clear()
        // 位图刚被整批释放，顺手把 malloc zone 里的空闲页也交还系统。
        malloc_zone_pressure_relief(nil, 0)
    }

    /// 补回指定页及相邻页的图标位图；更远的页等翻到附近时再补。
    /// 回收时已经清空了位图缓存，这里会按原路径重新生成。
    func restoreIconBitmaps(around page: Int) {
        guard hasReleasedIconBitmaps, !iconLayers.isEmpty else { return }
        var stillReleased = false
        for (index, pageLayers) in iconLayers.enumerated() {
            let isNear = abs(index - page) <= 1
            for container in pageLayers {
                guard let iconLayer = container.sublayers?.first(where: { $0.name == "icon" }),
                      iconLayer.contents == nil,
                      iconLayer.value(forKey: "iconContentsReleased") as? Bool == true,
                      let path = iconLayer.value(forKey: "iconPath") as? String else { continue }
                guard isNear else {
                    stillReleased = true
                    continue
                }
                iconLayer.setValue(false, forKey: "iconContentsReleased")
                reloadIconLayer(iconLayer, path: path)
            }
        }
        hasReleasedIconBitmaps = stillReleased
    }

    // MARK: - Layout

    func updateLayout() {
        guard bounds.width > 0, bounds.height > 0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)

        let pageWidth = bounds.width
        let pageHeight = bounds.height
        let pageStride = pageWidth + pageSpacing

        let availableWidth = max(0, pageWidth - contentInsets.left - contentInsets.right)
        let availableHeight = max(0, pageHeight - contentInsets.top - contentInsets.bottom)

        let totalColumnSpacing = columnSpacing * CGFloat(max(columns - 1, 0))
        let totalRowSpacing = rowSpacing * CGFloat(max(rows - 1, 0))
        let usableWidth = max(0, availableWidth - totalColumnSpacing)
        let usableHeight = max(0, availableHeight - totalRowSpacing)
        let cellWidth = usableWidth / CGFloat(max(columns, 1))
        let cellHeight = usableHeight / CGFloat(max(rows, 1))
        let strideX = cellWidth + columnSpacing

        // iconSize 通常是小数（columnWidth 除不尽），而位图必须是整数像素；
        // 若直接用 iconSize 当图层边长，182.4px 的图层配 183px 的位图，
        // Core Animation 会做一次非整数重采样，图标就"软"了。
        // 这里把边长取整到设备像素，保证图层像素数与位图像素数完全相等。
        let actualIconSize = effectiveIconSize
        let labelHeight: CGFloat = showLabels ? (labelFontSize + 8) : 0
        let labelTopSpacing: CGFloat = showLabels ? 6 : 0
        // 图标位置必须落在设备像素上：cellHeight 常是小数（如 100.33），
        // 图层落在半像素上会被插值采样，视觉上就是「图标模糊」。
        let backing = max(1, window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        func alignToPixel(_ value: CGFloat) -> CGFloat {
            (value * backing).rounded() / backing
        }

        for (pageIndex, pageLayers) in iconLayers.enumerated() {
            for (localIndex, containerLayer) in pageLayers.enumerated() {
                let col = localIndex % columns
                let row = localIndex / columns

                let cellOriginX = contentInsets.left + CGFloat(col) * strideX
                let cellOriginY = pageHeight - contentInsets.top - CGFloat(row + 1) * cellHeight - CGFloat(row) * rowSpacing

                let totalHeight = actualIconSize + labelTopSpacing + labelHeight
                let containerX = CGFloat(pageIndex) * pageStride + cellOriginX
                let containerY = cellOriginY + (cellHeight - totalHeight) / 2

                containerLayer.frame = CGRect(x: alignToPixel(containerX), y: alignToPixel(containerY),
                                              width: cellWidth, height: totalHeight)

                if let iconLayer = containerLayer.sublayers?.first(where: { $0.name == "icon" }) {
                    let iconX = (cellWidth - actualIconSize) / 2
                    let iconY = labelHeight + labelTopSpacing
                    let iconFrame = CGRect(x: alignToPixel(iconX), y: alignToPixel(iconY),
                                           width: actualIconSize, height: actualIconSize)
                    iconLayer.frame = iconFrame

                    if let checkboxLayer = containerLayer.sublayers?.first(where: { $0.name == "batchSelectionCheckbox" }) {
                        let checkboxSize = max(16, min(22, actualIconSize * 0.28))
                        let edgeInset = max(2.5, min(5.0, actualIconSize * 0.055))
                        let checkboxX = iconFrame.maxX - checkboxSize - edgeInset
                        let checkboxY = iconFrame.maxY - checkboxSize - edgeInset
                        checkboxLayer.frame = CGRect(x: checkboxX, y: checkboxY, width: checkboxSize, height: checkboxSize)
                        checkboxLayer.cornerRadius = checkboxSize * 0.5
                        if let markLayer = checkboxLayer.sublayers?.first(where: { $0.name == "batchSelectionCheckboxMark" }) as? CAShapeLayer {
                            markLayer.frame = checkboxLayer.bounds
                            markLayer.lineWidth = max(1.7, checkboxSize * 0.14)
                            markLayer.path = checkboxMarkPath(in: checkboxLayer.bounds)
                        }
                    }
                }
                
                // Update glass background for folders
                if let glassLayer = containerLayer.sublayers?.first(where: { $0.name == "glass" }) {
                    let glassSize = actualIconSize * 0.8
                    let glassX = (cellWidth - glassSize) / 2
                    let glassY = labelHeight + labelTopSpacing + (actualIconSize - glassSize) / 2
                    glassLayer.frame = CGRect(x: glassX, y: glassY, width: glassSize, height: glassSize)
                    glassLayer.cornerRadius = glassSize * 0.25  // Larger corner radius
                }

                if let textLayer = containerLayer.sublayers?.first(where: { $0.name == "label" }) as? CATextLayer {
                    let labelWidth = cellWidth - 8
                    textLayer.isHidden = !showLabels
                    textLayer.frame = CGRect(x: 4, y: 0, width: labelWidth, height: labelHeight)
                }
            }
        }

        let totalWidth = pageWidth * CGFloat(max(1, pageCount)) + pageSpacing * CGFloat(max(pageCount - 1, 0))
        // Avoid setting frame on a transformed layer; reset to identity, update frame, then re-apply translation.
        // This prevents visual/data misalignment caused by frame updates under non-identity transforms.
        pageContainerLayer.transform = CATransform3DIdentity
        pageContainerLayer.frame = CGRect(x: 0, y: 0, width: totalWidth, height: bounds.height)
        pageContainerLayer.transform = CATransform3DMakeTranslation(scrollOffset, 0, 0)
        refreshBatchSelectionUI()
        refreshHiddenResultBadges()

        syncFolderGlass()
        CATransaction.commit()

        // print("📐 [CAGrid] Layout: \(columns)x\(rows), iconSize=\(actualIconSize), cell=\(cellWidth)x\(cellHeight)")
    }

    func refreshBatchSelectionUI() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        for (pageIndex, pageLayers) in iconLayers.enumerated() {
            let pageStart = pageIndex * itemsPerPage
            for (localIndex, containerLayer) in pageLayers.enumerated() {
                let globalIndex = pageStart + localIndex
                guard items.indices.contains(globalIndex),
                      case .app(let app) = items[globalIndex],
                      let checkboxLayer = containerLayer.sublayers?.first(where: { $0.name == "batchSelectionCheckbox" }) else {
                    continue
                }
                let isSelected = batchSelectedAppPathSet.contains(app.url.path)
                checkboxLayer.isHidden = !isBatchSelectionMode
                if isSelected {
                    checkboxLayer.backgroundColor = NSColor.systemBlue.cgColor
                    checkboxLayer.borderColor = NSColor.systemBlue.withAlphaComponent(0.95).cgColor
                } else {
                    checkboxLayer.backgroundColor = NSColor.white.withAlphaComponent(0.88).cgColor
                    checkboxLayer.borderColor = NSColor.black.withAlphaComponent(0.35).cgColor
                }
                if let markLayer = checkboxLayer.sublayers?.first(where: { $0.name == "batchSelectionCheckboxMark" }) as? CAShapeLayer {
                    markLayer.isHidden = !isSelected
                    markLayer.strokeColor = NSColor.white.cgColor
                }
            }
        }

        CATransaction.commit()
    }

    static let hiddenResultBadgeName = "hiddenResultBadge"

    /// Marks hidden apps among search results with a corner badge. Badges are
    /// created on demand, so the ordinary grid draws no extra layers. Each one
    /// lives in its icon layer, so hover and selection scaling move it too.
    func refreshHiddenResultBadges() {
        guard !hiddenResultAppPaths.isEmpty || showsHiddenResultBadges else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var showsBadge = false
        for (pageIndex, pageLayers) in iconLayers.enumerated() {
            let pageStart = pageIndex * itemsPerPage
            for (localIndex, containerLayer) in pageLayers.enumerated() {
                let globalIndex = pageStart + localIndex
                guard let iconLayer = containerLayer.sublayers?.first(where: { $0.name == "icon" }) else { continue }
                let existing = iconLayer.sublayers?.first { $0.name == Self.hiddenResultBadgeName }
                guard items.indices.contains(globalIndex),
                      case .app(let app) = items[globalIndex],
                      hiddenResultAppPaths.contains(app.url.path) else {
                    existing?.removeFromSuperlayer()
                    continue
                }
                let badge = existing ?? makeHiddenResultBadge()
                if existing == nil { iconLayer.addSublayer(badge) }
                // Bottom-right, clear of the batch-selection checkbox at the top.
                let iconBounds = iconLayer.bounds
                let size = max(16, min(22, iconBounds.width * 0.28))
                let inset = max(2.5, min(5.0, iconBounds.width * 0.055))
                badge.frame = CGRect(x: iconBounds.maxX - size - inset,
                                     y: iconBounds.minY + inset,
                                     width: size, height: size)
                badge.cornerRadius = size / 2
                badge.sublayers?.first?.frame = badge.bounds.insetBy(dx: size * 0.2, dy: size * 0.2)
                showsBadge = true
            }
        }
        showsHiddenResultBadges = showsBadge
        CATransaction.commit()
    }

    private func makeHiddenResultBadge() -> CALayer {
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0
        let badge = CALayer()
        badge.name = Self.hiddenResultBadgeName
        badge.zPosition = 20
        badge.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        badge.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
        badge.borderWidth = 0.5
        badge.contentsScale = scale

        let glyph = CALayer()
        glyph.contentsGravity = .resizeAspect
        glyph.contentsScale = scale
        let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
        glyph.contents = NSImage(systemSymbolName: "eye.slash.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        badge.addSublayer(glyph)
        return badge
    }

    func checkboxMarkPath(in bounds: CGRect) -> CGPath {
        let path = CGMutablePath()
        let start = CGPoint(x: bounds.minX + bounds.width * 0.24, y: bounds.minY + bounds.height * 0.50)
        let mid = CGPoint(x: bounds.minX + bounds.width * 0.44, y: bounds.minY + bounds.height * 0.30)
        let end = CGPoint(x: bounds.minX + bounds.width * 0.76, y: bounds.minY + bounds.height * 0.66)
        path.move(to: start)
        path.addLine(to: mid)
        path.addLine(to: end)
        return path
    }

    override func viewWillDraw() {
        super.viewWillDraw()
        // 确保视图是第一响应者和滚轮监听器已安装
        if window != nil {
            makeFirstResponderIfAvailable()
            // 确保滚轮监听器存在
            if scrollEventMonitor == nil {
                setupScrollEventMonitor()
            }
        }
    }

    override func layout() {
        super.layout()

        guard bounds.width > 0, bounds.height > 0 else { return }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        containerLayer.frame = bounds
        CATransaction.commit()

        // Force layout update, especially important when bounds become valid after items were set
        syncIconRenderScale()
        updateLayout()
        refreshTrashDropZoneFrame()
        needsLayoutRefresh = false

        // Clamp currentPage to valid range after items/pageCount might have changed
        let validPage = max(0, min(pageCount - 1, currentPage))
        if validPage != currentPage {
            currentPage = validPage
        }

        // Reposition to current page without animation
        let pageStride = bounds.width + pageSpacing
        let expectedOffset = -CGFloat(currentPage) * pageStride
        // A SwiftUI layout pass during guided navigation must not skip the motion.
        if let motion = layoutRevealPageMotion, isScrollAnimating,
           motion.pageStride == pageStride, motion.to == expectedOffset {
            targetScrollOffset = expectedOffset
        } else if edgeBounceMotion != nil, isScrollAnimating, targetScrollOffset == expectedOffset {
            // An edge bounce returns to this same page; let it finish.
        } else {
            layoutRevealPageMotion = nil
            edgeBounceMotion = nil
            scrollOffset = expectedOffset
            targetScrollOffset = scrollOffset
            isScrollAnimating = false
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pageContainerLayer.transform = CATransform3DMakeTranslation(scrollOffset, 0, 0)
        syncFolderGlass()
        CATransaction.commit()
    }

}
