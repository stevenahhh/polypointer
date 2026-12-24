import SeatCore
import Testing

@Test func aConditionNeedsText() {
    #expect(Condition(.textPresent, text: "") == nil)
    #expect(Condition(.textAbsent, text: "", within: ElementRef(token: "list")) == nil)
    #expect(Condition(.textAbsent, text: "a", within: ElementRef(token: "list"))?.within == ElementRef(token: "list"))
}

@Test func neitherAConditionNorItsIntentRevealsTheText() throws {
    let condition = try #require(Condition(.textPresent, text: "hunter2 marker", within: ElementRef(token: "list")))
    let point = Target.point(WindowPoint(x: 1, y: 1))
    let holders: [Any] = [
        condition, Intent.click(point, expect: condition),
        Intent.pressKey(KeyPress(key: "a"), expect: condition), Intent.drag(from: point, to: point, kind: .html5, expect: condition),
    ]
    for holder in holders {
        var dumped = ""
        dump(holder, to: &dumped)
        for text in [dumped, String(describing: holder), String(reflecting: holder)] { #expect(!text.contains("hunter2")) }
    }
}
