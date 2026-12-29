import AgwebCore
import AppKit
import SwiftUI
import WebKit

/// One window for every agent: a sidebar of workspaces and their tabs, and a content area where all web views
/// sit stacked in the same frame, the displayed tab on top and the dashboard above them all. Which tabs are
/// shown to WebKit is Visibility.swift's business.
@MainActor
final class MainWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    let model: BrowserModel
    let urlField = AddressField()
    let container = NSView()
    lazy var findBar = FindBar(webView: { [weak self] in self?.model.displayedTab?.webView }, close: { [weak self] in self?.closeFind() })
    var findOpen = false
    /// The address field's narrowest width; less while the find field shares the toolbar.
    var urlMinWidth: NSLayoutConstraint?
    var findTabID: Int?
    private lazy var dashboard = NSHostingView(rootView: DashboardView(model: model))
    let dashboardButton = NSButton()
    /// The toolbar's key and the logins it shows (Autofill.swift).
    let autofillButton = NSButton()
    lazy var autofillPopover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        return popover
    }()
    private let placeholder = NSTextField(labelWithString: "No tabs yet.\nAgents: agweb -w <task> open <url>    You: ⌘T")

    init(model: BrowserModel) {
        self.model = model
        placeholder.alignment = .center
        placeholder.textColor = .secondaryLabelColor
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        container.clipsToBounds = true
        container.addSubview(placeholder)
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])

        let split = NSSplitViewController()
        let sidebar = NSSplitViewItem(sidebarWithViewController: NSHostingController(rootView: SidebarView(model: model)))
        sidebar.minimumThickness = 200
        sidebar.maximumThickness = 380
        let content = NSViewController()
        content.view = container
        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(NSSplitViewItem(viewController: content))

        window = AgentWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        window.contentViewController = split
        window.title = "Agweb"
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        // Workspaces restore themselves; AppKit's own restore would also reopen a quit test instance's window.
        window.isRestorable = false
        window.setContentSize(NSSize(width: 1280, height: 820))
        window.center()
        super.init()
        (window as? AgentWindow)?.onSideButton = { [weak self] forward in forward ? self?.goForward(nil) : self?.goBack(nil) }
        window.delegate = self
        installToolbar()
        trackPointer()
        // After the toolbar so it can't shift the frame. Not `setFrameAutosaveName`: AppKit drops a frame saved on a
        // secondary display whose visible height has since changed by a point, and recenters on the main one.
        if let saved = Settings.store.string(forKey: Self.frameKey).map(NSRectFromString),
           saved.width >= 400, NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            window.setFrame(saved, display: false)
        }
    }

    private static let frameKey = "agwebMainFrame"

    private func saveFrame() { Settings.store.set(NSStringFromRect(window.frame), forKey: Self.frameKey) }
    func windowDidMove(_ notification: Notification) { saveFrame() }
    func windowDidResize(_ notification: Notification) { saveFrame() }

    /// Closed (ordered out) or minimized windows don't render, so snapshots and recordings get nothing.
    static func isRendering(_ window: NSWindow) -> Bool { window.isVisible && !window.isMiniaturized }
    static let notRendering = "the window is closed or minimized, so pages are not rendering; run: agweb show"

    /// Puts the window on screen behind everything else, so it appears in the window list without
    /// covering or activating anything.
    func showQuietly() {
        if !window.isVisible { window.orderBack(nil) }
    }

    /// Each web view sits in an opaque host filling the content area, so a tab resized smaller doesn't show the
    /// tabs stacked under it.
    func add(_ webView: WKWebView) {
        let host = NSView(frame: container.bounds)
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        host.clipsToBounds = true
        webView.frame = host.bounds
        webView.autoresizingMask = [.width, .height]
        host.addSubview(webView)
        container.addSubview(host, positioned: .above, relativeTo: placeholder)
    }

    private static let askBar = NSUserInterfaceItemIdentifier("ask")

    /// `ask`'s bar, floating over the bottom of the tab so it hides little of the page.
    func showAsk(on webView: WKWebView, message: String, done: @escaping () -> Void) {
        guard let host = webView.superview else { return }
        hideAsk(on: webView)
        // The key only where there is a vault to open.
        let autofill: (() -> Void)? = Vault.cli == nil ? nil : { [weak self] in self?.showAutofill(nil) }
        let bar = NSHostingView(rootView: AskBar(message: message, autofill: autofill, done: done))
        bar.identifier = Self.askBar
        let width = min(bar.fittingSize.width, host.bounds.width - 32)
        bar.frame = NSRect(x: (host.bounds.width - width) / 2, y: 16, width: width, height: bar.fittingSize.height)
        bar.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        host.addSubview(bar)
    }

    func hideAsk(on webView: WKWebView) {
        webView.superview?.subviews.filter { $0.identifier == Self.askBar }.forEach { $0.removeFromSuperview() }
    }

    /// Over every tab; the tabs underneath are hidden while it shows.
    func showDashboard(_ open: Bool) {
        dashboardButton.state = open ? .on : .off
        // Removed, not hidden: a hidden NSHostingView still takes clicks, passing the page mouse-downs but no
        // mouse-ups, which leaves WebKit holding the button until a restart.
        guard open else { return dashboard.removeFromSuperview() }
        dashboard.frame = container.bounds
        dashboard.autoresizingMask = [.width, .height]
        container.addSubview(dashboard, positioned: .above, relativeTo: nil)
    }

    // MARK: Live dashboard tiles

    /// Where each on-screen tile's page goes, in the dashboard's coordinates (top-left origin), as DashboardView lays
    /// them out; a tile scrolled out of the lazy grid has none.
    var tileFrames: [Int: CGRect] = [:]
    /// A tiled web view's own frame and resizing, put back when it leaves its tile; its presence means tiled.
    private var untiled: [ObjectIdentifier: (frame: NSRect, mask: NSView.AutoresizingMask)] = [:]
    /// Tabs kept out of their tile for now (`fullSize`).
    private var heldFullSize: Set<ObjectIdentifier> = []

    /// Out of its dashboard tile while `body` sizes or measures the view (resize, a full-page screenshot), then back.
    func fullSize<T>(_ id: Int, _ webView: WKWebView, _ body: () async throws -> T) async rethrows -> T {
        let key = ObjectIdentifier(webView)
        heldFullSize.insert(key)
        placeTiles([(id, webView)])
        defer {
            heldFullSize.remove(key)
            placeTiles([(id, webView)])
        }
        return try await body()
    }

    /// With the dashboard open, each shown tab whose tile is on screen is drawn in that tile, live: its host takes the
    /// tile's frame above the dashboard, and WebKit's view scale keeps the page laid out at its usual size, drawn
    /// small. The tile has the content area's proportions, so the page's viewport doesn't change at all. Every other
    /// tab, and all of them once the dashboard closes, fills the content area under the dashboard as before.
    func placeTiles(_ tabs: [(id: Int, webView: WKWebView)]) {
        let open = dashboard.superview != nil
        let full = container.bounds
        // Only the workspace on show has tiles. Another workspace's agent keeps working at full size under the
        // dashboard, even where a frame of its tile is left from when the dashboard last showed it.
        let shown = Set(model.dashboardShown?.tabs.map(\.id) ?? [])
        for (id, webView) in tabs {
            guard let host = webView.superview else { continue }
            let key = ObjectIdentifier(webView)
            if open, Self.canScale, shown.contains(id), !host.isHidden, !heldFullSize.contains(key), let tile = tileFrames[id], tile.width > 1, full.width > 1 {
                let saved = untiled[key] ?? (webView.frame, webView.autoresizingMask)
                untiled[key] = saved
                // Whole points, up to one more than the tile: WebKit drops the fraction, which made the page a few
                // pixels narrower than at full size and left a gap at the tile's edge.
                let area = NSSize(width: tile.width.rounded(.up), height: tile.height.rounded(.up))
                host.autoresizingMask = []
                host.frame = NSRect(x: tile.minX, y: full.height - tile.minY - area.height, width: area.width, height: area.height)
                webView.autoresizingMask = []
                // The content area, or an agent's own viewport size (resize) pinned to the top left as at full size, less
                // the toolbar band a tile doesn't have. The scale comes from the whole-point width, so the page's width
                // is exact.
                let page = saved.mask == [.width, .height] ? full.size : saved.frame.size
                let width = (page.width * area.width / full.width).rounded(.down)
                let scale = width / page.width
                let height = (max(0, page.height - topInset) * scale).rounded(.up)
                webView.frame = NSRect(x: 0, y: area.height - height, width: width, height: height)
                if abs(Self.viewScale(webView) - scale) > 0.0001 { Self.setViewScale(webView, scale) }
                if let above = container.subviews.firstIndex(of: dashboard), let at = container.subviews.firstIndex(of: host), at < above {
                    container.addSubview(host, positioned: .above, relativeTo: dashboard)
                }
            } else if let saved = untiled.removeValue(forKey: key) {
                host.frame = full
                host.autoresizingMask = [.width, .height]
                webView.autoresizingMask = saved.mask
                webView.frame = saved.mask == [.width, .height] ? host.bounds
                    : NSRect(x: 0, y: host.bounds.height - saved.frame.height, width: saved.frame.width, height: saved.frame.height)
                Self.setViewScale(webView, 1)
                if open { container.addSubview(host, positioned: .below, relativeTo: dashboard) }
            }
        }
        if !open, let displayed = model.displayedTab { bringToTop(displayed.webView) }
    }

    func isTiled(_ webView: WKWebView) -> Bool { untiled[ObjectIdentifier(webView)] != nil }

    // The pointer over the dashboard, from a tracking area on the content area: once it is over a live tile it is
    // over a web view, where SwiftUI's hover can't see it.
    private lazy var pointerTracking = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                      owner: self)

    func trackPointer() { container.addTrackingArea(pointerTracking) }

    @objc(mouseEntered:) func pointerEntered(_ event: NSEvent) { pointerMoved(event) }
    @objc(mouseMoved:) func pointerMoved(_ event: NSEvent) {
        guard dashboard.superview != nil else { return }
        let point = container.convert(event.locationInWindow, from: nil)
        let flipped = CGPoint(x: point.x, y: container.bounds.height - point.y)
        if !model.pointerOverDashboard { model.pointerOverDashboard = true }
        // Only the tiles on show: a tab closed, or a workspace changed, while the dashboard was shut leaves frames behind.
        let open = Set(model.dashboardShown?.tabs.map(\.id) ?? [])
        model.onTileHover?(tileFrames.first { open.contains($0.key) && $0.value.contains(flipped) }?.key)
    }
    @objc(mouseExited:) func pointerExited(_ event: NSEvent) {
        if model.pointerOverDashboard { model.pointerOverDashboard = false }
        model.onTileHover?(nil)
    }

    /// Without the SPI tiles stay pictures: a web view sized to its tile would lay the page out for a tiny window.
    static let canScale = WKWebView.instancesRespond(to: NSSelectorFromString("_setViewScale:"))
        && WKWebView.instancesRespond(to: NSSelectorFromString("_viewScale"))
        && WKWebView.instancesRespond(to: NSSelectorFromString("_setLayoutMode:"))

    /// WebKit SPI: lays the page out at frame / scale and draws it scaled, mapping events itself. Input.swift scales by it.
    static func setViewScale(_ webView: WKWebView, _ scale: CGFloat) {
        typealias Set = @convention(c) (AnyObject, Selector, CGFloat) -> Void
        let selector = NSSelectorFromString("_setViewScale:")
        guard webView.responds(to: selector) else { return }
        // Mode first, since it sizes the layout from the scale; back at 1 it goes last.
        if scale != 1 { setLayoutMode(webView, 2) }
        unsafeBitCast(webView.method(for: selector), to: Set.self)(webView, selector, scale)
        if scale == 1 { setLayoutMode(webView, 0) }
    }

    /// _WKLayoutMode: 0 lays the page out at the view's own size, 2 at that size / view scale. With the scale alone the
    /// page was laid out as wide as the tile and then shrunk too, into the tile's corner.
    private static func setLayoutMode(_ webView: WKWebView, _ mode: Int) {
        typealias Set = @convention(c) (AnyObject, Selector, Int) -> Void
        let selector = NSSelectorFromString("_setLayoutMode:")
        guard webView.responds(to: selector) else { return }
        unsafeBitCast(webView.method(for: selector), to: Set.self)(webView, selector, mode)
    }

    static func viewScale(_ webView: WKWebView) -> CGFloat {
        typealias Get = @convention(c) (AnyObject, Selector) -> CGFloat
        let selector = NSSelectorFromString("_viewScale")
        return webView.responds(to: selector) ? unsafeBitCast(webView.method(for: selector), to: Get.self)(webView, selector) : 1
    }

    @objc func toggleDashboard(_ sender: Any?) { model.dashboardOpen.toggle() }

    /// The dashboard as PNG, drawn by AppKit, so it needs no screen recording permission.
    func dashboardPNG() -> Data? {
        guard let rep = dashboard.bitmapImageRepForCachingDisplay(in: dashboard.bounds) else { return nil }
        dashboard.cacheDisplay(in: dashboard.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    /// On the host: WebKit sees a hidden ancestor as a hidden page.
    func setHidden(_ webView: WKWebView, _ hidden: Bool) {
        if let host = webView.superview, host.isHidden != hidden { host.isHidden = hidden }
    }

    func isHidden(_ webView: WKWebView) -> Bool { webView.superview?.isHidden ?? false }

    func remove(_ webView: WKWebView) {
        // Keyed by identity, which a later web view may reuse.
        untiled.removeValue(forKey: ObjectIdentifier(webView))
        heldFullSize.remove(ObjectIdentifier(webView))
        webView.superview?.removeFromSuperview()
        webView.removeFromSuperview()
    }

    func bringToTop(_ webView: WKWebView) {
        guard let host = webView.superview else { return }
        let responder = window.firstResponder
        // The dashboard stays above every tab.
        if dashboard.superview != nil {
            container.addSubview(host, positioned: isTiled(webView) ? .above : .below, relativeTo: dashboard)
        } else if container.subviews.last !== host {
            container.addSubview(host, positioned: .above, relativeTo: nil)
        }
        if responder === webView { window.makeFirstResponder(webView) }
    }

    /// The toolbar band a full-size content view lays over the top of the content area; WebKit insets pages below it.
    var topInset: CGFloat { max(0, container.convert(container.bounds, to: nil).maxY - window.contentLayoutRect.maxY) }

    /// A web view `size` points across and that tall below the toolbar band, pinned to the top left; nil fills the
    /// content area again. Larger than the window is clipped on screen, not in snapshots.
    func setSize(_ webView: WKWebView, _ size: CGSize?) {
        guard let host = webView.superview else { return }
        guard let size else {
            webView.frame = host.bounds
            webView.autoresizingMask = [.width, .height]
            return
        }
        webView.autoresizingMask = [.maxXMargin, .minYMargin]
        let height = size.height + topInset
        webView.frame = NSRect(x: 0, y: host.bounds.height - height, width: size.width, height: height)
    }

    /// The dashboard hides the address item and shows it again a moment after it closes, so the field may join the
    /// window late (⌘T in the dashboard); tries for about half a second.
    func focusAddress(tries: Int = 15) {
        window.layoutIfNeeded()
        if urlField.window === window, !urlField.isHiddenOrHasHiddenAncestor, window.makeFirstResponder(urlField) {
            urlField.selectText(nil)
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in self?.focusAddress(tries: tries - 1) }
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }

    // MARK: Menu and toolbar actions, all on the displayed tab

    @objc func newTab(_ sender: Any?) { model.onNewTab?(nil) }

    /// Asks for a name and a profile, then opens the workspace with an empty tab, its address field focused.
    @objc func newWorkspace(_ sender: Any?) {
        let taken = Set(model.workspaces.map(\.name))
        let name = NSTextField(string: (1...).lazy.map { "workspace-\($0)" }.first { !taken.contains($0) }!)
        let profile = NSPopUpButton()
        profile.addItem(withTitle: "Fresh profile")
        profile.addItems(withTitles: Profiles.names.sorted())
        let fields = NSStackView(views: [name, profile])
        fields.orientation = .vertical
        fields.alignment = .leading
        fields.frame = NSRect(x: 0, y: 0, width: 260, height: 56)
        name.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let alert = NSAlert()
        alert.messageText = "New Workspace"
        alert.informativeText = "A workspace's tabs share its profile: a named one keeps its logins."
        alert.accessoryView = fields
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = name
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            let chosen = name.stringValue.trimmingCharacters(in: .whitespaces)
            let error = chosen.isEmpty ? "A workspace needs a name."
                : taken.contains(chosen) ? "\(chosen) is open already."
                : self.model.onNewWorkspace?(chosen, profile.indexOfSelectedItem == 0 ? nil : profile.titleOfSelectedItem)
            guard let error else { return }
            let failed = NSAlert()
            failed.messageText = "Can't create the workspace"
            failed.informativeText = error
            failed.beginSheetModal(for: self.window)
        }
    }

    @objc func closeTab(_ sender: Any?) {
        if let tab = model.displayedTab { model.onCloseTab?(tab) } else { window.orderOut(nil) }
    }

    @objc func openLocation(_ sender: Any?) {
        if model.displayedTab == nil { model.onNewTab?(nil) } else { model.dashboardOpen = false; focusAddress() }
    }

    /// Every tab in sidebar order, across workspaces, wrapping at either end.
    @objc func showNextTab(_ sender: Any?) { stepTab(1) }
    @objc func showPreviousTab(_ sender: Any?) { stepTab(-1) }

    /// ⌘1…⌘8 show that tab in sidebar order, ⌘9 the last, as in Safari; the menu item's tag is the number.
    @objc func showTabNumber(_ sender: NSMenuItem) {
        let tabs = model.workspaces.flatMap(\.tabs)
        guard let tab = sender.tag == 9 ? tabs.last : tabs.dropFirst(sender.tag - 1).first else { return }
        model.dashboardOpen = false
        model.display(tab.id)
    }

    private func stepTab(_ step: Int) {
        let tabs = model.workspaces.flatMap(\.tabs)
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == model.displayedTabID }.map { ($0 + step + tabs.count) % tabs.count } ?? 0
        model.dashboardOpen = false
        model.display(tabs[index].id)
    }

    @objc func goBack(_ sender: Any?) { model.displayedTab?.webView.goBack() }
    @objc func goForward(_ sender: Any?) { model.displayedTab?.webView.goForward() }
    @objc func reloadPage(_ sender: Any?) { model.displayedTab?.webView.reload() }

    // Safari's steps. Clicks and screenshots already scale by pageZoom; a zoomed page has a narrower CSS viewport,
    // so this is for the person, per tab, and not saved.
    private static let zoomSteps: [CGFloat] = [0.5, 0.75, 0.85, 1, 1.15, 1.25, 1.5, 1.75, 2, 2.5, 3]
    @objc func zoomIn(_ sender: Any?) { zoom { zoom in Self.zoomSteps.first { $0 > zoom + 0.001 } } }
    @objc func zoomOut(_ sender: Any?) { zoom { zoom in Self.zoomSteps.last { $0 < zoom - 0.001 } } }
    @objc func actualSize(_ sender: Any?) { zoom { _ in 1 } }

    private func zoom(_ next: (CGFloat) -> CGFloat?) {
        guard let webView = model.displayedTab?.webView, let zoom = next(webView.pageZoom) else { return }
        webView.pageZoom = zoom
    }
}

