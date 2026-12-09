import SwiftUI
import AppKit
import Combine

@main
struct CDPlayerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var colimaManager: ColimaManager!
    private var dockerManager: DockerManager!
    private var cancellables = Set<AnyCancellable>()

    /// One persistent menu whose items are rebuilt in place, so an open menu updates live.
    private let statusMenu = NSMenu()
    /// Fingerprint of the last built menu, to skip rebuilds that change nothing
    /// (a rebuild closes any open submenu).
    private var lastMenuSignature = ""

    /// When we started waiting for docker to come up after Colima became active
    private var dockerWaitStart: Date?
    /// After this long, "Waiting for Docker…" turns into "Docker Not Responding"
    private let dockerWaitTimeout: TimeInterval = 120

    func applicationDidFinishLaunching(_ notification: Notification) {
        colimaManager = ColimaManager()
        dockerManager = DockerManager()

        setupStatusItem()
        setupMenu()

        // DispatchQueue.main (unlike RunLoop.main) is also serviced while a menu is open.
        // @Published fires in willSet, so we hop async to read the new values.
        colimaManager.$instances
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateStatusIcon()
                self?.stateChanged()
            }
            .store(in: &cancellables)

        Publishers.MergeMany(
            colimaManager.$configuredUser.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$containers.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$pinnedContainerIds.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$unavailableReason.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$isAvailable.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$hasCompletedFirstPoll.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$pendingActions.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$actionErrors.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$startupStage.map { _ in () }.eraseToAnyPublisher(),
            dockerManager.$containerStartup.map { _ in () }.eraseToAnyPublisher(),
            ProgressClock.shared.$frame.map { _ in () }.eraseToAnyPublisher()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] in self?.stateChanged() }
        .store(in: &cancellables)
    }

    // MARK: - Docker wait state

    private var dockerIsUp: Bool {
        dockerManager.isAvailable || !dockerManager.containers.isEmpty
    }

    /// Colima is up or coming up, so docker should appear at some point
    private var colimaIsActive: Bool {
        colimaManager.instances.contains { $0.status.isRunning || $0.status.isStarting }
    }

    private func stateChanged() {
        updateDockerWaitState()
        // Animate only while a container action, a Colima start/stop, or the wait for
        // docker is in progress. Each frame rebuilds the menu (in place), which also
        // updates the elapsed seconds of "Waiting for Docker…".
        let busy = !dockerManager.pendingActions.isEmpty
            || colimaManager.instances.contains { $0.status.isTransitioning }
            || isWaitingForDockerWithinTimeout
            || dockerManager.containerStartup != nil
        ProgressClock.shared.setActive(busy)
        setupMenu()
    }

    private func updateDockerWaitState() {
        let waiting = dockerManager.hasCompletedFirstPoll
            && colimaIsActive
            && !dockerIsUp
            && dockerManager.unavailableReason != .permissionDenied
        if waiting && dockerWaitStart == nil {
            dockerWaitStart = Date()
            // Also covers Colima started outside the app: poll fast until docker answers
            dockerManager.expectAvailable(within: dockerWaitTimeout)
        } else if !waiting && dockerWaitStart != nil {
            dockerWaitStart = nil
        }
    }

    private var isWaitingForDockerWithinTimeout: Bool {
        guard let start = dockerWaitStart else { return false }
        return Date().timeIntervalSince(start) < dockerWaitTimeout
    }

    private func waitingTitle(_ elapsed: Int) -> String {
        let phase: String
        switch dockerManager.startupStage {
        case .engine: phase = "Starting Docker engine…"
        case .vm: phase = "Booting VM…"
        case .colima: phase = "Starting Colima…"
        case nil:
            let starting = colimaManager.instances.contains { $0.status.isStarting }
            phase = starting ? "Starting Colima…" : "Waiting for Docker…"
        }
        return "\(ProgressClock.shared.symbol) \(phase) (\(elapsed)s)"
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === statusMenu else { return }
        // Fresh data the moment the user looks
        colimaManager.refreshStatus()
        dockerManager.refresh()
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusMenu.autoenablesItems = false
        statusMenu.delegate = self
        statusItem.menu = statusMenu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem.button else { return }

        // let hasTransitioning = colimaManager.instances.contains { $0.status.isTransitioning }
        let hasStopping = colimaManager.instances.contains { $0.status.isStopping }
        let hasRunning = colimaManager.hasRunningInstance

        let symbolName: String
        let accessibilityLabel: String

        /* if hasTransitioning { // Half-filled icon
            // symbolName = "hare"  // Indicates activity
            symbolName = "circle.grid.2x2.fill"  // Indicates activity
            accessibilityLabel = "Colima Busy"
        } else */ 
        if hasRunning || hasStopping  {
            // symbolName = "hare.fill"
            // symbolName = "circle.grid.2x2.fill"
            symbolName = "smallcircle.fill.circle.fill"
            accessibilityLabel = "Colima Running"
        } else {
            // symbolName = "hare"
            // symbolName = "circle.grid.2x2"
            symbolName = "smallcircle.circle"
            accessibilityLabel = "Colima Stopped"
        }

        if let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: accessibilityLabel) {
            image.isTemplate = true
            button.image = image
        }
    }

    private func setupMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false

        // // ── Colima Section ──
        // let colimaHeader = NSMenuItem(title: "── Colima ──", action: nil, keyEquivalent: "")
        // colimaHeader.isEnabled = false
        // menu.addItem(colimaHeader)

        if colimaManager.instances.isEmpty {
            let noInstancesItem = NSMenuItem(title: "No Colima instances found", action: nil, keyEquivalent: "")
            noInstancesItem.isEnabled = false
            menu.addItem(noInstancesItem)
        } else if colimaManager.hasOnlyDefaultProfile {
            let instance = colimaManager.instances[0]

            // Header with instance name and status icon
            let statusIcon = instance.status.isTransitioning ? ProgressClock.shared.symbol : (instance.status.isRunning ? "●" : "○")
            let headerItem = NSMenuItem(title: "\(statusIcon) Colima (\(instance.name))", action: nil, keyEquivalent: "")
            headerItem.isEnabled = false
            menu.addItem(headerItem)

            for line in instance.statusLines {
                let item = NSMenuItem(title: "    \(line)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }

            menu.addItem(NSMenuItem.separator())

            if instance.status.isTransitioning {
                let actionItem = NSMenuItem(title: instance.status == .starting ? "Starting..." : "Stopping...", action: nil, keyEquivalent: "")
                actionItem.isEnabled = false
                menu.addItem(actionItem)
            } else if instance.status.isStopped {
                let startItem = NSMenuItem(title: "Start Colima", action: #selector(startInstance(_:)), keyEquivalent: "s")
                startItem.target = self
                startItem.representedObject = instance.name
                menu.addItem(startItem)
            } else if instance.status.isRunning {
                let stopItem = NSMenuItem(title: "Stop Colima", action: #selector(stopInstance(_:)), keyEquivalent: "s")
                stopItem.target = self
                stopItem.representedObject = instance.name
                menu.addItem(stopItem)
            }
        } else {
            for instance in colimaManager.instances {
                let instanceMenu = NSMenu()
                instanceMenu.autoenablesItems = false

                for line in instance.statusLines {
                    let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    instanceMenu.addItem(item)
                }

                instanceMenu.addItem(NSMenuItem.separator())

                if instance.status.isTransitioning {
                    let actionItem = NSMenuItem(title: instance.status == .starting ? "Starting..." : "Stopping...", action: nil, keyEquivalent: "")
                    actionItem.isEnabled = false
                    instanceMenu.addItem(actionItem)
                } else if instance.status.isStopped {
                    let startItem = NSMenuItem(title: "Start", action: #selector(startInstance(_:)), keyEquivalent: "")
                    startItem.target = self
                    startItem.representedObject = instance.name
                    instanceMenu.addItem(startItem)
                } else if instance.status.isRunning {
                    let stopItem = NSMenuItem(title: "Stop", action: #selector(stopInstance(_:)), keyEquivalent: "")
                    stopItem.target = self
                    stopItem.representedObject = instance.name
                    instanceMenu.addItem(stopItem)
                }

                let statusIcon: String
                if instance.status.isTransitioning {
                    statusIcon = ProgressClock.shared.symbol
                } else if instance.status.isRunning {
                    statusIcon = "●"
                } else {
                    statusIcon = "○"
                }
                let instanceItem = NSMenuItem(title: "\(statusIcon) Colima (\(instance.name))", action: nil, keyEquivalent: "")
                instanceItem.identifier = NSUserInterfaceItemIdentifier("colima:\(instance.name)")
                instanceItem.submenu = instanceMenu
                menu.addItem(instanceItem)
            }
        }

        // // ── Docker Section ──
        menu.addItem(NSMenuItem.separator())
        // let dockerHeader = NSMenuItem(title: "── Docker ──", action: nil, keyEquivalent: "")
        // dockerHeader.isEnabled = false
        // menu.addItem(dockerHeader)

        if !dockerManager.hasCompletedFirstPoll {
            let item = NSMenuItem(title: "Checking Docker…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else if !dockerIsUp {
            let reason = dockerManager.unavailableReason
            if reason == .permissionDenied {
                let item = NSMenuItem(title: "Docker: Permission Denied...", action: #selector(runDockerDiagnostics), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            } else if let waitStart = dockerWaitStart {
                let elapsed = Int(Date().timeIntervalSince(waitStart))
                if Double(elapsed) < dockerWaitTimeout {
                    let item = NSMenuItem(title: waitingTitle(elapsed), action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    menu.addItem(item)
                } else {
                    // Remote user: diagnostics can explain socket issues. Local: just retry.
                    let action = colimaManager.needsSudo ? #selector(runDockerDiagnostics) : #selector(retryDocker)
                    let item = NSMenuItem(title: "Docker Not Responding — \(colimaManager.needsSudo ? "Diagnose" : "Retry")…", action: action, keyEquivalent: "")
                    item.target = self
                    menu.addItem(item)
                }
            } else if reason == .daemonNotRunning || reason == .socketNotFound || !colimaIsActive {
                let item = NSMenuItem(title: "Docker Unavailable (Colima Not Running)", action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            } else {
                let unavailable = NSMenuItem(title: "Docker Unavailable", action: nil, keyEquivalent: "")
                unavailable.isEnabled = false
                menu.addItem(unavailable)
            }
        } else {
            // Containers coming back up after Colima start
            if let progress = dockerManager.containerStartup {
                let item = NSMenuItem(
                    title: "\(ProgressClock.shared.symbol) Starting containers… \(progress.running)/\(progress.total)",
                    action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }

            let pinned = dockerManager.pinnedContainers
            if pinned.isEmpty {
                let noPinned = NSMenuItem(title: "No Pinned Containers", action: nil, keyEquivalent: "")
                noPinned.isEnabled = false
                menu.addItem(noPinned)
            } else {
                for container in pinned {
                    let submenu = NSMenu()
                    submenu.autoenablesItems = false

                    // Info items
                    let imageItem = NSMenuItem(title: "Image: \(container.image)", action: nil, keyEquivalent: "")
                    imageItem.isEnabled = false
                    submenu.addItem(imageItem)

                    let statusItem = NSMenuItem(title: container.statusText, action: nil, keyEquivalent: "")
                    statusItem.isEnabled = false
                    submenu.addItem(statusItem)

                    // Last action failed: short note, full docker output as tooltip
                    if let error = dockerManager.actionErrors[container.id] {
                        let errorItem = NSMenuItem(title: "⚠︎ \(error.message)", action: nil, keyEquivalent: "")
                        errorItem.isEnabled = false
                        errorItem.toolTip = error.detail.isEmpty ? nil : error.detail
                        submenu.addItem(errorItem)
                    }

                    let parsedPorts = DockerContainer.parsePorts(container.ports)
                    if !parsedPorts.isEmpty {
                        if parsedPorts.count <= 3 {
                            let portsStr = parsedPorts.joined(separator: ", ")
                            let portsItem = NSMenuItem(title: "Ports: \(portsStr)", action: nil, keyEquivalent: "")
                            portsItem.isEnabled = false
                            submenu.addItem(portsItem)
                        } else {
                            let portsHeader = NSMenuItem(title: "Ports:", action: nil, keyEquivalent: "")
                            portsHeader.isEnabled = false
                            submenu.addItem(portsHeader)
                            for port in parsedPorts {
                                let portItem = NSMenuItem(title: "    \(port)", action: nil, keyEquivalent: "")
                                portItem.isEnabled = false
                                submenu.addItem(portItem)
                            }
                        }
                    }

                    submenu.addItem(NSMenuItem.separator())

                    // Actions based on state (or a placeholder while an action is in progress)
                    let pending = dockerManager.pendingActions[container.id]
                    if let pending {
                        let item = NSMenuItem(title: pending.label, action: nil, keyEquivalent: "")
                        item.isEnabled = false
                        submenu.addItem(item)
                    } else {
                        switch container.status {
                        case .running:
                            let stop = NSMenuItem(title: "Stop", action: #selector(dockerStopContainer(_:)), keyEquivalent: "")
                            stop.target = self
                            stop.representedObject = container.id
                            if let img = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop") { stop.image = img }
                            submenu.addItem(stop)
    
                            let pause = NSMenuItem(title: "Pause", action: #selector(dockerPauseContainer(_:)), keyEquivalent: "")
                            pause.target = self
                            pause.representedObject = container.id
                            if let img = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "Pause") { pause.image = img }
                            submenu.addItem(pause)
                        case .paused:
                            let unpause = NSMenuItem(title: "Unpause", action: #selector(dockerUnpauseContainer(_:)), keyEquivalent: "")
                            unpause.target = self
                            unpause.representedObject = container.id
                            if let img = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Unpause") { unpause.image = img }
                            submenu.addItem(unpause)
    
                            let stop = NSMenuItem(title: "Stop", action: #selector(dockerStopContainer(_:)), keyEquivalent: "")
                            stop.target = self
                            stop.representedObject = container.id
                            if let img = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "Stop") { stop.image = img }
                            submenu.addItem(stop)
                        case .exited, .created, .other:
                            let start = NSMenuItem(title: "Start", action: #selector(dockerStartContainer(_:)), keyEquivalent: "")
                            start.target = self
                            start.representedObject = container.id
                            if let img = NSImage(systemSymbolName: "play.fill", accessibilityDescription: "Start") { start.image = img }
                            submenu.addItem(start)
                        }
                    }

                    submenu.addItem(NSMenuItem.separator())

                    let idItem = NSMenuItem(title: "Copy \(container.shortId)", action: #selector(dockerCopyContainerId(_:)), keyEquivalent: "")
                    if let img = NSImage(systemSymbolName: "grid.circle", accessibilityDescription: "Copy ID") {
                        idItem.image = img
                    }
                    idItem.target = self
                    idItem.representedObject = container.id
                    submenu.addItem(idItem)

                    let unpin = NSMenuItem(title: "Unpin", action: #selector(dockerUnpinContainer(_:)), keyEquivalent: "")
                    unpin.target = self
                    unpin.representedObject = container.id
                    if let img = NSImage(systemSymbolName: "pin", accessibilityDescription: "Unpin") { unpin.image = img }
                    submenu.addItem(unpin)

                    let icon = pending != nil ? ProgressClock.shared.symbol : container.status.icon
                    let label = "\(icon) \(container.displayLabel)"
                    let containerItem = NSMenuItem(title: label, action: nil, keyEquivalent: "")
                    containerItem.identifier = NSUserInterfaceItemIdentifier("container:\(container.name)")
                    containerItem.submenu = submenu
                    menu.addItem(containerItem)
                }
            }

            let totalCount = dockerManager.containers.count
            let totalRunning = dockerManager.containers.filter { $0.status == .running }.count
            let allTitle: String
            if totalRunning > 0 {
                allTitle = "All Containers... (\(totalRunning) of \(totalCount) running)"
            } else {
                allTitle = "All Containers... (\(totalCount))"
            }
            let allContainers = NSMenuItem(title: allTitle, action: #selector(showAllContainers), keyEquivalent: "")
            allContainers.target = self
            menu.addItem(allContainers)
        }

        menu.addItem(NSMenuItem.separator())

        // Refresh
        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(refreshStatus), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        // Set User
        let userLabel = colimaManager.configuredUser.map { "Change User (\($0))" } ?? "Change User"
        let setUserItem = NSMenuItem(title: userLabel, action: #selector(setColimaUser), keyEquivalent: "")
        setUserItem.target = self
        menu.addItem(setUserItem)

        menu.addItem(NSMenuItem.separator())

        // Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        applyMenu(menu)
    }

    /// Move freshly built items into the persistent status menu, but only if something changed.
    private func applyMenu(_ built: NSMenu) {
        let signature = Self.signature(of: built)
        guard signature != lastMenuSignature else { return }
        lastMenuSignature = signature
        Self.sync(statusMenu, from: built)
    }

    /// Bring `target` (possibly open on screen) in line with `built`.
    /// If the layout matches, existing items are updated in place, so open submenus
    /// stay open and update live. Otherwise this menu's items are replaced — at the top
    /// level that closes an open submenu; inside a submenu the submenu itself stays open.
    private static func sync(_ target: NSMenu, from built: NSMenu) {
        guard layoutMatches(target, built) else {
            let items = built.items
            built.removeAllItems()
            target.removeAllItems()
            for item in items { target.addItem(item) }
            return
        }
        for (t, b) in zip(target.items, built.items) {
            if t.title != b.title { t.title = b.title }
            if t.isEnabled != b.isEnabled { t.isEnabled = b.isEnabled }
            if t.image !== b.image { t.image = b.image }
            if t.action != b.action { t.action = b.action }
            if t.target !== b.target { t.target = b.target }
            if t.keyEquivalent != b.keyEquivalent { t.keyEquivalent = b.keyEquivalent }
            if t.toolTip != b.toolTip { t.toolTip = b.toolTip }
            if t.state != b.state { t.state = b.state }
            t.representedObject = b.representedObject
            if let ts = t.submenu, let bs = b.submenu {
                sync(ts, from: bs)
            }
        }
    }

    /// Same number of items, and position by position the same kind (separator / submenu)
    /// and identity (e.g. which container a row belongs to).
    private static func layoutMatches(_ a: NSMenu, _ b: NSMenu) -> Bool {
        guard a.items.count == b.items.count else { return false }
        return zip(a.items, b.items).allSatisfy { x, y in
            x.isSeparatorItem == y.isSeparatorItem
                && (x.submenu != nil) == (y.submenu != nil)
                && x.identifier == y.identifier
        }
    }

    private static func signature(of menu: NSMenu) -> String {
        menu.items.map { item in
            var s = "\(item.title)|\(item.isEnabled)|\(item.isSeparatorItem)|\(String(describing: item.representedObject))"
            if let sub = item.submenu { s += "{\(signature(of: sub))}" }
            return s
        }.joined(separator: "\n")
    }

    // MARK: - Colima Actions

    @objc private func setColimaUser() {
        let alert = NSAlert()
        alert.messageText = "Change Colima User"
        alert.informativeText = "Enter the username whose colima.yaml configuration should be used (leave blank for current user):"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        textField.stringValue = colimaManager.configuredUser ?? ""
        textField.placeholderString = ProcessInfo.processInfo.userName
        alert.accessoryView = textField

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let user = textField.stringValue.trimmingCharacters(in: .whitespaces)
            if let error = colimaManager.setColimaUser(user.isEmpty ? nil : user) {
                let errorAlert = NSAlert()
                errorAlert.messageText = "Invalid User"
                errorAlert.informativeText = error
                errorAlert.alertStyle = .warning
                errorAlert.addButton(withTitle: "OK")
                errorAlert.runModal()
            } else {
                dockerManager.updateConfiguredUser(user.isEmpty ? nil : user)
            }
        }
    }

    @objc private func startInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        colimaManager.start(profile: profile)
        // VM boot can take well over 30 s; poll docker fast until it answers
        dockerManager.expectAvailable(within: 180)
    }

    @objc private func stopInstance(_ sender: NSMenuItem) {
        guard let profile = sender.representedObject as? String else { return }
        colimaManager.stop(profile: profile)
        dockerManager.expectUnavailable(within: 60)
    }

    @objc private func refreshStatus() {
        colimaManager.refreshStatus()
        dockerManager.refresh()
    }

    @objc private func retryDocker() {
        // Restart the wait clock (which also polls fast again and resumes the animation)
        dockerWaitStart = nil
        stateChanged()
    }

    @objc private func runDockerDiagnostics() {
        let (title, message) = dockerManager.runDiagnostics()
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: - Docker Actions

    @objc private func dockerStartContainer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockerManager.startContainer(id)
    }

    @objc private func dockerCopyContainerId(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
    }

    @objc private func dockerStopContainer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockerManager.stopContainer(id)
    }

    @objc private func dockerPauseContainer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockerManager.pauseContainer(id)
    }

    @objc private func dockerUnpauseContainer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockerManager.unpauseContainer(id)
    }

    @objc private func dockerUnpinContainer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        dockerManager.unpin(id)
    }

    @objc private func showAllContainers() {
        ContainerWindowController.shared.show(dockerManager: dockerManager)
    }

    @objc private func quitApp() {
        ContainerWindowController.shared.cleanup()
        // Close all remaining windows so terminate isn't blocked
        for w in NSApp.windows {
            w.close()
        }
        NSApplication.shared.terminate(nil)
    }
}
