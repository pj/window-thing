import SwiftUI
import AppKit
import UniformTypeIdentifiers
import WindowThingCore
import WindowThingViewModel

// MARK: - Drag payload

/// Identifies a pane being dragged onto another. Only its path in the layout
/// tree travels — the nodes are looked up on drop, so a stale subtree can never
/// be written back.
struct DraggedPane: Codable, Transferable {
    let indices: [Int]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .layoutPane)
    }
}

extension UTType {
    static let layoutPane = UTType(exportedAs: "com.windowthing.layout-pane")
}

enum SplitAxis {
    case vertical, horizontal
}

// MARK: - Palette

/// The surface runs in the opposite appearance to the system, so nothing in it
/// hard-codes a colour. `Color.primary` covers the foreground (it already flips
/// with the scheme); `ground` is its opposite, for the slabs the foreground
/// sits on.
private extension ColorScheme {
    var ground: Color { self == .dark ? .black : .white }
}

// MARK: - Window

/// The app's single activation surface, in the spirit of Mission Control or
/// Launchpad: it covers the whole display including the menu bar, blurs whatever
/// is behind it, and draws the layout's cells at their true on-screen positions
/// so every control sits directly over the region it acts on.
///
/// This is both the window browser and the layout editor — there is no separate
/// editor window. Cells are drawn where the windows actually are, so editing the
/// layout and rearranging windows are the same gesture vocabulary.
final class SpaceOverlayWindow: NSWindow {
    let viewModel: OverlayViewModel
    /// The screen this overlay covers. One window per screen, each showing that
    /// screen's own slice of the layout. Named to avoid NSWindow.screen.
    let targetScreen: NSScreen
    /// This screen's key in a screen set: `$PRIMARY` for the main display.
    let monitorKey: String
    /// Closing any overlay closes them all — it's one surface across screens.
    private let dismissAll: () -> Void

    init(
        viewModel: OverlayViewModel,
        screen: NSScreen,
        monitorKey: String,
        dismissAll: @escaping () -> Void
    ) {
        self.viewModel = viewModel
        self.targetScreen = screen
        self.monitorKey = monitorKey
        self.dismissAll = dismissAll

        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        acceptsMouseMovedEvents = true
        // Above the menu bar and the Dock, the way Mission Control sits.
        level = .screenSaver
        appearance = Self.invertedSystemAppearance()
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let host = NSHostingView(
            rootView: SpaceOverlayView(
                viewModel: viewModel,
                monitorKey: monitorKey,
                // The window covers the whole screen frame, notch included, and
                // a borderless NSHostingView gets no safe area of its own — so
                // the inset has to be handed in or the top of the chrome ends
                // up behind the camera housing.
                safeAreaTop: screen.safeAreaInsets.top,
                dismiss: dismissAll
            )
        )
        host.frame = NSRect(origin: .zero, size: screen.frame.size)
        contentView = host
    }

    /// The surface deliberately takes the opposite appearance to the system, so
    /// it reads as a layer over the desktop rather than part of it. Every colour
    /// in the view tree is derived from the appearance, so this one line flips
    /// the whole palette.
    private static func invertedSystemAppearance() -> NSAppearance? {
        let systemIsDark = NSApp.effectiveAppearance
            .bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return NSAppearance(named: systemIsDark ? .aqua : .darkAqua)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    /// Routes ⌘Z through the view model's undo stack rather than the app's.
    override var undoManager: UndoManager? { viewModel.undoManager }

    /// Set while capturing screenshots — nothing holds key focus in an
    /// automated session and the surface would dismiss itself immediately.
    var staysVisibleWhenInactive = false

    /// Present this screen's overlay. Shared model state — refresh, the focused
    /// window, the presentation counter — is handled once by the controller.
    func show() {
        // Re-read on every open: the system may have switched mode, or crossed
        // an auto-appearance boundary, since the window was built.
        appearance = Self.invertedSystemAppearance()

        // Re-fit: resolution may have changed since the window was built.
        setFrame(targetScreen.frame, display: false)
        (contentView as? NSHostingView<SpaceOverlayView>)?.frame =
            NSRect(origin: .zero, size: targetScreen.frame.size)

        orderFrontRegardless()
    }

    func hide() {
        orderOut(nil)
    }

    /// Open the surface with the cell picker already up for the frontmost window.
    func showCellPickerForFocusedWindow() {
        if !isVisible { show() }
        if let window = viewModel.selectedMoveWindow {
            viewModel.showCellPicker(for: window)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        dismissTopmostLayer()
    }

    /// Esc and the close button dismiss the whole surface, not one screen of it.
    private func closeSurface() {
        dismissAll()
    }

    override func resignKey() {
        super.resignKey()
        guard !staysVisibleWhenInactive else { return }

        // Our own transient windows take key focus too — a context menu, a
        // menu-button popup — and destroying the view that owns an open menu
        // (deleting a layout, say) can leave key focus unclaimed. Only dismiss
        // once AppKit has settled and the user has genuinely left the app.
        // Deliberately no re-keying here: while a menu is tracking it owns key
        // focus, and grabbing it back would dismiss the menu out from under the
        // user. Suppressing the hide is enough — the surface stays usable by
        // mouse, and a click on it restores key focus.
        // With one overlay per screen, focus moving between them is still "our
        // app is active" — only a genuine switch away closes the surface.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible, !self.staysVisibleWhenInactive else { return }
            guard !NSApp.isActive else { return }
            self.dismissAll()
        }
    }

    /// Esc peels one layer at a time: selector, then picker, then selection,
    /// then the surface itself.
    private func dismissTopmostLayer() {
        // A confirmation is the topmost layer and handles its own dismissal.
        if viewModel.isConfirmationPresented { return }

        if viewModel.isTextFieldFocused, viewModel.renamingLayoutId == nil {
            // Searching: give focus back before the surface starts closing.
            viewModel.isSearchFieldFocused = false
            makeFirstResponder(nil)
            return
        }
        if viewModel.renamingLayoutId != nil {
            viewModel.cancelRename()
            makeFirstResponder(nil)
            return
        }
        if viewModel.isAppSelectorVisible { viewModel.hideAppSelector(); return }
        if viewModel.isCellPickerVisible { viewModel.hideCellPicker(); return }
        closeSurface()
    }

    override func sendEvent(_ event: NSEvent) {
        // A click anywhere outside the rename field ends the rename. SwiftUI
        // won't do this for us: clicking a non-focusable area of an
        // NSHostingView leaves the text field as first responder.
        if event.type == .leftMouseDown,
           viewModel.renamingLayoutId != nil,
           !clickLandsInFirstResponder(event) {
            viewModel.commitRename()
            makeFirstResponder(nil)
        }

        if event.type == .keyDown, handleKeyDown(event) { return }

        // Shift toggles app/window mode while the selector is up.
        if event.type == .flagsChanged,
           viewModel.isAppSelectorVisible,
           event.modifierFlags.contains(.shift) {
            viewModel.toggleAppSelectorMode()
        }

        super.sendEvent(event)
    }

    /// Whether a mouse event falls inside the view currently holding focus —
    /// while renaming that's the text field's editor, and clicks there should
    /// just move the caret.
    private func clickLandsInFirstResponder(_ event: NSEvent) -> Bool {
        guard let view = firstResponder as? NSView else { return false }
        return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
    }

    /// Returns true when the event was consumed.
    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])

        // Escape
        if event.keyCode == 53 {
            dismissTopmostLayer()
            return true
        }

        // While a text field has focus its keystrokes are text, not commands:
        // a bare letter is a cell address here, and space closes the surface.
        if viewModel.isTextFieldFocused { return false }

        // A confirmation owns the keyboard while it is up — including Esc, which
        // should cancel it rather than close the surface behind it.
        if viewModel.isConfirmationPresented { return false }

        // ⌘Z / ⇧⌘Z — the surface saves as you go, so undo is the only way back.
        if modifiers.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if modifiers.contains(.shift) {
                viewModel.undoManager.redo()
            } else {
                viewModel.undoManager.undo()
            }
            return true
        }

        // ⌘1…⌘9 apply a layout. Plain digits are reserved for cell addresses,
        // which are the surface's primary verb.
        if modifiers == [.command],
           let chars = event.charactersIgnoringModifiers,
           let digit = Int(chars), digit >= 1, digit <= viewModel.layouts.count {
            viewModel.selectLayout(at: digit - 1)
            return true
        }

        if viewModel.isAppSelectorVisible {
            if let handled = handleAppSelectorKey(event), handled { return true }
            return false   // let letters and backspace reach the search field
        }

        if viewModel.isCellPickerVisible { return false }

        guard modifiers.isEmpty, let chars = event.charactersIgnoringModifiers else { return false }

        if event.keyCode == 49 {   // Space
            closeSurface()
            return true
        }

        // A bare cell address moves the window that was focused on activation.
        if chars.count == 1, let address = CellAddress(string: chars) {
            moveSelectedWindow(to: address)
            closeSurface()
            return true
        }

        return false
    }

    /// Handle key events while the app selector is visible.
    /// Returns true if consumed, nil to let the event through to SwiftUI.
    private func handleAppSelectorKey(_ event: NSEvent) -> Bool? {
        guard let chars = event.charactersIgnoringModifiers, chars.count == 1,
              let ch = chars.first else { return nil }

        if let digit = ch.wholeNumberValue, digit >= 1, digit <= 9 {
            viewModel.applyAppSelectorSelection(at: digit - 1)
            return true
        }

        if event.keyCode == 36 {   // Return
            viewModel.applyAppSelectorSelection(at: viewModel.appSelectorSelectedIndex)
            return true
        }

        let columnCount = 4   // matches the selector grid's adaptive width
        switch event.keyCode {
        case 123:   // left
            viewModel.appSelectorSelectedIndex = max(0, viewModel.appSelectorSelectedIndex - 1)
            return true
        case 124:   // right
            viewModel.appSelectorSelectedIndex = min(viewModel.appSelectorSelectedIndex + 1, maxSelectorIndex)
            return true
        case 126:   // up
            let newIdx = viewModel.appSelectorSelectedIndex - columnCount
            if newIdx >= 0 { viewModel.appSelectorSelectedIndex = newIdx }
            return true
        case 125:   // down
            let newIdx = viewModel.appSelectorSelectedIndex + columnCount
            if newIdx <= maxSelectorIndex { viewModel.appSelectorSelectedIndex = newIdx }
            return true
        default:
            return nil
        }
    }

    private var maxSelectorIndex: Int {
        let count: Int
        if viewModel.appSelectorMode == .app {
            count = viewModel.filteredApps.count
        } else if viewModel.selectorIsForStack {
            count = viewModel.stackWindows.count
        } else {
            count = viewModel.filteredWindows.count
        }
        return max(0, count - 1)
    }

    private func moveSelectedWindow(to address: CellAddress) {
        guard let window = viewModel.selectedMoveWindow else { return }
        let displays = viewModel.displays.isEmpty ? WindowManager.shared.getDisplays() : viewModel.displays
        try? LayoutManager.shared.moveWindow(window, toCellAt: address, displays: displays)
        viewModel.refreshRunningApps()
    }
}

