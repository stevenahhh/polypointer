import CoreGraphics
import SeatCore
import Testing
@testable import CDPDriver

struct BindingTests {
    private func page(_ target: String, _ title: String, window: Int = 1, x: Double = 100, url: String = "https://a.test/") -> PageCandidate {
        PageCandidate(target: target, title: title, url: url, browserWindow: window, bounds: CGRect(x: x, y: 50, width: 800, height: 700))
    }

    private func window(_ id: UInt32, _ title: String?, x: Double = 100) -> BrowserWindow {
        BrowserWindow(id: id, frame: CGRect(x: x, y: 50, width: 800, height: 700), title: title)
    }

    @Test func oneWindowInOnePlaceNeedsNoTitle() {
        let a = page("A", "One"), b = page("B", "Two", window: 2, x: 300)
        #expect(PageBinding.page(for: 1, in: [window(1, nil), window(2, nil, x: 300)], among: [a, b]) == .page(a))
        #expect(PageBinding.page(for: 2, in: [window(1, nil), window(2, nil, x: 300)], among: [a, b]) == .page(b))
    }

    @Test func tabsAreToldApartByTitleOrNotAtAll() {
        let a = page("A", "One"), b = page("B", "Two"), twin = page("C", "Two")
        #expect(PageBinding.page(for: 1, in: [window(1, "Two - Google Chrome")], among: [a, b]) == .page(b))
        #expect(PageBinding.page(for: 1, in: [window(1, "Two")], among: [a, b, twin]) == .ambiguous)
        #expect(PageBinding.page(for: 1, in: [window(1, nil)], among: [a, b]) == .ambiguous)
        #expect(PageBinding.page(for: 1, in: [window(1, "Three")], among: [a, b]) == .ambiguous)
        // A page without a title could be the one that is shown.
        #expect(PageBinding.page(for: 1, in: [window(1, "Two")], among: [page("A", ""), b]) == .ambiguous)
    }

    @Test func windowsInTheSamePlaceWithTheSameTitleAreAmbiguous() {
        let a = page("A", "Same"), b = page("B", "Same", window: 2)
        #expect(PageBinding.page(for: 1, in: [window(1, "Same"), window(2, "Same")], among: [a, b]) == .ambiguous)
        // Also when only one of them has a page: the leased one could be the other.
        #expect(PageBinding.page(for: 1, in: [window(1, "Same"), window(2, "Same")], among: [a]) == .ambiguous)
        let c = page("C", "Other", window: 2)
        #expect(PageBinding.page(for: 2, in: [window(1, "Same"), window(2, "Other")], among: [a, c]) == .page(c))
    }

    @Test func missingWindowsAndInternalPagesAreRefused() {
        #expect(PageBinding.page(for: 9, in: [window(1, "One")], among: [page("A", "One")]) == .windowGone)
        #expect(PageBinding.page(for: 1, in: [window(1, "One")], among: [page("A", "One", x: 400)]) == .noPage)
        for url in ["chrome://password-manager/", "devtools://x", "CHROME-extension://x/y.html"] {
            #expect(PageBinding.page(for: 1, in: [window(1, "One")], among: [page("A", "One", url: url)]) == .noPage)
        }
    }

    @Test func pointsAreConvertedOnlyWhenThePlaceOfThePageIsCertain() throws {
        let size = CGSize(width: 800, height: 700)
        let layout = try #require(PageLayout(window: size, zoom: 2, pinch: 1, width: 400, height: 300))
        let place = try #require(layout.pagePoint(WindowPoint(x: 100, y: 300)))
        #expect(place == (50, 100))
        #expect(layout.windowRect(CGRect(x: 50, y: 100, width: 10, height: 20)) == CGRect(x: 100, y: 300, width: 20, height: 40))
        #expect(layout.pagePoint(WindowPoint(x: 100, y: 99)) == nil)
        #expect(layout.pagePoint(WindowPoint(x: 800, y: 300)) == nil)
        #expect(PageLayout(window: size, zoom: 1, pinch: 1, width: 500, height: 600) == nil, "a side panel")
        #expect(PageLayout(window: size, zoom: 1, pinch: 1.5, width: 800, height: 600) == nil, "pinch zoom")
    }
}
