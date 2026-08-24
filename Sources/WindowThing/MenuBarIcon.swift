import AppKit
import WindowThingCore

extension NSImage {
    /// Creates a menubar icon that looks like a widescreen display with two windows
    static func menuBarIcon(size: NSSize = NSSize(width: 18, height: 18)) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let padding: CGFloat = 1.5
            let screenRect = rect.insetBy(dx: padding, dy: padding + 1)

            // Monitor dimensions - widescreen aspect ratio
            let monitorWidth = screenRect.width
            let monitorHeight = screenRect.height * 0.75
            let monitorY = screenRect.minY + (screenRect.height - monitorHeight) * 0.55

            // Screen bezel (outer frame of monitor)
            let bezelRadius: CGFloat = 1.5
            let bezelRect = NSRect(
                x: screenRect.minX,
                y: monitorY,
                width: monitorWidth,
                height: monitorHeight
            )
            let bezelPath = NSBezierPath(roundedRect: bezelRect, xRadius: bezelRadius, yRadius: bezelRadius)
            bezelPath.lineWidth = 1.2
            bezelPath.stroke()

            // Inner screen area
            let screenInset: CGFloat = 2.0
            let innerScreenRect = bezelRect.insetBy(dx: screenInset, dy: screenInset)

            // Simple vertical split line down the middle
            let splitPath = NSBezierPath()
            splitPath.move(to: NSPoint(x: innerScreenRect.midX, y: innerScreenRect.minY))
            splitPath.line(to: NSPoint(x: innerScreenRect.midX, y: innerScreenRect.maxY))
            splitPath.lineWidth = 0.9
            splitPath.stroke()

            // Base - just a horizontal line below the monitor
            let baseWidth: CGFloat = monitorWidth * 0.65
            let baseY = monitorY - 3.0
            let basePath = NSBezierPath()
            basePath.move(to: NSPoint(x: bezelRect.midX - baseWidth/2, y: baseY))
            basePath.line(to: NSPoint(x: bezelRect.midX + baseWidth/2, y: baseY))
            basePath.lineWidth = 1.2
            basePath.stroke()