// MARK: - Backdrop

/// Live blur of the desktop behind the window. `.behindWindow` blending is what
/// makes this read as a system surface rather than a translucent panel.
private struct BlurBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

// MARK: - Flattened layout geometry

/// A leaf cell resolved to its rect in overlay-window coordinates. Because the
/// window covers the display exactly, that rect is also where the real windows
/// assigned to this cell will land.
private struct TileSlot: Identifiable {
    let path: NodePath
    let node: LayoutNode
    let rect: CGRect
    let cellIndex: Int?

    var id: NodePath { path }
    var addressLabel: String? { cellIndex.flatMap { CellAddress.from(index: $0)?.stringValue } }
}

/// The boundary between two siblings — a resize target.
private struct DividerSlot: Identifiable {
    let parentPath: NodePath
    let index: Int
    let axis: SplitAxis
    let rect: CGRect
    let aPct: Double
    let bPct: Double
    let containerLength: CGFloat
    /// Sum of *every* sibling's percentage in this container, which is what
    /// `containerLength` spans. Percentages need not add to 100 — flattenTree
    /// normalises by this sum — so converting points to percent needs it.
    let siblingsPctSum: Double

    var id: String { "\(parentPath.indices.map(String.init).joined(separator: "."))#\(index)" }
}

private let dividerThickness: CGFloat = 14

/// Bumped each time the thumbnail cache refreshes.
///
/// Carried through the environment rather than passed down as a property.
/// As a property it was part of every intermediate view's value, so a capture
/// invalidated the whole chooser tree and forced a full re-layout — measured at
/// ~112ms of blocked main thread every few seconds. Read from the environment,
/// only the tiles that actually draw a thumbnail are invalidated.
private struct ThumbnailRevisionKey: EnvironmentKey {
    static let defaultValue = 0
}

extension EnvironmentValues {
    var thumbnailRevision: Int {
        get { self[ThumbnailRevisionKey.self] }
        set { self[ThumbnailRevisionKey.self] = newValue }
    }
}

/// Walk the tree once, resolving every leaf and every sibling boundary to a
/// concrete rect. Doing this up front (rather than nesting HStacks) keeps each
/// cell's true screen rect available for window hit-testing.
private func flattenTree(
    _ node: LayoutNode,
    root: LayoutNode,
    path: NodePath,
    rect: CGRect,
    tiles: inout [TileSlot],
    dividers: inout [DividerSlot]
) {
    func pctSum(_ children: [LayoutNode]) -> Double {
        let defaultP = children.isEmpty ? 100.0 : 100.0 / Double(children.count)
        return max(children.reduce(0.0) { $0 + ($1.percentage ?? defaultP) }, 0.001)
    }

    func childLengths(_ children: [LayoutNode], total: CGFloat) -> [CGFloat] {
        let defaultP = children.isEmpty ? 100.0 : 100.0 / Double(children.count)
        return children.map { CGFloat(($0.percentage ?? defaultP) / pctSum(children)) * total }
    }

    switch node.type {
    case .columns:
        guard let cols = node.columns, !cols.isEmpty else { break }
        let widths = childLengths(cols, total: rect.width)
        var x = rect.minX
        for (i, child) in cols.enumerated() {
            let childRect = CGRect(x: x, y: rect.minY, width: widths[i], height: rect.height)
            flattenTree(child, root: root, path: path.appending(i), rect: childRect,
                        tiles: &tiles, dividers: &dividers)
            x += widths[i]
            if i < cols.count - 1 {
                let defaultP = 100.0 / Double(cols.count)
                dividers.append(DividerSlot(
                    parentPath: path, index: i, axis: .vertical,
                    rect: CGRect(x: x - dividerThickness / 2, y: rect.minY,
                                 width: dividerThickness, height: rect.height),
                    aPct: cols[i].percentage ?? defaultP,
                    bPct: cols[i + 1].percentage ?? defaultP,
                    containerLength: rect.width,
                    siblingsPctSum: pctSum(cols)
                ))
            }
        }
        return

    case .rows:
        guard let rs = node.rows, !rs.isEmpty else { break }
        let heights = childLengths(rs, total: rect.height)
        var y = rect.minY
        for (i, child) in rs.enumerated() {
            let childRect = CGRect(x: rect.minX, y: y, width: rect.width, height: heights[i])
            flattenTree(child, root: root, path: path.appending(i), rect: childRect,
                        tiles: &tiles, dividers: &dividers)
            y += heights[i]
            if i < rs.count - 1 {
                let defaultP = 100.0 / Double(rs.count)
                dividers.append(DividerSlot(
                    parentPath: path, index: i, axis: .horizontal,
                    rect: CGRect(x: rect.minX, y: y - dividerThickness / 2,
                                 width: rect.width, height: dividerThickness),
                    aPct: rs[i].percentage ?? defaultP,
                    bPct: rs[i + 1].percentage ?? defaultP,
                    containerLength: rect.height,
                    siblingsPctSum: pctSum(rs)
                ))
            }
        }
        return

    default:
        break
    }

    tiles.append(TileSlot(path: path, node: node, rect: rect, cellIndex: root.leafIndex(at: path)))
}

// MARK: - Root view

struct SpaceOverlayView: View {
    @ObservedObject var viewModel: OverlayViewModel
    /// The screen set key this overlay edits — its own screen, not a cursor.
    let monitorKey: String
    /// How far the notch reaches down this screen. Zero on every screen without
    /// one, so the chrome sits flush against the top edge as before.
    let safeAreaTop: CGFloat
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var scheme

    @State private var floatingCloseHovering = false
    @State private var dropTarget: NodePath?
    @State private var hoveredPath: NodePath?

    private var root: LayoutNode? { viewModel.rootNode(forMonitor: monitorKey) }

    /// The display this overlay covers.
    private var display: Display? {
        if monitorKey == ScreenConfig.primaryKey {
            return viewModel.displays.first(where: { $0.isMain })
        }
        return viewModel.displays.first(where: { $0.name == monitorKey })
    }

    /// Every window, on every screen. The layout draws from a single pool, so
    /// a pane here can claim a window currently sitting on another display —
    /// pinning it is how you move it across.
    private var managedWindows: [WTWindow] {
        viewModel.runningWindows.filter {
            $0.pid != ProcessInfo.processInfo.processIdentifier
        }
    }

    /// Global centre point, in the same space as `Display.frame`.
    private func centre(of window: WTWindow) -> CGPoint {
        CGPoint(
            x: window.frame.x + window.frame.width / 2,
            y: window.frame.y + window.frame.height / 2
        )
    }

    var body: some View {
        GeometryReader { geo in
            let canvas = CGRect(origin: .zero, size: geo.size)
            let _ = RenderProbe.breadcrumb("SpaceOverlayView.body")
            let (tiles, dividers) = RenderProbe.measure("SpaceOverlayView.resolve") {
                resolve(in: canvas)
            }
            let _ = RenderProbe.flushTallies("previous pass built")

            ZStack {
                BlurBackdrop()
                    .ignoresSafeArea()

                // Blur alone leaves a bright, milky field; the scrim is what
                // makes the overlaid controls legible against any desktop.
                scheme.ground.opacity(0.42)
                    .ignoresSafeArea()

                if root == nil {
                    unmappedDisplayNotice
                } else {
                    cellCanvas(tiles: tiles, dividers: dividers)
                }

                // The chrome is the one layer that always wins: a cell's own
                // controls must never draw over the layout bar.
                chrome(tiles: tiles)
                    .zIndex(10)

                if viewModel.isAppSelectorVisible {
                    modalScrim { viewModel.hideAppSelector() }
                    AppSelectorView(viewModel: viewModel)
                }

                if viewModel.isCellPickerVisible {
                    modalScrim { viewModel.hideCellPicker() }
                    CellPickerView(viewModel: viewModel, onDismiss: {})
                }
            }
        }
    }

