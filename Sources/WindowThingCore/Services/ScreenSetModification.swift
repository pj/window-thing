import Foundation

/// Pure functions for editing screen sets (adding, removing, renaming display keys).
public enum ScreenSetModification {

    /// The standard default layout node for a newly-added display.
    public static var defaultDisplayNode: LayoutNode { .stackAll() }

    /// Add a new display key to a screen config with a given layout node.
    /// If the key already exists, replaces its layout node.
    public static func addDisplay(
        key: String,
        defaultNode: LayoutNode = .stackAll(),
        to screenConfig: ScreenConfig
    ) -> ScreenConfig {
        var layouts = screenConfig.layouts
        layouts[key] = defaultNode
        return ScreenConfig(layouts: layouts)
    }

    /// Remove a display key from a screen config.
    /// Returns nil if the key doesn't exist.
    public static func removeDisplay(
        key: String,
        from screenConfig: ScreenConfig
    ) -> ScreenConfig? {
        guard screenConfig.layouts[key] != nil else { return nil }
        var layouts = screenConfig.layouts
        layouts.removeValue(forKey: key)
        return ScreenConfig(layouts: layouts)
    }

    /// Rename a display key within a screen config, preserving its layout node.
    /// Returns nil if oldKey doesn't exist or newKey already exists.
    public static func renameDisplay(
        from oldKey: String,
        to newKey: String,
        in screenConfig: ScreenConfig
    ) -> ScreenConfig? {
        guard let node = screenConfig.layouts[oldKey] else { return nil }
        guard screenConfig.layouts[newKey] == nil else { return nil }
        var layouts = screenConfig.layouts
        layouts.removeValue(forKey: oldKey)
        layouts[newKey] = node
        return ScreenConfig(layouts: layouts)
    }
}

// MARK: - Layout Convenience Extensions

extension Layout {
    /// Return a copy with a new display key added to the screen set at `index`.
    public func addingDisplay(
        key: String,
        defaultNode: LayoutNode = .stackAll(),
        toScreenSetAt index: Int
    ) -> Layout? {
        guard index >= 0 && index < screenSets.count else { return nil }
        var copy = self
        copy.screenSets[index] = ScreenSetModification.addDisplay(
            key: key, defaultNode: defaultNode, to: screenSets[index]
        )
        return copy
    }

    /// Return a copy with a display key removed from the screen set at `index`.
    /// Returns nil if the key doesn't exist in that screen set.
    public func removingDisplay(
        key: String,
        fromScreenSetAt index: Int
    ) -> Layout? {
        guard index >= 0 && index < screenSets.count,
              let updated = ScreenSetModification.removeDisplay(key: key, from: screenSets[index])
        else { return nil }
        var copy = self
        copy.screenSets[index] = updated
        return copy
    }

    /// Return a copy with a display key renamed in the screen set at `index`.
    /// Returns nil if oldKey doesn't exist or newKey already exists.
    public func renamingDisplay(
        from oldKey: String,
        to newKey: String,
        inScreenSetAt index: Int
    ) -> Layout? {
        guard index >= 0 && index < screenSets.count,
              let updated = ScreenSetModification.renameDisplay(from: oldKey, to: newKey, in: screenSets[index])
        else { return nil }
        var copy = self
        copy.screenSets[index] = updated
        return copy
    }
}

// MARK: - Stack invariant

public extension ScreenConfig {
    /// Every monitor holding a stack. A layout is meant to have exactly one
    /// across all its displays — that single stack is where unpinned windows go.
    var stackKeys: [String] {
        layouts
            .filter { $0.value.findStackLocation() != nil }
            .keys
            .sorted { lhs, _ in lhs == ScreenConfig.primaryKey }
    }

    var containsStack: Bool { !stackKeys.isEmpty }

