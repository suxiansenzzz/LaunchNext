import SwiftUI
import AppKit
import SwiftData
import Combine
import QuartzCore
import Carbon
import Carbon.HIToolbox

extension Notification.Name {
    static let launchpadWindowShown = Notification.Name("LaunchpadWindowShown")
    static let launchpadWindowWillHide = Notification.Name("LaunchpadWindowWillHide")
    static let launchpadWindowHidden = Notification.Name("LaunchpadWindowHidden")
}

class BorderlessWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@main
struct LaunchpadApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    var body: some Scene {
        // 空的 Settings 商店原本会让 ⌘, 弹出一个全白窗口；改用命令接管，
        // 直接打开启动台内的设置面板。
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("设置…") {
                        appDelegate.openSettings()
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSGestureRecognizerDelegate {
    static var shared: AppDelegate?

    // let authStore = FileAuthStore()
    private var window: NSWindow?
    // Settings sheets can become key; background geometry belongs to this window.
    var launchpadWindow: NSWindow? { window }
    private let minimumContentSize = NSSize(width: 800, height: 600)
    private var lastShowAt: Date?
    private var cancellables = Set<AnyCancellable>()
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyEventHandler: EventHandlerRef?
    // private var aiHotKeyRef: EventHotKeyRef?
    private let launchpadHotKeySignature = fourCharCode("LNXK")
    // private let aiOverlayHotKeySignature = fourCharCode("AIOV")
    
    let appStore: AppStore
    var modelContainer: ModelContainer?
    private var cliIPCServer: LaunchNextCLIIPCServer?
    private var didConfigureModelContext = false
    private var isTerminating = false
    private var windowIsVisible = false
    private var isAnimatingWindow = false
    // 每次淡入淡出递增；动画回调与兜底收尾靠它去重。
    private var windowAnimationGeneration = 0
    private var pendingShow = false
    private var pendingHide = false
    private var engineMigrationReminder: EngineMigrationReminder?
    private var isHeadlessCLIRuntime = false
    private var isHeadlessTUIRuntime = false
    private var isPerformingExternalSystemDrag = false
    private var activeModalDialogCount = 0
    private var cliEndpointSocketPath: String?
    private var cliEndpointMonitorTimer: DispatchSourceTimer?
    private var hotCornerMonitor: HotCornerMonitor?
    // Experimental low-level gesture monitor.
    // Remove this property if gesture support is dropped together with
    // bindGesturePreference()/updateGestureMonitor()/handleGestureTrigger().
    private var gestureMonitor: GestureMonitor?
    // Wake recovery work items for the experimental gesture monitor.
    // If gesture support is removed later, delete this together with
    // bindGestureWakeRecovery()/scheduleGestureWakeRecovery().
    private var gestureWakeRecoveryWorkItems: [DispatchWorkItem] = []

    override init() {
        AppStore.migrateLegacyPreferencesIfNeeded()
        appStore = AppStore()
        super.init()
    }
    
    func applicationWillFinishLaunching(_ notification: Notification) {
        if LaunchNextCLIArguments.parse().mode == .gui {
            appStore.configureNotifications()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if runHeadlessModeIfRequested() { return }
        guard !isTerminating else { return }

        Self.shared = self
        engineMigrationReminder = EngineMigrationReminder(needsMigration: appStore.needsEngineMigration)
        // let copilotProvider = CopilotProvider(authStore: authStore)
        // LLMProviderRegistry.shared.register(provider: copilotProvider)

        appStore.syncGlobalHotKeyRegistration()
        // appStore.syncAIOverlayHotKeyRegistration()

        SoundManager.shared.bind(appStore: appStore)
        VoiceManager.shared.bind(appStore: appStore)

        let launchedAtLogin = wasLaunchedAsLoginItem()
        let shouldSilentlyLaunch = launchedAtLogin && appStore.isStartOnLogin

        setupWindow(showImmediately: !shouldSilentlyLaunch)
        appStore.performInitialScanIfNeeded()
        appStore.startAutoRescan()

        bindAppearancePreference()
        bindControllerPreference()
        bindControllerMenuToggle()
        bindSystemUIVisibility()
        bindCLICodePreference()
        bindHotCornerPreference()
        // Experimental gesture wiring entry point.
        // Remove this call if the gesture feature is removed later.
        bindGesturePreference()
        // Experimental wake recovery for low-level gesture input.
        // Remove this call if gesture support is removed later.
        bindGestureWakeRecovery()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.applyAppearancePreference(self.appStore.appearancePreference)
            self.updateSystemUIVisibility()
        }

        if appStore.isFullscreenMode { updateWindowMode(isFullscreen: true) }

        // 启动扫描要读几百个 bundle 与 InfoPlist，临时对象释放后 malloc zone 仍会
        // 攥着空闲页不放，表现为常驻内存里一块醒目的碎片。扫描结束后主动回收一次，
        // 把这些页还给系统（不影响任何仍在引用的对象）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func runHeadlessModeIfRequested() -> Bool {
        let parsed = LaunchNextCLIArguments.parse()
        guard parsed.mode != .gui else { return false }

        let needsEndpoint = requiresCLIEndpoint(parsed)
        if needsEndpoint && !appStore.developmentEnableCLICode {
            fputs("Command line interface is disabled.\n", stderr)
            fputs("Make sure \"Command line interface\" is ON in General settings.\n", stderr)
            isTerminating = true
            NSApp.terminate(nil)
            return true
        }

        let context: LaunchNextCLIContext
        var socketPathForEndpoint: String?
        if needsEndpoint {
            guard let socketPath = LaunchNextCLIIPCConfig.socketPath() else {
                fputs("Failed to resolve LaunchNext CLI socket path.\n", stderr)
                isTerminating = true
                NSApp.terminate(nil)
                return true
            }
            socketPathForEndpoint = socketPath
            context = LaunchNextCLIContext(executeRemoteCommand: { request in
                LaunchNextCLIIPCClient.execute(request: request, socketPath: socketPath)
            })
        } else {
            context = LaunchNextCLIContext()
        }

        isHeadlessCLIRuntime = true

        if parsed.mode == .tui {
            isHeadlessTUIRuntime = true
            cliEndpointSocketPath = socketPathForEndpoint
            startCLIEndpointMonitorIfNeeded()
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                _ = LaunchNextCLI.run(parsed: parsed, context: context)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.stopCLIEndpointMonitor()
                    self.isTerminating = true
                    NSApp.terminate(nil)
                }
            }
            return true
        }

        _ = LaunchNextCLI.run(parsed: parsed, context: context)
        isTerminating = true
        NSApp.terminate(nil)
        return true
    }