struct SidebarView: View {
    let model: BrowserModel
    @AppStorage(Settings.textSize, store: Settings.store) private var textSize = TextSize.medium

    var body: some View {
        // Nothing is selected while the dashboard shows, so clicking even the displayed tab goes back to it. A tap
        // gesture on the rows for that would stop List selecting them.
        List(selection: Binding(get: { model.dashboardOpen ? nil : model.displayedTabID },
                                set: { if let id = $0 { model.dashboardOpen = false; model.display(id) } })) {
            ForEach(model.workspaces) { workspace in
                Section {
                    ForEach(workspace.tabs) { tab in
                        TabRow(tab: tab, driven: tab.id == workspace.currentID) { model.onCloseTab?(tab) }
                            .tag(tab.id)
                            .contextMenu {
                                Button("Close Tab") { model.onCloseTab?(tab) }
                                Button("New Tab in \(workspace.name)") { model.onNewTab?(workspace) }
                            }
                    }
                } header: {
                    WorkspaceHeader(workspace: workspace, model: model)
                }
            }
        }
        .listStyle(.sidebar)
        .environment(\.sidebarRowSize, textSize.sidebarRows)
        .safeAreaInset(edge: .top) {
            if let label = Agweb.label {
                Label("Test: \(label)", systemImage: "flask").font(.caption.bold()).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 4)
                    .help("A separate instance keeping everything in \(Agweb.root.path)")
            }
        }
    }
}

