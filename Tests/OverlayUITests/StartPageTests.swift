import AppKit
import Testing
@testable import OverlayUI

@MainActor
struct StartPageTests {
    private func rows(_ granted: Permission...) -> [PermissionCenter.Row] {
        [Permission.accessibility, .screenRecording].map { .init(permission: $0, isGranted: granted.contains($0)) }
    }

    private func all(_ view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + all($0) } }

    private func says(_ content: StartPageView.Content, _ text: String) -> Bool {
        let view = StartPageView(content, text: Localizer(preferences: ["en"]))
        return all(view).contains { ($0 as? NSTextField)?.stringValue.contains(text) == true }
    }

    @Test func thePageCallsTheAppReadyOnlyWhenAgentsCanAct() {
        let problem = AppProblem(title: "Agents cannot connect", detail: "Install a signed copy.")
        #expect(says(.init(permissions: rows(.accessibility, .screenRecording)), "is ready"))
        #expect(!says(.init(permissions: rows(.accessibility)), "is ready"))
        let refused = StartPageView.Content(permissions: rows(.accessibility, .screenRecording), problem: problem)
        #expect(!says(refused, "is ready") && says(refused, "Agents cannot connect. Install a signed copy."))
    }

    /// The shortcut that works, which is not always the wanted one.
    @Test func thePageNamesTheShortcutThatStopsAgents() {
        for combination in KeyCombination.stopCandidates {
            #expect(says(.init(permissions: rows(), stopShortcut: combination.symbols), "Press \(combination.symbols)."))
        }
        #expect(!says(.init(permissions: rows()), "Press"))
    }

    @Test(arguments: ["en", "ko"]) func thePageFitsTheSmallestDisplay(language: String) {
        let page = StartPageView(
            .init(permissions: rows(), stopShortcut: KeyCombination.stopCandidates[0].symbols), text: Localizer(preferences: [language])
        )
        let window = NSWindow.frameRect(forContentRect: page.frame, styleMask: [.titled, .closable])
        #expect(window.height <= Fixture.smallestDisplay.visibleFrame.height, "\(window.height)")
    }

    /// The end of the app closes the window as well, and says nothing about the person.
    @Test(arguments: [true, false]) func onlyThePersonFinishesThePage(_ isPerson: Bool) {
        var finished = 0
        let center = PermissionCenter(access: FakePermissionAccess())
        let page = StartPage(center: center, text: Localizer(preferences: ["en"])) { .init(permissions: center.rows) }
        let window = page.prepared { finished += 1 }
        if isPerson { window.close() } else { page.close() }
        #expect(finished == (isPerson ? 1 : 0))
        window.close()
        #expect(finished == (isPerson ? 1 : 0))
    }
}
