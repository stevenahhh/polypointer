import SeatCore

/// What the person denied within the last minutes. An agent that asks for the same again is denied without a prompt, so it
/// cannot wear the person down.
struct RecentDenials {
    static let time = Duration.seconds(300)

    private struct Denial {
        let seat: SeatID
        let ends: Moment
        var isRepeated = false
    }

    /// By the hash of the request, so no text of an app stays here.
    private var denials: [Int: Denial] = [:]

    /// Only for a click of the person. A question that ran out or was ended by a stop says nothing about what they want.
    mutating func add(_ request: ConfirmationRequest, at now: Moment) {
        denials = denials.filter { $0.value.ends > now }
        denials[request.hashValue] = Denial(seat: request.seat, ends: now + Self.time)
    }

    /// Whether this is what they denied: the same agent, action and target, with the same texts around it.
    mutating func covers(_ request: ConfirmationRequest, at now: Moment) -> Bool {
        guard let denial = denials[request.hashValue], denial.ends > now else { return false }
        denials[request.hashValue]?.isRepeated = true
        return true
    }

    /// The agents that asked again meanwhile.
    func repeated(at now: Moment) -> Set<SeatID> { Set(denials.values.filter { $0.isRepeated && $0.ends > now }.map(\.seat)) }

    mutating func forget(_ seat: SeatID) { denials = denials.filter { $0.value.seat != seat } }
}
