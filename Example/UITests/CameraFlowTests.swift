import XCTest

/// Drives the demo on the Simulator, where the camera shows a drawn stand-in.
@MainActor
final class CameraFlowTests: XCTestCase {
    private func launch(_ camera: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["DEMO_CAMERA"] = camera
        app.launchEnvironment["DRISH_DEBUG_CAMERA"] = "photo"
        app.launch()
        return app
    }

    private func element(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        a.name = name; a.lifetime = .keepAlways; add(a)
    }

    func testChatPhotoReachesTheApp() {
        let app = launch("chat")
        let shutter = element(app, "drish-camera-shutter")
        XCTAssertTrue(shutter.waitForExistence(timeout: 10))
        shutter.tap()
        let send = element(app, "drish-camera-send")
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        shot("chat-captured")
        send.tap()
        XCTAssertTrue(app.staticTexts["DrishCamera"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["None yet"].exists)
        shot("received")
    }

    func testProPanelRatioAndGallery() {
        let app = launch("pro")
        XCTAssertTrue(element(app, "drish-camera-shutter").waitForExistence(timeout: 10))
        element(app, "drish-camera-pro").tap()
        XCTAssertTrue(element(app, "drish-camera-pro-panel").waitForExistence(timeout: 5))
        shot("pro-panel")
        element(app, "drish-camera-pro").tap()
        element(app, "drish-camera-gallery").tap()
        XCTAssertTrue(element(app, "drish-camera-gallery-close").waitForExistence(timeout: 10))
        shot("gallery")
        element(app, "drish-camera-gallery-close").tap()
        XCTAssertTrue(element(app, "drish-camera-shutter").waitForExistence(timeout: 5))
    }
}
