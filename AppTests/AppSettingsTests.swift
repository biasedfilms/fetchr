import FetchrCore
import XCTest

@MainActor
final class AppSettingsTests: XCTestCase {
    func testPresetRoundTrip() throws {
        var preferences = Preferences()
        preferences.appearance = .dark
        preferences.retentionDays = 30
        preferences.presets = [Preset(name: "Audio archive", output: .flac, convert: true, naming: .titleAndID)]
        let restored = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(preferences))
        XCTAssertEqual(restored.appearance, .dark)
        XCTAssertEqual(restored.retentionDays, 30)
        XCTAssertEqual(restored.presets.first?.options.output, .flac)
        XCTAssertEqual(restored.presets.first?.options.allowConversion, true)
        XCTAssertEqual(restored.presets.first?.options.naming, .titleAndID)
    }

    func testDefaultsRequireOptIn() {
        let preferences = Preferences()
        XCTAssertFalse(preferences.notifications)
        XCTAssertFalse(preferences.clipboard)
        XCTAssertFalse(preferences.menuBar)
    }
}