    /// A layout describes named screens, so a display it has never seen has no
    /// tree at all. Rather than a blank surface, offer to add it.
    private var unmappedDisplayNotice: some View {
        VStack(spacing: 14) {
            Image(systemName: "display.trianglebadge.exclamationmark")
                .font(.system(size: 34))
                .foregroundColor(.primary.opacity(0.5))

            Text(viewModel.editingLayout.map { "“\($0.name)” doesn't cover this display" }
                ?? "No layout for this display")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(.primary)

            if let name = display?.name {
                // A choice of where it goes, rather than silently landing in
                // whichever set happens to be selected. The fallback is not
                // among the options: it is the primary display alone, and it
                // has to stay that way to always apply.
                Menu {
                    Button("New set with all attached displays") {
                        viewModel.addScreenSetForCurrentDisplays()
                    }
                    let targets = viewModel.screenSetIndicesAcceptingMonitors
                    if !targets.isEmpty {
                        Divider()
                        ForEach(targets, id: \.self) { index in
                            Button("Add to Set \(index + 1)") {
                                viewModel.addMonitor(name, toScreenSetAt: index)
                            }
                        }
                    }
                } label: {
                    Text("Add \(name) to this layout")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .background(Capsule().fill(Color.accentColor.opacity(0.35)))
                        .overlay(Capsule().strokeBorder(Color.accentColor, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("Add \(name) to this layout")
                .accessibilityIdentifier("display.add.\(name)")
            }
        }
    }

    private func resolve(in canvas: CGRect) -> ([TileSlot], [DividerSlot]) {
        guard let root else { return ([], []) }
        var tiles: [TileSlot] = []
        var dividers: [DividerSlot] = []
        flattenTree(root, root: root, path: .root, rect: canvas, tiles: &tiles, dividers: &dividers)
        return (tiles, dividers)
    }

    private func modalScrim(_ onTap: @escaping () -> Void) -> some View {
        scheme.ground.opacity(0.4)
            .ignoresSafeArea()
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
    }

    // MARK: - Canvas

    private func cellCanvas(tiles: [TileSlot], dividers: [DividerSlot]) -> some View {
        ZStack {
            ForEach(tiles) { slot in
                CellView(
                    slot: slot,
                    windows: windows(for: slot),
                    isHovered: hoveredPath == slot.path,
                    isDropTarget: dropTarget == slot.path,
                    runningApps: viewModel.runningApps,
                    topInset: chromeOverlap(for: slot),
                    onChoose: { choose($0, on: slot) },
                    onChooseApp: { chooseApp($0, on: slot) },
                    onChooseEmpty: { setType(slot, to: .empty) },
                    onTextFocusChanged: { viewModel.isSearchFieldFocused = $0 },
                    sessionID: viewModel.presentationCount,
                    onSetType: { setType(slot, to: $0) },
                    onSplit: { split(slot, axis: $0) },
                    onDelete: { deleteCell(slot) }
                )
                .frame(width: slot.rect.width, height: slot.rect.height)
                .position(x: slot.rect.midX, y: slot.rect.midY)
                .onHover { inside in
                    if inside { hoveredPath = slot.path }
                    else if hoveredPath == slot.path { hoveredPath = nil }
                }
                .draggable(DraggedPane(indices: slot.path.indices)) {
                    PaneDragPreview(
                        label: slot.addressLabel,
                        node: slot.node,
                        windowCount: windows(in: slot.rect).count
                    )
                }
                .dropDestination(for: DraggedPane.self) { items, _ in
                    handlePaneDrop(items, on: slot)
                } isTargeted: { targeted in
                    if targeted { dropTarget = slot.path }
                    else if dropTarget == slot.path { dropTarget = nil }
                }
            }

            ForEach(dividers) { divider in
                DividerHandle(
                    divider: divider,
                    onDragStarted: { viewModel.captureDragSnapshot(forMonitor: monitorKey) },
                    onChanging: { a, b in resize(divider, a: a, b: b, live: true) },
                    onCommitted: { a, b in resize(divider, a: a, b: b, live: false) }
                )
                .frame(width: divider.rect.width, height: divider.rect.height)
                .position(x: divider.rect.midX, y: divider.rect.midY)
            }
        }
        .ignoresSafeArea()
        // A drag gesture reports translation in whatever coordinate space it is
        // given, and the default is the dragged view's own. A divider handle is
        // `.position`-ed from the layout it is resizing, so it moves as you drag
        // it — measuring the drag against the handle's own frame means measuring
        // it against something the drag is currently moving, which oscillates.
        // The dividers read their translation in this space instead, which is
        // pinned to the canvas and stays put.
        .coordinateSpace(name: Self.canvasSpace)
        .environment(\.thumbnailRevision, viewModel.thumbnailRevision)
    }

    /// Fixed reference frame for divider drags. See `.coordinateSpace` above.
    fileprivate static let canvasSpace = "windowthing.layout-canvas"

    /// How far the floating chrome reaches into a pane. Only panes touching the
    /// top of the screen are affected; everything lower gets nothing.
    private func chromeOverlap(for slot: TileSlot) -> CGFloat {
        // Only the primary screen carries the bar. Elsewhere the close button
        // is the whole of the chrome, and it is a small control in the corner
        // rather than a band across the top — pushing every top pane down for
        // it would cost far more room than it occupies.
        // The band's own height: 12 top padding + a card + 12 bottom. Panes
        // run underneath it, so their contents start below it instead.
        let barBottom: CGFloat = showsLayoutBar
            ? LayoutSwitcherBar.height(topInset: safeAreaTop)
            : 0
        return max(0, barBottom - slot.rect.minY)
    }

    /// What a pane offers. Everything except the stack is a chooser: it shows
    /// every running window so any of them can be pinned there, including when
    /// the pane already holds a pin. The stack instead shows what's really in
    /// it, since its whole job is to catch the windows nothing else claimed.
    private func windows(for slot: TileSlot) -> [WTWindow] {
        guard slot.node.type != .stack else { return windows(in: slot.rect) }
        return managedWindows
    }

    /// A window belongs to the cell containing its centre point.
    private func windows(in rect: CGRect) -> [WTWindow] {
        managedWindows.filter { rect.contains(localCentre(of: $0)) }
    }

    /// Clicking a window in a chooser pane pins its app there. In the stack
    /// there's nothing to choose — the click just brings the window forward.
    private func choose(_ window: WTWindow, on slot: TileSlot) {
        guard slot.node.type != .stack else {
            activate(window)
            return
        }
        // Pin this window specifically, identified three ways so the pin degrades
        // instead of breaking: the id names it exactly for as long as it exists,
        // the title recognises it again after a relaunch, and the app catches
        // everything else. `LayoutManager.windowMatchScore` ranks them in that
        // order, so a pane falls back rather than emptying out.
        let pinned = PinnedConfig(
            application: window.application,
            bundleId: window.bundleId,
            windowTitles: window.title.isEmpty ? nil : [window.title],
            windowId: window.id
        )
        let node = LayoutNode(type: .pinned, percentage: slot.node.percentage, pinned: pinned)
        replaceNode(at: slot.path, with: node, actionName: "Pin Window")
    }

    /// Choosing an app pins it without tying the pane to any one of its windows.
    private func chooseApp(_ app: RunningAppInfo, on slot: TileSlot) {
        guard slot.node.type != .stack else { return }
        let pinned = PinnedConfig(application: app.name, bundleId: app.bundleId)
        let node = LayoutNode(type: .pinned, percentage: slot.node.percentage, pinned: pinned)
        replaceNode(at: slot.path, with: node, actionName: "Pin App")
    }

    /// Window frames are global; the overlay's coordinates are display-local.
    private func localCentre(of window: WTWindow) -> CGPoint {
        let origin = display?.frame ?? WindowFrame(x: 0, y: 0, width: 0, height: 0)
        return CGPoint(
            x: window.frame.x + window.frame.width / 2 - origin.x,
            y: window.frame.y + window.frame.height / 2 - origin.y
        )
    }

    // MARK: - Chrome

    /// The bar is drawn on the primary display only.
    ///
    /// The surface puts a window on every screen, and repeating the bar on each
    /// one read as per-display state — which it is not. Switching layout is
    /// global, so showing the same control on three screens invited the idea
    /// that each screen had its own. A secondary screen is there to show that
    /// display's panes; it gets those and the close button, nothing else.
    private var showsLayoutBar: Bool {
        viewModel.editingLayout != nil && monitorKey == ScreenConfig.primaryKey
    }

    /// Close and the layout bar are laid out independently: the bar is centred
    /// at the top, close is pinned to the corner. Stacking them in one VStack
    /// tied close's position to the bar's width, and the bar is not on every
    /// screen while close is.
    /// The bar is a band across the top, not an object hovering over the
    /// canvas. It floated at first, as a rounded, shadowed card inset from the
    /// edges — which read as something detached from the editor rather than
    /// part of its frame, and left an awkward strip of canvas showing above it.
    /// Flush to the top edge, full width, with a hairline under it, it reads as
    /// the editor's own toolbar and the panes pass beneath it.
    private func chrome(tiles: [TileSlot]) -> some View {
        ZStack(alignment: .top) {
            if showsLayoutBar {
                VStack(spacing: 0) {
                    LayoutSwitcherBar(
                        viewModel: viewModel,
                        topInset: safeAreaTop,
                        onClose: dismiss
                    )
                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
            }

            // The screens with no band. Close leads, and the set chip follows
            // it in the same row: both belong at the top left, and laid out
            // separately they landed on top of each other.
            if !showsLayoutBar {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        closeButton
                        if showsMonitorSetChip {
                            monitorSetChip
                        }
                        Spacer(minLength: 0)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 24 + safeAreaTop)
                .padding(.leading, 24)
            }
        }
        .allowsHitTesting(true)
    }

    /// The close button for the screens with no band to carry one.
    ///
    /// On the primary it lives at the band's leading edge instead. Here there
    /// is nothing behind it, so it needs its own ground and a shadow to stay
    /// legible over whatever the canvas is showing.
    private var closeButton: some View {
        Button(action: dismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary.opacity(0.75))
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
                )
                // Brighter rim rather than a brighter fill: this one sits on
                // its own ground over the canvas, and lightening the fill made
                // it look disabled against the blur rather than hovered.
                .overlay(
                    Circle().strokeBorder(
                        Color.primary.opacity(floatingCloseHovering ? 0.45 : 0.12),
                        lineWidth: 1
                    )
                )
                .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        }
        .buttonStyle(.plain)
        .onHover { floatingCloseHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: floatingCloseHovering)
        .help("Close (esc)")
        .accessibilityLabel("Close layout surface")
        .accessibilityIdentifier("surface.close")
    }

    /// Shown on the screens the bar is not on, and only when this screen is
    /// actually part of the set. When it is not, `unmappedDisplayNotice` is
    /// already on screen offering to add it, and two controls saying opposite
    /// things about the same display would be worse than one.
    private var showsMonitorSetChip: Bool {
        viewModel.editingLayout != nil
            && monitorKey != ScreenConfig.primaryKey
            && root != nil
    }

    /// Which set this screen belongs to, and the way out of it.
    ///
    /// Removing a monitor belongs here rather than in the layout bar: the thing
    /// being removed is this screen, and this is the screen. From a card on
    /// another display you would be picking a display name off a list to
    /// operate on a screen you cannot see.
    private var monitorSetChip: some View {
        let setIndex = viewModel.selectedScreenSetIndex
        let removable = viewModel.removableMonitorKeys(inScreenSetAt: setIndex)
            .contains(monitorKey)

        return Menu {
            Button("Remove This Display from the Set", role: .destructive) {
                viewModel.removeMonitor(monitorKey, fromScreenSetAt: setIndex)
            }
            .disabled(!removable)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "display")
                    .font(.system(size: 10, weight: .medium))
                Text(viewModel.screenSetTitle(setIndex))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundColor(.primary.opacity(0.85))
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.35), radius: 10, y: 3)
        .help("This display is part of “\(viewModel.screenSetTitle(setIndex))”")
        .accessibilityLabel("Monitor set for this display")
        .accessibilityIdentifier("display.screenSet")
    }

    // MARK: - Window actions

    private func activate(_ window: WTWindow) {
        NSRunningApplication(processIdentifier: window.pid)?
            .activate(options: [.activateAllWindows])
        dismiss()
    }

    /// Dropping one pane on another exchanges them. Only the contents move —
    /// each position keeps its own size, so the layout's proportions hold.
    private func handlePaneDrop(_ items: [DraggedPane], on target: TileSlot) -> Bool {
        dropTarget = nil
        guard let dragged = items.first, let root else { return false }

        let source = NodePath(dragged.indices)
        guard source != target.path else { return false }

        // Both paths come from the flattened tree, so both are leaves and
        // neither can contain the other — the two replacements are independent.
        guard let sourceNode = source.isRoot ? root : source.node(in: root),
              let targetNode = target.path.isRoot ? root : target.path.node(in: root)
        else { return false }

        guard let step = root.replacingNode(
                at: source.indices,
                with: targetNode.withPercentage(sourceNode.percentage ?? 100)
              ),
              let updated = step.replacingNode(
                at: target.path.indices,
                with: sourceNode.withPercentage(targetNode.percentage ?? 100)
              )
        else { return false }

        viewModel.commitEdit(updated, forMonitor: monitorKey, actionName: "Swap Panes")
        return true
    }

    // MARK: - Layout edits
    //
    // Every edit goes through `commitEdit`, which registers undo, persists the
    // config, and re-applies the layout — so the real windows follow the cells
    // as you rearrange them.

    private func replaceNode(at path: NodePath, with newNode: LayoutNode, actionName: String) {
        guard let root, let updated = root.replacingNode(at: path.indices, with: newNode) else { return }
        viewModel.commitEdit(updated, forMonitor: monitorKey, actionName: actionName)
    }

    private func setType(_ slot: TileSlot, to type: LayoutType) {
        if type == .stack {
            moveStack(to: slot)
            return
        }
        replaceNode(at: slot.path, with: slot.node.withType(type), actionName: "Change Cell")
    }

    /// A layout has exactly one stack, so making a pane the stack relocates it
    /// rather than creating a second one: the stack moves here, and this pane's
    /// contents take over the position the stack just left.
    /// Where the layout's one stack currently lives, across every monitor of
    /// the current screen set.
    private func stackLocation() -> (key: String, path: NodePath)? {
        guard let layout = viewModel.editingLayout,
              let screenSet = layout.screenSets[safe: viewModel.selectedScreenSetIndex]
        else { return nil }

        for (key, node) in screenSet.layouts {
            if let indices = node.findStackLocation() {
                return (key, NodePath(indices))
            }
        }
        return nil
    }

    private func moveStack(to slot: TileSlot) {
        guard let root, slot.node.type != .stack else { return }

        guard let existing = stackLocation() else {
            // Nothing to move — this layout has no stack yet.
            replaceNode(at: slot.path, with: slot.node.withType(.stack), actionName: "Set Stack")
            return
        }

        // The stack is on another screen: swap the two panes across monitors in
        // one edit, so the layout is never left with none or two.
        guard existing.key == monitorKey else {
            moveStackAcrossMonitors(from: existing, to: slot)
            return
        }

        let stackPath = existing.path
        guard let stackNode = stackPath.isRoot ? root : stackPath.node(in: root) else { return }

        // Both are leaves, so neither path contains the other and the two
        // replacements are independent. Percentages stay with the positions.
        guard let step = root.replacingNode(
                at: slot.path.indices,
                with: stackNode.withPercentage(slot.node.percentage ?? 100)
              ),
              let updated = step.replacingNode(
                at: stackPath.indices,
                with: slot.node.withPercentage(stackNode.percentage ?? 100)
              )
        else { return }

        viewModel.commitEdit(updated, forMonitor: monitorKey, actionName: "Move Stack")
    }

    /// Exchange this pane with the stack pane on another monitor.
    private func moveStackAcrossMonitors(
        from existing: (key: String, path: NodePath),
        to slot: TileSlot
    ) {
        guard let root,
              let otherRoot = viewModel.rootNode(forMonitor: existing.key),
              let stackNode = existing.path.isRoot
                ? otherRoot : existing.path.node(in: otherRoot)
        else { return }

        // Percentages belong to the positions, so each node adopts its new slot's.
        guard let here = root.replacingNode(
                at: slot.path.indices,
                with: stackNode.withPercentage(slot.node.percentage ?? 100)
              ),
              let there = otherRoot.replacingNode(
                at: existing.path.indices,
                with: slot.node.withPercentage(stackNode.percentage ?? 100)
              )
        else { return }

        viewModel.commitEdits(
            [monitorKey: here, existing.key: there],
            actionName: "Move Stack"
        )
    }

    private func split(_ slot: TileSlot, axis: SplitAxis) {
        let halves = [slot.node.withPercentage(50), LayoutNode.empty(percentage: 50)]
        let newNode = axis == .vertical ? LayoutNode.columns(halves) : LayoutNode.rows(halves)
        replaceNode(at: slot.path, with: newNode, actionName: "Split Cell")
        viewModel.selectedNodePath = slot.path.appending(1)
    }

    private func deleteCell(_ slot: TileSlot) {
        guard let root else { return }

        // Walk up past containers that hold nothing but this pane. Splitting and
        // deleting leaves such wrappers behind, and `removingColumn`/`removingRow`
        // refuse to empty a container — so detaching the leaf alone would fail and
        // the pane would appear undeletable.
        var target = slot.path
        while let parentPath = target.parent,
              let parent = parentPath.isRoot ? root : parentPath.node(in: root),
              childCount(of: parent) == 1 {
            target = parentPath
        }

        if let parentPath = target.parent,
           let index = target.indexInParent,
           let parent = parentPath.isRoot ? root : parentPath.node(in: root),
           let trimmed = parent.type == .columns
                ? parent.removingColumn(at: index)
                : parent.removingRow(at: index),
           let updated = root.replacingNode(at: parentPath.indices, with: trimmed) {
            viewModel.commitEdit(updated, forMonitor: monitorKey, actionName: "Remove Cell")
            return
        }

        // Nothing to detach from — a lone root pane can only be cleared.
        replaceNode(at: slot.path,
                    with: .empty(percentage: slot.node.percentage ?? 100),
                    actionName: "Clear Cell")
    }

    private func childCount(of node: LayoutNode) -> Int {
        switch node.type {
        case .columns: return node.columns?.count ?? 0
        case .rows:    return node.rows?.count ?? 0
        default:       return 0
        }
    }

    private func resize(_ divider: DividerSlot, a: Double, b: Double, live: Bool) {
        guard let root else { return }
        let parent = divider.parentPath.isRoot ? root : divider.parentPath.node(in: root)
        guard let parent else { return }

        var children = parent.type == .columns ? (parent.columns ?? []) : (parent.rows ?? [])
        guard divider.index + 1 < children.count else { return }
        children[divider.index] = children[divider.index].withPercentage(a)
        children[divider.index + 1] = children[divider.index + 1].withPercentage(b)

        let newParent = parent.type == .columns ? parent.withColumns(children) : parent.withRows(children)
        guard let updated = root.replacingNode(at: divider.parentPath.indices, with: newParent) else { return }

        if live {
            viewModel.updateRootNodeLive(updated, forMonitor: monitorKey)
        } else {
            viewModel.commitDragFromSnapshot(to: updated, forMonitor: monitorKey)
        }
    }
}