    /// A copy with any surplus stacks demoted to empty panes, keeping one.
    ///
    /// The primary display keeps it when it has one, since that's where it
    /// usually belongs; otherwise the first monitor holding one does.
    func deduplicatingStacks() -> ScreenConfig {
        let keys = stackKeys
        guard keys.count > 1 else { return self }

        let keeper = keys[0]
        var copy = self
        for key in keys.dropFirst() {
            guard let node = copy.layouts[key],
                  let indices = node.findStackLocation() else { continue }
            let path = NodePath(indices)
            let percentage = (path.isRoot ? node : path.node(in: node))?.percentage
            copy.layouts[key] = node.replacingNode(
                at: indices,
                with: .empty(percentage: percentage ?? 100)
            ) ?? node
        }
        return copy
    }
}

public extension Layout {
    /// A copy with the one-stack-per-screen-set invariant restored.
    func deduplicatingStacks() -> Layout {
        var copy = self
        copy.screenSets = screenSets.map { $0.deduplicatingStacks() }
        return copy
    }
}

// MARK: - Availability

public extension ScreenConfig {
    /// The displays this set names, ignoring `$PRIMARY` — which matches
    /// whatever the main display happens to be and so is always satisfied.
    var requiredDisplayNames: Set<String> {
        Set(layouts.keys.filter { $0 != ScreenConfig.primaryKey })
    }

    /// A set describes one particular arrangement of screens, so it only
    /// applies when every screen it names is actually attached. A set built for
    /// a desk with two externals means nothing on a laptop on its own.
    func isAvailable(with displays: [Display]) -> Bool {
        requiredDisplayNames.isSubset(of: Set(displays.map(\.name)))
    }

    /// Names the main display and nothing else — the shape of the fallback set.
    ///
    /// Not the same as *being* the fallback: a set is the fallback by position,
    /// not by content, or the first monitor added to a new set would turn it
    /// into an ordinary one and there would be no way to build one up.
    var containsOnlyPrimary: Bool {
        Set(layouts.keys) == [ScreenConfig.primaryKey]
    }
}

// MARK: - The fallback screen set

public extension Layout {
    /// Where the fallback set lives. Always first, so "the default" is a
    /// position rather than a flag in the file.
    static var defaultScreenSetIndex: Int { 0 }

    /// The primary display on its own, showing everything.
    ///
    /// A layout is a logical arrangement, and which set applies depends on what
    /// is plugged in — so every layout needs one that always applies, or it
    /// would be undefined on an unfamiliar set of screens. Every Mac has a main
    /// display, which is why this one can never fail to match.
    static var defaultScreenSet: ScreenConfig {
        ScreenConfig(layouts: [ScreenConfig.primaryKey: .stackAll()])
    }

    /// Whether the first set is already a primary-only fallback.
    var hasDefaultScreenSet: Bool {
        screenSets.first?.containsOnlyPrimary ?? false
    }

    /// A copy that is guaranteed to start with a fallback set.
    ///
    /// Layouts written before this existed may lead with any arrangement, or
    /// have none at all. Their sets are kept as they are, with a fallback put
    /// in front — so a layout that used to fall back to a synthesised stack now
    /// falls back to a set you can see and edit.
    func normalizingScreenSets() -> Layout {
        guard !hasDefaultScreenSet else { return self }
        var copy = self
        copy.screenSets.insert(Self.defaultScreenSet, at: Self.defaultScreenSetIndex)
        return copy
    }

    /// Whether the set at `index` applies to the displays currently attached.
    func screenSetIsAvailable(at index: Int, displays: [Display]) -> Bool {
        guard index >= 0, index < screenSets.count else { return false }
        return screenSets[index].isAvailable(with: displays)
    }

    /// A copy with a screen set removed. Refuses the fallback: without it a
    /// layout would have nothing to fall back to on unfamiliar screens.
    func removingScreenSet(at index: Int) -> Layout? {
        guard index != Self.defaultScreenSetIndex,
              index >= 0, index < screenSets.count else { return nil }
        var copy = self
        copy.screenSets.remove(at: index)
        return copy
    }
}
