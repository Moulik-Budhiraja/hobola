import XCTest

@testable import Hobola

final class UpdateChainTests: XCTestCase {
    func testARelaunchLooksAgainOnlyWhenTheInstallIsBehind() {
        // Sparkle downloaded 35 and 37 is out: after 35, go on to 37.
        XCTAssertTrue(UpdateChain.isNeeded(installing: 35, newest: 37))
        XCTAssertFalse(UpdateChain.isNeeded(installing: 37, newest: 37))
        // The feed couldn't be read.
        XCTAssertFalse(UpdateChain.isNeeded(installing: 37, newest: 0))
        // A build number Sparkle gave that isn't a number.
        XCTAssertFalse(UpdateChain.isNeeded(installing: 0, newest: 37))
    }
}
