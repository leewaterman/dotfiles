import XCTest
@testable import QwenSwitcher

// Source: the logo replaces the "Qwen4:" prefix; the state word and accessibility label stay.
final class MenuBarTitleTests: XCTestCase {
    func testStateWordsStayAndAccessibilityLabelKeepsModelName() {
        for word in ["Splash", "llama.cpp", "Unavailable"] {
            XCTAssertEqual(MenuBarTitle.title(for: word), word)
            XCTAssertEqual(MenuBarTitle.accessibilityLabel(for: word), "Qwen4: \(word)")
        }
    }
}