// MARK: - Cell

private struct CellView: View {
    let slot: TileSlot
    let windows: [WTWindow]
    let isHovered: Bool
    let isDropTarget: Bool
    let runningApps: [RunningAppInfo]
    /// Extra headroom for panes that reach under the floating layout bar.
    let topInset: CGFloat
    let onChoose: (WTWindow) -> Void
    let onChooseApp: (RunningAppInfo) -> Void
    let onChooseEmpty: () -> Void
    let onTextFocusChanged: (Bool) -> Void
    let sessionID: Int
    let onSetType: (LayoutType) -> Void
    let onSplit: (SplitAxis) -> Void
    let onDelete: () -> Void

    /// Owned here rather than in the chooser: the field is in the band and the
    /// list it filters is in the content, and they are siblings.
    @State private var query = ""
    @FocusState private var searchFocused: Bool

    /// Only a pane showing a chooser has anything to search. The stack shows
    /// what has landed in it, and an empty pane shows a hint.
    private var showsChooser: Bool {
        !windows.isEmpty && slot.node.type != .stack
    }

    /// The pane's footer: its controls, and the search for its chooser.
    private var paneBar: some View {
        HStack(spacing: 8) {
            CellControls(
                addressLabel: slot.addressLabel,
                node: slot.node,
                canDelete: !slot.path.isRoot,
                cellSize: slot.rect.size,
                onSetType: onSetType,
                onSplit: onSplit,
                onDelete: onDelete
            )

            if showsChooser {
                searchField
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(height: 1)
        }
    }

    /// Moved out of the chooser's scrolling list, where it scrolled away with
    /// the results it was filtering.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary.opacity(0.5))

            TextField("Search apps and windows", text: $query)
                .accessibilityLabel("Search apps and windows")
                .accessibilityIdentifier("chooser.search")
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundColor(.primary)
                .focused($searchFocused)
                .onSubmit { chooseFirstMatch() }

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundColor(.primary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Capsule().fill(Color.primary.opacity(0.08)))
        .overlay(
            Capsule().strokeBorder(
                searchFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.15),
                lineWidth: searchFocused ? 2 : 1
            )
        )
        // Lets the window stand down from treating keystrokes as commands.
        .onChange(of: searchFocused) { focused in onTextFocusChanged(focused) }
        .onDisappear { onTextFocusChanged(false) }
        // The window is retained between showings, so this would otherwise
        // carry a stale query over from last time.
        .onChange(of: sessionID) { _ in query = "" }
    }

    /// Return picks the obvious result: the single matching window if the query
    /// narrowed to one, otherwise the first app still standing.
    private func chooseFirstMatch() {
        let matches = ChooserMatch.filtered(
            ChooserMatch.groups(apps: runningApps, windows: windows),
            query: query
        )
        guard let first = matches.first else { return }
        if matches.count == 1, first.windows.count == 1 {
            onChoose(first.windows[0])
        } else {
            onChooseApp(first.app)
        }
    }

    private var borderOpacity: Double {
        if isDropTarget { return 0.95 }
        if isHovered { return 0.6 }
        return 0.28
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 18)
                .fill(Color.primary.opacity(isDropTarget ? 0.18 : 0.05))

            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(
                    Color.primary.opacity(borderOpacity),
                    lineWidth: isDropTarget ? 3 : 1.5
                )
                .allowsHitTesting(false)

            // The band is part of the pane now, so the content sits above it
            // rather than behind it. Top panes still inset past the layout bar,
            // which is a separate opaque thing over them.
            VStack(spacing: 0) {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(EdgeInsets(top: 30 + topInset, leading: 30, bottom: 12, trailing: 30))

                paneBar
            }
        }
        // Clips the band to the pane's own bottom corners, so it ends where the
        // pane ends instead of squaring off inside a rounded box.
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .animation(.easeOut(duration: 0.12), value: isDropTarget)
    }

    @ViewBuilder
    private var content: some View {
        if windows.isEmpty {
            EmptyCellHint(node: slot.node)
        } else if slot.node.type == .stack {
            // Only the frontmost window is showing in reality, so show only
            // that — the glyph says the rest are behind it.
            ZStack {
                WindowTile(window: windows[0], fills: true)
                    .onTapGesture { onChoose(windows[0]) }
                StackGlyph(count: windows.count)
            }
        } else {
            PaneChooser(
                windows: windows,
                apps: runningApps,
                pinned: slot.node.pinned,
                isEmpty: slot.node.type == .empty,
                onChooseApp: onChooseApp,
                onChooseWindow: onChoose,
                onChooseEmpty: onChooseEmpty,
                query: query
            )
        }
    }
}

private struct EmptyCellHint: View {
    let node: LayoutNode