    private func startCLIEndpointMonitorIfNeeded() {
        guard isHeadlessTUIRuntime else { return }
        guard let socketPath = cliEndpointSocketPath else { return }

        stopCLIEndpointMonitor()

        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "io.roversx.launchnext.cli.endpoint-monitor"))
        var failureCount = 0
        timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.isHeadlessTUIRuntime, !self.isTerminating else { return }

            let pingResult = LaunchNextCLIIPCClient.execute(
                request: LaunchNextCLIRequest(command: "ping"),
                socketPath: socketPath
            )

            switch pingResult {
            case .success:
                failureCount = 0
            case .failure:
                failureCount += 1
            }

            if failureCount >= 2 {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard self.isHeadlessTUIRuntime, !self.isTerminating else { return }
                    fputs("LaunchNext GUI disconnected. Exiting TUI process.\n", stderr)
                    self.isTerminating = true
                    NSApp.terminate(nil)
                }
            }
        }
        cliEndpointMonitorTimer = timer
        timer.resume()
    }

    private func stopCLIEndpointMonitor() {
        cliEndpointMonitorTimer?.cancel()
        cliEndpointMonitorTimer = nil
    }

    private func requiresCLIEndpoint(_ parsed: LaunchNextCLIArguments) -> Bool {
        if parsed.mode == .tui {
            return true
        }
        if parsed.mode == .cli {
            return parsed.command == "list" || parsed.command == "snapshot" || parsed.command == "search" || parsed.command == "create-folder" || parsed.command == "move"
        }
        return false
    }

    private func buildCLISnapshotJSON() -> String? {
        let columns = max(appStore.gridColumnsPerPage, 1)
        let rows = max(appStore.gridRowsPerPage, 1)
        let itemsPerPage = max(columns * rows, 1)
        let totalItems = appStore.items.count
        let totalPages = max(1, (totalItems + itemsPerPage - 1) / itemsPerPage)

        var itemEntries: [[String: Any]] = []
        itemEntries.reserveCapacity(totalItems)

        for (index, item) in appStore.items.enumerated() {
            var payload: [String: Any] = [
                "globalIndex": index,
                "pageIndex": index / itemsPerPage,
                "position": index % itemsPerPage
            ]

            switch item {
            case .app(let app):
                payload["kind"] = "app"
                payload["name"] = app.name
                payload["path"] = app.url.path
            case .folder(let folder):
                payload["kind"] = "folder"
                payload["id"] = folder.id
                payload["name"] = folder.name
                payload["apps"] = folder.apps.enumerated().map { (appIndex, app) in
                    [
                        "index": appIndex,
                        "name": app.name,
                        "path": app.url.path
                    ]
                }
            case .empty(let token):
                payload["kind"] = "empty"
                payload["token"] = token
            case .missingApp(let placeholder):
                payload["kind"] = "missingApp"
                payload["name"] = placeholder.displayName
                payload["path"] = placeholder.bundlePath
                if let source = placeholder.removableSource {
                    payload["removableSource"] = source
                }
            }

            itemEntries.append(payload)
        }

        let root: [String: Any] = [
            "snapshotType": "launchNext.layout",
            "exportedAt": ISO8601DateFormatter().string(from: Date()),
            "layout": [
                "columnsPerPage": columns,
                "rowsPerPage": rows,
                "itemsPerPage": itemsPerPage,
                "currentPage": appStore.currentPage,
                "totalItems": totalItems,
                "totalPages": totalPages,
                "fullscreenMode": appStore.isFullscreenMode
            ],
            "hiddenAppPaths": appStore.hiddenAppPaths.sorted(),
            "items": itemEntries
        ]

        guard let data = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func configureModelLayerIfNeeded() {
        if modelContainer == nil {
            modelContainer = makePreferredModelContainer() ?? makeFallbackModelContainer()
        }

        guard !didConfigureModelContext, let container = modelContainer else { return }
        appStore.configure(modelContext: container.mainContext)
        didConfigureModelContext = true
    }

    private func makePreferredModelContainer() -> ModelContainer? {
        do {
            let fm = FileManager.default
            let appSupport = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            let storeDir = appSupport.appendingPathComponent("LaunchNext", isDirectory: true)
            if !fm.fileExists(atPath: storeDir.path) {
                try fm.createDirectory(at: storeDir, withIntermediateDirectories: true)
            }
            let storeURL = storeDir.appendingPathComponent("Data.store")
            let configuration = ModelConfiguration(url: storeURL)
            return try ModelContainer(for: TopItemData.self, PageEntryData.self, configurations: configuration)
        } catch {
            return nil
        }
    }

    private func makeFallbackModelContainer() -> ModelContainer? {
        try? ModelContainer(for: TopItemData.self, PageEntryData.self)
    }

    private func bindCLICodePreference() {
        appStore.$developmentEnableCLICode
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] enabled in
                self?.updateCLIIPCServer(enabled: enabled)
            }
            .store(in: &cancellables)
    }

    private func bindHotCornerPreference() {
        Publishers.CombineLatest4(
            appStore.$hotCornerEnabled.removeDuplicates(),
            appStore.$hotCornerPosition.removeDuplicates(),
            appStore.$hotCornerTriggerDelay.removeDuplicates(),
            appStore.$hotCornerHitboxSize.removeDuplicates()
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] enabled, position, delay, hitboxSize in
            self?.updateHotCornerMonitor(
                enabled: enabled,
                position: position,
                triggerDelay: delay,
                hitboxSize: hitboxSize
            )
        }
        .store(in: &cancellables)
    }

    private func bindGesturePreference() {
        // Experimental gesture settings are funneled through one Combine pipeline
        // so the monitor can be rebuilt from a single source of truth.
        // If gesture support is removed later, delete this binder together with
        // updateGestureMonitor()/handleGestureTrigger() and the Gesture folder.
        Publishers.CombineLatest(
            Publishers.CombineLatest4(
                appStore.$gestureEnabled.removeDuplicates(),
                appStore.$gestureCloseOnPinchOut.removeDuplicates(),
                appStore.$gestureTapAction.removeDuplicates(),
                appStore.$gestureFingerCount.removeDuplicates()
            ),
            Publishers.CombineLatest(
                appStore.$gestureDeviceSelectionMode.removeDuplicates(),
                appStore.$gestureSelectedDeviceIDs.removeDuplicates()
            )
        )
        .receive(on: RunLoop.main)
        .sink { [weak self] combined, deviceSelection in
            let (enabled, closeOnPinchOut, tapAction, fingerCount) = combined
            let (deviceSelectionMode, selectedDeviceIDs) = deviceSelection
            self?.updateGestureMonitor(
                enabled: enabled,
                closeOnPinchOut: closeOnPinchOut,
                tapAction: tapAction,
                fingerCount: fingerCount,
                deviceSelectionMode: deviceSelectionMode,
                selectedDeviceIDs: selectedDeviceIDs
            )
        }
        .store(in: &cancellables)
    }

    // Rebuilds the experimental gesture listener after sleep/wake.
    // The low-level multitouch listener can become stale after wake even when
    // its local "isListening" flag still looks healthy. If gesture support is
    // removed later, delete this binder together with schedule/cancel helpers.
    private func bindGestureWakeRecovery() {
        let center = NSWorkspace.shared.notificationCenter

        center.publisher(for: NSWorkspace.willSleepNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.cancelGestureWakeRecovery()
            }
            .store(in: &cancellables)

        center.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.scheduleGestureWakeRecovery()
            }
            .store(in: &cancellables)
    }

    private func scheduleGestureWakeRecovery() {
        guard appStore.gestureEnabled || appStore.gestureTapAction != .off else { return }
        guard !isTerminating else { return }

        cancelGestureWakeRecovery()

        // Rebuild twice: once after the initial wake settles, then again as a
        // fallback for longer sleep/wake paths where the trackpad comes back
        // later than NSWorkspaceDidWakeNotification.
        for delay in [0.8, 2.0] {
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !self.isTerminating else { return }
                guard self.appStore.gestureEnabled || self.appStore.gestureTapAction != .off else { return }
                self.appStore.refreshGestureDeviceInventory()
                self.gestureMonitor?.restart()
            }
            gestureWakeRecoveryWorkItems.append(workItem)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        }
    }

    private func cancelGestureWakeRecovery() {
        gestureWakeRecoveryWorkItems.forEach { $0.cancel() }
        gestureWakeRecoveryWorkItems.removeAll()
    }

    private func updateHotCornerMonitor(enabled: Bool,
                                        position: AppStore.HotCornerPosition,
                                        triggerDelay: Double,
                                        hitboxSize: Double) {
        let configuration = HotCornerMonitor.Configuration(
            isEnabled: enabled,
            position: position,
            triggerDelay: triggerDelay,
            hitboxSize: CGFloat(hitboxSize)
        )

        if hotCornerMonitor == nil {
            hotCornerMonitor = HotCornerMonitor(configuration: configuration) { [weak self] in
                DispatchQueue.main.async {
                    self?.handleHotCornerTrigger()
                }
            }
        }

        hotCornerMonitor?.update(configuration: configuration)
    }

    private func handleHotCornerTrigger() {
        guard !isTerminating else { return }
        guard !appStore.isSetting else { return }
        guard !isPerformingExternalSystemDrag else { return }
        guard !isAnimatingWindow else { return }

        if windowIsVisible {
            guard appStore.hotCornerToggleWhenOpen else { return }
            hideWindow()
            return
        }

        showWindow()
    }

    // Bridges Settings state into the experimental gesture monitor.
    // If gesture support needs to be removed later, this is one of the main seams:
    // delete LaunchNext/Gesture/, remove the Gesture settings/AppStore fields,
    // then remove this method together with bindGesturePreference().
    private func updateGestureMonitor(enabled: Bool,
                                      closeOnPinchOut: Bool,
                                      tapAction: AppStore.GestureTapAction,
                                      fingerCount: AppStore.GestureFingerCount,
                                      deviceSelectionMode: GestureDeviceSelectionMode,
                                      selectedDeviceIDs: [String]) {
        let configuration = GestureMonitor.Configuration(
            isEnabled: enabled || tapAction != .off,
            closeOnPinchOutEnabled: closeOnPinchOut,
            tapEnabled: tapAction != .off,
            tapTogglesWindow: tapAction == .toggle,
            deviceSelectionMode: deviceSelectionMode,
            selectedDeviceIDs: selectedDeviceIDs,
            requiredFingerCount: fingerCount.rawValue,
            minimumOpenParticipatingFingerCount: fingerCount.minimumOpenParticipatingFingerCount
        )

        if gestureMonitor == nil {
            gestureMonitor = GestureMonitor(configuration: configuration) { [weak self] action in
                DispatchQueue.main.async {
                    self?.handleGestureTrigger(action: action)
                }
            }
        }

        gestureMonitor?.update(configuration: configuration)
    }

    // Maps recognized gesture actions onto the existing window flow.
    // Keeping the behavior translation here avoids spreading experimental gesture
    // branches into showWindow()/hideWindow() and makes later rollback simple:
    // remove this handler and the gesture monitor callback wiring.
    private func handleGestureTrigger(action: GestureTriggerAction) {
        guard !isTerminating else { return }
        guard !isPerformingExternalSystemDrag else { return }
        guard !isAnimatingWindow else { return }

        switch action {
        case .open:
            guard !windowIsVisible else { return }
            showWindow()
        case .close:
            guard windowIsVisible else { return }
            hideWindow()
        case .toggle:
            if windowIsVisible {
                hideWindow()
            } else {
                showWindow()
            }
        }
    }

    private func updateCLIIPCServer(enabled: Bool) {
        if !enabled {
            cliIPCServer?.stop()
            return
        }
        guard let socketPath = LaunchNextCLIIPCConfig.socketPath() else { return }

        if cliIPCServer == nil {
            cliIPCServer = LaunchNextCLIIPCServer(socketPath: socketPath) { [weak self] command, arguments in
                guard let self else { return .failure("LaunchNext GUI is unavailable.") }
                return self.handleCLIIPCCommand(command, arguments: arguments)
            }
        }

        do {
            try cliIPCServer?.start()
        } catch {
            NSLog("LaunchNext: Failed to start CLI IPC server: \(error.localizedDescription)")
        }
    }

    private func handleCLIIPCCommand(_ command: String, arguments: [String: String]) -> LaunchNextCLICommandResult {
        let normalized = command.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return runOnMainSync {
            switch normalized {
            case "ping":
                return .success("ok")
            case "list":
                return .success(self.buildCLIListOutput())
            case "snapshot":
                guard let snapshot = self.buildCLISnapshotJSON() else {
                    return .failure("Layout snapshot is unavailable.")
                }
                return .success(snapshot)
            case "search":
                return self.handleCLISearch(arguments)
            case "create-folder":
                return self.handleCLICreateFolder(arguments)
            case "move":
                return self.handleCLIMove(arguments)
            default:
                return .failure("Unsupported CLI command: \(command)")
            }
        }
    }

    private func handleCLISearch(_ arguments: [String: String]) -> LaunchNextCLICommandResult {
        let rawQuery = arguments["query"] ?? ""
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .failure("Missing search query. Use --query <text>.")
        }

        let format = arguments["format"]?.lowercased() ?? "text"
        let wantsJSON = format == "json"
        let requestedLimit = Int(arguments["limit"] ?? "")
        let maxResults = min(max(requestedLimit ?? 50, 1), 500)

        func normalized(_ value: String) -> String {
            value.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
        }

        let normalizedQuery = normalized(query)
        func matches(_ value: String) -> Bool {
            normalized(value).contains(normalizedQuery)
        }

        var rows: [[String: String]] = []
        rows.reserveCapacity(min(maxResults, 64))

        func appendRow(_ row: [String: String]) -> Bool {
            rows.append(row)
            return rows.count >= maxResults
        }

        searchLoop: for (globalIndex, item) in appStore.items.enumerated() {
            switch item {
            case .app(let app):
                if matches(app.name) || matches(app.url.path) {
                    let shouldStop = appendRow([
                        "kind": "app",
                        "name": app.name,
                        "path": app.url.path,
                        "location": "top-level",
                        "index": String(globalIndex)
                    ])
                    if shouldStop { break searchLoop }
                }
            case .folder(let folder):
                if matches(folder.name) {
                    let shouldStop = appendRow([
                        "kind": "folder",
                        "name": folder.name,
                        "folderID": folder.id,
                        "location": "top-level",
                        "index": String(globalIndex)
                    ])
                    if shouldStop { break searchLoop }
                }

                for (folderIndex, app) in folder.apps.enumerated() {
                    if matches(app.name) || matches(app.url.path) {
                        let shouldStop = appendRow([
                            "kind": "app",
                            "name": app.name,
                            "path": app.url.path,
                            "location": "folder",
                            "folderName": folder.name,
                            "folderID": folder.id,
                            "folderIndex": String(folderIndex)
                        ])
                        if shouldStop { break searchLoop }
                    }
                }
            case .missingApp(let placeholder):
                if matches(placeholder.displayName) || matches(placeholder.bundlePath) {
                    let shouldStop = appendRow([
                        "kind": "missingApp",
                        "name": placeholder.displayName,
                        "path": placeholder.bundlePath,
                        "location": "top-level",
                        "index": String(globalIndex)
                    ])
                    if shouldStop { break searchLoop }
                }
            case .empty:
                continue
            }
        }

        if wantsJSON {
            let payload: [String: Any] = [
                "query": query,
                "returned": rows.count,
                "limit": maxResults,
                "results": rows
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
                  let output = String(data: data, encoding: .utf8) else {
                return .failure("Failed to build search JSON output.")
            }
            return .success(output)
        }

        guard !rows.isEmpty else {
            return .success("No matches for \"\(query)\".")
        }

        var lines: [String] = []
        lines.reserveCapacity(rows.count * 4 + 2)
        lines.append("Search query: \"\(query)\"")
        lines.append("Returned \(rows.count) result(s).")
        for (offset, row) in rows.enumerated() {
            let kind = row["kind"] ?? "item"
            let name = row["name"] ?? "(unnamed)"
            lines.append("\(offset + 1). [\(kind)] \(name)")

            if let path = row["path"], !path.isEmpty {
                lines.append("   Path: \(path)")
            }

            if row["location"] == "folder" {
                let folderName = row["folderName"] ?? "(folder)"
                let folderID = row["folderID"] ?? "-"
                let folderIndex = row["folderIndex"] ?? "-"
                lines.append("   Location: folder \"\(folderName)\" (id: \(folderID), index: \(folderIndex))")
            } else {
                let index = row["index"] ?? "-"
                lines.append("   Location: top-level index \(index)")
            }
        }
        return .success(lines.joined(separator: "\n"))
    }

    private func handleCLICreateFolder(_ arguments: [String: String]) -> LaunchNextCLICommandResult {
        if appStore.isLayoutLocked {
            return .failure("Layout is locked. Disable layout lock before using create-folder.")
        }

        guard let rawPathsJSON = arguments["appPathsJSON"], !rawPathsJSON.isEmpty else {
            return .failure("Missing app paths. Use --path multiple times.")
        }
        guard let pathsData = rawPathsJSON.data(using: .utf8),
              let rawPaths = try? JSONDecoder().decode([String].self, from: pathsData) else {
            return .failure("Invalid appPathsJSON payload.")
        }

        var normalizedPaths: [String] = []
        normalizedPaths.reserveCapacity(rawPaths.count)
        var seenPaths = Set<String>()
        for rawPath in rawPaths {
            let normalized = normalizedCLIPath(rawPath)
            if seenPaths.insert(normalized).inserted {
                normalizedPaths.append(normalized)
            }
        }
        if normalizedPaths.count < 2 {
            return .failure("create-folder needs at least two unique app paths.")
        }

        let dryRun = arguments["dryRun"] == "true"
        let destinationIndex: Int? = {
            guard let raw = arguments["destinationIndex"], !raw.isEmpty else { return nil }
            return Int(raw)
        }()
        if arguments["destinationIndex"] != nil, destinationIndex == nil {
            return .failure("Invalid destinationIndex.")
        }
        if let destinationIndex, destinationIndex < 0 {
            return .failure("destinationIndex must be non-negative.")
        }

        let folderName: String? = {
            guard let raw = arguments["folderName"] else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }()

        var selectedApps: [AppInfo] = []
        var selectedItems: [[String: Any]] = []
        selectedApps.reserveCapacity(normalizedPaths.count)
        selectedItems.reserveCapacity(normalizedPaths.count)

        for path in normalizedPaths {
            if let topRef = topLevelAppReference(path: path) {
                selectedApps.append(topRef.app)
                selectedItems.append([
                    "name": topRef.app.name,
                    "path": path,
                    "index": topRef.index
                ])
                continue
            }

            if let folderRef = anyFolderAppReference(path: path) {
                return .failure("create-folder only supports top-level apps right now. App is inside folderID \(folderRef.folderID): \(path)")
            }

            return .failure("App is not found at top level: \(path)")
        }

        if dryRun {
            var extra: [String: Any] = [
                "folderName": folderName ?? "Untitled",
                "appCount": selectedApps.count,
                "apps": selectedItems
            ]
            if let destinationIndex {
                extra["destinationIndex"] = destinationIndex
            }
            return .success(buildCLICreateFolderJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: create-folder",
                extra: extra
            ))
        }

        let createdFolder = appStore.createFolder(with: selectedApps, name: folderName ?? "Untitled", insertAt: destinationIndex)
        var extra: [String: Any] = [
            "folderID": createdFolder.id,
            "folderName": createdFolder.name,
            "appCount": selectedApps.count,
            "apps": selectedItems
        ]
        if let destinationIndex {
            extra["destinationIndex"] = destinationIndex
        }
        return .success(buildCLICreateFolderJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Created folder from top-level apps.",
            extra: extra
        ))
    }

    private func handleCLIMove(_ arguments: [String: String]) -> LaunchNextCLICommandResult {
        if appStore.isLayoutLocked {
            return .failure("Layout is locked. Disable layout lock before using move.")
        }

        guard let requestedSourceType = arguments["sourceType"],
              let destinationType = arguments["destinationType"] else {
            return .failure("Invalid move request: missing sourceType or destinationType.")
        }
        guard requestedSourceType == "normal-app" || requestedSourceType == "folder-app" else {
            return .failure("Unsupported sourceType: \(requestedSourceType)")
        }

        let dryRun = arguments["dryRun"] == "true"
        var resolvedArguments = arguments

        // Resolve app source location from path so callers do not need to know whether it is top-level or inside a folder.
        if let rawPath = arguments["sourcePath"] {
            let normalizedPath = normalizedCLIPath(rawPath)
            resolvedArguments["sourcePath"] = normalizedPath

            if let source = topLevelAppReference(path: normalizedPath) {
                if requestedSourceType == "folder-app",
                   let expectedFolderID = arguments["sourceFolderID"],
                   !expectedFolderID.isEmpty {
                    return .failure("sourcePath does not belong to sourceFolderID \(expectedFolderID).")
                }
                resolvedArguments["sourceType"] = "normal-app"
                resolvedArguments.removeValue(forKey: "sourceFolderID")
                resolvedArguments["resolvedSourceIndex"] = String(source.index)
            } else if let source = anyFolderAppReference(path: normalizedPath) {
                if requestedSourceType == "folder-app",
                   let expectedFolderID = arguments["sourceFolderID"],
                   !expectedFolderID.isEmpty,
                   expectedFolderID != source.folderID {
                    return .failure("sourcePath belongs to folderID \(source.folderID), not \(expectedFolderID).")
                }
                resolvedArguments["sourceType"] = "folder-app"
                resolvedArguments["sourceFolderID"] = source.folderID
                resolvedArguments["resolvedSourceIndex"] = String(source.index)
            } else {
                return .failure("Source app is not found: \(normalizedPath)")
            }
        }

        guard let sourceType = resolvedArguments["sourceType"] else {
            return .failure("Invalid move request: sourceType resolution failed.")
        }

        switch (sourceType, destinationType) {
        case ("normal-app", "normal-index"):
            return moveNormalAppToNormalIndex(resolvedArguments, dryRun: dryRun)
        case ("folder-app", "normal-index"):
            return moveFolderAppToNormalIndex(resolvedArguments, dryRun: dryRun)
        case ("normal-app", "folder-append"):
            return moveNormalAppToFolderAppend(resolvedArguments, dryRun: dryRun)
        case ("folder-app", "folder-append"):
            return moveFolderAppToFolderAppend(resolvedArguments, dryRun: dryRun)
        case ("folder-app", "folder-index"):
            return moveFolderAppToFolderIndex(resolvedArguments, dryRun: dryRun)
        default:
            return .failure("Unsupported move combination: \(sourceType) -> \(destinationType)")
        }
    }

    private func moveNormalAppToNormalIndex(_ arguments: [String: String], dryRun: Bool) -> LaunchNextCLICommandResult {
        guard let sourcePathRaw = arguments["sourcePath"] else {
            return .failure("Missing sourcePath.")
        }
        guard let rawDestination = arguments["destinationIndex"], let destinationIndex = Int(rawDestination), destinationIndex >= 0 else {
            return .failure("Invalid destinationIndex.")
        }

        let sourcePath = normalizedCLIPath(sourcePathRaw)
        guard let source = topLevelAppReference(path: sourcePath) else {
            return .failure("Source normal-app is not found at top level.")
        }

        if dryRun {
            return .success(buildCLIMoveJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: normal-app -> normal-index",
                extra: [
                    "sourceType": "normal-app",
                    "sourcePath": sourcePath,
                    "sourceIndex": source.index,
                    "destinationType": "normal-index",
                    "destinationIndex": destinationIndex
                ]
            ))
        }

        appStore.moveItemAcrossPagesWithCascade(item: .app(source.app), to: destinationIndex)
        return .success(buildCLIMoveJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Moved normal-app to normal-index.",
            extra: [
                "sourceType": "normal-app",
                "sourcePath": sourcePath,
                "destinationType": "normal-index",
                "destinationIndex": destinationIndex
            ]
        ))
    }

    private func moveFolderAppToNormalIndex(_ arguments: [String: String], dryRun: Bool) -> LaunchNextCLICommandResult {
        guard let sourceFolderID = arguments["sourceFolderID"], !sourceFolderID.isEmpty else {
            return .failure("Missing sourceFolderID.")
        }
        guard let sourcePathRaw = arguments["sourcePath"] else {
            return .failure("Missing sourcePath.")
        }
        guard let rawDestination = arguments["destinationIndex"], let destinationIndex = Int(rawDestination), destinationIndex >= 0 else {
            return .failure("Invalid destinationIndex.")
        }

        let sourcePath = normalizedCLIPath(sourcePathRaw)
        guard let folderRef = folderReference(id: sourceFolderID) else {
            return .failure("Source folder is not found.")
        }
        guard let folderAppRef = folderAppReference(folder: folderRef.folder, path: sourcePath) else {
            return .failure("Source folder-app is not found.")
        }

        if dryRun {
            return .success(buildCLIMoveJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: folder-app -> normal-index",
                extra: [
                    "sourceType": "folder-app",
                    "sourcePath": sourcePath,
                    "sourceFolderID": sourceFolderID,
                    "sourceFolderIndex": folderAppRef.index,
                    "destinationType": "normal-index",
                    "destinationIndex": destinationIndex
                ]
            ))
        }

        appStore.removeAppFromFolder(folderAppRef.app, folder: folderRef.folder)
        guard let topRef = topLevelAppReference(path: sourcePath) else {
            return .failure("Move failed: app did not appear at top level after folder removal.")
        }
        appStore.moveItemAcrossPagesWithCascade(item: .app(topRef.app), to: destinationIndex)

        return .success(buildCLIMoveJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Moved folder-app to normal-index.",
            extra: [
                "sourceType": "folder-app",
                "sourcePath": sourcePath,
                "sourceFolderID": sourceFolderID,
                "destinationType": "normal-index",
                "destinationIndex": destinationIndex
            ]
        ))
    }

    private func moveNormalAppToFolderAppend(_ arguments: [String: String], dryRun: Bool) -> LaunchNextCLICommandResult {
        guard let sourcePathRaw = arguments["sourcePath"] else {
            return .failure("Missing sourcePath.")
        }
        guard let destinationFolderID = arguments["destinationFolderID"], !destinationFolderID.isEmpty else {
            return .failure("Missing destinationFolderID.")
        }

        let sourcePath = normalizedCLIPath(sourcePathRaw)
        guard let source = topLevelAppReference(path: sourcePath) else {
            return .failure("Source normal-app is not found at top level.")
        }
        guard let destinationFolder = folderReference(id: destinationFolderID)?.folder else {
            return .failure("Destination folder is not found.")
        }

        if dryRun {
            return .success(buildCLIMoveJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: normal-app -> folder-append",
                extra: [
                    "sourceType": "normal-app",
                    "sourcePath": sourcePath,
                    "sourceIndex": source.index,
                    "destinationType": "folder-append",
                    "destinationFolderID": destinationFolderID,
                    "destinationFolderAppCount": destinationFolder.apps.count
                ]
            ))
        }

        appStore.addAppToFolder(source.app, folder: destinationFolder)
        return .success(buildCLIMoveJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Moved normal-app into folder (append).",
            extra: [
                "sourceType": "normal-app",
                "sourcePath": sourcePath,
                "destinationType": "folder-append",
                "destinationFolderID": destinationFolderID
            ]
        ))
    }

    private func moveFolderAppToFolderAppend(_ arguments: [String: String], dryRun: Bool) -> LaunchNextCLICommandResult {
        guard let sourceFolderID = arguments["sourceFolderID"], !sourceFolderID.isEmpty else {
            return .failure("Missing sourceFolderID.")
        }
        guard let sourcePathRaw = arguments["sourcePath"] else {
            return .failure("Missing sourcePath.")
        }
        guard let destinationFolderID = arguments["destinationFolderID"], !destinationFolderID.isEmpty else {
            return .failure("Missing destinationFolderID.")
        }

        let sourcePath = normalizedCLIPath(sourcePathRaw)
        guard let sourceFolder = folderReference(id: sourceFolderID)?.folder else {
            return .failure("Source folder is not found.")
        }
        guard let sourceApp = folderAppReference(folder: sourceFolder, path: sourcePath)?.app else {
            return .failure("Source folder-app is not found.")
        }
        guard let destinationFolder = folderReference(id: destinationFolderID)?.folder else {
            return .failure("Destination folder is not found.")
        }

        if dryRun {
            return .success(buildCLIMoveJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: folder-app -> folder-append",
                extra: [
                    "sourceType": "folder-app",
                    "sourcePath": sourcePath,
                    "sourceFolderID": sourceFolderID,
                    "destinationType": "folder-append",
                    "destinationFolderID": destinationFolderID
                ]
            ))
        }

        if sourceFolderID == destinationFolderID {
            let targetIndex = max(sourceFolder.apps.count - 1, 0)
            let reordered = reorderFolderApp(folderID: sourceFolderID, appPath: sourcePath, toIndex: targetIndex)
            if !reordered {
                return .failure("Move failed: unable to reorder folder app.")
            }
        } else {
            appStore.removeAppFromFolder(sourceApp, folder: sourceFolder)
            appStore.addAppToFolder(sourceApp, folder: destinationFolder)
        }

        return .success(buildCLIMoveJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Moved folder-app into destination folder (append).",
            extra: [
                "sourceType": "folder-app",
                "sourcePath": sourcePath,
                "sourceFolderID": sourceFolderID,
                "destinationType": "folder-append",
                "destinationFolderID": destinationFolderID
            ]
        ))
    }

    private func moveFolderAppToFolderIndex(_ arguments: [String: String], dryRun: Bool) -> LaunchNextCLICommandResult {
        guard let sourceFolderID = arguments["sourceFolderID"], !sourceFolderID.isEmpty else {
            return .failure("Missing sourceFolderID.")
        }
        guard let sourcePathRaw = arguments["sourcePath"] else {
            return .failure("Missing sourcePath.")
        }
        guard let destinationFolderID = arguments["destinationFolderID"], !destinationFolderID.isEmpty else {
            return .failure("Missing destinationFolderID.")
        }
        guard let rawDestination = arguments["destinationIndex"], let destinationIndex = Int(rawDestination), destinationIndex >= 0 else {
            return .failure("Invalid destinationIndex.")
        }

        let sourcePath = normalizedCLIPath(sourcePathRaw)
        guard let sourceFolder = folderReference(id: sourceFolderID)?.folder else {
            return .failure("Source folder is not found.")
        }
        guard let sourceAppRef = folderAppReference(folder: sourceFolder, path: sourcePath) else {
            return .failure("Source folder-app is not found.")
        }
        guard let destinationFolder = folderReference(id: destinationFolderID)?.folder else {
            return .failure("Destination folder is not found.")
        }

        if dryRun {
            return .success(buildCLIMoveJSON(
                ok: true,
                applied: false,
                dryRun: true,
                summary: "Dry run: folder-app -> folder-index",
                extra: [
                    "sourceType": "folder-app",
                    "sourcePath": sourcePath,
                    "sourceFolderID": sourceFolderID,
                    "sourceFolderIndex": sourceAppRef.index,
                    "destinationType": "folder-index",
                    "destinationFolderID": destinationFolderID,
                    "destinationIndex": destinationIndex
                ]
            ))
        }

        if sourceFolderID == destinationFolderID {
            let reordered = reorderFolderApp(folderID: sourceFolderID, appPath: sourcePath, toIndex: destinationIndex)
            if !reordered {
                return .failure("Move failed: unable to reorder folder app.")
            }
        } else {
            appStore.removeAppFromFolder(sourceAppRef.app, folder: sourceFolder)
            appStore.addAppToFolder(sourceAppRef.app, folder: destinationFolder)

            let reordered = reorderFolderApp(folderID: destinationFolderID, appPath: sourcePath, toIndex: destinationIndex)
            if !reordered {
                return .failure("Move failed: unable to place app in destination folder index.")
            }
        }

        return .success(buildCLIMoveJSON(
            ok: true,
            applied: true,
            dryRun: false,
            summary: "Moved folder-app to folder-index.",
            extra: [
                "sourceType": "folder-app",
                "sourcePath": sourcePath,
                "sourceFolderID": sourceFolderID,
                "destinationType": "folder-index",
                "destinationFolderID": destinationFolderID,
                "destinationIndex": destinationIndex
            ]
        ))
    }

    private func normalizedCLIPath(_ raw: String) -> String {
        URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func topLevelAppReference(path normalizedPath: String) -> (index: Int, app: AppInfo)? {
        for (index, item) in appStore.items.enumerated() {
            guard case .app(let app) = item else { continue }
            if normalizedCLIPath(app.url.path) == normalizedPath {
                return (index, app)
            }
        }
        return nil
    }

    private func folderReference(id: String) -> (index: Int, folder: FolderInfo)? {
        guard let index = appStore.folders.firstIndex(where: { $0.id == id }) else { return nil }
        return (index, appStore.folders[index])
    }

    private func folderAppReference(folder: FolderInfo, path normalizedPath: String) -> (index: Int, app: AppInfo)? {
        for (index, app) in folder.apps.enumerated() {
            if normalizedCLIPath(app.url.path) == normalizedPath {
                return (index, app)
            }
        }
        return nil
    }

    private func anyFolderAppReference(path normalizedPath: String) -> (folderID: String, index: Int, app: AppInfo)? {
        for folder in appStore.folders {
            if let ref = folderAppReference(folder: folder, path: normalizedPath) {
                return (folder.id, ref.index, ref.app)
            }
        }
        return nil
    }

    private func reorderFolderApp(folderID: String, appPath normalizedPath: String, toIndex: Int) -> Bool {
        guard let folderIndex = appStore.folders.firstIndex(where: { $0.id == folderID }) else { return false }

        var folder = appStore.folders[folderIndex]
        guard let currentIndex = folder.apps.firstIndex(where: { normalizedCLIPath($0.url.path) == normalizedPath }) else {
            return false
        }
        let app = folder.apps.remove(at: currentIndex)
        let clamped = min(max(0, toIndex), folder.apps.count)
        folder.apps.insert(app, at: clamped)

        appStore.folders[folderIndex] = folder
        if appStore.openFolder?.id == folder.id {
            appStore.openFolder = folder
        }
        appStore.notifyFolderContentChanged(folder)
        return true
    }

    private func buildCLIMoveJSON(ok: Bool, applied: Bool, dryRun: Bool, summary: String, extra: [String: Any]) -> String {
        var payload: [String: Any] = [
            "ok": ok,
            "command": "move",
            "applied": applied,
            "dryRun": dryRun,
            "summary": summary
        ]
        payload["layout"] = [
            "totalItems": appStore.items.count,
            "totalFolders": appStore.folders.count,
            "currentPage": appStore.currentPage
        ]
        for (key, value) in extra {
            payload[key] = value
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":\(ok),\"command\":\"move\",\"summary\":\"\(summary)\"}"
        }
        return text
    }

    private func buildCLICreateFolderJSON(ok: Bool, applied: Bool, dryRun: Bool, summary: String, extra: [String: Any]) -> String {
        var payload: [String: Any] = [
            "ok": ok,
            "command": "create-folder",
            "applied": applied,
            "dryRun": dryRun,
            "summary": summary
        ]
        payload["layout"] = [
            "totalItems": appStore.items.count,
            "totalFolders": appStore.folders.count,
            "currentPage": appStore.currentPage
        ]
        for (key, value) in extra {
            payload[key] = value
        }

        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"ok\":\(ok),\"command\":\"create-folder\",\"summary\":\"\(summary)\"}"
        }
        return text
    }

    private func buildCLIListOutput() -> String {
        guard !appStore.apps.isEmpty else { return "No apps found." }

        var lines: [String] = []
        lines.reserveCapacity(appStore.apps.count * 2 + 1)
        for (index, app) in appStore.apps.enumerated() {
            lines.append("\(index + 1). \(app.name)")
            lines.append("   \(app.url.path)")
        }
        lines.append("Total: \(appStore.apps.count)")
        return lines.joined(separator: "\n")
    }

    private func runOnMainSync<T>(_ work: @escaping () -> T) -> T {
        if Thread.isMainThread {
            return work()
        }
        return DispatchQueue.main.sync(execute: work)
    }

    // MARK: - Global Hotkey

    func updateGlobalHotKey(configuration: AppStore.HotKeyConfiguration?) {
        unregisterGlobalHotKey()
        guard let configuration else {
            appStore.hotKeyRegistrationFailed = false
            return
        }
        registerGlobalHotKey(configuration)
    }

    // func updateAIOverlayHotKey(configuration: AppStore.HotKeyConfiguration?) {
    //     unregisterAIOverlayHotKey()
    //     guard let configuration, appStore.isAIEnabled else { return }
    //     registerAIOverlayHotKey(configuration)
    // }

    private func registerGlobalHotKey(_ configuration: AppStore.HotKeyConfiguration) {
        ensureHotKeyEventHandler()
        let hotKeyID = EventHotKeyID(signature: launchpadHotKeySignature, id: 1)
        let status = RegisterEventHotKey(configuration.keyCodeUInt32,
                                         configuration.carbonModifierFlags,
                                         hotKeyID,
                                         GetEventDispatcherTarget(),
                                         0,
                                         &hotKeyRef)
        if status != noErr {
            NSLog("LaunchNext: Failed to register launchpad hotkey (status %d)", status)
            hotKeyRef = nil
            // 多半是组合键已被系统或其他应用占用（⌘Space 尤其常见），
            // 把状态回给设置页，避免界面上一副「已启用」的样子。
            appStore.hotKeyRegistrationFailed = true
        } else {
            appStore.hotKeyRegistrationFailed = false
        }
    }

    // private func registerAIOverlayHotKey(_ configuration: AppStore.HotKeyConfiguration) {
    //     ensureHotKeyEventHandler()
    //     var hotKeyID = EventHotKeyID(signature: aiOverlayHotKeySignature, id: 1)
    //     let status = RegisterEventHotKey(configuration.keyCodeUInt32,
    //                                      configuration.carbonModifierFlags,
    //                                      hotKeyID,
    //                                      GetEventDispatcherTarget(),
    //                                      0,
    //                                      &aiHotKeyRef)
    //     if status != noErr {
    //         NSLog("LaunchNext: Failed to register AI overlay hotkey (status %d)", status)
    //         aiHotKeyRef = nil
    //     }
    // }

    private func unregisterGlobalHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        cleanUpHotKeyEventHandlerIfNeeded()
    }

    // private func unregisterAIOverlayHotKey() {
    //     if let aiHotKeyRef {
    //         UnregisterEventHotKey(aiHotKeyRef)
    //         self.aiHotKeyRef = nil
    //     }
    //     cleanUpHotKeyEventHandlerIfNeeded()
    // }

    private func cleanUpHotKeyEventHandlerIfNeeded() {
        // if hotKeyRef == nil && aiHotKeyRef == nil, let handler = hotKeyEventHandler {
        if hotKeyRef == nil, let handler = hotKeyEventHandler {
            RemoveEventHandler(handler)
            hotKeyEventHandler = nil
        }
    }

    private func ensureHotKeyEventHandler() {
        guard hotKeyEventHandler == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(GetEventDispatcherTarget(), hotKeyEventCallback, 1, &eventType, UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque()), &hotKeyEventHandler)
        if status != noErr {
            NSLog("LaunchNext: Failed to install hotkey handler (status %d)", status)
        }
    }

    fileprivate func handleHotKeyEvent(signature: OSType, id: UInt32) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            switch (signature, id) {
            case (self.launchpadHotKeySignature, 1):
                self.toggleWindow()
            // case (self.aiOverlayHotKeySignature, 1):
            //     self.appStore.toggleAIOverlayPreview()
            default:
                break
            }
        }
    }

    private func setupWindow(showImmediately: Bool = true) {
        guard let screen = NSScreen.main else { return }
        let rect = calculateContentRect(for: screen)
        
        window = BorderlessWindow(contentRect: rect, styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        window?.delegate = self
        // 无边框窗口没有标题栏，窗口模式下只能靠「拖动背景」来移动；
        // 全屏模式下面板贴满屏幕，不需要也不该被拖动。
        window?.isMovable = !appStore.isFullscreenMode
        window?.isMovableByWindowBackground = !appStore.isFullscreenMode
        window?.level = .floating
        window?.collectionBehavior = [.transient, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        window?.isOpaque = false
        window?.backgroundColor = .clear
        window?.contentAspectRatio = NSSize(width: 4, height: 3)
        if let window { updateMinimumWindowSize(window, for: screen) }
        
        configureModelLayerIfNeeded()
        if let container = modelContainer {
            window?.contentView = NSHostingView(rootView: LaunchpadView(appStore: appStore).modelContainer(container))
        } else {
            window?.contentView = NSHostingView(rootView: LaunchpadView(appStore: appStore))
        }
        
        applyCornerRadius()
        window?.alphaValue = 0
        // 只对窗口本身做 alpha 动画；contentView 保持不透明，避免两层 alpha
        // 相乘造成淡入曲线非线性，也省掉一整棵视图树的离屏合成。
        window?.contentView?.alphaValue = 1
        windowIsVisible = false

        // 初始化完成后执行首个淡入
        if showImmediately {
            showWindow()
        }

        // 背景点击关闭逻辑改为 SwiftUI 内部实现，避免与输入控件冲突
    }

    private func bindAppearancePreference() {
        appStore.$appearancePreference
            .receive(on: RunLoop.main)
            .sink { [weak self] preference in
                DispatchQueue.main.async {
                    self?.applyAppearancePreference(preference)
                }
            }
            .store(in: &cancellables)
    }

    

    private func bindControllerPreference() {
        appStore.$gameControllerEnabled
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { enabled in
                if enabled {
                    ControllerInputManager.shared.start()
                } else {
                    ControllerInputManager.shared.stop()
                }
            }
            .store(in: &cancellables)
    }

    private func bindControllerMenuToggle() {
        ControllerInputManager.shared.commands
            .receive(on: RunLoop.main)
            .sink { [weak self] command in
                guard let self else { return }
                guard case .menu = command else { return }
                guard self.appStore.gameControllerEnabled else { return }

                if self.appStore.gameControllerMenuTogglesLaunchpad {
                    self.toggleWindow()
                } else if self.windowIsVisible {
                    self.hideWindow()
                }
            }
            .store(in: &cancellables)
    }

    private func bindSystemUIVisibility() {
        Publishers.CombineLatest3(
            appStore.$hideDock.removeDuplicates(),
            appStore.$hideMenuBar.removeDuplicates(),
            appStore.$isFullscreenMode.removeDuplicates()
        )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateSystemUIVisibility()
            }
            .store(in: &cancellables)
    }

    func updateSystemUIVisibility() {
        let shouldHideDock = appStore.hideDock && windowIsVisible
        let shouldHideMenuBar = appStore.hideMenuBar && appStore.isFullscreenMode && windowIsVisible
        var options: NSApplication.PresentationOptions = []
        if shouldHideMenuBar {
            options.insert(.hideDock)
            options.insert(.hideMenuBar)
        } else if shouldHideDock {
            options.insert(.autoHideDock)
        }
        if options != NSApp.presentationOptions {
            NSApp.presentationOptions = options
        }
        updateWindowLevelForSystemUI()
    }

    private func updateWindowLevelForSystemUI() {
        guard let window else { return }
        let shouldCoverMenuBar = appStore.hideMenuBar && appStore.isFullscreenMode && windowIsVisible
            && activeModalDialogCount == 0
        let targetLevel: NSWindow.Level = shouldCoverMenuBar
            ? NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
            : .floating
        if window.level != targetLevel {
            window.level = targetLevel
        }
    }

    /// AppKit resets standalone modal panels to its modal level. Keep the
    /// launcher and its settings sheet below them without changing system UI
    /// visibility, then restore the level required by the current preferences.
    @discardableResult
    static func withModalDialog<Result>(_ present: () -> Result) -> Result {
        guard let delegate = shared else { return present() }
        delegate.activeModalDialogCount += 1
        delegate.updateWindowLevelForSystemUI()
        defer {
            delegate.activeModalDialogCount -= 1
            delegate.updateWindowLevelForSystemUI()
        }
        return present()
    }

    private func wasLaunchedAsLoginItem() -> Bool {
        guard #available(macOS 13.0, *) else { return false }
        guard let event = NSAppleEventManager.shared().currentAppleEvent else { return false }
        guard event.eventID == kAEOpenApplication else { return false }
        guard let descriptor = event.paramDescriptor(forKeyword: keyAEPropData) else { return false }
        return descriptor.enumCodeValue == keyAELaunchedAsLogInItem
    }

    private func applyAppearancePreference(_ preference: AppearancePreference) {
        let appearance = preference.nsAppearance.flatMap { NSAppearance(named: $0) }
        window?.appearance = appearance
        NSApp.appearance = appearance
    }

    func presentLaunchError(_ error: Error, for url: URL) { }
    
    /// ⌘, 与菜单「设置…」的入口：直接打开启动台内嵌的设置面板，
    /// 避免 SwiftUI 的空 Settings 场景弹出一个白窗。
    func openSettings() {
        appStore.isSetting = true
        showWindow()
    }

    func showWindow() {        pendingShow = true
        pendingHide = false
        startPendingWindowTransition()
    }
    
    func prepareEngineMigrationTest() {
        guard appStore.needsEngineMigration, let engineMigrationReminder else { return }
        engineMigrationReminder.requestTestOnDismissal()
        appStore.isSetting = false
    }

    func hideWindow() {
        pendingHide = true
        pendingShow = false
        startPendingWindowTransition()
    }

    func openExternalURL(_ url: URL) {
        // LaunchNext uses a floating window, so opening a URL alone can leave the
        // settings sheet covering the browser. Follow the same handoff policy as
        // launching an app: dismiss LaunchNext, then let the target app activate.
        appStore.isSetting = false
        hideWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if !NSWorkspace.shared.open(url) {
                NSSound.beep()
            }
        }
    }

    func beginExternalSystemDragSession() {
        isPerformingExternalSystemDrag = true
    }

    func endExternalSystemDragSession() {
        guard isPerformingExternalSystemDrag else { return }
        isPerformingExternalSystemDrag = false
        guard windowIsVisible, !appStore.isSetting, let window else { return }
        guard !window.isKeyWindow && !window.isMainWindow else { return }
        hideWindow()
    }

    func toggleWindow() {
        if windowIsVisible {
            hideWindow()
        } else {
            showWindow()
        }
    }

    // MARK: - Quit with fade
    func quitWithFade() {
        guard !isTerminating else { NSApp.terminate(nil); return }
        isTerminating = true
        if let window = window {
            pendingShow = false
            pendingHide = false
            animateWindow(to: 0, resumePending: false) {
                window.orderOut(nil)
                window.alphaValue = 1
                window.contentView?.alphaValue = 1
                NSApp.terminate(nil)
            }
        } else {
            NSApp.terminate(nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateNow }
        quitWithFade()
        return .terminateLater
    }

    deinit {
        stopCLIEndpointMonitor()
        cliIPCServer?.stop()
        unregisterGlobalHotKey()
    }
    
    func updateWindowMode(isFullscreen: Bool) {
        guard let window = window else { return }
        let screen = getCurrentActiveScreen() ?? NSScreen.main!
        // 窗口模式下允许拖背景移动（顶栏空白处也能拖），全屏时禁止。
        window.isMovable = !isFullscreen
        window.isMovableByWindowBackground = !isFullscreen
        updateMinimumWindowSize(window, for: screen)
        window.contentAspectRatio = isFullscreen ? NSSize(width: 0, height: 0) : NSSize(width: 4, height: 3)
        window.setFrame(isFullscreen ? screen.frame : calculateContentRect(for: screen), display: true)
        applyCornerRadius()
    }
    
    func updateWindowShadow() {
        guard let window else { return }
        let enabled = !appStore.isFullscreenMode && appStore.windowShadowEnabled
        if window.hasShadow != enabled { window.hasShadow = enabled }
    }

    private func applyCornerRadius() {
        updateWindowShadow()
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        contentView.layer?.cornerRadius = appStore.isFullscreenMode ? 0 : 30
        contentView.layer?.masksToBounds = true
    }
    
    private func calculateContentRect(for screen: NSScreen) -> NSRect {
        CompactWindowLayout.frame(in: screen.visibleFrame, minimum: minimumContentSize,
                                  maximumWidth: appStore.compactWindowMaxWidth,
                                  maximumHeight: appStore.compactWindowMaxHeight)
    }

    private func updateMinimumWindowSize(_ window: NSWindow, for screen: NSScreen) {
        let size = CompactWindowLayout.minimumSize(in: screen.visibleFrame, preferred: minimumContentSize)
        window.contentMinSize = size
        window.minSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
    }
    
    private func getCurrentActiveScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        // CGRect.contains misses a pointer pinned to the top edge (y == maxY),
        // which is where a top hot corner fires.
        let mouseScreen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
        switch appStore.screenTarget {
        case .mouse:
            return mouseScreen
        case .main, .frontmost:
            // NSScreen.main 是键盘焦点窗口所在屏幕，也即主屏 / 当前激活应用所在屏幕
            return NSScreen.main ?? mouseScreen
        case .dock:
            return dockScreen() ?? mouseScreen
        }
    }

    /// Dock 所在屏幕：可见区域比整屏在 Dock 边缘少一条，以此定位。
    private func dockScreen() -> NSScreen? {
        NSScreen.screens.first { screen in
            let frame = screen.frame
            let visible = screen.visibleFrame
            return visible.minY > frame.minY      // Dock 在底部
                || visible.minX > frame.minX      // Dock 在左侧
                || visible.maxX < frame.maxX      // Dock 在右侧
        }
    }

    // MARK: - Window animation helpers

    /// 让面板真正拿到键盘焦点。
    /// 本应用是 LSUIElement（菜单栏常驻、无 Dock 图标），从 `open -a` 拉起、
    /// 换屏后重新显示、或系统刚唤醒时，系统往往不把应用切到前台：窗口画出来了
    /// 却不是 key window，挂在 .keyDown 上的本地事件监视器就收不到任何按键，
    /// 表现成「面板开着，Esc 和方向键全都不好使」。
    /// 这里连着走三步（应用激活 → 强制上屏 → 设 key），并在下一轮 runloop
    /// 再补一次，覆盖系统延迟交还焦点的情况。
    private func activateWindowForKeyboard(_ window: NSWindow) {
        NSApp.activate(ignoringOtherApps: true)
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        window.makeKeyAndOrderFront(nil)
        window.makeKey()
        window.makeMain()

        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.windowIsVisible else { return }
            guard !window.isKeyWindow else { return }
            NSApp.activate(ignoringOtherApps: true)
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            window.makeKey()
        }
    }

    private func startPendingWindowTransition() {
        guard !isAnimatingWindow else { return }
        if pendingShow {
            performShowWindow()
        } else if pendingHide {
            performHideWindow()
        }
    }

    private func performShowWindow() {
        pendingShow = false
        guard let window = window else { return }

        if windowIsVisible && !isAnimatingWindow && window.alphaValue >= 0.99 {
            return
        }

        let screen = getCurrentActiveScreen() ?? NSScreen.main!
        let rect = appStore.isFullscreenMode ? screen.frame : calculateContentRect(for: screen)
        updateMinimumWindowSize(window, for: screen)
        window.setFrame(rect, display: true)
        applyCornerRadius()

        if window.alphaValue <= 0.01 || !windowIsVisible {
            window.alphaValue = 0
            window.contentView?.alphaValue = 1
        }

        // 先恢复窗口状态（可见标记、level、Dock/菜单栏占用）再上屏。反过来的
        // 顺序会让整屏窗口先以旧 level 出现在屏幕上，随后再被系统做一次空间
        // 切换去改 level / 隐藏菜单栏，关闭时就会在桌面留下半透明的整屏残影。
        windowIsVisible = true
        updateSystemUIVisibility()

        window.makeKeyAndOrderFront(nil)
        window.collectionBehavior = [.transient, .canJoinAllApplications, .fullScreenAuxiliary, .ignoresCycle]
        window.orderFrontRegardless()

        // 窗口只是 orderOut，自绘图层一直常驻在上一次的宿主里。上屏后强制
        // 提交一次绘制，避免 WindowServer 继续合成关闭前的旧表面（残留的
        // 第二层网格 / 圆角外的重复图标就是那张旧表面）。
        window.displayIfNeeded()
        window.contentView?.layer?.setNeedsDisplay()
        window.contentView?.displayIfNeeded()
        CATransaction.flush()

        // Force window to become key and main window for proper focus
        activateWindowForKeyboard(window)

        lastShowAt = Date()
        appStore.reconcileApplicationsOnWindowShow()
        SoundManager.shared.play(.launchpadOpen)
        NotificationCenter.default.post(name: .launchpadWindowShown, object: nil)

        let finalizeShow: () -> Void = {
            self.windowIsVisible = true
            self.updateSystemUIVisibility()
            // Ensure focus after animation completes
            DispatchQueue.main.async {
                self.window?.makeKey()
                self.window?.makeMain()
            }
        }

        if appStore.enableWindowOpenAnimation {
            animateWindow(to: 1) {
                finalizeShow()
            }
        } else {
            window.alphaValue = 1
            window.contentView?.alphaValue = 1
            finalizeShow()
        }
    }

    private func performHideWindow() {
        pendingHide = false
        guard let window = window else { return }
        NotificationCenter.default.post(name: .launchpadWindowWillHide, object: window)

        let wasVisible = windowIsVisible
        let shouldPlaySound = wasVisible && !isTerminating

        let finalize: () -> Void = {
            // 先把窗口从 WindowServer 的合成列表里摘掉，再恢复 Dock / 菜单栏与
            // 窗口 level。全屏模式下窗口铺满整屏、level 高过菜单栏，如果先
            // updateSystemUIVisibility() 再 orderOut，系统会在菜单栏/Dock 回场
            // 的空间切换里给这个整屏窗口拍一张快照，关闭后桌面就留下满屏残影。
            window.orderOut(nil)
            self.windowIsVisible = false
            self.updateSystemUIVisibility()
            window.alphaValue = 1
            window.contentView?.alphaValue = 1
            self.appStore.isSetting = false
            if self.appStore.rememberLastPage {
                self.appStore.persistCurrentPageIfNeeded()
            } else {
                self.appStore.currentPage = 0
            }
            self.appStore.searchText = ""
            self.appStore.openFolder = nil
            self.appStore.saveAllOrder()
            NotificationCenter.default.post(name: .launchpadWindowHidden, object: nil)
            if wasVisible, let reminder = self.engineMigrationReminder {
                Task { @MainActor in
                    await reminder.afterDismissal(canPresent: {
                        !self.windowIsVisible && !self.pendingShow && !self.isTerminating && self.appStore.needsEngineMigration
                    }, deliver: self.appStore.sendEngineMigrationReminder)
                }
            }
        }

        if (!windowIsVisible && window.alphaValue <= 0.01) || isTerminating {
            if shouldPlaySound {
                SoundManager.shared.play(.launchpadClose)
            }
            finalize()
            return
        }

        if shouldPlaySound {
            SoundManager.shared.play(.launchpadClose)
        }

        if appStore.enableWindowOpenAnimation {
            animateWindow(to: 0) {
                finalize()
            }
        } else {
            finalize()
        }
    }

    private func animateWindow(to targetAlpha: CGFloat, resumePending: Bool = true, completion: (() -> Void)? = nil) {
        guard let window = window else {
            completion?()
            return
        }

        isAnimatingWindow = true
        windowAnimationGeneration += 1
        let generation = windowAnimationGeneration
        let duration = appStore.windowAnimationDuration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = targetAlpha
        }, completionHandler: { [weak self] in
            self?.finishWindowAnimation(generation: generation,
                                        targetAlpha: targetAlpha,
                                        resumePending: resumePending,
                                        completion: completion)
        })
        // 全屏关闭时紧接着会改 presentationOptions / level，animator 的完成回调
        // 有可能被系统丢掉。isAnimatingWindow 一旦卡在 true，startPendingWindowTransition()
        // 的闸门会让此后所有 show/hide 请求（含全局快捷键）静默失效，只能杀进程。
        // 兜底：动画时长过后仍未收尾就自己收尾，状态与动画正常结束完全一致。
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.5) { [weak self] in
            self?.finishWindowAnimation(generation: generation,
                                        targetAlpha: targetAlpha,
                                        resumePending: resumePending,
                                        completion: completion)
        }
    }

    private func finishWindowAnimation(generation: Int,
                                       targetAlpha: CGFloat,
                                       resumePending: Bool,
                                       completion: (() -> Void)?) {
        // 动画回调与兜底只让先到的那个生效。
        guard generation == windowAnimationGeneration else { return }
        windowAnimationGeneration += 1
        window?.alphaValue = targetAlpha
        window?.contentView?.alphaValue = 1
        isAnimatingWindow = false
        completion?()
        if resumePending {
            startPendingWindowTransition()
        }
    }
    
    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let minSize = sender.contentMinSize
        let contentSize = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let clamped = NSSize(width: max(contentSize.width, minSize.width), height: max(contentSize.height, minSize.height))
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: clamped)).size
    }
    
    func windowDidResignKey(_ notification: Notification) { autoHideIfNeeded() }
    func windowDidResignMain(_ notification: Notification) { autoHideIfNeeded() }
    private func autoHideIfNeeded() {
        guard !isPerformingExternalSystemDrag else { return }
        guard !appStore.isSetting else { return }
        hideWindow()
    }
    
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if isHeadlessCLIRuntime {
            // TUI/CLI helper process should not absorb Dock reopen events.
            isTerminating = true
            NSApp.terminate(nil)
            return true
        }
        if isAnimatingWindow {
            // Dock activation can overlap auto-hide. isVisible remains true
            // until orderOut, so treating this as a toggle would queue another
            // hide. Queue a show instead; during fade-in it simply coalesces
            // with the current show and cancels any pending hide.
            showWindow()
        } else if window?.isVisible == true {
            hideWindow()
        } else {
            showWindow()
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopCLIEndpointMonitor()
        ControllerInputManager.shared.stop()
    }
    
    private func isInteractiveView(_ view: NSView?) -> Bool {
        var v = view
        while let cur = v {
            if cur is NSControl || cur is NSTextView || cur is NSScrollView || cur is NSVisualEffectView { return true }
            v = cur.superview
        }
        return false
    }

    @objc private func handleBackgroundClick(_ sender: NSClickGestureRecognizer) {
        guard appStore.openFolder == nil && !appStore.isFolderNameEditing else { return }
        guard let view = sender.view else { return }
        let p = sender.location(in: view)
        if let hit = view.hitTest(p), isInteractiveView(hit) { return }
        hideWindow()
    }

    // MARK: - NSGestureRecognizerDelegate
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        guard let contentView = window?.contentView else { return true }
        let point = contentView.convert(event.locationInWindow, from: nil)
        if let hit = contentView.hitTest(point), isInteractiveView(hit) {
            return false
        }
        return true
    }
}

private func hotKeyEventCallback(eventHandlerCallRef: EventHandlerCallRef?, event: EventRef?, userData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let userData, let event else { return noErr }
    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(event,
                                   EventParamName(kEventParamDirectObject),
                                   EventParamType(typeEventHotKeyID),
                                   nil,
                                   MemoryLayout<EventHotKeyID>.size,
                                   nil,
                                   &hotKeyID)
    if status != noErr {
        return status
    }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue()
    delegate.handleHotKeyEvent(signature: hotKeyID.signature, id: hotKeyID.id)
    return noErr
}

private func fourCharCode(_ string: String) -> FourCharCode {
    var result: UInt32 = 0
    for scalar in string.unicodeScalars.prefix(4) {
        result = (result << 8) | (scalar.value & 0xFF)
    }
    return result
}