            return true
        }

        image.isTemplate = true
        return image
    }

    /// Creates a menubar icon with a more detailed split pattern
    static func menuBarIconWithColumns(size: NSSize = NSSize(width: 18, height: 18)) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let padding: CGFloat = 1.5
            let screenRect = rect.insetBy(dx: padding, dy: padding + 1)

            // Monitor dimensions
            let monitorWidth = screenRect.width
            let monitorHeight = screenRect.height * 0.75
            let monitorY = screenRect.minY + (screenRect.height - monitorHeight) * 0.6

            // Screen bezel
            let bezelRadius: CGFloat = 1.5
            let bezelRect = NSRect(
                x: screenRect.minX,
                y: monitorY,
                width: monitorWidth,
                height: monitorHeight
            )
            let bezelPath = NSBezierPath(roundedRect: bezelRect, xRadius: bezelRadius, yRadius: bezelRadius)
            bezelPath.lineWidth = 1.2
            bezelPath.stroke()

            // Inner screen area
            let screenInset: CGFloat = 1.8
            let innerScreenRect = bezelRect.insetBy(dx: screenInset, dy: screenInset)

            // Draw two split lines (thirds layout)
            let thirdWidth = innerScreenRect.width / 3
            for i in 1...2 {
                let x = innerScreenRect.minX + thirdWidth * CGFloat(i)
                let splitPath = NSBezierPath()
                splitPath.move(to: NSPoint(x: x, y: innerScreenRect.minY))
                splitPath.line(to: NSPoint(x: x, y: innerScreenRect.maxY))
                splitPath.lineWidth = 0.8
                splitPath.stroke()
            }

            // Monitor stand
            let standWidth: CGFloat = monitorWidth * 0.25
            let standHeight: CGFloat = 2.5
            let standPath = NSBezierPath()

            let standTop = monitorY
            let standBottom = standTop - standHeight
            let standCenterX = bezelRect.midX

            standPath.move(to: NSPoint(x: standCenterX - standWidth/2 + 1, y: standTop))
            standPath.line(to: NSPoint(x: standCenterX - standWidth/2, y: standBottom))
            standPath.line(to: NSPoint(x: standCenterX + standWidth/2, y: standBottom))
            standPath.line(to: NSPoint(x: standCenterX + standWidth/2 - 1, y: standTop))
            standPath.lineWidth = 1.0
            standPath.stroke()

            // Base
            let baseWidth: CGFloat = monitorWidth * 0.45
            let baseHeight: CGFloat = 1.5
            let baseRect = NSRect(
                x: standCenterX - baseWidth/2,
                y: standBottom - baseHeight,
                width: baseWidth,
                height: baseHeight
            )
            let basePath = NSBezierPath(roundedRect: baseRect, xRadius: 0.5, yRadius: 0.5)
            basePath.fill()

            return true
        }

        image.isTemplate = true
        return image
    }

    /// Creates a menu item icon representing a layout structure
    /// The icon shows a simplified view of how windows are arranged
    static func layoutIcon(for layout: Layout, size: NSSize = NSSize(width: 16, height: 16)) -> NSImage {
        LayoutIconCache.shared.image(for: layout, size: size) {
            drawLayoutIcon(for: layout, size: size)
        }
    }

    private static func drawLayoutIcon(for layout: Layout, size: NSSize) -> NSImage {
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            // Everything here was tuned for the 16pt menubar icon. The layout
            // bar draws the same graphic six times that size, where a 1.5pt
            // corner reads as a square and a hairline separator all but
            // disappears. Strokes grow with the square root of the size — a
            // proportional stroke at 96pt would be a fat black bar — while the
            // corner grows linearly, since that is what keeps the silhouette
            // looking like the same object. At 16pt both are identities, so the
            // menubar is unchanged.
            let strokeScale = max(1.0, (size.height / 16.0).squareRoot())
            let padding: CGFloat = 1.0 * strokeScale
            let screenRect = rect.insetBy(dx: padding, dy: padding)

            // Draw the monitor outline
            let cornerRadius = max(1.5, size.height * 0.075)
            let bezelPath = NSBezierPath(
                roundedRect: screenRect,
                xRadius: cornerRadius,
                yRadius: cornerRadius
            )
            bezelPath.lineWidth = 1.0 * strokeScale
            bezelPath.stroke()

            // Get the primary display's layout
            guard let screenSet = layout.screenSets.first,
                  let primaryLayout = screenSet.layouts[ScreenConfig.primaryKey] else {
                return true
            }

            // The splits are drawn right up to the inside of the bezel, so a
            // divider meets the monitor's edge the way a real one does. Inset by
            // half the bezel's line width and no more: the stroke straddles
            // screenRect, so its inner face sits half a point inside.
            let innerRect = screenRect.insetBy(dx: bezelPath.lineWidth / 2,
                                               dy: bezelPath.lineWidth / 2)

            // Draw the layout structure
            drawLayoutNode(primaryLayout, in: innerRect, strokeScale: strokeScale)

            return true
        }

        image.isTemplate = true
        return image
    }

    /// Recursively draws a layout node structure
    private static func drawLayoutNode(_ node: LayoutNode, in rect: NSRect, strokeScale: CGFloat = 1.0) {
        switch node.type {
        case .columns:
            if let children = node.columns {
                drawColumns(children, in: rect, strokeScale: strokeScale)
            }
        case .rows:
            if let children = node.rows {
                drawRows(children, in: rect, strokeScale: strokeScale)
            }
        case .pinned, .empty, .stack, .floatZoomed:
            // Single cell or unsupported types, nothing to draw inside
            break
        }
    }

    private static func drawColumns(_ children: [LayoutNode], in rect: NSRect, strokeScale: CGFloat = 1.0) {
        guard children.count > 1, rect.width > 1, rect.height > 1 else { return }

        let defaultP = 100.0 / CGFloat(children.count)
        let total = children.reduce(CGFloat(0)) { $0 + CGFloat($1.percentage ?? Double(defaultP)) }
        guard total > 0 else { return }

        var x = rect.minX
        for (index, child) in children.enumerated() {
            let percentage = CGFloat(child.percentage ?? Double(defaultP))
            let width = rect.width * (percentage / total)

            if index > 0 {
                let separatorPath = NSBezierPath()
                separatorPath.move(to: NSPoint(x: x, y: rect.minY))
                separatorPath.line(to: NSPoint(x: x, y: rect.maxY))
                separatorPath.lineWidth = 0.8 * strokeScale
                separatorPath.stroke()
            }

            if width > 2 {
                // Not inset: a nested split has to reach this column's own edges
                // for its dividers to meet the ones around it.
                let columnRect = NSRect(x: x, y: rect.minY, width: width, height: rect.height)
                drawLayoutNode(child, in: columnRect, strokeScale: strokeScale)
            }

            x += width
        }
    }

    private static func drawRows(_ children: [LayoutNode], in rect: NSRect, strokeScale: CGFloat = 1.0) {
        guard children.count > 1, rect.width > 1, rect.height > 1 else { return }

        let defaultP = 100.0 / CGFloat(children.count)
        let total = children.reduce(CGFloat(0)) { $0 + CGFloat($1.percentage ?? Double(defaultP)) }
        guard total > 0 else { return }

        var y = rect.maxY
        for (index, child) in children.enumerated() {
            let percentage = CGFloat(child.percentage ?? Double(defaultP))
            let height = rect.height * (percentage / total)

            if index > 0 {
                let separatorPath = NSBezierPath()
                separatorPath.move(to: NSPoint(x: rect.minX, y: y))
                separatorPath.line(to: NSPoint(x: rect.maxX, y: y))
                separatorPath.lineWidth = 0.8 * strokeScale
                separatorPath.stroke()
            }

            if height > 2 {
                // Not inset, for the same reason as the columns above.
                let rowRect = NSRect(x: rect.minX, y: y - height, width: rect.width, height: height)
                drawLayoutNode(child, in: rowRect, strokeScale: strokeScale)
            }

            y -= height
        }
    }
}

