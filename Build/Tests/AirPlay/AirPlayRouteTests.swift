import XCTest

final class AirPlayRouteTests: XCTestCase {

    @MainActor
    func testSelectNamedOutput() throws {
        let receiver = try XCTUnwrap(ProcessInfo.processInfo.environment["MPVUI_AIRPLAY_OUTPUT"])
        let app = XCUIApplication()
        app.launchArguments = ["-show-airplay-picker"]
        app.launchEnvironment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"] = ProcessInfo.processInfo.environment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"]
        app.launch()
        let current = app.staticTexts["currentOutput"]
        guard current.waitForExistence(timeout: 10) else {
            return XCTFail("The host did not report its output")
        }

        app.otherElements["chooseOutput"].buttons.firstMatch.tap()

        // AVRoutePickerView's button belongs to the host. iOS presents the
        // receiver list in a separate service with its own accessibility tree.
        let service = XCUIApplication(bundleIdentifier: "com.apple.MediaRemoteUIService")
        let match = NSPredicate(format: "label == %@ OR label BEGINSWITH %@", receiver, receiver + ",")
        let choice = service.descendants(matching: .any).matching(match).firstMatch
        guard choice.waitForExistence(timeout: 15) else {
            return XCTFail("Receiver \(receiver) was absent from the AirPlay picker.\n\(service.debugDescription)")
        }

        if !choice.isSelected {
            choice.tap()
        }
        // The old receiver can still report AirPlay while the picker switches destinations.
        guard choice.wait(for: \.isSelected, toEqual: true, timeout: 20) else {
            return XCTFail("The picker did not select \(receiver).\n\(service.debugDescription)")
        }

        let done = service.buttons["Done"]
        if done.exists {
            done.tap()
        }
        if app.launchEnvironment["MPVUI_RUN_AIRPLAY_VIDEO_TESTS"] == "1" {
            // A video destination can have an independent route. The playback
            // test checks AVPlayer.isExternalPlaybackActive with the movie loaded.
            return
        }
        // Some ports expose only the generic name. Match the destination whenever a name is available.
        let route = NSPredicate(format: "value == %@ AND (label == %@ OR label == %@)", "airplay", receiver, "AirPlay")
        let connected = XCTNSPredicateExpectation(predicate: route, object: current)
        XCTAssertEqual(XCTWaiter.wait(for: [connected], timeout: 20), .completed, app.debugDescription)
    }
}
