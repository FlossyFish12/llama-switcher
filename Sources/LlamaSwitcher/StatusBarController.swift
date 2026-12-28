import AppKit
import LlamaSwitcherCore
import Observation
import SwiftUI

@MainActor
final class StatusBarController: NSObject, NSPopoverDelegate, NSMenuDelegate {
    private let store: SwitcherStore
    private let hoverState = ModelHoverState()
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var observationTask: Task<Void, Never>?

    init(store: SwitcherStore) {
        self.store = store
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        super.init()

        configurePopover()
        configureStatusButton()
        updateStatusButton()
        startObservingStore()
    }

    func tearDown() {
        observationTask?.cancel()
        observationTask = nil
        removeEventMonitors()
        if popover.isShown {
            popover.performClose(nil)
        }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    private func configurePopover() {
        popover.behavior = .applicationDefined
        popover.animates = true
        popover.delegate = self

        let rootView = PopoverRootView(
            store: store,
            hoverState: hoverState,
            onOpenWebUI: { [weak self] in self?.openWebUI() },
            onEditConfig: { [weak self] in self?.openConfig() },
            onOpenLogs: { [weak self] in self?.openLogs() },
            onQuit: { [weak self] in self?.quitApp() }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.intrinsicContentSize]
        popover.contentViewController = hostingController
    }

    private func configureStatusButton() {
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusButtonClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        button.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    }

    private func startObservingStore() {
        observationTask?.cancel()
        observationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await withCheckedContinuation { continuation in
                    withObservationTracking {
                        _ = self.store.menuBarPresentation
                    } onChange: {
                        continuation.resume()
                    }
                }
                guard !Task.isCancelled else { return }
                self.updateStatusButton()
            }
        }
    }

    private func updateStatusButton() {
        guard let button = statusItem.button else { return }
        let presentation = store.menuBarPresentation

        let symbolConfig = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(
            systemSymbolName: presentation.symbolName,
            accessibilityDescription: presentation.tooltip
        )?.withSymbolConfiguration(symbolConfig)
        image?.isTemplate = true
        button.image = image

        if let title = presentation.shortTitle, !title.isEmpty {
            button.title = " " + title
            button.imagePosition = .imageLeading
        } else {
            button.title = ""
            button.imagePosition = .imageOnly
        }
        button.toolTip = presentation.tooltip
    }

    @objc private func handleStatusButtonClick(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            togglePopover(sender)
            return
        }

        let isRightClick = event.type == .rightMouseUp
            || (event.type == .leftMouseUp && event.modifierFlags.contains(.control))

        if isRightClick {
            if popover.isShown {
                popover.performClose(sender)
            }
            showQuickMenu(from: sender)
        } else {
            togglePopover(sender)
        }
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        switch PopoverTogglePolicy.actionOnStatusButtonLeftClick(isPopoverShown: popover.isShown) {
        case .close:
            popover.performClose(sender)
        case .open:
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            store.setPopoverVisible(true)
            installEventMonitors()
        }
    }

    private func showQuickMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        let pauseTitle = store.pauseState.paused ? "Resume Inference" : "Pause Inference"
        let pauseItem = menu.addItem(withTitle: pauseTitle, action: #selector(menuTogglePause), keyEquivalent: "")
        pauseItem.target = self
        pauseItem.isEnabled = store.canTogglePause

        if let llm = store.activeLLMModel {
            let unloadLLM = menu.addItem(
                withTitle: "Unload \(llm.shortBarLabel)",
                action: #selector(menuUnloadActiveLLM),
                keyEquivalent: ""
            )
            unloadLLM.target = self
            unloadLLM.isEnabled = store.canUnloadModels

            if !store.activeEmbeddingModels.isEmpty {
                let unloadAll = menu.addItem(
                    withTitle: "Unload All Local Models",
                    action: #selector(menuUnloadActive),
                    keyEquivalent: ""
                )
                unloadAll.target = self
                unloadAll.isEnabled = store.canUnloadModels
            }
        } else if !store.activeEmbeddingModels.isEmpty {
            let unloadEmb = menu.addItem(
                withTitle: "Unload Embeddings",
                action: #selector(menuUnloadActive),
                keyEquivalent: ""
            )
            unloadEmb.target = self
            unloadEmb.isEnabled = store.canUnloadModels
        } else {
            let unloadItem = menu.addItem(
                withTitle: "Unload Active Model",
                action: #selector(menuUnloadActive),
                keyEquivalent: ""
            )
            unloadItem.target = self
            unloadItem.isEnabled = false
        }

        menu.addItem(.separator())

        let labelItem = menu.addItem(
            withTitle: "Show Model Name in Menu Bar",
            action: #selector(menuToggleBarLabel),
            keyEquivalent: ""
        )
        labelItem.target = self
        labelItem.state = store.showMenuBarLabel ? .on : .off

        let webItem = menu.addItem(withTitle: "Open llama-swap Web UI", action: #selector(menuOpenWebUI), keyEquivalent: "")
        webItem.target = self

        menu.addItem(.separator())

        let quitItem = menu.addItem(withTitle: "Quit LlamaSwitcher", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self

        statusItem.menu = menu
        button.performClick(nil)
    }

    func menuDidClose(_ menu: NSMenu) {
        statusItem.menu = nil
    }

    func popoverDidClose(_ notification: Notification) {
        removeEventMonitors()
        hoverState.hoveredModelID = nil
        store.setPopoverVisible(false)
    }

    private func installEventMonitors() {
        removeEventMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            let eventWindow = event.window
            let popoverWindow = self.popover.contentViewController?.view.window
            let statusWindow = self.statusItem.button?.window
            let isInsidePopover = eventWindow != nil && eventWindow === popoverWindow
            let isInsideStatus = eventWindow != nil && eventWindow === statusWindow
            if PopoverTogglePolicy.shouldDismissOnLocalMouseDown(
                isPopoverShown: self.popover.isShown,
                isInsidePopover: isInsidePopover,
                isInsideStatusButton: isInsideStatus
            ) {
                self.popover.performClose(nil)
            }
            return event
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, let self, self.popover.isShown {
                self.popover.performClose(nil)
                return nil
            }
            return event
        }
        resignActiveObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: NSApp,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.popover.isShown else { return }
                self.popover.performClose(nil)
            }
        }
    }

    private func removeEventMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let resignActiveObserver {
            NotificationCenter.default.removeObserver(resignActiveObserver)
            self.resignActiveObserver = nil
        }
    }

    private func openWebUI() {
        popover.performClose(nil)
        if let url = URL(string: "/ui/#/models", relativeTo: store.baseURL) {
            NSWorkspace.shared.open(url.absoluteURL)
        }
    }

    private func openConfig() {
        popover.performClose(nil)
        let configURL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".config/llama-swap/config.yaml")
        if FileManager.default.fileExists(atPath: configURL.path) {
            NSWorkspace.shared.open(configURL)
        } else {
            NSWorkspace.shared.open(configURL.deletingLastPathComponent())
        }
    }

    private func openLogs() {
        popover.performClose(nil)
        let stateDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/state/llama-swap")
        let logFile = stateDir.appending(path: "llama-swap.log")
        if FileManager.default.fileExists(atPath: logFile.path) {
            NSWorkspace.shared.open(logFile)
        } else {
            NSWorkspace.shared.open(stateDir)
        }
    }

    private func quitApp() {
        popover.performClose(nil)
        NSApp.terminate(nil)
    }

    @objc private func menuTogglePause() { store.togglePause() }
    @objc private func menuUnloadActiveLLM() {
        if let llm = store.activeLLMModel {
            store.unloadModel(llm.id)
        }
    }
    @objc private func menuUnloadActive() { store.unloadActive() }
    @objc private func menuToggleBarLabel() { store.toggleMenuBarLabel() }
    @objc private func menuOpenWebUI() { openWebUI() }
    @objc private func menuQuit() { quitApp() }
}
