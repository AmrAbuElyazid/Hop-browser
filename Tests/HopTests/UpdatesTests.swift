import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Which builds update themselves. The updates themselves are tested end
    /// to end by Scripts/test-update.sh.
    @Suite(.serialized) struct UpdatesTests {
        let released: [String: Any] = ["SUFeedURL": "https://github.com/AmrAbuElyazid/Hop-browser/releases/latest/download/appcast.xml",
                                       "SUPublicEDKey": "5D6co+JM0ie2l89hsQ9TOHuBafJFkuOaJNE+pT64xr4="]

        @Test func onlyABuildWithAFeedAndAKeyUpdates() {
            #expect(Updates.shouldStart(info: released, environment: [:]))
            // Debug builds have neither.
            #expect(!Updates.shouldStart(info: [:], environment: [:]))
            #expect(!Updates.shouldStart(info: ["SUFeedURL": released["SUFeedURL"]!], environment: [:]))
            #expect(!Updates.shouldStart(info: ["SUFeedURL": "", "SUPublicEDKey": "x"], environment: [:]))
        }

        @Test func testRunsDontUpdateExceptTheUpdateTest() {
            // UI scripts and other runs on throwaway data leave the updater off…
            #expect(!Updates.shouldStart(info: released, environment: ["HOP_DATA_DIR": "/tmp/x"]))
            #expect(!Updates.shouldStart(info: released, environment: ["HOP_SCRIPT": "/tmp/x.hop"]))
            // …but the update test's own builds turn it on.
            #expect(Updates.shouldStart(info: released, environment: ["HOP_DATA_DIR": "/tmp/x", "HOP_UPDATE_TEST": "1"]))
        }

        @Test func thisTestBuildDoesntUpdateItself() {
            // The test runner isn't Hop: no feed, so nothing starts.
            #expect(!Updates.shared.isOn)
            #expect(Updates.shared.state == "off")
        }
    }
}