    var body: some View {
        VStack(spacing: 6) {
            switch node.type {
            case .pinned:
                Image(systemName: "pin.fill")
                    .font(.system(size: 18))
                Text(node.pinned?.application ?? node.pinned?.bundleId ?? "Pinned")
                    .font(.system(size: 13, weight: .medium))
            case .stack:
                Image(systemName: "square.stack.3d.up.fill")
                    .font(.system(size: 18))
                Text("Everything else")
                    .font(.system(size: 13, weight: .medium))
            default:
                Text("Drop a window")
                    .font(.system(size: 13, weight: .medium))
            }
        }
        .foregroundColor(.primary.opacity(0.45))
    }
}

/// Grouping and filtering for the chooser.
///
/// Lifted out of `PaneChooser` when the search field moved into the pane bar.
/// The field and the list it filters now live in different views — the bar and
/// the pane's content — and both need the same answer about what matches, so
/// neither can own it.
private enum ChooserMatch {
    struct Group: Identifiable {
        let app: RunningAppInfo
        let windows: [WTWindow]
        var id: String { app.bundleId ?? app.name }
    }

    /// One box per running app — including apps with nothing open, so a pane
    /// can still be pinned to an app that isn't showing a window right now.
    /// Apps with windows sort first, since those are what you're usually after.
    static func groups(apps: [RunningAppInfo], windows: [WTWindow]) -> [Group] {
        apps
            .map { app in Group(app: app, windows: windows.filter { belongs($0, to: app) }) }
            .sorted { lhs, rhs in
                if lhs.windows.isEmpty != rhs.windows.isEmpty { return !lhs.windows.isEmpty }
                return lhs.app.name.localizedCaseInsensitiveCompare(rhs.app.name) == .orderedAscending
            }
    }

    /// An app matches by name — keeping all its windows — or by any of its
    /// window titles, in which case only the matching windows are shown.
    static func filtered(_ groups: [Group], query: String) -> [Group] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !needle.isEmpty else { return groups }

        return groups.compactMap { group in
            if group.app.name.lowercased().contains(needle) { return group }
            let hits = group.windows.filter { $0.title.lowercased().contains(needle) }
            return hits.isEmpty ? nil : Group(app: group.app, windows: hits)
        }
    }

    private static func belongs(_ window: WTWindow, to app: RunningAppInfo) -> Bool {
        if let bundleId = app.bundleId, let windowBundleId = window.bundleId {
            return windowBundleId == bundleId
        }
        return window.application.localizedCaseInsensitiveCompare(app.name) == .orderedSame
    }
}

// MARK: - Cell controls

/// The editor, such as it is: a floating cluster of controls that sits on the
/// cell it acts on. Nothing here lives in a panel or a sidebar. Always visible —
/// the cell's address leads it, so the bar doubles as the cell's label.
private struct CellControls: View {
    @Environment(\.colorScheme) private var scheme

    let addressLabel: String?
    let node: LayoutNode
    let canDelete: Bool
    /// The cell's own size, which decides how much of the bar fits.
    let cellSize: CGSize
    let onSetType: (LayoutType) -> Void
    let onSplit: (SplitAxis) -> Void
    let onDelete: () -> Void

    /// Names an action for the pane it belongs to. Every pane draws the same
    /// row of controls, so without this both VoiceOver and anything driving the
    /// interface see several identical "Split into columns" buttons and cannot
    /// tell which is which.
    private func paneLabel(_ action: String) -> String {
        guard let addressLabel else { return action }
        return "\(action) — pane \(addressLabel)"
    }

    /// Width the bar needs before it starts clipping: the address chip plus
    /// five buttons and their dividers.
    private var isCompact: Bool { cellSize.width < 240 || cellSize.height < 110 }

    /// A layout needs somewhere for unpinned windows to land, so the stack can't
    /// be converted or removed from here. Splitting it is fine — the stack
    /// survives in one of the halves.
    private var isStack: Bool { node.type == .stack }

    private let stackLockHelp = "The stack can't be removed — every layout needs one"

    var body: some View {
        HStack(spacing: 4) {
            if let addressLabel {
                Text(addressLabel)
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundColor(.primary)
                    .frame(minWidth: 26, minHeight: 26)
                    .background(Capsule().fill(Color.primary.opacity(0.16)))
                    .help("Press \(addressLabel) to send the focused window here")

                separator
            }

            if isCompact {
                overflowMenu
            } else {
                fullControls
            }
        }
        // No ground of its own any more. These controls sit in the pane's
        // bottom band, which supplies the background and the edge — a capsule
        // with a shadow floating inside the pane read as a separate object
        // hovering over the content rather than as the pane's own footer.
    }

    private var separator: some View {
        Divider()
            .frame(height: 18)
            .overlay(Color.primary.opacity(0.2))
            .padding(.horizontal, 2)
    }

    // MARK: - Full bar
    //
    // Only the two roles a pane can play. Which app is pinned is chosen in the
    // pane's own window grid, and shown there — not restated here.

    @ViewBuilder
    private var fullControls: some View {
        OverlayIconButton(
            systemName: "pin.fill",
            help: isStack ? stackLockHelp : "Hold one app here",
            axLabel: paneLabel(isStack ? stackLockHelp : "Hold one app here"),
            active: node.type == .pinned
        ) { onSetType(.pinned) }
            .disabled(isStack)
            .opacity(isStack ? 0.35 : 1)

        OverlayIconButton(
            systemName: "square.stack.3d.up.fill",
            help: "Everything else lands here",
            axLabel: paneLabel("Everything else lands here"),
            active: isStack
        ) { onSetType(.stack) }

        separator

        OverlayIconButton(
            systemName: "rectangle.split.2x1",
            help: "Split into columns",
            axLabel: paneLabel("Split into columns")
        ) { onSplit(.vertical) }
        OverlayIconButton(
            systemName: "rectangle.split.1x2",
            help: "Split into rows",
            axLabel: paneLabel("Split into rows")
        ) { onSplit(.horizontal) }

        if canDelete {
            separator
            OverlayIconButton(
                systemName: "trash",
                help: isStack ? stackLockHelp : "Remove this cell",
                axLabel: paneLabel(isStack ? stackLockHelp : "Remove this cell"),
                action: onDelete
            )
            .disabled(isStack)
            .opacity(isStack ? 0.35 : 1)
        }
    }

    // MARK: - Compact bar

    /// Narrow cells get the same actions behind one button rather than a
    /// clipped row — nothing is unreachable at any cell size.
    private var overflowMenu: some View {
        Menu {
            Button {
                onSetType(.pinned)
            } label: {
                Label("Hold One App Here",
                      systemImage: node.type == .pinned ? "checkmark" : "pin.fill")
            }
            .disabled(isStack)

            Button {
                onSetType(.stack)
            } label: {
                Label("Everything Else Lands Here",
                      systemImage: isStack ? "checkmark" : "square.stack.3d.up.fill")
            }

            Divider()

            Button {
                onSplit(.vertical)
            } label: {
                Label("Split into Columns", systemImage: "rectangle.split.2x1")
            }
            Button {
                onSplit(.horizontal)
            } label: {
                Label("Split into Rows", systemImage: "rectangle.split.1x2")
            }

            if canDelete {
                Divider()
                Button(role: .destructive, action: onDelete) {
                    Label("Remove Cell", systemImage: "trash")
                }
                .disabled(isStack)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.primary)
                .frame(width: 28, height: 26)
                .background(Capsule().fill(Color.primary.opacity(0.1)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct OverlayIconButton: View {
    let systemName: String
    let help: String
    /// Spoken name, when it needs to differ from the tooltip — the pane controls
    /// repeat across panes, so theirs say which pane they belong to.
    var axLabel: String? = nil
    var active: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary)
                .frame(width: 28, height: 26)
                .background(
                    Capsule().fill(Color.primary.opacity(active ? 0.24 : hovering ? 0.14 : 0.0))
                )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        // Without this these announce as their SF Symbol name — VoiceOver read
        // one of them as "rectangle.split.2x1". The help text is already the
        // sentence a person would use, so it serves as the label unless a
        // caller needs something more specific.
        .accessibilityLabel(axLabel ?? help)
    }
}

// MARK: - Divider handle

/// Drag a boundary to repartition its two neighbours. The change is applied live
/// to the tree but only committed (and pushed to real windows) on mouse-up.
private struct DividerHandle: View {
    let divider: DividerSlot
    let onDragStarted: () -> Void
    let onChanging: (Double, Double) -> Void
    let onCommitted: (Double, Double) -> Void

    @State private var dragging = false
    @State private var hovering = false
    @State private var startA: Double = 0
    @State private var startB: Double = 0
    @State private var startSum: Double = 100
    @State private var lastA: Double = 0
    @State private var lastB: Double = 0

    private var isVertical: Bool { divider.axis == .vertical }

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .overlay(
                Capsule()
                    .fill(Color.primary.opacity(dragging ? 0.95 : hovering ? 0.6 : 0.0))
                    .frame(
                        width: isVertical ? 4 : 46,
                        height: isVertical ? 46 : 4
                    )
            )
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                if inside {
                    (isVertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 2, coordinateSpace: .named(SpaceOverlayView.canvasSpace))
                    .onChanged { value in
                        if !dragging {
                            dragging = true
                            (isVertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
                            startA = divider.aPct
                            startB = divider.bPct
                            startSum = divider.siblingsPctSum
                            lastA = startA
                            lastB = startB
                            onDragStarted()
                        }
                        let travel = isVertical ? value.translation.width : value.translation.height
                        let resolved = DividerResize.resolve(
                            travel: travel,
                            containerLength: divider.containerLength,
                            startA: startA,
                            startB: startB,
                            siblingsPctSum: startSum
                        )
                        lastA = resolved.a
                        lastB = resolved.b
                        onChanging(lastA, lastB)
                    }
                    .onEnded { _ in
                        dragging = false
                        NSCursor.pop()
                        onCommitted(lastA, lastB)
                    }
            )
    }
}

// MARK: - Window tiles

/// What follows the cursor while a pane is being dragged. Deliberately abstract:
/// a pane is a slot in the layout, not the windows that happen to be in it.
private struct PaneDragPreview: View {
    @Environment(\.colorScheme) private var scheme

    let label: String?
    let node: LayoutNode
    let windowCount: Int

    var body: some View {
        HStack(spacing: 10) {
            if let label {
                Text(label)
                    .font(.system(size: 15, weight: .semibold, design: .rounded))
                    .foregroundColor(.primary)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(Color.primary.opacity(0.18)))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                if windowCount > 0 {
                    Text(windowCount == 1 ? "1 window" : "\(windowCount) windows")
                        .font(.system(size: 11))
                        .foregroundColor(.primary.opacity(0.6))
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(scheme.ground.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.25), lineWidth: 1))
    }

    private var title: String {
        switch node.type {
        case .pinned: return node.pinned?.application ?? node.pinned?.bundleId ?? "Pinned"
        case .stack:  return "Everything else"
        default:      return "Empty pane"
        }
    }
}

/// Marks a cell as the stack and says how many windows are in it. Sits over the
/// frontmost window's preview without intercepting it, so the tile underneath
/// stays clickable and draggable.
private struct StackGlyph: View {
    @Environment(\.colorScheme) private var scheme

    let count: Int

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: "square.stack.3d.up.fill")
                .font(.system(size: 26, weight: .medium))
            if count > 1 {
                Text("\(count)")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
            }
        }
        .foregroundColor(.primary.opacity(0.92))
        .frame(width: 62, height: 62)
        .background(Circle().fill(scheme.ground.opacity(0.5)))
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.2), lineWidth: 1))
        .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
        .allowsHitTesting(false)
    }
}

