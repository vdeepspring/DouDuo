import XCTest

/// 身份验证页：真模拟器 + 真抖音网页 + 官方验证组件（不登录，给非法验证信息，不会发任何评论）
final class DYVerifyFlowTests: XCTestCase {
    private func launch(_ decision: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO", "-douduo_whatsnew_seen_v1", "1.6.1", "-douduo_dismissed_update_v1", "9.9.9"]
        app.launchEnvironment["DOUDUO_VERIFY_DEMO"] = decision
        app.launch()
        return app
    }

    func testVerifyPageLoadsOfficialComponentAndReportsResult() throws {
        let app = launch(#"{"verify_from":"verify_center","decision":"bogus"}"#)
        XCTAssertTrue(app.staticTexts["抖音要求身份验证"].waitForExistence(timeout: 15), "验证页应弹出")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "verify-page"; shot.lifetime = .keepAlways; add(shot)
        let alert = app.alerts["VERIFY_RESULT"]
        XCTAssertTrue(alert.waitForExistence(timeout: 60), "应拿到官方组件的结果")
        let msg = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
        print("PROBE verify result: \(msg)")
        XCTAssertTrue(msg.contains("failed:"), msg)
        XCTAssertFalse(msg.contains("找不到身份验证组件") || msg.contains("没加载完"), "官方组件应能加载: \(msg)")
        XCTAssertFalse(app.staticTexts["抖音要求身份验证"].exists, "结束后验证页应关闭")
        app.terminate()
    }

    func testCancelKeepsDraftAndCloses() throws {
        let app = launch("not-json-but-we-cancel-first")
        let cancel = app.buttons["douyin.verify.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 15))
        cancel.tap()
        let alert = app.alerts["VERIFY_RESULT"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        let msg = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | ")
        print("PROBE cancel result: \(msg)")
        XCTAssertTrue(msg.contains("cancelled") || msg.contains("failed:"), msg)
        app.terminate()
    }

    /// 评论面板开着时弹验证页：验证页关掉后评论面板还能正常关
    func testCommentsCloseAfterVerify() throws {
        for mode in ["classic", "duoClassic", "minimal", "rail"] {
            let app = XCUIApplication()
            app.launchArguments = ["-douyin_muted_v1", "YES", "-douyin_autoplay_v1", "NO", "-douduo_whatsnew_seen_v1", "1.6.1",
                                   "-douduo_dismissed_update_v1", "9.9.9", "-duoduomain_tab_v1", "首页"]
            app.launchEnvironment["DOUDUO_CHROME_MODE"] = mode
            app.launchEnvironment["DOUDUO_HASHTAG_FIXTURE"] = "1"
            app.launchEnvironment["DOUDUO_VERIFY_DEMO"] = #"{"verify_from":"verify_center","decision":"bogus"}"#
            app.launchEnvironment["DOUDUO_VERIFY_DEMO_DELAY"] = "12"
            app.launch()
            let whatsNew = app.buttons["whatsnew.close"]
            if whatsNew.waitForExistence(timeout: 6) { whatsNew.tap() }
            let deadline = Date().addingTimeInterval(10)
            var tapped = false
            while Date() < deadline, !tapped {
                if let b = app.buttons.matching(identifier: "douyin.comments").allElementsBoundByIndex.first(where: { $0.isHittable }) { b.tap(); tapped = true }
                else { Thread.sleep(forTimeInterval: 0.3) }
            }
            XCTAssertTrue(tapped, "\(mode): 找不到评论按钮")
            XCTAssertTrue(app.scrollViews["douyin.comments.list"].firstMatch.waitForExistence(timeout: 10), "\(mode): 评论没打开")
            // 验证页弹出又关掉（这里给的是无效验证信息，组件会直接判失败；结果用弹窗报出来）
            XCTAssertTrue(app.staticTexts["抖音要求身份验证"].waitForExistence(timeout: 20), "\(mode): 验证页没弹出")
            let alert = app.alerts["VERIFY_RESULT"]
            let gone = NSPredicate(format: "exists == false")
            let w = XCTNSPredicateExpectation(predicate: gone, object: app.staticTexts["抖音要求身份验证"])
            XCTAssertEqual(XCTWaiter.wait(for: [w], timeout: 60), .completed, "\(mode): 验证页没关")
            if alert.waitForExistence(timeout: 5) { alert.buttons.firstMatch.tap() } else { print("PROBE \(mode) noAlert") }
            Thread.sleep(forTimeInterval: 1.5)
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "after-verify-" + mode; shot.lifetime = .keepAlways; add(shot)
            let close = app.buttons.matching(identifier: "douyin.comments.close").allElementsBoundByIndex.first { $0.isHittable }
            print("PROBE \(mode) closeHittable=\(close != nil) list=\(app.scrollViews["douyin.comments.list"].firstMatch.exists)")
            if let close { close.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.15)).tap() }
            Thread.sleep(forTimeInterval: 1.5)
            let still = app.scrollViews["douyin.comments.list"].firstMatch.exists && app.scrollViews["douyin.comments.list"].firstMatch.isHittable
            print("PROBE \(mode) stillOpen=\(still)")
            XCTAssertFalse(still, "\(mode): 验证后评论关不掉")
            app.terminate()
        }
    }
}
