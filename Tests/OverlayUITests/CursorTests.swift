import AppKit
import SeatCore
import Testing
@testable import OverlayUI

@MainActor
struct CursorTests {
    let harness = DeckHarness()
    let seat = Fixture.seat(0)

    @Test func aCursorOfARemovedDisplayIsCompleteOnTheRemainingOne() throws {
        let main = Fixture.display.frame
        for (dx, dy) in [(main.width, 0), (-main.width, 0), (0, main.height), (0, -main.height)] {
            let harness = DeckHarness()
            let gone = main.offsetBy(dx: dx, dy: dy)
            harness.displays.append(Display(id: 9, frame: gone, visibleFrame: gone))
            let spot = CGPoint(x: gone.midX, y: gone.midY)
            harness.place(seat, at: spot)
            harness.displays.removeLast()
            harness.deck.displaysChanged { _ in spot }
            let surface = try #require(harness.surface(slot: 0))
            let tip = try #require(surface.tip)
            let bounds = try #require(surface.placement).bounds.offsetBy(dx: tip.x, dy: tip.y)
            #expect(CursorPlacement.isComplete(bounds, on: main))
            // Only the outline crosses the edge.
            #expect(!main.contains(bounds))
            #expect(!CursorPlacement.isComplete(bounds.offsetBy(dx: dx.sign == .minus ? -3 : dx > 0 ? 3 : 0, dy: dy.sign == .minus ? -3 : dy > 0 ? 3 : 0), on: main))
        }
    }

    @Test func framesRunOnlyWhileACursorMoves() throws {
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        #expect(!harness.ticker.isRunning)
        harness.place(seat, at: CGPoint(x: 700, y: 100))
        #expect(harness.ticker.isRunning)

        let surface = try #require(harness.surface(slot: 0))
        harness.ticker.tick(10)
        #expect(surface.tip == CGPoint(x: 100, y: 100))
        harness.ticker.tick(10.1)
        let middle = try #require(surface.tip)
        #expect(middle.x > 100 && middle.x < 700)
        harness.ticker.tick(11)
        #expect(surface.tip == CGPoint(x: 700, y: 100))
        #expect(!harness.ticker.isRunning)
    }

    @Test func aSecondMoveStartsWhereTheCursorIs() throws {
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        harness.place(seat, at: CGPoint(x: 700, y: 100))
        harness.ticker.tick(10)
        harness.ticker.tick(10.1)
        let surface = try #require(harness.surface(slot: 0))
        let middle = try #require(surface.tip)
        harness.place(seat, at: CGPoint(x: 100, y: 500))
        #expect(surface.tip == middle)
        harness.ticker.tick(20)
        harness.ticker.tick(21)
        #expect(surface.tip == CGPoint(x: 100, y: 500))
        #expect(harness.ticker.starts.count == 1)
        #expect(!harness.ticker.isRunning)
    }

    @Test func framesRunUntilTheLastCursorStops() {
        for slot in 0..<2 { harness.place(Fixture.seat(slot), at: CGPoint(x: 100, y: 100)) }
        harness.place(Fixture.seat(0), at: CGPoint(x: 110, y: 100))
        harness.ticker.tick(0)
        harness.place(Fixture.seat(1), at: CGPoint(x: 1400, y: 800))
        harness.ticker.tick(0.13)
        #expect(harness.ticker.isRunning)
        harness.ticker.tick(1)
        #expect(!harness.ticker.isRunning)
    }

    @Test func withReduceMotionACursorFadesToItsNewPlaceWithoutFrames() {
        harness.reduceMotion = true
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        #expect(harness.surface(slot: 0)?.fades == 0)
        harness.place(seat, at: CGPoint(x: 700, y: 100))
        #expect(harness.ticker.starts.isEmpty)
        #expect(harness.surface(slot: 0)?.tip == CGPoint(x: 700, y: 100))
        #expect(harness.surface(slot: 0)?.fades == 1)
    }

    @Test func anotherStateChangesTheCursorInPlace() throws {
        let measured = DeckHarness(measure: CursorView.tagWidth)
        let point = CGPoint(x: 700, y: 100)
        func place(_ state: CursorStyle.State) { measured.deck.place(seat, style: CursorStyle(slot: 0, name: "Agent 1", state: state), at: point) }
        place(.acting)
        let surface = try #require(measured.surface(slot: 0)), width = try #require(surface.tag?.width)
        for state in [CursorStyle.State.waiting, .stopped] {
            place(state)
            #expect(surface.style.state == state && surface.tip == point)
            // Room for the symbol before the name.
            #expect(try #require(surface.tag?.width) > width)
        }
        place(.idle)
        #expect(surface.tag?.width == width && measured.surfaces.count == 1 && measured.ticker.starts.isEmpty)
    }

    @Test func closingOrHidingAMovingCursorStopsTheFrames() throws {
        for hide in [true, false] {
            harness.place(seat, at: CGPoint(x: 100, y: 100))
            harness.place(seat, at: CGPoint(x: 700, y: 100))
            harness.ticker.tick(1)
            let surface = try #require(harness.surface(slot: 0))
            #expect(harness.ticker.isRunning)
            if hide { harness.place(seat, at: nil) } else { harness.deck.close(seat) }
            #expect(!harness.ticker.isRunning)
            #expect(hide ? surface.tip == nil : surface.isClosed)
        }
    }