/// Everything a pane can hold, grouped by app. Each app is one selectable box
/// containing its windows, so choosing "Safari" is a single click rather than a
/// hunt through a flat list of look-alike screenshots. Apps with many windows
/// wrap onto more rows inside their own box.
private struct PaneChooser: View {
    let windows: [WTWindow]
    let apps: [RunningAppInfo]
    let pinned: PinnedConfig?
    /// The pane holds nothing on purpose — the ghost box is its current choice.
    let isEmpty: Bool
    let onChooseApp: (RunningAppInfo) -> Void
    let onChooseWindow: (WTWindow) -> Void
    let onChooseEmpty: () -> Void
    /// What the pane bar's search field currently holds. Owned by `CellView`:
    /// the field lives in the bar now, and the list it filters lives here, so
    /// neither can be the one holding the state.
    let query: String

    private let spacing: CGFloat = 12
    /// Padding inside an app box, both sides.
    private let boxInset: CGFloat = 24
    /// Gap between window tiles inside a box.
    private let tileGap: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            let _ = RenderProbe.breadcrumb("PaneChooser.body")
            let metrics = RenderProbe.measure("PaneChooser.metrics") {
                self.metrics(for: geo.size.width)
            }
            let _ = RenderProbe.tally("PaneChooser")

            ScrollView(showsIndicators: false) {
                // Lazy: a chooser lists every running app, but only a few rows
                // are ever on screen. A plain VStack builds all of them —
                // measured at 44 app groups and 51 window tiles for two panes,
                // most of them scrolled out of sight.
                LazyVStack(spacing: spacing) {
                    EmptyChoiceBox(isCurrent: isEmpty)
                        .onTapGesture(perform: onChooseEmpty)

                    // Boxes are as wide as their contents need, so they flow and
                    // wrap rather than sitting in fixed columns.
                    ForEach(Array(rows(metrics: metrics).enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: spacing) {
                            ForEach(row) { group in
                                let perRow = tilesPerRow(for: group, metrics: metrics)
                                AppWindowGroup(
                                    app: group.app,
                                    windows: group.windows,
                                    isCurrent: matchesPin(group.app),
                                    tileWidth: metrics.tile,
                                    tileGap: tileGap,
                                    tilesPerRow: perRow,
                                    pinned: matchesPin(group.app) ? pinned : nil,
                                    onChooseApp: { onChooseApp(group.app) },
                                    onChooseWindow: onChooseWindow
                                )
                                .frame(width: boxWidth(perRow: perRow, metrics: metrics))
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                // Floor the content at the pane's height so a chooser that fits
                // sits centred; a taller one overflows this and just scrolls.
                .frame(minHeight: geo.size.height, alignment: .center)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }

    // MARK: - Sizing

    private struct Metrics {
        let tile: CGFloat
        /// Most tiles that fit on one row of a box at this pane width.
        let maxPerRow: Int
        let available: CGFloat
    }

    /// Tiles shrink so that three always fit across, however narrow the pane —
    /// that's the floor a row breaks at.
    private func metrics(for width: CGFloat) -> Metrics {
        let preferred: CGFloat = 140
        let widest = max(48, (width - boxInset - 2 * tileGap) / 3)
        let tile = min(preferred, widest)
        let maxPerRow = max(3, Int((width - boxInset + tileGap) / (tile + tileGap)))
        return Metrics(tile: tile, maxPerRow: maxPerRow, available: width)
    }

    /// A box is as wide as its windows need: one tile per window up to what fits,
    /// then it wraps onto another row rather than growing further.
    private func tilesPerRow(for group: AppGroup, metrics: Metrics) -> Int {
        max(1, min(max(group.windows.count, 1), metrics.maxPerRow))
    }

    private func boxWidth(perRow: Int, metrics: Metrics) -> CGFloat {
        boxInset + CGFloat(perRow) * metrics.tile + CGFloat(perRow - 1) * tileGap
    }

    /// Greedy left-to-right packing: a box joins the current row if it fits,
    /// otherwise it starts the next one.
    private func rows(metrics: Metrics) -> [[AppGroup]] {
        var rows: [[AppGroup]] = []
        var current: [AppGroup] = []
        var used: CGFloat = 0

        for group in filteredGroups {
            let width = boxWidth(perRow: tilesPerRow(for: group, metrics: metrics), metrics: metrics)
            let needed = current.isEmpty ? width : used + spacing + width
            if !current.isEmpty, needed > metrics.available {
                rows.append(current)
                current = []
                used = 0
            }
            used = current.isEmpty ? width : used + spacing + width
            current.append(group)
        }
        if !current.isEmpty { rows.append(current) }
        return rows
    }

    // MARK: - Search

    // MARK: - Grouping

    private typealias AppGroup = ChooserMatch.Group

    private var filteredGroups: [AppGroup] {
        ChooserMatch.filtered(
            ChooserMatch.groups(apps: apps, windows: windows),
            query: query
        )
    }

    /// Mirrors `LayoutManager.windowMatches` for the app-level fields the
    /// chooser writes, so the highlight agrees with what will be placed.
    private func matchesPin(_ app: RunningAppInfo) -> Bool {
        guard let pinned else { return false }
        if let bundleId = pinned.bundleId { return app.bundleId == bundleId }
        if let application = pinned.application {
            return app.name.localizedCaseInsensitiveCompare(application) == .orderedSame
        }
        return false
    }
}

/// One app's box: a header naming it, and its windows wrapped below. The box
/// itself is the selection target; the tiles inside are a way to pick which of
/// the app's windows should be the one on top.
private struct AppWindowGroup: View {
    let app: RunningAppInfo
    let windows: [WTWindow]
    let isCurrent: Bool
    let tileWidth: CGFloat
    let tileGap: CGFloat
    let tilesPerRow: Int
    /// The pane's pin, so the box can mark the window it names.
    let pinned: PinnedConfig?
    let onChooseApp: () -> Void
    let onChooseWindow: (WTWindow) -> Void

    /// Which of the two targets the pointer is over. The tiles sit on top of the
    /// box, so without this there's nothing to say whether a click will pin the
    /// app or one of its windows.
    @State private var hoveringBox = false
    @State private var hoveredWindow: CGWindowID?

    private var boxHighlighted: Bool { hoveringBox && hoveredWindow == nil }

    var body: some View {
        let _ = RenderProbe.tally("AppWindowGroup")
        let _ = RenderProbe.breadcrumb("AppWindowGroup.body")
        return RenderProbe.measure("AppWindowGroup") { VStack(alignment: .leading, spacing: 10) {
            header

            if windows.isEmpty {
                Text("No open windows")
                    .font(.system(size: 11))
                    .foregroundColor(.primary.opacity(0.4))
            } else {
                LazyVGrid(
                    // Fixed rather than adaptive: the row count is decided by the
                    // box's width up front, so tiles shrink to fit rather than
                    // reflowing to fewer per line.
                    columns: Array(
                        repeating: GridItem(.fixed(tileWidth), spacing: tileGap),
                        count: tilesPerRow
                    ),
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(windows, id: \.id) { window in
                        // No app label on the tile: the box header already names
                        // it, and no accent either — the box carries selection.
                        WindowTile(
                            window: window,
                            showsAppLabel: false,
                            isCurrent: isPinnedWindow(window),
                            isHovered: hoveredWindow == window.id
                        )
                        .onHover { inside in
                            if inside { hoveredWindow = window.id }
                            else if hoveredWindow == window.id { hoveredWindow = nil }
                        }
                        .onTapGesture { onChooseWindow(window) }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(
                    isCurrent ? Color.accentColor.opacity(0.22)
                        : boxHighlighted ? Color.accentColor.opacity(0.12)
                        : Color.primary.opacity(0.05)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    isCurrent ? Color.accentColor
                        : boxHighlighted ? Color.accentColor.opacity(0.7)
                        : Color.primary.opacity(0.15),
                    lineWidth: isCurrent || boxHighlighted ? 3 : 1
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .onHover { hoveringBox = $0 }
        .onTapGesture(perform: onChooseApp)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("All windows of \(app.name)")
        .accessibilityAddTraits(.isButton)
        .animation(.easeOut(duration: 0.12), value: isCurrent)
        .animation(.easeOut(duration: 0.12), value: boxHighlighted)
        } }

    /// Marked only when the pin names this window, so an app-level pin
    /// highlights the box alone and doesn't imply a window was chosen.
    private func isPinnedWindow(_ window: WTWindow) -> Bool {
        guard let titles = pinned?.windowTitles, !titles.isEmpty else { return false }
        return titles.contains { window.title.contains($0) }
    }

    /// The header is the dependable app target — the tiles cover most of the
    /// box, so without this "click the app" often lands on a window instead.
    private var header: some View {
        HStack(spacing: 8) {
            icon
                .frame(width: 20, height: 20)
            Text(app.name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary)
                .lineLimit(1)
            if windows.count > 1 {
                Text("\(windows.count)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundColor(.primary.opacity(0.6))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.primary.opacity(0.12)))
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            // Counts as the box, not a window.
            if inside { hoveredWindow = nil }
        }
        .onTapGesture(perform: onChooseApp)
    }

    @ViewBuilder
    private var icon: some View {
        if let image = appIcon {
            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
        } else {
            Image(systemName: "app.dashed")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .foregroundColor(.primary.opacity(0.4))
        }
    }

    /// Cached: this is read from a view body, once per app box per pane, so
    /// resolving it here meant a Launch Services lookup and a disk read of the
    /// bundle's icon on every pass of the render loop.
    private var appIcon: NSImage? {
        AppIconCache.shared.icon(bundleId: app.bundleId, appName: app.name)
    }
}

/// The "leave it empty" option, shaped like an app box so it reads as a peer.
private struct EmptyChoiceBox: View {
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.dashed")
                .font(.system(size: 13))
                .frame(width: 20, height: 20)
            Text("Empty")
                .font(.system(size: 13, weight: .semibold))
            Text("leave this pane unassigned")
                .font(.system(size: 11))
                .foregroundColor(.primary.opacity(0.45))
            Spacer(minLength: 0)
        }
        .foregroundColor(.primary)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(isCurrent ? Color.accentColor.opacity(0.22) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(
                    isCurrent ? Color.accentColor : Color.primary.opacity(0.25),
                    style: StrokeStyle(lineWidth: isCurrent ? 3 : 1, dash: isCurrent ? [] : [6, 4])
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 14))
        .animation(.easeOut(duration: 0.12), value: isCurrent)
    }
}

private struct WindowTile: View {
    @Environment(\.colorScheme) private var scheme

    let window: WTWindow
    @Environment(\.thumbnailRevision) private var thumbnailRevision
    /// Fill the space offered instead of holding a fixed 16:10 card. Used when
    /// the tile stands for the whole pane, so it takes the pane's proportions.
    var fills = false
    /// Off inside an app group, where the box header already names the app.
    var showsAppLabel = true
    /// This is the window its pane will place.
    var isCurrent = false
    /// The pointer is over this tile, so a click means this window — not its app.
    var isHovered = false

    var body: some View {
        // Referencing the revision is what re-reads the cache as captures land.
        let _ = thumbnailRevision
        let _ = RenderProbe.tally("WindowTile")
        let _ = RenderProbe.breadcrumb("WindowTile.body")

        VStack(alignment: .leading, spacing: 6) {
            if showsAppLabel { appLabel }

            card
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            isCurrent ? Color.accentColor
                                : isHovered ? Color.accentColor.opacity(0.75)
                                : Color.primary.opacity(0.3),
                            lineWidth: isCurrent || isHovered ? 3 : 1
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.accentColor.opacity(isHovered && !isCurrent ? 0.18 : 0))
                        .allowsHitTesting(false)
                )
                .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
        }
        // Named so a particular window can be picked out. Untitled windows fall
        // back to their app, which is all a person has to go on too.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            window.title.isEmpty
                ? "Window of \(window.application)"
                : "Window \(window.title) of \(window.application)"
        )
        // Only a tile drawing a window large needs the native-size capture, and
        // only while it is on screen. Tied to the tile's own lifetime rather
        // than to the app label, which a filling tile may not show at all.
        .onAppear {
            guard fills else { return }
            WindowThumbnailCache.shared.requestFullResolution(for: window.id)
        }
        .onDisappear {
            guard fills else { return }
            WindowThumbnailCache.shared.releaseFullResolution(for: window.id)
        }
    }

    /// Names the app above its preview — screenshots of a blank document or a
    /// dark editor look much alike, and the window title below the preview says
    /// which window, not which app.
    private var appLabel: some View {
        HStack(spacing: 6) {
            if let icon = appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 16, height: 16)
            }
            Text(window.application)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
    }

    private var thumbnail: NSImage? {
        // A pane-filling preview is drawn far larger than the capped thumbnail,
        // where the downscaling would read as blur. Those windows are captured
        // at native size as well; fall back to the thumbnail until the next
        // capture lands, so the tile is never empty while waiting.
        if fills, let full = WindowThumbnailCache.shared.fullImage(for: window.id) {
            return full
        }
        return WindowThumbnailCache.shared.nsImage(for: window.id)
    }

    @ViewBuilder
    private var card: some View {
        if fills {
            cardBody.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            cardBody.aspectRatio(16.0 / 10.0, contentMode: .fit)
        }
    }

    private var cardBody: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 10)
                .fill(scheme.ground.opacity(0.3))

            if let thumbnail {
                // Clipped and non-sizing: a .fill image would otherwise push the
                // card's layout out to the image's own dimensions.
                Color.clear.overlay(
                    Image(nsImage: thumbnail)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                )
                .clipped()
            } else if let icon = appIcon {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(28)
            }

            // Title sits on the tile itself — no separate label row, so the
            // tile stays a single clean rectangle at any size. Stays white on a
            // dark gradient in both appearances: it's over a screenshot, whose
            // content the surface's own palette says nothing about.
            Text(window.title.isEmpty ? window.application : window.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    LinearGradient(
                        colors: [.black.opacity(0), .black.opacity(0.75)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
        }
    }

    private var appIcon: NSImage? {
        AppIconCache.shared.icon(pid: window.pid)
    }
}

// MARK: - Layout switcher

/// Floating layout picker. Deliberately chrome-less — it hovers over the cells
/// rather than living in a sidebar or title bar. Everything the old editor's
/// sidebar did (rename, set key, duplicate, delete) lives in each pill's
/// context menu.
private struct LayoutSwitcherBar: View {
    @ObservedObject var viewModel: OverlayViewModel
    /// How far the notch reaches down this screen. The band's background still
    /// runs to the very top edge — it is the band's *contents* that move down,
    /// so nothing is lost behind the camera housing and the band still reads as
    /// attached to the top of the screen rather than floating below it.
    let topInset: CGFloat
    let onClose: () -> Void

    @State private var closeHovering = false
    @State private var addHovering = false

    /// Width reserved for the close button, and for the empty space opposite
    /// it. See `body` for why the second one exists.
    private static let controlWidth: CGFloat = 34

    /// What `chromeOverlap` reserves: padding above and below, one card, and
    /// whatever the notch takes. Declared here so the two cannot drift apart —
    /// when they did, panes either started under the band or left a gap.
    static func height(topInset: CGFloat) -> CGFloat {
        12 + topInset + LayoutCard.cardHeight + 12
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            closeButton

            Spacer(minLength: 12)

            // Shrink to fit when the layouts fit, scroll when they do not. The
            // cards are deliberately large enough to read the layout's shape
            // off, so five or six fill a laptop screen — shrinking them to make
            // room would give up the only thing the redesign bought.
            ViewThatFits(in: .horizontal) {
                cardRow
                ScrollView(.horizontal, showsIndicators: false) { cardRow }
            }

            Spacer(minLength: 12)

            // Empty, and exactly as wide as the close button opposite. Without
            // it the cards centre on the space left over beside the button
            // rather than on the band, which reads as very slightly off and is
            // worse than an obvious offset because it looks like a mistake.
            Color.clear
                .frame(width: Self.controlWidth, height: 1)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12 + topInset)
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity)
        // Opaque and full width, so the band is the editor's own frame rather
        // than another translucent layer floating in the stack.
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.15))
                .frame(height: 1)
        }
    }

