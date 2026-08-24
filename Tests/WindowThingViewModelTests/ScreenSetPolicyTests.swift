import Testing
import Foundation
import CoreGraphics
@testable import WindowThingCore
@testable import WindowThingViewModel

/// The rules around screen sets that live above the model: which sets accept
/// monitors, which are available, and what a new set is seeded with.
@Suite("Screen set policy")
struct ScreenSetPolicyTests {

    private func display(_ name: String, main: Bool = false, id: Int = 1) -> Display {
        Display(id: id, name: name,
                frame: WindowFrame(x: 0, y: 0, width: 1920, height: 1080),
                isMain: main)
    }

    /// Built on mocks, never the shared singletons.
    ///
    /// `OverlayViewModel()` uses the real ConfigManager and LayoutManager, so
    /// any test that edits a layout writes to the developer's own
    /// ~/Library/Application Support/WindowThing/config.yaml — these tests
    /// overwrote a real configuration with their fixtures before this was
    /// caught. Every view-model test in this target constructs the mocks
    /// explicitly for that reason.
    private func makeVM(layout: Layout, displays: [Display]) -> OverlayViewModel {
        let lm = MockLayoutManager()
        lm.layouts = [layout]
        let wm = MockWindowManager()
        wm.displays = displays
        let cm = MockConfigManager()
        let vm = OverlayViewModel(windowManager: wm, layoutManager: lm, configManager: cm)
        vm.layouts = [layout]
        vm.originalLayouts = [layout]
        vm.editingLayout = layout
        vm.displays = displays
        return vm
    }

    private var deskDisplays: [Display] {
        [display("Built-in", main: true, id: 1), display("Studio Display", id: 2)]
    }

    private var deskSet: ScreenConfig {
        ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
    }

    @Test("The fallback refuses monitors, so it keeps always applying")
    func fallbackRefusesMonitors() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.addMonitor("Studio Display", toScreenSetAt: Layout.defaultScreenSetIndex)

        #expect(vm.editingLayout?.screenSets[0].containsOnlyPrimary == true)
    }

    @Test("An ordinary set accepts an attached monitor")
    func ordinarySetAcceptsMonitor() {
        let layout = Layout(name: "L", screenSets: [
            Layout.defaultScreenSet,
            ScreenConfig(layouts: [ScreenConfig.primaryKey: .stackAll()])
        ])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.addMonitor("Studio Display", toScreenSetAt: 1)

        #expect(vm.editingLayout?.screenSets[1].layouts["Studio Display"] != nil)
    }

    @Test("A monitor that is not attached cannot be added")
    func detachedMonitorRefused() {
        let layout = Layout(name: "L", screenSets: [
            Layout.defaultScreenSet,
            ScreenConfig(layouts: [ScreenConfig.primaryKey: .stackAll()])
        ])
        // Only the laptop is plugged in.
        let vm = makeVM(layout: layout, displays: [display("Built-in", main: true)])

        vm.addMonitor("Studio Display", toScreenSetAt: 1)

        #expect(vm.editingLayout?.screenSets[1].layouts["Studio Display"] == nil)
    }

    @Test("Only the fallback is barred from accepting monitors")
    func targetsExcludeOnlyTheFallback() {
        let layout = Layout(name: "L", screenSets: [
            Layout.defaultScreenSet, deskSet, deskSet
        ])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        #expect(vm.screenSetIndicesAcceptingMonitors == [1, 2])
    }

    @Test("A new set is seeded with every attached display, stack on the main one")
    func newSetCoversAttachedDisplays() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.addScreenSetForCurrentDisplays()

        let added = vm.editingLayout?.screenSets.last
        #expect(added?.layouts.count == 2)
        #expect(added?.layouts[ScreenConfig.primaryKey]?.type == .stack)
        #expect(added?.layouts["Studio Display"]?.type == .empty)
        // Still exactly one stack across the set.
        #expect(added?.stackKeys.count == 1)
    }

    @Test("Availability follows what is plugged in")
    func availabilityFollowsDisplays() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])

        let atDesk = makeVM(layout: layout, displays: deskDisplays)
        #expect(atDesk.isScreenSetAvailable(0))
        #expect(atDesk.isScreenSetAvailable(1))

        let onTheRoad = makeVM(layout: layout, displays: [display("Built-in", main: true)])
        #expect(onTheRoad.isScreenSetAvailable(0))
        #expect(!onTheRoad.isScreenSetAvailable(1))
    }

    @Test("The fallback cannot be deleted through the view model either")
    func fallbackNotDeletable() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.removeScreenSet(at: Layout.defaultScreenSetIndex)

        #expect(vm.editingLayout?.screenSets.count == 2)
    }

    @Test("Other sets can be deleted, leaving the fallback in place")
    func otherSetsDeletable() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.removeScreenSet(at: 1)

        #expect(vm.editingLayout?.screenSets.count == 1)
        #expect(vm.editingLayout?.hasDefaultScreenSet == true)
    }

    // MARK: - Which set a card names

    /// A card belonging to a layout that is not being edited has no selection
    /// to show, so it names the set that layout would actually use right now.
    /// Building one view model per layout is not an option — the bar holds
    /// every layout at once.

    @Test("The edited layout's card follows the selection, not the displays")
    func editedLayoutFollowsSelection() {
        let layout = Layout(name: "L", screenSets: [Layout.defaultScreenSet, deskSet])
        let vm = makeVM(layout: layout, displays: deskDisplays)

        vm.selectScreenSet(0)
        #expect(vm.displayedScreenSetIndex(for: layout) == 0)

        vm.selectScreenSet(1)
        #expect(vm.displayedScreenSetIndex(for: layout) == 1)
    }

    @Test("Another layout's card names the most specific set that fits")
    func otherLayoutNamesMostSpecificAvailableSet() {
        let edited = Layout(name: "Edited", screenSets: [Layout.defaultScreenSet])
        let other = Layout(name: "Other", screenSets: [Layout.defaultScreenSet, deskSet])
        let vm = makeVM(layout: edited, displays: deskDisplays)

        // The desk set names a display that is attached, so it is what "Other"
        // would apply — naming the fallback instead would be simply wrong.
        #expect(vm.displayedScreenSetIndex(for: other) == 1)
    }

    @Test("A set whose display is unplugged is not the one named")
    func unavailableSetIsNotNamed() {
        let other = Layout(name: "Other", screenSets: [Layout.defaultScreenSet, deskSet])
        let laptopOnly = [display("Built-in", main: true, id: 1)]
        let vm = makeVM(layout: Layout(name: "Edited", screenSets: [Layout.defaultScreenSet]),
                        displays: laptopOnly)

        #expect(vm.displayedScreenSetIndex(for: other) == Layout.defaultScreenSetIndex)
    }

    @Test("With two sets that both fit, the more specific one wins")
    func moreSpecificSetWins() {
        let oneExtra = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty()
        ])
        let twoExtra = ScreenConfig(layouts: [
            ScreenConfig.primaryKey: .stackAll(),
            "Studio Display": .empty(),
            "Sidecar": .empty()
        ])
        let other = Layout(name: "Other",
                           screenSets: [Layout.defaultScreenSet, oneExtra, twoExtra])
        let displays = deskDisplays + [display("Sidecar", id: 3)]
        let vm = makeVM(layout: Layout(name: "Edited", screenSets: [Layout.defaultScreenSet]),
                        displays: displays)

        #expect(vm.displayedScreenSetIndex(for: other) == 2)
    }

    @Test("A layout with only the fallback names the fallback")
    func fallbackOnlyLayout() {
        let other = Layout(name: "Other", screenSets: [Layout.defaultScreenSet])
        let vm = makeVM(layout: Layout(name: "Edited", screenSets: [Layout.defaultScreenSet]),
                        displays: deskDisplays)

        #expect(vm.displayedScreenSetIndex(for: other) == Layout.defaultScreenSetIndex)
    }

    @Test("Sets are titled by their displays for any layout, not just the edited one")
    func titlesForOtherLayouts() {
        let other = Layout(name: "Other", screenSets: [Layout.defaultScreenSet, deskSet])
        let vm = makeVM(layout: Layout(name: "Edited", screenSets: [Layout.defaultScreenSet]),
                        displays: deskDisplays)

        #expect(vm.screenSetTitle(0, in: other) == "Any display")
        #expect(vm.screenSetTitle(1, in: other).contains("Studio Display"))
        #expect(vm.isScreenSetAvailable(1, in: other) == true)
    }

}