private struct WorkspaceHeader: View {
    let workspace: Workspace
    let model: BrowserModel

    var body: some View {
        let shown = model.dashboardOpen && model.dashboardShown === workspace
        HStack(spacing: 6) {
            Text(workspace.name).fontWeight(shown ? .semibold : nil).foregroundStyle(shown ? Color.accentColor : .secondary)
            if let profile = workspace.profile {
                Label(profile, systemImage: "person.crop.circle").labelStyle(.titleAndIcon).foregroundStyle(.tertiary)
                    .help("Profile \(profile): logins shared by every workspace using it")
            }
            Spacer()
            if workspace.busy { ProgressView().controlSize(.mini) }
        }
        // The workspace's name opens the dashboard on its tabs.
        .contentShape(Rectangle())
        .onTapGesture { model.showDashboard(of: workspace) }
        .help("Show \(workspace.name)'s tabs in the dashboard")
        .contextMenu {
            Button("Show in Dashboard") { model.showDashboard(of: workspace) }
            Button("New Tab") { model.onNewTab?(workspace) }
            Button("Close Workspace") { model.onCloseWorkspace?(workspace) }
        }
    }
}

private struct TabRow: View {
    let tab: Tab
    let driven: Bool
    let close: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(driven ? Color.green : Color.clear)
                .frame(width: 6, height: 6)
                .help("the tab this agent is driving")
            Text(tab.title.isEmpty ? (tab.url.isEmpty ? "New tab" : tab.url) : tab.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if let asking = tab.asking {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange).help("The agent asks you: \(asking)")
            }
            Button(action: close) { Image(systemName: "xmark").font(.caption2) }
                .buttonStyle(.borderless)
                .opacity(hovering ? 1 : 0)
                .help("Close tab")
        }
        .onHover { hovering = $0 }
    }
}