    /// Top-aligned with the cards rather than centred on the band: centred, it
    /// drifted to the middle of a 168pt-tall row and stopped reading as the
    /// window's own close button.
    private var closeButton: some View {
        Button(action: onClose) {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(.primary.opacity(0.75))
                .frame(width: Self.controlWidth, height: Self.controlWidth)
                .background(Circle().fill(Color.primary.opacity(closeHovering ? 0.18 : 0.08)))
        }
        .buttonStyle(.plain)
        .onHover { closeHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: closeHovering)
        .help("Close (esc)")
        .accessibilityLabel("Close layout surface")
        .accessibilityIdentifier("surface.close")
    }

    private var cardRow: some View {
        HStack(alignment: .top, spacing: 12) {
            ForEach(Array(viewModel.layouts.enumerated()), id: \.element.id) { index, layout in
                LayoutCard(
                    viewModel: viewModel,
                    layout: layout,
                    index: index,
                    isActive: layout.id == viewModel.editingLayout?.id
                )
            }

            addButton
        }
    }

    /// Sized and aligned like a card rather than like a toolbar button, so the
    /// row reads as "these layouts, and room for one more".
    private var addButton: some View {
        Button {
            viewModel.addLayout()
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 22, weight: .medium))
                .foregroundColor(.primary.opacity(0.55))
                .frame(width: 64, height: LayoutCard.cardHeight)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(addHovering ? 0.14 : 0.06))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(addHovering ? 0.22 : 0.0),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        // Kept below a selected card's own weight, so hovering reads as
        // reachable rather than as already chosen.
        .onHover { addHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: addHovering)
        .help("New layout")
        .accessibilityLabel("New layout")
        .accessibilityIdentifier("layout.add")
    }
}


/// Cursor feedback for a hover region.
///
/// `push()`/`pop()` is the usual pairing, but a layout chip can be deleted
/// while the pointer is still over it, and then the pop never happens — the
/// cursor stays changed for the rest of the session. Popping on disappear too
/// keeps the stack balanced.
private struct HoverCursor: ViewModifier {
    let cursor: NSCursor
    @State private var inside = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                guard hovering != inside else { return }
                inside = hovering
                if hovering { cursor.push() } else { NSCursor.pop() }
            }
            .onDisappear {
                if inside {
                    NSCursor.pop()
                    inside = false
                }
            }
    }
}

private extension View {
    func hoverCursor(_ cursor: NSCursor) -> some View {
        modifier(HoverCursor(cursor: cursor))
    }
}

/// One layout, as a card: its shape, its shortcut, its name, and which monitor
/// set it is showing.
///
/// This used to be a capsule with a 21x13 thumbnail. The thumbnail was too
/// small to tell a two-column layout from a three-column one at a glance, which
/// left the name doing all the work of identifying a layout whose whole point
/// is its shape.
private struct LayoutCard: View {
    @ObservedObject var viewModel: OverlayViewModel
    let layout: WTLayout
    let index: Int
    let isActive: Bool

    @State private var nameHovering = false
    @State private var cardHovering = false
    @State private var confirmingDelete = false
    @FocusState private var nameFocused: Bool

    static let cardWidth: CGFloat = 178
    static let cardHeight: CGFloat = 168
    private static let previewSize = CGSize(width: 154, height: 96)

    /// Mirrors the dialog's state onto the view model so the window stands down
    /// while it is up. Routed through a Binding rather than set in the button
    /// action because the dialog can also be dismissed by clicking away, and the
    /// flag has to come back down however that happens.
    private var confirmingDeleteBinding: Binding<Bool> {
        Binding(
            get: { confirmingDelete },
            set: { presented in
                confirmingDelete = presented
                viewModel.isConfirmationPresented = presented
            }
        )
    }

    private var isRenaming: Bool { viewModel.renamingLayoutId == layout.id }

