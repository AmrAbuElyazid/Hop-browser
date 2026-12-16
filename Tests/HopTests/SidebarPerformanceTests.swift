import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Opt in with HOP_BENCH_SIDEBAR=1. No network, real browsing data or WebKit views.
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["HOP_BENCH_SIDEBAR"] == "1"))
    struct SidebarPerformanceTests {
        @Test func largeSpaceDrag() {
            let ids = (0..<1000).map { _ in UUID() }
            let tree = (0..<50).map { i in
                PinnedNode.folder(Folder(name: "Group \(i)", children: ids[i*10..<i*10+10].map(PinnedNode.tab)))
            }
            let today = Array(ids.suffix(500))
            let splits = stride(from: 0, to: 1000, by: 10).map { SplitRecord(tabIDs: [ids[$0], ids[$0 + 1]]) }
            let clock = ContinuousClock()
            var layout = SidebarLayout(pinned: [], today: [])
            let build = clock.measure {
                for i in 0..<100 {
                    layout = SidebarLayout(pinned: tree, today: today, splits: splits, hiding: ids[i*10+2])
                }
            } / 100
            #expect(layout.today.count == 449)
            var placement: SidebarPlacement?
            let step = clock.measure {
                for index in 0..<2000 {
                    placement = layout.placement(y: CGFloat(index * 17), depthHint: 1, isFolder: false, current: placement)
                }
            } / 2000
            #expect(placement?.target == .after(ids.last!))
            print("Sidebar (1,000 tabs, 100 splits) layout \(build), placement \(step)")
        }
    }
}
