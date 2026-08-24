import Testing
@testable import WindowThingCore

/// The fallback screen set, and when a set applies at all.
///
/// A layout is a logical arrangement whose meaning depends on what is plugged
/// in: the same "Half Split" means one thing on a laptop and another on a desk
/// with two externals. Each screen set is one of those meanings, and the
/// fallback is the one that always applies.
@Suite("Default screen set")
struct DefaultScreenSetTests {

    private func display(_ name: String, main: Bool = false, id: Int = 1) -> Display {
        Display(
            id: id,
            name: name,
            frame: WindowFrame(x: 0, y: 0, width: 1920, height: 1080),
            isMain: main
        )
    }

    private var laptopOnly: [Display] { [display("Built-in Retina Display", main: true)] }
    private var desk: [Display] {
        [display("Built-in Retina Display", main: true, id: 1), display("Studio Display", id: 2)]
    }

    // MARK: - Shape

    @Test("The fallback names the primary display and nothing else")
    func fallbackIsPrimaryOnly() {
        #expect(Layout.defaultScreenSet.containsOnlyPrimary)
        #expect(Layout.defaultScreenSet.requiredDisplayNames.isEmpty)
    }

    @Test("The fallback shows everything, so a layout is never empty on unfamiliar screens")
    func fallbackIsFullscreen() {
        let node = Layout.defaultScreenSet.layouts[ScreenConfig.primaryKey]
        #expect(node?.type == .stack)
        #expect(node?.stackRemaining == true)
    }

    // MARK: - Normalizing

    @Test("A layout without a fallback gains one, in front of what it had")
    func normalizingInsertsFallback() {
        let deskSet = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
        let layout = Layout(name: "Desk", screenSets: [deskSet])
        #expect(!layout.hasDefaultScreenSet)

        let normalized = layout.normalizingScreenSets()
        #expect(normalized.hasDefaultScreenSet)
        #expect(normalized.screenSets.count == 2)
        // The arrangement it already had is kept, just no longer first.
        #expect(normalized.screenSets[1] == deskSet)
    }

    @Test("A layout that already leads with a fallback is left alone")
    func normalizingIsIdempotent() {
        let layout = Layout(name: "Fine", screenSets: [Layout.defaultScreenSet])
        #expect(layout.normalizingScreenSets() == layout)
        #expect(layout.normalizingScreenSets().normalizingScreenSets() == layout)
    }

    @Test("A layout with no screen sets at all gains a fallback")
    func normalizingEmptyLayout() {
        let layout = Layout(name: "Empty", screenSets: [])
        let normalized = layout.normalizingScreenSets()
        #expect(normalized.screenSets.count == 1)
        #expect(normalized.hasDefaultScreenSet)
    }

    // MARK: - Availability

    @Test("A set applies only when every display it names is attached")
    func availabilityNeedsEveryDisplay() {
        let deskSet = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
        #expect(deskSet.isAvailable(with: desk))
        #expect(!deskSet.isAvailable(with: laptopOnly))
    }

    @Test("The fallback applies whatever is plugged in")
    func fallbackAlwaysApplies() {
        #expect(Layout.defaultScreenSet.isAvailable(with: laptopOnly))
        #expect(Layout.defaultScreenSet.isAvailable(with: desk))
        #expect(Layout.defaultScreenSet.isAvailable(with: []))
    }

    @Test("A set naming two externals does not apply when only one is attached")
    func partialMatchIsNotAvailable() {
        let bigDesk = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty(),
            "LG UltraFine": .empty()
        ])
        #expect(!bigDesk.isAvailable(with: desk))
    }

    // MARK: - Deleting

    @Test("The fallback cannot be removed")
    func fallbackIsNotRemovable() {
        let layout = Layout(name: "L", screenSets: [
            Layout.defaultScreenSet,
            ScreenConfig(layouts: [ScreenConfig.primaryKey: .stackAll(), "Studio Display": .empty()])
        ])
        #expect(layout.removingScreenSet(at: Layout.defaultScreenSetIndex) == nil)
    }

    @Test("Any other set can be removed, and the fallback stays first")
    func otherSetsAreRemovable() {
        let layout = Layout(name: "L", screenSets: [
            Layout.defaultScreenSet,
            ScreenConfig(layouts: [ScreenConfig.primaryKey: .stackAll(), "Studio Display": .empty()])
        ])
        let updated = layout.removingScreenSet(at: 1)
        #expect(updated?.screenSets.count == 1)
        #expect(updated?.hasDefaultScreenSet == true)
    }

    @Test("Removing out of range is refused rather than trapping")
    func removingOutOfRange() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet])
        #expect(layout.removingScreenSet(at: 7) == nil)
        #expect(layout.removingScreenSet(at: -1) == nil)
    }

    // MARK: - Which set wins

    @Test("A matching multi-display set is preferred over the fallback")
    func specificSetWinsWhenAvailable() {
        let deskSet = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])
        #expect(layout.matchingScreenSet(for: desk) == deskSet)
    }

    @Test("The fallback is used when the specific set's displays are missing")
    func fallbackWinsWhenUnplugged() {
        let deskSet = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])
        #expect(layout.matchingScreenSet(for: laptopOnly) == Layout.defaultScreenSet)
    }
}
