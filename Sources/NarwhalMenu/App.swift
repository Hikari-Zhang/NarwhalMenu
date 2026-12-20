import SwiftUI
import NarwhalCore

@main @MainActor
final class NarwhalApp: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let model = Monitor()
    private let popover = NSPopover()
    private var item: NSStatusItem!
    private var guide: NSPanel?
    private var pluginWindow: NSWindow?

    private func showPlugins() {
        popover.performClose(nil)
        if pluginWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: PluginSettings(model: model)))
            window.title = "鲸港设置"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            NotificationCenter.default.addObserver(self, selector: #selector(settingsClosed),
                name: NSWindow.willCloseNotification, object: window)
            pluginWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        pluginWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func settingsClosed() {
        model.accounts.cancelValidation()
        model.closeSettings()
        pluginWindow = nil
    }
    private var presentationID: UUID?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?

    static func main() {
        if CommandLine.arguments.contains("--check-plugins") {
            let registry = Monitor().accounts.registry
            for spec in registry.manifests {
                print(spec.id, spec.version, spec.ui.tabs.map { $0.title }.joined(separator: ", "))
            }
            return
        }
        let app = NSApplication.shared
        let delegate = NarwhalApp()
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installShortcuts()
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.image = Mark.normalStatus
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel("WhaleDock")
            button.action = #selector(togglePanel)
            button.target = self
        }
        popover.behavior = .transient
        popover.animates = false
        popover.delegate = self
        model.onChange = { [weak self] in self?.updateStatus() }
        model.openBrowser = { [weak self] in self?.startBrowserConnection() }
        model.showPlugins = { [weak self] in self?.showPlugins() }
        model.showQQG = { [weak self] in
            self?.model.addingQQG = true
            self?.showPlugins()
        }
        model.restore()
        updateStatus()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake),
            name: NSWorkspace.didWakeNotification, object: nil)
        if model.mode == .disconnected {
            DispatchQueue.main.async { [weak self] in self?.showPanel() }
        }
    }

    private func installShortcuts() {
        let menu = NSMenu()
        let main = NSMenuItem()
        main.submenu = NSMenu()
        main.submenu?.addItem(withTitle: "退出 WhaleDock", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(main)
        let edit = NSMenuItem()
        let actions = NSMenu(title: "编辑")
        for (name, action, key) in [("剪切", #selector(NSText.cut(_:)), "x"), ("复制", #selector(NSText.copy(_:)), "c"),
                                    ("粘贴", #selector(NSText.paste(_:)), "v"), ("全选", #selector(NSText.selectAll(_:)), "a")] {
            actions.addItem(withTitle: name, action: action, keyEquivalent: key)
        }
        edit.submenu = actions
        menu.addItem(edit)
        NSApp.mainMenu = menu
    }

    private func startBrowserConnection() {
        popover.performClose(nil)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 286, height: 126),
                            styleMask: [.titled, .closable, .nonactivatingPanel, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "WhaleDock"
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = NSHostingView(rootView: ReturnGuide { [weak self] in self?.showPanel() })
        if let screen = item.button?.window?.screen ?? NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameTopLeftPoint(NSPoint(x: frame.maxX - panel.frame.width - 22, y: frame.maxY - 48))
        }
        guide = panel
        panel.orderFrontRegardless()
        guard model.options.enabled, let url = model.manifest.origins["website"].flatMap(URL.init(string:)) else { return }
        NSWorkspace.shared.open(url, configuration: .init()) { [weak panel] _, error in
            if error != nil {
                DispatchQueue.main.async { panel?.title = "请手动打开官网" }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    @objc private func wake() { model.tick() }
    @objc private func togglePanel() {
        if popover.isShown { popover.performClose(nil) } else { showPanel() }
    }
    @objc private func statusItemScreenChanged(_ notification: Notification) {
        showPanel()
    }

    private func showPanel() {
        guard let button = item?.button, let window = button.window else { return }
        pluginWindow?.close()
        // At launch the status item can still be offscreen until AppKit places it.
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeScreenNotification, object: window)
        guard let screen = window.screen else {
            center.addObserver(self, selector: #selector(statusItemScreenChanged(_:)),
                               name: NSWindow.didChangeScreenNotification, object: window)
            return
        }
        if guide != nil {
            guide?.close()
            guide = nil
            model.settings = model.mode != .disconnected
        }
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown {
            Panel.prepare(popover, model: model, visibleHeight: screen.visibleFrame.height)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverWillShow(_ notification: Notification) {
        model.panelOpened()
        guard presentationID == nil else { return }
        // Already queued mouse/focus events must not close a later presentation.
        let id = UUID()
        presentationID = id
        // A click in a nonactivating window need not deactivate our menu bar app.
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            guard let self, self.presentationID == id,
                  self.item.button?.window?.frame.contains(NSEvent.mouseLocation) != true else { return }
            self.dismissPanel()
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            self?.handleLocalClick(event)
            return event
        }
    }

    func popoverDidShow(_ notification: Notification) {
        guard let window = popover.contentViewController?.view.window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(panelResignedKey),
                                               name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func panelResignedKey(_ notification: Notification) {
        // Nonactivating panels can take keyboard focus without switching the active app.
        // Allow AppKit to finish transferring focus to a menu or sheet before deciding.
        guard let id = presentationID, let window = notification.object as? NSWindow else { return }
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, self.presentationID == id, let window,
                  window === self.popover.contentViewController?.view.window,
                  !window.isKeyWindow, NSApp.keyWindow == nil,
                  self.item.button?.window?.frame.contains(NSEvent.mouseLocation) != true else { return }
            self.dismissPanel()
        }
    }

    private func handleLocalClick(_ event: NSEvent) {
        guard let panel = popover.contentViewController?.view.window else { return }
        let anchor = item.button?.window
        if let window = event.window {
            // Leave the status button to togglePanel, and let controls track their own menus.
            guard window !== anchor, window.level < .popUpMenu else { return }
            var owner: NSWindow? = window
            while let current = owner {
                if current === panel { return }
                owner = current.sheetParent ?? current.parent
            }
        } else {
            let point = event.locationInWindow
            guard !panel.frame.contains(point), anchor?.frame.contains(point) != true else { return }
        }
        dismissPanel()
    }

    func applicationDidResignActive(_ notification: Notification) {
        dismissPanel()
    }

    private func dismissPanel() {
        guard presentationID != nil, popover.isShown, NSApp.modalWindow == nil,
              popover.contentViewController?.view.window?.attachedSheet == nil else { return }
        popover.close()
    }

    func popoverWillClose(_ notification: Notification) {
        presentationID = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
        outsideClickMonitor = nil
        localClickMonitor = nil
        model.panelClosed()
    }

    private func updateStatus() {
        guard let button = item?.button else { return }
        Self.updateStatus(button, model: model)
    }

    static func updateStatus(_ button: NSStatusBarButton, model: Monitor) {
        let dimmed = model.hasOthers ? !model.primaryFresh && !model.connections.contains(where: { $0.current })
            && model.connections.allSatisfy { $0.error != nil || $0.snapshot != nil }
            : model.mode != .demo && (model.failure != nil || model.stale)
        let title: String
        let hint: String
        if model.mode == .demo {
            title = ""
            hint = "演示模式"
        } else if model.hasOthers {
            let failed = model.connections.filter { !$0.current }.count + (model.mode == .live && !model.primaryFresh ? 1 : 0)
            title = dimmed ? "" : (model.aggregateIssues > 0 ? " \(model.aggregateIssues)" : "") + (failed > 0 ? " ·" : "")
            hint = "\(model.aggregateRunning) / \(model.aggregateCount) 运行中，\(failed) 个账号未同步"
        } else if dimmed {
            title = ""
            hint = model.failure?.message ?? "数据已过期"
        } else if model.mode == .live && model.snapshot == nil {
            title = ""
            hint = model.busy ? "正在同步…" : "打开查看最新状态"
        } else if model.snapshot != nil {
            title = model.issues > 0 ? " \(model.issues)" : ""
            hint = "\(model.running) / \(model.all.count) 运行中，\(model.issues) 台待处理"
        } else {
            title = ""
            hint = model.options.enabled ? (model.busy ? "正在同步…" : "连接" + model.manifest.displayName) : "未启用服务商插件"
        }
        button.title = title
        // Swap template images so the menu bar redraws even when the title stays empty.
        let icon = dimmed ? Mark.dimmedStatus : Mark.normalStatus
        if button.image !== icon {
            button.image = icon
            button.needsDisplay = true
        }
        button.setAccessibilityHelp(hint)
        button.toolTip = "WhaleDock（鲸港）· " + hint + (model.snapshot.map { "\n更新于 " + $0.fetched.formatted() } ?? "")
    }
}


private struct ReturnGuide: View {
    let done: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label("在官网选择 Google 登录", systemImage: "safari").font(.headline)
            Text("已登录可直接进入「账号设置」。复制已有的 API 密钥后，回到应用粘贴。")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button(action: done) {
                Text("返回 WhaleDock").frame(maxWidth: .infinity)
            }.controlSize(.large).buttonStyle(.borderedProminent).tint(ocean)
        }.padding(14).frame(width: 286, height: 126)
    }
}