    @Test(arguments: [
        CGPoint(x: 700, y: 450), CGPoint(x: 0, y: 0), CGPoint(x: 1439, y: 0), CGPoint(x: 0, y: 899), CGPoint(x: 1439, y: 899),
        CGPoint(x: 700, y: 899),
    ])
    func fourCursorsAtOnePointKeepTheirNamesReadable(point: CGPoint) throws {
        for slot in 0..<4 { harness.place(Fixture.seat(slot), at: point) }
        let tags = try (0..<4).map { try #require(harness.surface(slot: $0)?.tag) }
        for (index, tag) in tags.enumerated() {
            #expect(Fixture.display.frame.contains(tag))
            #expect(harness.surface(slot: index)?.tip == point)
            for other in tags[(index + 1)...] { #expect(!tag.intersects(other)) }
        }
    }

    @Test func framesComeFromTheDisplayThatShowsTheCursor() {
        harness.displays = [Fixture.display, Fixture.secondDisplay]
        harness.place(seat, at: CGPoint(x: 1500, y: 100))
        harness.place(seat, at: CGPoint(x: 2000, y: 900))
        #expect(harness.ticker.starts == [2])
    }

    @Test func removingTheDisplayUnderAMovingCursorMovesItToARemainingOne() throws {
        harness.displays = [Fixture.display, Fixture.secondDisplay]
        harness.place(seat, at: CGPoint(x: 1500, y: 100))
        harness.place(seat, at: CGPoint(x: 2000, y: 1000))
        harness.ticker.tick(1)
        harness.displays = [Fixture.display]
        harness.deck.displaysChanged { _ in nil }
        #expect(!harness.ticker.isRunning)
        let surface = try #require(harness.surface(slot: 0))
        #expect(surface.tip == CGPoint(x: 1439, y: 899))
        #expect(Fixture.display.frame.contains(try #require(surface.tag)))
    }

    @Test func aDisplayChangeFollowsTheWindowAndKeepsHiddenCursorsHidden() {
        let hidden = Fixture.seat(1)
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        harness.place(hidden, at: nil)
        harness.deck.displaysChanged { _ in CGPoint(x: 300, y: 200) }
        #expect(harness.surface(slot: 0)?.tip == CGPoint(x: 300, y: 200))
        #expect(harness.surface(slot: 1)?.tip == nil)
    }

    @Test func withoutDisplaysNothingIsShownAndTheCursorReturnsLater() {
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        harness.displays = []
        harness.deck.displaysChanged { _ in CGPoint(x: 100, y: 100) }
        #expect(harness.surface(slot: 0)?.tip == nil)
        harness.displays = [Fixture.display]
        harness.place(seat, at: CGPoint(x: 100, y: 100))
        #expect(harness.surface(slot: 0)?.tip == CGPoint(x: 100, y: 100))
    }

    @Test func conversionToAppKitCoordinatesIsReversible() {
        let frame = CGRect(x: -500, y: -200, width: 40, height: 50)
        let flipped = Displays.flip(frame, primaryHeight: 900)
        #expect(flipped == CGRect(x: -500, y: 1050, width: 40, height: 50))
        #expect(Displays.flip(flipped, primaryHeight: 900) == frame)
    }

    @Test func nameTagsHaveReadableContrast() {
        for color in CursorView.palette + [CursorView.stoppedColor] {
            func linear(_ value: CGFloat) -> Double {
                value <= 0.03928 ? Double(value) / 12.92 : pow((Double(value) + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
            #expect(1.05 / (luminance + 0.05) >= 7)
        }
    }
}

@MainActor
struct CursorSpotTests {
    let directory = FakeDirectory()

    func spot(_ target: Target?) -> CGPoint? {
        var seat = SeatBoard.Seat(id: Fixture.seat(0), lease: Fixture.window)
        seat.target = target
        return SeatNames(directory: directory, text: Localizer(preferences: ["en"])).spot(of: seat)
    }

    @Test func pointsAndElementsAreRelativeToTheWindow() {
        directory.elements[ElementRef(token: "button")] = WindowPoint(x: 5, y: 6)
        #expect(spot(.point(WindowPoint(x: 10, y: 20))) == CGPoint(x: 110, y: 120))
        #expect(spot(.element(ElementRef(token: "button"))) == CGPoint(x: 105, y: 106))
    }

    @Test func unknownAndInvalidTargetsUseTheCornerOfTheWindow() {
        let corner = CGPoint(x: 488, y: 112)
        #expect(spot(nil) == corner)
        #expect(spot(.element(ElementRef(token: "gone"))) == corner)
        #expect(spot(.point(WindowPoint(x: .nan, y: 1))) == corner)
        #expect(spot(.point(WindowPoint(x: 1, y: .infinity))) == corner)
        directory.windows[Fixture.window] = WindowDescription(appName: nil, title: nil, frame: CGRect(x: 5, y: 5, width: 4, height: 4))
        #expect(spot(nil) == CGPoint(x: 5, y: 9))
    }

    @Test func aPointOutsideTheWindowStaysOnItsEdge() {
        #expect(spot(.point(WindowPoint(x: 99_999, y: -5))) == CGPoint(x: 500, y: 100))
    }
}
