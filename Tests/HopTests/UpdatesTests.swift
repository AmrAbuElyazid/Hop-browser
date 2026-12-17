import Foundation
import Sparkle
import Testing
@testable import Hop

/// Which builds update themselves. The updates themselves are tested end
/// to end by Scripts/test-update.sh.
@Suite struct UpdatesTests {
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

        @Test func problemClassifiesSparkleErrorStagesAndIgnoresBenignErrors() {
            #expect(Updates.problem(in: nil) == nil)
            let noUpdate = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.noUpdateError.rawValue))
            let cancelled = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.installationCanceledError.rawValue))
            #expect(Updates.problem(in: noUpdate) == nil)
            #expect(Updates.problem(in: cancelled) == nil)

            let checkErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.appcastError.rawValue),
                                   userInfo: [NSLocalizedDescriptionKey: "bad feed"])
            #expect(Updates.problem(in: checkErr) == Updates.Problem(stage: .check, message: "bad feed"))

            let dlErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.downloadError.rawValue),
                                userInfo: [NSLocalizedDescriptionKey: "timeout"])
            #expect(Updates.problem(in: dlErr) == Updates.Problem(stage: .download, message: "timeout"))

            let installErr = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.unarchivingError.rawValue),
                                     userInfo: [NSLocalizedDescriptionKey: "corrupt zip"])
            #expect(Updates.problem(in: installErr) == Updates.Problem(stage: .install, message: "corrupt zip"))

            let other = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                userInfo: [NSLocalizedDescriptionKey: "offline"])
            #expect(Updates.problem(in: other) == Updates.Problem(stage: .check, message: "offline"))
        }

        @Test func statusLineFormatsWaitingProblemsNeverCheckedAndFutureDates() {
            let now = Date(timeIntervalSince1970: 1_700_000_000)
            #expect(Updates.statusLine(waiting: "0.8.0", problem: nil, lastChecked: nil, now: now)
                    == "Hop 0.8.0 is downloaded and installs when you quit.")
            #expect(Updates.statusLine(waiting: nil, problem: .init(stage: .check, message: "offline"), lastChecked: nil, now: now)
                    == "Couldn’t check: offline")
            #expect(Updates.statusLine(waiting: nil, problem: .init(stage: .download, message: "404"), lastChecked: nil, now: now)
                    == "Couldn’t download the update: 404")
            #expect(Updates.statusLine(waiting: nil, problem: .init(stage: .install, message: "disk full"), lastChecked: nil, now: now)
                    == "Couldn’t install the update: disk full")
            #expect(Updates.statusLine(waiting: nil, problem: nil, lastChecked: nil, now: now)
                    == "Not checked yet.")
            // Future clock skew clamps `lastChecked` to `now` identically across any locale.
            let future = now.addingTimeInterval(300)
            let atNow = Updates.statusLine(waiting: nil, problem: nil, lastChecked: now, now: now)
            let checked = Updates.statusLine(waiting: nil, problem: nil, lastChecked: future, now: now)
            #expect(checked == atNow)
        }
    }
