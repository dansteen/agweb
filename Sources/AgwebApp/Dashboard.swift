import AgwebCore
import AppKit
import SwiftUI
import WebKit

// One workspace's tabs at once, in the window's content area, the workspace picked at its top or in the sidebar. A
// tile whose tab is shown (an agent working on it, or the pointer
// over it; see Visibility.swift) is the live page, drawn small by WebKit's view scale at its usual layout
// (MainWindow.placeTiles); every other tile is a thumbnail, so idle tabs can still be suspended. A thumbnail is a
// small snapshot, which works on hidden tabs, refreshed about once a second for shown tabs.
extension Browser {
    func dashboardChanged(_ open: Bool) {
        dashboardTask?.cancel()
        if !open { model.hoveredTileID = nil }
        mainWindow.showDashboard(open)
        updateVisibility()
        scheduleSave()
        guard open else { return }
        dashboardTask = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled, let self {
                await self.refreshThumbnails()
                if Settings.store.bool(forKey: Settings.showUsage) {
                    if tick % 5 == 0 { self.model.processes = self.usageSampler.sample() }
                } else if !self.model.processes.isEmpty {
                    self.model.processes = [:]
                }
                tick += 1
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    static let tileLinger: TimeInterval = 10

    /// The pointer moved onto another tile (or off them all): that one goes live; the one it left stays live a while,
    /// so passing over tiles doesn't flicker them between page and picture.
    func tileHovered(_ id: Int?) {
        guard model.dashboardOpen, id != model.hoveredTileID else { return }
        if let left = model.hoveredTileID, let tab = model.workspaces.lazy.flatMap(\.tabs).first(where: { $0.id == left }) {
            tab.liveUntil = Date().addingTimeInterval(Self.tileLinger)
            Task {
                try? await Task.sleep(for: .seconds(Self.tileLinger + 0.1))
                self.updateVisibility()
            }
        }
        model.hoveredTileID = id
        updateVisibility()
    }

    func tileMoved(_ id: Int, _ frame: CGRect?) {
        // Closing the dashboard makes every tile disappear; its frames are still right when it opens again.
        if frame == nil, !model.dashboardOpen { return }
        mainWindow.tileFrames[id] = frame
        if let tab = model.workspaces.lazy.flatMap(\.tabs).first(where: { $0.id == id }) { mainWindow.placeTiles([(id, tab.webView)]) }
    }

    private func refreshThumbnails() async {
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = 480
        // Only the tiles on show: the other workspaces' pictures are taken when the dashboard turns to them.
        for tab in model.dashboardShown?.tabs ?? [] where tab.pendingURL == nil && tab.webView.url != nil {
            // Idle tabs keep their picture: a snapshot of a suspended tab would wake its process. The displayed tab is
            // hidden under the dashboard too; refreshing it every second kept the GPU process at 20% on YouTube.
            // A live tile covers its picture, so none is taken while it is tiled: a snapshot of a view drawn at a view
            // scale came out as the page small in a corner. It gets one picture, at full size, once it leaves its tile.
            if mainWindow.isTiled(tab.webView) {
                tab.thumbnailStale = true
                continue
            }
            let active = tab.workspace.busy || tab.awakeUntil > Date() || !mainWindow.isHidden(tab.webView)
            guard active || tab.thumbnail == nil || tab.thumbnailStale else { continue }
            if let image = try? await tab.snapshot(config, timeout: 3), !mainWindow.isTiled(tab.webView) {
                tab.thumbnail = image
                tab.thumbnailStale = false
            }
        }
    }

    /// What a dashboard tile says the agent did last; never the text it typed, filled or evaluated.
    static func summary(_ request: Request) -> String {
        let shown = CommandLog.textCommands.contains(request.command)
            ? request.command + (request.command == "fill" || request.command == "select" ? request.args.first.map { " \($0)" } ?? "" : "")
            : ([request.command] + request.args.prefix(1)).joined(separator: " ")
        return String(shown.prefix(48))
    }
}

struct DashboardView: View {
    let model: BrowserModel
    /// The order while the pointer is over the grid, so a tile doesn't move away just as it is clicked.
    @State private var frozen: [Int]?
    @AppStorage(Settings.showUsage, store: Settings.store) private var showUsage = true
    @AppStorage(Settings.columns, store: Settings.store) private var columns = 0
    @AppStorage(Settings.textSize, store: Settings.store) private var textSize = TextSize.medium

    var body: some View {
        // One workspace's tabs, in its own (the sidebar's) order; what agents do in a tab never moves it.
        let shown = model.dashboardShown
        let ordered = shown?.tabs ?? []
        let place = Dictionary(uniqueKeysWithValues: (frozen ?? ordered.map(\.id)).enumerated().map { ($1, $0) })
        // New tabs go last while frozen.
        let tabs = ordered.sorted { (place[$0.id] ?? .max) < (place[$1.id] ?? .max) }
        let usage = showUsage ? model.processes : [:]
        let sharing = Dictionary(grouping: model.workspaces.flatMap(\.tabs).map(\.processID), by: { $0 }).mapValues(\.count)
        let bar = 30 + 14 * textSize.scale
        GeometryReader { proxy in
            VStack(spacing: 0) {
                WorkspaceBar(model: model, shown: shown, scale: textSize.scale).frame(height: bar)
                Divider()
                ScrollView {
                    if tabs.isEmpty {
                        Text(shown == nil ? "No workspaces yet" : "No tabs in \(shown!.name)").foregroundStyle(.secondary).padding(40)
                    }
                    // Tiles keep the whole content area's shape (a live tile is the page at its usual size), laid out in
                    // what the bar leaves.
                    LazyVGrid(columns: grid(for: tabs.count, in: CGSize(width: proxy.size.width, height: proxy.size.height - bar - 1),
                                            aspect: aspect(proxy.size)), spacing: 18) {
                    ForEach(tabs) { tab in
                        let pid = tab.processID
                        TabTile(tab: tab, displayed: model.displayedTabID == tab.id, usage: usage[pid]?.usage, shared: (sharing[pid] ?? 0) > 1,
                                scale: textSize.scale, aspect: aspect(proxy.size),
                                expand: {
                                    model.dashboardOpen = false
                                    model.display(tab.id)
                                },
                                close: { model.onCloseTab?(tab) },
                                // In the content area's coordinates: the grid's own, plus what the toolbar band insets it by.
                                moved: { model.onTileFrame?(tab.id, $0?.offsetBy(dx: proxy.safeAreaInsets.leading, dy: proxy.safeAreaInsets.top)) })
                        }
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                    .animation(.default, value: tabs.map(\.id))
                }
                // Another workspace's tiles are new views, not these moved.
                .id(shown?.name)
            }
            .coordinateSpace(name: Self.space)
        }
        // From AppKit: over a live tile the pointer is over a web view, where SwiftUI's hover can't see it.
        .onChange(of: model.pointerOverDashboard) { _, inside in frozen = inside ? tabs.map(\.id) : nil }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Tile frames are measured in this, the dashboard's own space. Not `.global`: that is the window's, so the
    /// sidebar's width put every live tile that far right of its place.
    static let space = "dashboard"

    /// The content area's proportions below the toolbar, so a live tile shows the page's whole viewport unchanged.
    private func aspect(_ size: CGSize) -> CGFloat { size.width > 1 && size.height > 1 ? size.width / size.height : 16 / 10 }

    /// Automatic columns grow the tiles to fill the window: each tile as wide as the width and the height allow, at the
    /// column count that makes it biggest. Too many tabs for that at the 260 pt minimum scroll instead.
    private func grid(for count: Int, in size: CGSize, aspect: CGFloat) -> [GridItem] {
        if columns > 0 { return Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: columns) }
        let width = size.width - 32, height = size.height - 32
        let caption = 22 + 48 * textSize.scale, minimum: CGFloat = 260
        let widest = max(1, min(count, Int((width + 16) / (minimum + 16))))
        // Not the fewest columns that fit: in a tall window one squeezed column of four can fit, yet two of two are larger.
        let best = (1...widest).map { cols -> (cols: Int, tile: CGFloat) in
            let rows = (count + cols - 1) / cols
            let byWidth = (width - 16 * CGFloat(cols - 1)) / CGFloat(cols)
            let byHeight = ((height - 18 * CGFloat(rows - 1)) / CGFloat(rows) - caption) * aspect
            return (cols, min(byWidth, byHeight))
        }.max { $0.tile < $1.tile }!
        if best.tile >= minimum { return Array(repeating: GridItem(.fixed(best.tile), spacing: 16, alignment: .top), count: best.cols) }
        return Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top), count: widest)
    }
}

/// The dashboard's top: one button per workspace, the shown one marked; picking one shows its tabs. A workspace
/// whose agent is working shows a spinner, one waiting on the person (`ask`) a raised hand.
private struct WorkspaceBar: View {
    let model: BrowserModel
    let shown: Workspace?
    let scale: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.workspaces) { workspace in
                    let selected = workspace === shown
                    Button { model.dashboardWorkspace = workspace.name } label: {
                        HStack(spacing: 5) {
                            Text(workspace.name).lineLimit(1)
                            Text("\(workspace.tabs.count)").monospacedDigit().foregroundStyle(selected ? .white.opacity(0.8) : .secondary)
                            if workspace.tabs.contains(where: { $0.asking != nil }) {
                                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                            } else if workspace.busy {
                                ProgressView().controlSize(.mini)
                            }
                        }
                        .font(.system(size: 12 * scale, weight: selected ? .semibold : .regular))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .foregroundStyle(selected ? .white : .primary)
                        .background(selected ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(workspace.profile.map { "\(workspace.name), profile \($0)" } ?? workspace.name)
                }
            }
            .padding(.horizontal, 16)
            .frame(maxHeight: .infinity)
        }
    }
}

