import Foundation
import Testing
@testable import Hop

/// Stress test for large spaces (1,000 tabs, 50 folders, 100 splits).
/// Pure in-memory layout logic: runs in normal CI; set HOP_BENCH_SIDEBAR=1 for repeated timings.
@Suite struct SidebarPerformanceTests {
    @Test func largeSpaceDrag() {
        let benchmark = ProcessInfo.processInfo.environment["HOP_BENCH_SIDEBAR"] == "1"
        let buildRuns = benchmark ? 100 : 1
        let stepRuns = benchmark ? 2000 : 200
        let ids = (0..<1000).map { _ in UUID() }
        let tree = (0..<50).map { i in
            PinnedNode.folder(Folder(name: "Group \(i)", children: ids[i*10..<i*10+10].map(PinnedNode.tab)))
        }
        let today = Array(ids.suffix(500))
        let splits = stride(from: 0, to: 1000, by: 10).map { SplitRecord(tabIDs: [ids[$0], ids[$0 + 1]]) }
        let clock = ContinuousClock()
        var layout = SidebarLayout(pinned: [], today: [])
        let build = clock.measure {
            if benchmark {
                for i in 0..<100 {
                    layout = SidebarLayout(pinned: tree, today: today, splits: splits, hiding: ids[i*10+2])
                }
            } else {
                layout = SidebarLayout(pinned: tree, today: today, splits: splits, hiding: ids[99 * 10 + 2])
            }
        } / buildRuns
        #expect(layout.today.count == 449)
        var placement: SidebarPlacement?
        let step = clock.measure {
            for index in 0..<stepRuns {
                let y = CGFloat((index * 17) + (benchmark ? 0 : 1800 * 17))
                placement = layout.placement(y: y, depthHint: 1, isFolder: false, current: placement)
            }
        } / stepRuns
        #expect(placement?.target == .after(ids.last!))
        if benchmark {
            print("Sidebar (1,000 tabs, 100 splits) layout \(build), placement \(step)")
        }
    }
}
