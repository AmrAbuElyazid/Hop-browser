import CoreLocation
import Foundation
import Testing
@testable import Hop

extension AllTests {
    /// Geolocation provider state machine without touching real CoreLocation or private WebKit C callbacks.
    @MainActor @Suite(.serialized) struct SiteLocationTests {
        private final class MockLocator: Locating {
            var status: CLAuthorizationStatus
            var precise = false
            var askCount = 0
            var startCount = 0
            var stopCount = 0
            var statusChanged: (() -> Void)?
            var found: ((CLLocation) -> Void)?
            var failed: ((Error) -> Void)?

            init(status: CLAuthorizationStatus) {
                self.status = status
            }

            func ask() { askCount += 1 }
            func start() { startCount += 1 }
            func stop() { stopCount += 1 }
        }

        private let managerA = UnsafeRawPointer(bitPattern: 0x1000)!
        private let managerB = UnsafeRawPointer(bitPattern: 0x2000)!

        @Test func authorizationFlowStartsDeliversAndRefcountsMultipleManagers() {
            let loc = MockLocator(status: .notDetermined)
            let site = SiteLocation()
            site.makeLocator = { loc }
            var refusedCount = 0
            var delivered: [(UnsafeRawPointer, Double, Double)] = []
            var failures: [UnsafeRawPointer] = []
            site.refused = { refusedCount += 1 }
            site.deliverPosition = { m, place in delivered.append((m, place.coordinate.latitude, place.coordinate.longitude)) }
            site.deliverFailure = { failures.append($0) }

            // First request while undetermined asks macOS rather than starting immediately.
            site.setPrecise(true)
            site.start(managerA)
            #expect(loc.askCount == 1)
            #expect(loc.startCount == 0)
            #expect(loc.precise == true)
            #expect(site.waitingCount == 1)

            // User approves -> locator starts and delivers coordinates to all waiting managers.
            loc.status = .authorizedAlways
            loc.statusChanged?()
            #expect(loc.startCount == 1)

            site.start(managerB)
            #expect(site.waitingCount == 2)

            let place = CLLocation(latitude: 37.3346, longitude: -122.0090)
            loc.found?(place)
            #expect(delivered.count == 2)
            #expect(delivered[0].0 == managerA)
            #expect(delivered[1].0 == managerB)

            // Stopping one manager keeps locator running; stopping the last stops it.
            site.stop(managerA)
            #expect(loc.stopCount == 0)
            site.stop(managerB)
            #expect(loc.stopCount == 1)
            #expect(refusedCount == 0)
            #expect(failures.isEmpty)
        }

        @Test func deniedErrorsRefuseOnceAndLocationUnknownIsIgnored() {
            let loc = MockLocator(status: .authorizedAlways)
            let site = SiteLocation()
            site.makeLocator = { loc }
            var refusedCount = 0
            var failures: [UnsafeRawPointer] = []
            site.refused = { refusedCount += 1 }
            site.deliverFailure = { failures.append($0) }

            site.start(managerA)
            #expect(loc.startCount == 1)

            // Transient `.locationUnknown` must NOT fail or refuse.
            loc.failed?(CLError(.locationUnknown))
            #expect(refusedCount == 0)
            #expect(failures.isEmpty)

            // `.denied` calls `refused` once and notifies waiting managers.
            loc.failed?(CLError(.denied))
            loc.failed?(CLError(.denied))
            #expect(refusedCount == 1)
            #expect(failures.count == 2)

            // Other CoreLocation errors fail without calling `refused`.
            let beforeRefused = refusedCount
            loc.failed?(CLError(.network))
            #expect(refusedCount == beforeRefused)
            #expect(failures.count == 3)
        }

        @Test func nilLocatorOrDeniedStatusFailsCleanly() {
            let noLocator = SiteLocation()
            noLocator.makeLocator = { nil }
            var failed = 0
            noLocator.deliverFailure = { _ in failed += 1 }
            noLocator.start(managerA)
            #expect(failed == 1)

            let deniedLoc = MockLocator(status: .denied)
            let deniedSite = SiteLocation()
            deniedSite.makeLocator = { deniedLoc }
            var refused = 0
            var deniedFailed = 0
            deniedSite.refused = { refused += 1 }
            deniedSite.deliverFailure = { _ in deniedFailed += 1 }
            deniedSite.start(managerA)
            #expect(deniedLoc.startCount == 0)
            #expect(refused == 1)
            #expect(deniedFailed == 1)
        }
    }
}