/// The toolbar's middle while the dashboard is open: tab count and every process counted once, with the split by
/// kind in the tooltip. Empty with Settings ▸ CPU and memory off.
struct UsageTotal: View {
    let model: BrowserModel
    @AppStorage(Settings.showUsage, store: Settings.store) private var showUsage = true
    @AppStorage(Settings.textSize, store: Settings.store) private var textSize = TextSize.medium

    var body: some View {
        let tabs = model.workspaces.reduce(0) { $0 + $1.tabs.count }
        if showUsage, !model.processes.isEmpty {
            total(model.processes, tabs: tabs)
        }
    }

    private func total(_ usage: [pid_t: (name: String, usage: Usage)], tabs: Int) -> some View {
        func sum(_ list: some Sequence<(name: String, usage: Usage)>) -> Usage {
            list.reduce(Usage(cpu: 0, memory: 0)) { Usage(cpu: $0.cpu + $1.usage.cpu, memory: $0.memory + $1.usage.memory) }
        }
        let kinds: [(String, (String) -> Bool)] = [("Pages", { $0.contains("WebContent") }), ("GPU", { $0.contains("GPU") }),
                                                   ("Network", { $0.contains("Networking") }), ("App and other", { _ in true })]
        var left = Array(usage.values)
        let parts = kinds.map { kind, matches in
            let mine = left.filter { matches($0.name) }
            left.removeAll { matches($0.name) }
            return "\(kind): \(sum(mine).label)"
        }
        return Label("\(tabs) \(tabs == 1 ? "tab" : "tabs") · " + sum(usage.values).label, systemImage: "gauge.with.dots.needle.33percent")
            .font(.system(size: 12 * textSize.scale)).monospacedDigit().foregroundStyle(.primary)
            // The toolbar shows a Label as its icon alone.
            .labelStyle(.titleAndIcon)
            .padding(.horizontal, 10)
            .fixedSize()
            .help(parts.joined(separator: "\n"))
    }
}