// MARK: - Mocks

private class MockLayoutManager: LayoutManaging {
    var layouts: [Layout] = []
    var savedSetups: [SavedSetup] = []
    var currentLayout: Layout?
    var lastUsedLayout: Layout?
    var updatedLayouts: [Layout] = []

    func loadLayouts(from config: AppConfig) { layouts = config.layouts }
    func applyLayout(_ layout: Layout) { currentLayout = layout; lastUsedLayout = layout }
    func updateLayout(_ layout: Layout) {
        updatedLayouts.append(layout)
        if let i = layouts.firstIndex(where: { $0.id == layout.id }) { layouts[i] = layout }
    }
    func setLayouts(_ newLayouts: [Layout]) { layouts = newLayouts }
    func saveCurrentSetup(name: String) {}
    func loadSetup(_ setup: SavedSetup) {}
    func moveWindow(_ window: Window, toCellAt address: CellAddress, displays: [Display]) throws {}
    func cellAddresses(for layout: Layout, displays: [Display]) -> [IndexedCell] {
        CellIndexer.indexCells(layout: layout, displays: displays)
    }
}

private class MockWindowManager: WindowManaging {
    var displays: [Display] = []
    var windows: [Window] = []
    var focusedApplication: Application?
    func getDisplays() -> [Display] { displays }
    func getWindows() -> [Window] { windows }
    func setWindowFrame(pid: pid_t, windowTitle: String?, frame: WindowFrame) -> Bool { true }
    func setWindowFrame(pid: pid_t, windowId: CGWindowID, frame: WindowFrame) -> Bool { true }
    func getFocusedApplication() -> Application? { focusedApplication }
}

private class MockConfigManager: ConfigProviding {
    var config: AppConfig = .default
    var configFilePath: URL = URL(fileURLWithPath: "/tmp/test-config.yaml")
    var setupsFilePath: URL = URL(fileURLWithPath: "/tmp/test-setups.yaml")
    var savedLayouts: [Layout] = []
    func loadConfig() {}
    func saveConfig() {}
    func saveLayouts(_ layouts: [Layout]) { savedLayouts = layouts }
}
