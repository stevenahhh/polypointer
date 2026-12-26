import CoreGraphics

/// The condition that kept the run from measuring.
struct FocusMissing: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) { self.description = description }
}

/// A point in window B: in the global space of CoreGraphics.
struct FocusSpot: Equatable {
    let window: Int
    let global: CGPoint

    /// The middle of the part of B's canvas that A covers.
    static func find(in layout: ProbeEvent) throws(FocusMissing) -> FocusSpot {
        guard let windows = layout.fields["windows"] as? [String: [String: Any]],
              let a = windows["A"].flatMap({ rect($0["frame"]) }), let b = windows["B"],
              let number = b["number"] as? Int, let canvas = rect(b["canvas"])
        else {
            throw FocusMissing("layout: \(layout.string("error") ?? "the frame of A, or number or canvas of B, is missing")")
        }
        let covered = canvas.intersection(a)
        guard !covered.isNull, covered.width > 20, covered.height > 20 else {
            throw FocusMissing("layout: more than 20 points of B's canvas \(canvas) must lie under A \(a)")
        }
        return FocusSpot(window: number, global: CGPoint(x: covered.midX.rounded(), y: covered.midY.rounded()))
    }

    static func rect(_ value: Any?) -> CGRect? {
        guard let r = value as? [String: Double], let x = r["x"], let y = r["y"], let w = r["w"], let h = r["h"]
        else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// Looks until something is found: at once, after every change, and a last time when `changes` ends.
@MainActor
struct FocusSearch<Found: Sendable> {
    let result: Result<Found, FocusMissing>
    let looks: Int
    /// What the first look lacked, also when a later one succeeded.
    let first: FocusMissing?

    init(_ changes: AsyncStream<Void>, _ look: () async -> Result<Found, FocusMissing>) async {
        var latest = await look(), count = 1
        first = if case .failure(let missing) = latest { missing } else { nil }
        var next = changes.makeAsyncIterator(), isOpen = true
        while case .failure = latest, isOpen {
            isOpen = await next.next() != nil
            latest = await look()
            count += 1
        }
        (result, looks) = (latest, count)
    }
}
