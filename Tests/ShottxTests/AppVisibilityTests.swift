import AppKit
import XCTest

@testable import Shottx

final class AppVisibilityTests: XCTestCase {
    private func withSettings(_ check: (UserDefaults) -> Void) throws {
        let name = "ShottxTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        check(defaults)
    }

    func testDefaultShowsDockOnlyWhileEditing() throws {
        try withSettings { settings in
            let visibility = AppVisibility(settings)
            XCTAssertTrue(visibility.showsMenuBarIcon)
            XCTAssertEqual(visibility.policy(editorOpen: false), .accessory)
            XCTAssertEqual(visibility.policy(editorOpen: true), .regular)
        }
    }

    func testMenuBarOnlySurvivesReopeningAndCanBeDisabled() throws {
        try withSettings { settings in
            settings.set(true, forKey: "menuBarOnly")
            for open in [false, true, false, true] {
                let visibility = AppVisibility(settings)
                XCTAssertTrue(visibility.showsMenuBarIcon)
                XCTAssertEqual(visibility.policy(editorOpen: open), .accessory)
            }
            settings.set(false, forKey: "menuBarOnly")
            XCTAssertEqual(AppVisibility(settings).policy(editorOpen: true), .regular)
        }
    }

    func testMenuBarOnlyTakesPriorityOverPreviouslyHiddenIcon() throws {
        try withSettings { settings in
            settings.set(true, forKey: "hideIcon")
            settings.set(true, forKey: "menuBarOnly")
            XCTAssertTrue(AppVisibility(settings).showsMenuBarIcon)
            XCTAssertEqual(AppVisibility(settings).policy(editorOpen: true), .accessory)
            settings.set(false, forKey: "menuBarOnly")
            XCTAssertFalse(AppVisibility(settings).showsMenuBarIcon)
            XCTAssertEqual(AppVisibility(settings).policy(editorOpen: false), .regular)
        }
    }
}