private struct TabTile: View {
    let tab: Tab
    let displayed: Bool
    let usage: Usage?
    let shared: Bool
    /// The Settings text size; macOS text styles have fixed sizes, so these are the styles' sizes scaled.
    let scale: CGFloat
    /// The tile's width over height; a live tile draws the page at exactly this shape.
    let aspect: CGFloat
    let expand: () -> Void
    let close: () -> Void
    /// Where the page area is, for a live tile's web view to sit over it.
    let moved: (CGRect?) -> Void

    var body: some View {
        let workspace = tab.workspace
        let driven = workspace.currentID == tab.id
        VStack(alignment: .leading, spacing: 6) {
            // The picture shows while the tile isn't live; a live tile's page covers it, so nothing here may need a
            // click: the buttons are in the caption.
            Color(nsColor: .textBackgroundColor)
                .aspectRatio(aspect, contentMode: .fit)
                .overlay(alignment: .top) {
                    if let image = tab.thumbnail {
                        Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                    } else {
                        Image(systemName: "globe").font(.system(size: 26 * scale)).foregroundStyle(.tertiary).frame(maxHeight: .infinity)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(displayed ? Color.accentColor : Color(nsColor: .separatorColor),
                                                                        lineWidth: displayed ? 2 : 1))
                .overlay(alignment: .bottom) {
                    if let asking = tab.asking {
                        Label { Text(asking).lineLimit(2) } icon: { Image(systemName: "hand.raised.fill").foregroundStyle(.orange) }
                            .font(.system(size: 11 * scale))
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(.regularMaterial, in: Capsule()).padding(8)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if tab.state != "visible" {
                        Text(tab.state).font(.system(size: 10 * scale)).padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule()).padding(6)
                    }
                }
                // On appearing too: onGeometryChange reports only a change, so a tile back at its old place said nothing.
                .background(GeometryReader { geometry in
                    Color.clear
                        .onAppear { moved(geometry.frame(in: .named(DashboardView.space))) }
                        .onChange(of: geometry.frame(in: .named(DashboardView.space))) { _, frame in moved(frame) }
                })
                .onDisappear { moved(nil) }
                .contentShape(Rectangle())
                .onTapGesture(perform: expand)
            HStack(spacing: 6) {
                Circle().fill(driven ? Color.green : Color.clear).frame(width: 6, height: 6)
                Text(tab.title.isEmpty ? (tab.url.isEmpty ? "New tab" : tab.url) : tab.title).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Button(action: expand) { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 22, height: 22) }
                    .help("Open full size")
                Button(action: close) { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .help("Close tab")
            }
            .buttonStyle(.plain)
            .font(.system(size: 13 * scale))
            .contentShape(Rectangle())
            .onTapGesture(perform: expand)
            .help("Click to open full size")
            HStack(spacing: 6) {
                Label(workspace.name, systemImage: "square.stack").lineLimit(1)
                if let profile = workspace.profile { Label(profile, systemImage: "person.crop.circle").lineLimit(1) }
                Spacer(minLength: 0)
                if workspace.busy { ProgressView().controlSize(.mini) }
            }
            .font(.system(size: 10 * scale)).foregroundStyle(.secondary)
            if let usage {
                Text(usage.label + (shared ? " · shared" : "")).font(.system(size: 10 * scale)).monospacedDigit().foregroundStyle(.secondary)
                    .help(shared ? "This page shares its process with another tab, so both show the same numbers" : "This page's process")
            }
            if driven, let last = workspace.lastCommand, let at = workspace.lastCommandAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text("\(last) · \(Self.ago(at, context.date))").font(.system(size: 10 * scale)).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
        }
    }

    private static func ago(_ date: Date, _ now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        return seconds < 60 ? "\(seconds) s ago" : seconds < 3600 ? "\(seconds / 60) min ago" : "\(seconds / 3600) h ago"
    }
}
