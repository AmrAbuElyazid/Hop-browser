import AppKit
import Testing
@testable import Hop

extension AllTests {
    /// The window-edge watcher behind the peeking sidebar.
    @MainActor @Suite struct PointerWatchTests {
        /// AppKit tells a tracking area's owner `mouseEntered:` and
        /// `mouseExited:` by those names, sometimes without asking first
        /// (in a modal alert's loop). Swift names a plain object's
        /// `mouseExited(with:)` `mouseExitedWith:`, so the owner must answer
        /// to AppKit's names, or Hop stops on "unrecognized selector".
        @Test func trackingOwnerAnswersAppKitsNames() {
            let owner = PointerWatch.Coordinator()
            #expect(owner.responds(to: #selector(NSResponder.mouseExited(with:))))
            #expect(owner.responds(to: #selector(NSResponder.mouseEntered(with:))))
        }
    }
}
