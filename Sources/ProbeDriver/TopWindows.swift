/// Windows that the window server names as the top one at a point although it has them on no list, over many looks.
struct TopWindows {
    struct Top {
        let window: Int
        let isListed: Bool
        /// One of the windows that AppKit knows in this process.
        let isKnown: Bool
    }

    private struct Unlisted {
        let isKnown: Bool
        let first: Double
        var last: Double
        var looks = 1
        var points: Set<Int>
    }

    private var unlisted: [Int: Unlisted] = [:]
    private(set) var looks = 0
    private var lastLook = 0.0

    /// `tops` has one entry for each point, always in the same order.
    mutating func look(at time: Double, _ tops: [Top]) {
        (looks, lastLook) = (looks + 1, time)
        var counted: Set<Int> = []
        for (point, top) in tops.enumerated() where !top.isListed && top.window != 0 {
            var one = unlisted[top.window] ?? Unlisted(isKnown: top.isKnown, first: time, last: time, looks: 0, points: [])
            if counted.insert(top.window).inserted { one.looks += 1 }
            one.last = time
            one.points.insert(point)
            unlisted[top.window] = one
        }
    }

    /// Times count from `start`. Numbers of windows grow, so the difference to the menu says which one is newer.
    func json(since start: Double, menu: Int?) -> [[String: Any]] {
        unlisted.sorted { $0.value.first < $1.value.first }.map { window, one in
            var line: [String: Any] = [
                "knownToThisProcess": one.isKnown, "firstMs": ms(one.first - start), "lastMs": ms(one.last - start), "looks": one.looks,
                "points": one.points.sorted(), "thereAtTheEnd": one.last == lastLook,
            ]
            line["numberMinusMenu"] = menu.map { window - $0 }
            return line
        }
    }

    private func ms(_ seconds: Double) -> Double { (seconds * 10_000).rounded() / 10 }
}