/// Memoises the drawn icon per layout, per size.
///
/// The layout bar draws this at 154x96 for every layout at once, and SwiftUI
/// re-evaluates those bodies on any change to the view model — including each
/// keystroke while renaming. Redrawing six bitmaps of that size per keystroke
/// was slow enough to drop characters: the interface tests caught it as a typed
/// "Two Words" arriving as "Two Word". At the menubar's 16pt the redraw was
/// cheap enough that this never mattered before.
///
/// Keyed on identity and size, and validated against the layout's whole value,
/// so any change to a layout's shape or name misses and redraws. Bounded by the
/// number of layouts times the two sizes actually asked for.
private final class LayoutIconCache: @unchecked Sendable {
    static let shared = LayoutIconCache()

    private struct Key: Hashable {
        let id: UUID
        let width: CGFloat
        let height: CGFloat
    }

    private var entries: [Key: (layout: Layout, image: NSImage)] = [:]
    private let lock = NSLock()

    func image(for layout: Layout, size: NSSize, draw: () -> NSImage) -> NSImage {
        let key = Key(id: layout.id, width: size.width, height: size.height)

        lock.lock()
        if let hit = entries[key], hit.layout == layout {
            lock.unlock()
            return hit.image
        }
        lock.unlock()

        // Drawn outside the lock: it is the expensive part, and holding a lock
        // across it would serialise every card in the bar behind the first.
        let image = draw()

        lock.lock()
        entries[key] = (layout, image)
        lock.unlock()

        return image
    }
}
