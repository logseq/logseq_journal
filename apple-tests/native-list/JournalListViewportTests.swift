import XCTest

/// Geometry acceptance for the public List; use only the disposable fixture host.
final class JournalListViewportTests: XCTestCase {
  @MainActor func testVisibleIdentitySurvivesReturnAndCaptureScroll() {
    let app = XCUIApplication(bundleIdentifier: "org.logseq.journal.warm-start-probe")
    continueAfterFailure = false
    app.launchEnvironment = [
      "LOGSEQ_JOURNAL_E2EE_TEST_PRIVATE_KEY_STORAGE": "memory",
      "LOGSEQ_JOURNAL_E2EE_TEST_WRAPPED_KEY_STORAGE": "memory",
    ]
    app.launchArguments = ["--fixture", "batch41-performance.json", "--support-root", "batch41-support"]
    app.launch()
    XCTAssertTrue(app.buttons["Capture"].waitForExistence(timeout: 15))
    let list = app.collectionViews.firstMatch
    XCTAssertTrue(list.waitForExistence(timeout: 10))
    list.swipeUp()
    let rows = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Native row"))
      .allElementsBoundByIndex.filter { $0.isHittable }
    XCTAssertFalse(rows.isEmpty)
    let row = rows[rows.count / 2]
    let label = row.label
    let position = row.frame.midY
    row.tap()
    XCTAssertTrue(app.buttons["Append"].waitForExistence(timeout: 5))
    app.navigationBars.buttons["Back"].tap()
    let returned = app.buttons.matching(NSPredicate(format: "label == %@", label)).firstMatch
    XCTAssertTrue(returned.waitForExistence(timeout: 5))
    XCTAssertEqual(returned.frame.midY, position, accuracy: 3)
    app.buttons["Capture"].tap()
    let editor = app.textViews.firstMatch
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    let inserted = "Viewport acceptance " + UUID().uuidString
    editor.tap()
    editor.typeText(inserted)
    app.buttons["Save"].tap()
    let first = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Graph 1 — Encrypted offline Journal")).firstMatch
    XCTAssertTrue(first.waitForExistence(timeout: 10))
    XCTAssertTrue(first.isHittable, "accepted Capture did not return to the first Journal row")
  }
}

/// Detail append regression: repeated text-only sends at the revealed bottom
/// with the software keyboard visible must stay responsive and persist once.
/// Uses only the disposable `detail-nested.json` fixture documented in README.md.
final class JournalDetailKeyboardAppendTests: XCTestCase {
  @MainActor private func openDetail(_ app: XCUIApplication) {
    let root = app.descendants(matching: .any)["block:80000000-0000-4000-a000-000000000001"]
    XCTAssertTrue(root.waitForExistence(timeout: 18))
    root.tap()
    let detailRoot = app.descendants(matching: .any)["detail-block:80000000-0000-4000-a000-000000000001"]
    XCTAssertTrue(detailRoot.waitForExistence(timeout: 12))
  }

  @MainActor private func row(_ app: XCUIApplication, _ text: String) -> XCUIElement {
    app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'detail-block:' AND label == %@", text)).firstMatch
  }

  @MainActor private func append(_ app: XCUIApplication, _ text: String) {
    let open = app.descendants(matching: .any)["journal-capture-open"]
    XCTAssertTrue(open.waitForExistence(timeout: 6))
    open.tap()
    let field = app.textFields["field.composer"]
    XCTAssertTrue(field.waitForExistence(timeout: 6))
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6), "software keyboard must be visible")
    field.tap()
    field.typeText(text)
    let send = app.descendants(matching: .any)["button.send"]
    XCTAssertTrue(send.waitForExistence(timeout: 6))
    XCTAssertTrue(app.keyboards.firstMatch.exists, "software keyboard must remain visible for send")
    send.tap()
  }

  @MainActor func testSecondKeyboardTextAppendAtRevealedBottomStaysResponsive() {
    let app = XCUIApplication(bundleIdentifier: "org.logseq.journal.warm-start-probe")
    continueAfterFailure = false
    app.launchEnvironment = [
      "LOGSEQ_JOURNAL_E2EE_TEST_PRIVATE_KEY_STORAGE": "memory",
      "LOGSEQ_JOURNAL_E2EE_TEST_WRAPPED_KEY_STORAGE": "memory",
    ]
    app.launchArguments = ["--fixture", "detail-nested.json", "--support-root", "detail-nested-support"]
    app.launch()
    openDetail(app)
    XCTAssertEqual(app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'detail-block:' AND label == 'camera.jpg'")).count, 8)

    let firstText = "Regression first"
    let secondText = "Regression second"
    append(app, firstText)
    let first = row(app, firstText)
    XCTAssertTrue(first.waitForExistence(timeout: 8), "first append did not finish")
    XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8), "first append did not dismiss the keyboard")
    XCTAssertTrue(first.isHittable, "first row is not revealed in the viewport")
    XCTAssertTrue(app.frame.contains(CGPoint(x: first.frame.midX, y: first.frame.midY)), "first reveal is offscreen")

    append(app, secondText)
    let second = row(app, secondText)
    XCTAssertTrue(second.waitForExistence(timeout: 8), "second append stalled with keyboard open at revealed bottom")
    XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 8), "second append did not finish")
    XCTAssertFalse(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Saving'")).firstMatch.exists)
    XCTAssertTrue(second.isHittable, "second row is not revealed in the viewport")
    XCTAssertTrue(app.frame.contains(CGPoint(x: second.frame.midX, y: second.frame.midY)), "second reveal is offscreen")
    XCTAssertEqual(app.state, .runningForeground)

    app.terminate()
    app.launch()
    openDetail(app)
    XCTAssertEqual(app.descendants(matching: .any).matching(
      NSPredicate(format: "identifier BEGINSWITH 'detail-block:' AND label == 'camera.jpg'")).count, 8)
    app.swipeUp()
    app.swipeUp()
    XCTAssertTrue(row(app, firstText).waitForExistence(timeout: 6), "first row missing after relaunch")
    XCTAssertTrue(row(app, secondText).waitForExistence(timeout: 6), "second row missing after relaunch")
    XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", firstText)).count, 1)
    XCTAssertEqual(app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", secondText)).count, 1)
  }
}
