import XCTest

final class JournalIPhoneAcceptance: XCTestCase {
  private let bundleID = "org.logseq.journal.warm-start-probe"
  private let captureMarker = "iPhone isolated Capture 32"
  private let appendMarker = "iPhone isolated Append 32"

  @MainActor private func application(relaunch: Bool = false) -> XCUIApplication {
    let app = XCUIApplication(bundleIdentifier: bundleID)
    app.launchEnvironment = [
      "LOGSEQ_JOURNAL_E2EE_TEST_PRIVATE_KEY_STORAGE": "memory",
      "LOGSEQ_JOURNAL_E2EE_TEST_WRAPPED_KEY_STORAGE": "memory",
    ]
    app.launchArguments = ["--fixture", "valid.json", "--support-root", "support-valid"]
    if relaunch { app.terminate(); app.launch() } else { app.activate() }
    return app
  }

  @MainActor private func record(_ title: String, _ app: XCUIApplication) {
    let tree = XCTAttachment(string: app.debugDescription)
    tree.name = title + " accessibility"
    tree.lifetime = .keepAlways
    add(tree)
    let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
    screen.name = title
    screen.lifetime = .keepAlways
    add(screen)
  }

  @MainActor private func row(_ marker: String, in app: XCUIApplication) -> XCUIElement {
    app.collectionViews.buttons.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
  }

