import Foundation
import XCTest
@testable import KVMCore

final class RFBAutomaticModeTests: XCTestCase {
    func test_eachModeHasItsOwnProfile() {
        XCTAssertEqual(RFBSessionProfile.apple(.automatic), .appleAutomatic)
        XCTAssertTrue(RFBSessionProfile.appleAutomatic.usesAppleHighPerformance)
        XCTAssertTrue(RFBSessionProfile.appleAutomatic.fallsBackToStandard)
        XCTAssertEqual(RFBSessionProfile.apple(.highPerformance), .appleHighPerformance)
        XCTAssertFalse(RFBSessionProfile.appleHighPerformance.fallsBackToStandard, "an explicit choice is kept, and its errors shown")
        XCTAssertEqual(RFBSessionProfile.apple(.standard), .appleScreenSharing)
    }

    /// After a fallback, Automatic starts in Standard for a while, so the Mac's windows
    /// aren't moved to the virtual display and back on every reconnect.
    func test_automaticStartsInStandardSoonAfterAFallback() {
        XCTAssertEqual(RFBSessionProfile.appleAutomatic.starting(fellBackRecently: true), .appleScreenSharing)
        XCTAssertEqual(RFBSessionProfile.appleAutomatic.starting(fellBackRecently: false), .appleAutomatic)
        XCTAssertEqual(RFBSessionProfile.appleHighPerformance.starting(fellBackRecently: true), .appleHighPerformance)
    }

    func test_aFallbackIsRememberedForHalfAnHour() {
        var memory = RFBAutomaticModeMemory()
        let device = UUID(), other = UUID()
        let start = ContinuousClock.now
        XCTAssertFalse(memory.fellBackRecently(device, at: start))
        memory.fellBack(device, at: start)
        XCTAssertTrue(memory.fellBackRecently(device, at: start + .seconds(29 * 60)))
        XCTAssertFalse(memory.fellBackRecently(other, at: start))
        XCTAssertFalse(memory.fellBackRecently(device, at: start + .seconds(30 * 60)))
    }

    /// A session that gave way tries High Performance again once the fallback is forgotten.
    func test_highPerformanceIsTriedAgainWhenTheFallbackIsForgotten() {
        var memory = RFBAutomaticModeMemory()
        let device = UUID()
        let start = ContinuousClock.now
        XCTAssertNil(memory.retryAt(device))
        memory.fellBack(device, at: start)
        XCTAssertEqual(memory.retryAt(device), start + .seconds(30 * 60))
        XCTAssertFalse(memory.fellBackRecently(device, at: memory.retryAt(device)!))
    }

    /// The stream's own failures give way to Standard; the connection's don't.
    func test_onlyTheStreamsFailuresGiveWay() {
        XCTAssertEqual(RFBError.mediaStreamRefused(kind: 1, subCode: 1).mediaStreamReason, "another viewer is using it on this Mac")
        XCTAssertNotNil(RFBError.mediaStreamRefused(kind: 2, subCode: 7).mediaStreamReason)
        XCTAssertEqual(RFBError.mediaStreamUnreachable("nothing arrived").mediaStreamReason, "nothing arrived")
        XCTAssertNil(RFBError.stalled.mediaStreamReason)
        XCTAssertNil(RFBError.authenticationFailed("no").mediaStreamReason)
    }

}