private struct AskBar: View {
    let message: String
    /// Opens the person's logins for this page; nil without a password manager.
    let autofill: (() -> Void)?
    let done: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            Text(message).lineLimit(3).frame(maxWidth: 480, alignment: .leading)
            if let autofill {
                Button(action: autofill) { Image(systemName: "key.fill") }.help("Logins from Bitwarden for this site (\(AutofillShortcut.current.display) fills the first)")
            }
            // No Return shortcut: it would take Enter from the login form under the bar.
            Button("Done", action: done)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .fixedSize()
    }
}

/// WebKit ignores mouse moves in a window that is not key, so agents' hovers would never happen. While the app
/// is in the background the window reports key, which WebKit reads when key status changes; making it key for
/// real would take the keyboard from the person's app. Scoping this to each move does not work for that reason.
final class AgentWindow: NSWindow {
    override var isKeyWindow: Bool { super.isKeyWindow || !NSApp.isActive }

    /// The person's mouse buttons 4 and 5 go back and forward, as in Safari; WebKit ignores them. Agents' clicks
    /// go to the web view directly and never pass here.
    var onSideButton: ((_ forward: Bool) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if [.otherMouseDown, .otherMouseUp].contains(event.type), [3, 4].contains(event.buttonNumber) {
            if event.type == .otherMouseDown { onSideButton?(event.buttonNumber == 4) }
            return
        }
        super.sendEvent(event)
    }
}