  @MainActor func testBottomBarNavigationAndInlineCapture() {
    continueAfterFailure = false
    let app = application(relaunch: true)
    let timeline = app.tabBars.buttons["Journals"]
    let favorites = app.tabBars.buttons["Favorites"]
    let capture = app.buttons["journal-capture-open"]
    XCTAssertTrue(timeline.waitForExistence(timeout: 25))
    XCTAssertTrue(timeline.isSelected)
    XCTAssertTrue(favorites.isHittable)
    XCTAssertTrue(capture.isHittable)
    let destinations = timeline.frame.union(favorites.frame)
    XCTAssertLessThan(destinations.maxX, capture.frame.minX)
    XCTAssertEqual(destinations.midY, capture.frame.midY, accuracy: 2)
    XCTAssertEqual(capture.frame.width, 54.6, accuracy: 0.5)
    XCTAssertEqual(capture.frame.height, 54.6, accuracy: 0.5)
    for destination in [timeline, favorites] {
      XCTAssertGreaterThanOrEqual(destination.frame.width, 44)
      XCTAssertGreaterThanOrEqual(destination.frame.height, 44)
    }
    record("Bottom bar Timeline", app)
    let captureGap = app.frame.maxY - capture.frame.maxY
    XCTAssertEqual(captureGap, 33.5, accuracy: 1.5)
    let tabGap = app.frame.maxY - destinations.maxY
    XCTAssertEqual(tabGap, captureGap + 3, accuracy: 1)

    favorites.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.94)).tap()
    XCTAssertTrue(app.staticTexts["favorites-header-title"].waitForExistence(timeout: 10))
    XCTAssertTrue(favorites.isSelected)
    XCTAssertFalse(timeline.isSelected)
    XCTAssertFalse(capture.exists)
    record("Bottom bar Favorites", app)
    XCTAssertEqual(app.frame.maxY - timeline.frame.union(favorites.frame).maxY,
      tabGap, accuracy: 1)

    timeline.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.94)).tap()
    XCTAssertTrue(capture.waitForExistence(timeout: 10))
    XCTAssertTrue(timeline.isSelected)
    XCTAssertFalse(favorites.isSelected)

    // The upper part of each icon must receive taps even when the lower edge works.
    let upperIcon = CGVector(dx: 0.5, dy: 0.18)
    favorites.coordinate(withNormalizedOffset: upperIcon).tap()
    XCTAssertTrue(app.staticTexts["favorites-header-title"].waitForExistence(timeout: 10))
    timeline.coordinate(withNormalizedOffset: upperIcon).tap()
    XCTAssertTrue(capture.waitForExistence(timeout: 10))

    capture.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.94)).tap()
    let editor = app.textFields["field.composer"]
    XCTAssertTrue(editor.waitForExistence(timeout: 10), app.debugDescription)
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    XCTAssertTrue(timeline.exists)
    XCTAssertTrue(capture.exists)
    record("Bottom bar inline Capture", app)
  }

  @MainActor func testCaptureSaveAndStatus() {
    continueAfterFailure = false
    let app = application(relaunch: true)
    XCTAssertTrue(app.buttons["Capture"].waitForExistence(timeout: 25))
    XCTAssertTrue(app.staticTexts["warm-start-status"].label.hasPrefix("PASS"))
    record("Isolated encrypted iPhone timeline", app)
    app.buttons["Capture"].tap()
    let editor = app.textViews.firstMatch
    XCTAssertTrue(editor.waitForExistence(timeout: 10))
    XCTAssertEqual(editor.value as? String, "")
    XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
    editor.typeText(captureMarker)
    XCTAssertEqual(editor.value as? String, captureMarker)
    if app.buttons["Task"].value as? String != "1" { app.buttons["Task"].tap() }
    app.buttons["Save"].tap()
    let saved = row(captureMarker, in: app)
    for _ in 0..<150 {
      if saved.exists && saved.isHittable { break }
      app.collectionViews.firstMatch.swipeUp(velocity: .fast)
    }
    record("Capture after timeline paging", app)
    XCTAssertTrue(saved.isHittable)
    XCTAssertTrue(saved.label.contains("Todo"))
    record("Saved iPhone Capture", app)
    app.buttons["Capture"].tap()
    XCTAssertTrue(editor.waitForExistence(timeout: 5))
    XCTAssertEqual(editor.value as? String, "")
    app.buttons["Close"].firstMatch.tap()
    saved.press(forDuration: 1)
    XCTAssertTrue(app.buttons["Change status"].waitForExistence(timeout: 5))
    app.buttons["Change status"].tap()
    XCTAssertTrue(app.navigationBars["Set status"].waitForExistence(timeout: 5))
    for _ in 0..<6 {
      if app.buttons["Done"].exists && app.buttons["Done"].isHittable { break }
      app.collectionViews.element(boundBy: app.collectionViews.count - 1).swipeUp()
    }
    XCTAssertTrue(app.buttons["Done"].isHittable)
    app.buttons["Done"].tap()
    let done = app.collectionViews.buttons.matching(NSPredicate(format:
      "label CONTAINS %@ AND label CONTAINS %@", captureMarker, "Done")).firstMatch
    XCTAssertTrue(done.waitForExistence(timeout: 10))
    record("Saved iPhone Done status", app)
  }

  @MainActor func testAppendAfterPartialChildren() {
    continueAfterFailure = false
    let app = application(relaunch: true)
    let parent = row("Graph 1 — Encrypted offline Journal", in: app)
    XCTAssertTrue(parent.waitForExistence(timeout: 25))
    parent.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Graph 1 — Encrypted offline Journal")).firstMatch.tap()
    XCTAssertTrue(app.buttons["Append"].waitForExistence(timeout: 10))
    app.buttons["Append"].tap()
    let editor = app.textViews.firstMatch
    XCTAssertTrue(editor.waitForExistence(timeout: 10))
    editor.tap()
    editor.typeText(appendMarker)
    XCTAssertEqual(editor.value as? String, appendMarker)
    app.buttons["Save"].tap()
    XCTAssertTrue(app.navigationBars["Block"].waitForExistence(timeout: 10))
    record("Append saved before pagination", app)
    for step in 0..<60 {
      let more = app.buttons["Load more"]
      if more.exists && more.isHittable { more.tap() }
      if app.staticTexts["Native child 135 — nested content"].exists && app.staticTexts[appendMarker].exists { break }
      app.collectionViews.firstMatch.swipeUp(velocity: .fast)
      if step % 10 == 0 { print("APPEND_PAGING_STEP=\(step)") }
      XCTAssertFalse(app.buttons["Retry loading children"].exists)
    }
    XCTAssertTrue(app.staticTexts["Native child 135 — nested content"].exists)
    XCTAssertTrue(app.staticTexts[appendMarker].exists)
    XCTAssertFalse(app.buttons["Load more"].exists)
    record("All children after partial-page Append", app)
  }

  @MainActor func testInspectNativeOutline() {
    continueAfterFailure = false
    let app = application(relaunch: true)
    let parent = row("Graph 1 — Encrypted offline Journal", in: app)
    XCTAssertTrue(parent.waitForExistence(timeout: 10))
    let title = parent.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Graph 1 — Encrypted offline Journal")).firstMatch
    XCTAssertTrue(title.isHittable)
    title.tap()
    XCTAssertTrue(app.navigationBars["Block"].waitForExistence(timeout: 10))
    record("Isolated native iPhone outline", app)
  }
}
