import XCTest

/// 版本号从跟着原版的 3.1.2.x 换成自己的 1.0.0 起，检查更新不能把旧包当成新版
final class DDUpdateVersionTests: XCTestCase {
    func testLegacyReleaseIsNotAnUpdate() {
        XCTAssertFalse(DDUpdateChecker.isNewer("3.1.2.6", than: "1.0.0"))
        XCTAssertTrue(DDUpdateChecker.isNewer("1.0.0", than: "3.1.2.28"))
    }

    func testOwnVersionsCompareByNumber() {
        XCTAssertTrue(DDUpdateChecker.isNewer("1.0.1", than: "1.0.0"))
        XCTAssertTrue(DDUpdateChecker.isNewer("1.10.0", than: "1.9.0"))
        XCTAssertTrue(DDUpdateChecker.isNewer("3.1.2", than: "3.1.1"))
        XCTAssertFalse(DDUpdateChecker.isNewer("1.0.0", than: "1.0.0"))
        XCTAssertFalse(DDUpdateChecker.isNewer("1.0.0", than: "1.0.1"))
    }
}