    var body: some View {
        card
            // Every operation is reachable here as well as from its own control.
            .contextMenu {
                Button("Rename") { beginRename() }
                Menu("Menu Key") { menuKeyItems }
                Button("Duplicate") { viewModel.duplicateLayout(layout) }
                Divider()
                Button("Delete", role: .destructive) { confirmingDeleteBinding.wrappedValue = true }
                    .disabled(viewModel.layouts.count <= 1)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Layout \(layout.name)")
            .accessibilityIdentifier("layout.pill.\(layout.name)")
            // Renaming is a double-click, and duplicating is in a context menu.
            // Neither is reachable without a mouse, so both are offered as
            // actions as well — which is also the only way anything can drive
            // them from outside.
            .accessibilityAction(named: "Rename") { beginRename() }
            .accessibilityAction(named: "Duplicate") { viewModel.duplicateLayout(layout) }
            // Deleting writes the config straight away and there is no undo for
            // it, unlike edits to a layout's panes.
            .confirmationDialog(
                "Delete “\(layout.name)”?",
                isPresented: confirmingDeleteBinding,
                titleVisibility: .visible
            ) {
                Button("Delete Layout", role: .destructive) {
                    viewModel.deleteLayout(layout)
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This layout will be removed from your configuration. This cannot be undone.")
            }
    }

    /// Single click applies the layout, double click renames it; declaring the
    /// two-tap gesture first is what lets SwiftUI give it precedence. The
    /// delete button and the set menu sit inside and take their own clicks
    /// first.
    @ViewBuilder
    private var card: some View {
        if isRenaming {
            cardBody
        } else {
            cardBody
                .onTapGesture(count: 2) { beginRename() }
                .onTapGesture { viewModel.selectLayout(at: index) }
        }
    }

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            preview
            monitorSetMenu
        }
        .padding(10)
        .frame(width: Self.cardWidth, height: Self.cardHeight, alignment: .top)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(cardFill))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(cardBorder), lineWidth: isActive ? 2.5 : 1)
        )
        // The delete control straddles the corner rather than sitting inside,
        // so it never competes with the preview for width.
        .overlay(alignment: .topLeading) {
            deleteButton
                // Hidden by clipping, never by opacity. `.opacity(0)` removes a
                // view from the accessibility tree outright — that cost twelve
                // interface assertions the last time it was tried here, and
                // left the control undriveable and invisible to VoiceOver.
                // Clipping keeps it addressable in both states.
                //
                // Revealing it cannot shift the bar, either: the card is a
                // fixed size and this is an overlay on its corner, which is
                // what made the old hover-revealed trash unworkable — that one
                // resized the chip under the pointer and moved everything
                // along the row as you swept across it.
                .frame(width: showsDelete ? 18 : 0)
                .clipped()
                .offset(x: -7, y: -7)
        }
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { cardHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: cardHovering)
    }

    /// On the card being pointed at, and on the selected one. Four permanently
    /// visible delete buttons made the bar read as though deleting layouts were
    /// the main thing it was for.
    private var showsDelete: Bool { cardHovering || isActive }

    /// Selected outweighs hovered: a hovered card should look reachable, not
    /// look chosen.
    private var cardFill: Double {
        if isRenaming || isActive { return 0.20 }
        return cardHovering ? 0.13 : 0.06
    }

    private var cardBorder: Double {
        if isActive { return 0.55 }
        return cardHovering ? 0.22 : 0.10
    }

    // MARK: Header

    private var header: some View {
        // Baseline, not centre: the shortcut is 10pt against the name's 13pt,
        // so centring them leaves the smaller text floating high.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            keyBadge

            if isRenaming {
                TextField("Name", text: $viewModel.renameDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                    // Explicit width, not the space the HStack happens to
                    // leave. A plain TextField has no intrinsic width, so on a
                    // fixed-width card it collapses to nothing — it is still in
                    // the accessibility tree, still focusable in principle, and
                    // completely unclickable, so the driver's click to focus it
                    // landed on the card behind and every keystroke went
                    // nowhere. The rename silently did not happen.
                    .frame(width: Self.cardWidth - 60)
                    .focused($nameFocused)
                    .onSubmit { viewModel.commitRename() }
                    .onExitCommand { viewModel.cancelRename() }
                    .onAppear { nameFocused = true }
                    // Unlabelled, this field was invisible to VoiceOver and to
                    // anything driving the interface — a text box with no name.
                    .accessibilityLabel("Layout name")
                    .accessibilityIdentifier("layout.nameField")
            } else {
                Text(layout.name.isEmpty ? "Untitled" : layout.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Renaming is a double-click with nothing to suggest it.
                    // The tint is drawn as a background with negative insets so
                    // revealing it cannot change the card's width.
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.primary.opacity(nameHovering ? 0.14 : 0))
                            .padding(EdgeInsets(top: -2, leading: -4, bottom: -2, trailing: -4))
                    )
                    .onHover { nameHovering = $0 }
                    .hoverCursor(.iBeam)
                    .help("Double-click to rename")

                Spacer(minLength: 0)
            }
        }
    }

    /// A plain badge rather than the drawn keycap it replaces. The keycap was a
    /// menu button for a setting changed once, and it cost more width than the
    /// name beside it.
    private var keyBadge: some View {
        Text(keyChipLabel)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundColor(.primary.opacity(layout.quickKey?.isEmpty == false ? 0.85 : 0.45))
            .help("Menu bar shortcut \(keyChipLabel) — right-click to change")
            .accessibilityHidden(true)
    }

    // MARK: Preview

    /// The layout's shape, drawn by the same renderer the menubar menu uses so
    /// that the two always agree.
    ///
    /// Not MultiMonitorPreviewView: that is built for thumbnails several times
    /// this size, and its stack's fanned cards have floor sizes that stop
    /// scaling down, so every layout came out as the same orange blob.
    private var preview: some View {
        Image(nsImage: NSImage.layoutIcon(
            for: layout,
            size: NSSize(width: Self.previewSize.width, height: Self.previewSize.height)
        ))
        .renderingMode(.template)
        .foregroundStyle(.primary.opacity(0.8))
        .frame(width: Self.previewSize.width, height: Self.previewSize.height)
        .accessibilityHidden(true)
    }

    // MARK: Monitor set

    /// Which monitor set this layout is showing, and a menu to change it.
    ///
    /// Only selection lives here. Adding a display to a set happens on that
    /// display's own overlay, where there is something to point at; taking one
    /// out happens on the canvas. A set's membership is a property of the
    /// screens, so editing it from a 178pt card was always the wrong place.
    private var monitorSetMenu: some View {
        let setIndex = viewModel.displayedScreenSetIndex(for: layout)
        let available = viewModel.isScreenSetAvailable(setIndex, in: layout)

        return Menu {
            ForEach(layout.screenSets.indices, id: \.self) { i in
                Button {
                    viewModel.selectLayout(at: index)
                    viewModel.selectScreenSet(i)
                } label: {
                    Label(
                        viewModel.screenSetTitle(i, in: layout),
                        systemImage: i == setIndex ? "checkmark" : ""
                    )
                }
            }

            Divider()

            Button("New Set with Attached Displays") {
                viewModel.selectLayout(at: index)
                viewModel.addScreenSetForCurrentDisplays()
            }

            // The fallback is the primary display alone and is what a layout
            // falls back to when nothing else matches, so it cannot be removed.
            if setIndex != WTLayout.defaultScreenSetIndex {
                Button("Delete This Set", role: .destructive) {
                    viewModel.selectLayout(at: index)
                    viewModel.removeScreenSet(at: setIndex)
                }
            }
        } label: {
            // Icon and text only, and no menuIndicator(.hidden).
            //
            // A borderlessButton menu renders its label's content but discards
            // any frame, background or border set on it, so the decoration
            // hangs off the Menu below instead. It also would not draw a
            // trailing chevron of our own — two attempts at one came out
            // invisible — so the indicator is left to the system, which puts
            // its own at the trailing edge of whatever width the Menu is
            // given. That is why there is no .fixedSize() here: the Menu takes
            // the card's width, and the indicator lands against its right edge
            // where a pop-up button's belongs.
            HStack(spacing: 5) {
                Image(systemName: available ? "display" : "display.trianglebadge.exclamationmark")
                    .font(.system(size: 10, weight: .medium))
                Text(viewModel.screenSetTitle(setIndex, in: layout))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundColor(.primary.opacity(available ? 0.85 : 0.45))
        }
        .menuStyle(.borderlessButton)
        .frame(width: Self.cardWidth - 34, alignment: .leading)
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.primary.opacity(0.15))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.20), lineWidth: 1)
        )
        .help(setHelp(index: setIndex, available: available))
        .accessibilityLabel("Monitor set for \(layout.name)")
        .accessibilityIdentifier("layout.screenSet.\(layout.name)")
    }

    /// Says which displays a set needs, and whether they are here.
    private func setHelp(index: Int, available: Bool) -> String {
        guard index != WTLayout.defaultScreenSetIndex else {
            return "The primary display on its own. Used whenever no other set matches."
        }
        guard let set = layout.screenSets[safe: index] else { return "Monitor set" }
        let needed = set.requiredDisplayNames.sorted().joined(separator: ", ")
        return available ? "Applies with: \(needed)" : "Not connected: needs \(needed)"
    }

    // MARK: Controls

    /// Always present and always visible.
    ///
    /// A hover-revealed trash used to resize the chip under the pointer, which
    /// shifted the whole bar as you moved across it; a card is a fixed size, so
    /// the control can simply live in the corner. It must stay a real button —
    /// an .accessibilityAction is not enough, because AXUIElementPerformAction
    /// reports success on a custom action and does nothing, leaving VoiceOver
    /// and anything driving the interface both stuck.
    private var deleteButton: some View {
        Button {
            confirmingDeleteBinding.wrappedValue = true
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundColor(.primary.opacity(0.65))
                .frame(width: 18, height: 18)
                .background(
                    Circle().fill(Color(nsColor: .windowBackgroundColor))
                )
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(viewModel.layouts.count <= 1)
        .help("Delete this layout")
        // Named, not just "button". VoiceOver announced every control in this
        // surface identically, and nothing could address one from outside.
        .accessibilityLabel("Delete layout \(layout.name)")
        .accessibilityIdentifier("layout.delete.\(layout.name)")
    }

    /// Clicking picks this layout's menu bar shortcut. When none is set it
    /// falls back to showing the positional ⌘1–⌘9, which always works inside
    /// this surface regardless of what's assigned here.
    @ViewBuilder
    private var menuKeyItems: some View {
        Button {
            setQuickKey(nil)
        } label: {
            Label("None", systemImage: layout.quickKey == nil ? "checkmark" : "")
        }

        Divider()

        ForEach(quickKeyChoices, id: \.self) { choice in
            Button {
                setQuickKey(choice)
            } label: {
                Label("⌘\(choice.uppercased())",
                      systemImage: layout.quickKey == choice ? "checkmark" : "")
            }
        }
    }

    private var keyChipLabel: String {
        if let quickKey = layout.quickKey, !quickKey.isEmpty {
            return "⌘\(quickKey.uppercased())"
        }
        return index < 9 ? "⌘\(index + 1)" : "⌘–"
    }

    private var quickKeyChoices: [String] {
        (1...9).map(String.init) + "abcdefghijklmnopqrstuvwxyz".map(String.init)
    }

    private func beginRename() {
        viewModel.beginRename(layout)
    }

    private func setQuickKey(_ key: String?) {
        var updated = layout
        updated.quickKey = key
        viewModel.updateLayoutMeta(updated)
    }
}
