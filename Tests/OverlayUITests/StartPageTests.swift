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

    private func hasResumeButton(_ content: StartPageView.Content) -> Bool {
        all(StartPageView(content, text: Localizer(preferences: ["en"]))).contains { ($0 as? NSButton)?.title == "Resume Agents…" }
    }

    @Test(arguments: [(ShortcutProof.agentsStopped, "Agents were stopped."), (.noAgent, "No agent was connected.")])
    func thePageSaysThatTheShortcutWorksOnlyAfterItStoppedTheEngine(_ proof: ShortcutProof, _ rest: String) {
        let symbols = KeyCombination.stopCandidates[0].symbols
        #expect(says(.init(permissions: rows(), stopShortcut: symbols, shortcutProof: proof), "The shortcut works. \(rest)"))
        #expect(!says(.init(permissions: rows(), stopShortcut: symbols), "The shortcut works"))
    }

    /// The way to go on is the one that exists, and it is offered while there is something to resume.
    @Test func thePageOffersToResumeWhileTheShortcutsStopIsInForce() {
        let proof = ShortcutProof.agentsStopped
        #expect(hasResumeButton(.init(permissions: rows(), shortcutProof: proof, isStopped: true)))
        #expect(!hasResumeButton(.init(permissions: rows(), shortcutProof: proof, isStopped: false)))
        #expect(!hasResumeButton(.init(permissions: rows(), isStopped: true)))
    }

    @Test(arguments: ["en", "ko"]) func thePageFitsTheSmallestDisplay(language: String) {
        let page = StartPageView(
            .init(permissions: rows(), stopShortcut: KeyCombination.stopCandidates[0].symbols), text: Localizer(preferences: [language])
        )
        let window = NSWindow.frameRect(forContentRect: page.frame, styleMask: [.titled, .closable])
        #expect(window.height <= Fixture.smallestDisplay.visibleFrame.height, "\(window.height)")
    }

    /// With the line of the shortcut and the way to go on, the page shrinks as the window does when the display is small.
    @Test(arguments: ["en", "ko"]) func thePageWithTheShortcutsLineStillFitsTheSmallestDisplay(language: String) {
        let content = StartPageView.Content(
            permissions: rows(), stopShortcut: KeyCombination.stopCandidates[0].symbols, shortcutProof: .noAgent, isStopped: true)
        let chrome = NSWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled, .closable]).height - 100
        let room = Fixture.smallestDisplay.visibleFrame.height - chrome
        let page = TextStyles.largest(within: room) { StartPageView(content, text: Localizer(preferences: [language]), styles: $0) }
        #expect(page.frame.height <= room, "\(page.frame.height)")
    }

    /// The end of the app closes the window as well, and says nothing about the person.
    @Test(arguments: [true, false]) func onlyThePersonFinishesThePage(_ isPerson: Bool) {
        var finished = 0
        let center = PermissionCenter(access: FakePermissionAccess())
        let page = StartPage(center: center, text: Localizer(preferences: ["en"]), onClose: { finished += 1 }) { .init(permissions: center.rows) }
        let window = page.prepared()
        if !isPerson { page.close() }
        window.close()
        #expect(finished == (isPerson ? 1 : 0))
    }
}
