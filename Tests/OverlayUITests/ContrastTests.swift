import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct ContrastTests {
    private func fields(_ view: NSView, isInBox: Bool = false) -> [(field: NSTextField, isInBox: Bool)] {
        view.subviews.flatMap { child in
            let isInBox = isInBox || child is AppBoxView
            return ((child as? NSTextField).map { [($0, isInBox)] } ?? []) + fields(child, isInBox: isInBox)
        }
    }

    /// Every text of a prompt and of the start page, on the ground it stands on.
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func everyTextStandsOutFromItsGround(appearance: NSAppearance.Name) throws {
        let names = SeatNames(directory: FakeDirectory(), text: Localizer(preferences: ["en"]))
        let app = Fixture.app(.team(identifier: "com.example.tool", team: "ABCDE12345"), path: "/tmp/tool")
        let action = Fixture.request(label: "Delete", surroundings: .none, textsChanged: true)
        var views: [NSView] = [PromptSubject.action(action), .newApp(app), .resume(after: .macSlept), .pausedApp(Fixture.pausedApp)].map { subject in
            let view = PromptView(PromptContent(subject, names: names), onDown: { _, _ in }, onUp: { _, _ in })
            view.update(PromptState(isSettled: true, waiting: 2))
            if case .newApp = subject { view.toggleDetails() }
            return view
        }
        views.append(StartPageView(.init(
            permissions: [.init(permission: .accessibility, isGranted: true), .init(permission: .screenRecording, isGranted: false)],
            problem: AppProblem(title: "Agents cannot connect", detail: "Install a signed copy.")
        ), text: names.text))
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            let ground = NSColor.windowBackgroundColor, box = Contrast.over(.quaternarySystemFill, ground)
            for (field, isInBox) in views.flatMap({ fields($0) }) where !field.stringValue.isEmpty {
                let color = field.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor ?? field.textColor
                let below = isInBox ? box : ground, seen = Contrast.over(color ?? .clear, below)
                #expect(Contrast.ratio(Contrast.luminance(seen), Contrast.luminance(below)) >= 4.5, "\(field.stringValue)")
            }
        }
    }
}
