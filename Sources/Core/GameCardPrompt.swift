/// A ticket is issued by the guest for each visit to its card entry screen.
/// The same ticket remains consumed even if iOS closes the scanner or the app
/// temporarily goes inactive during the system sheet.
public struct GameCardPrompt: Sendable {
    private var consumed: UInt64 = 0

    public init() {}

    public mutating func shouldOpen(ticket: UInt64, foreground: Bool, scannerIdle: Bool) -> Bool {
        guard foreground, scannerIdle, ticket > consumed else { return false }
        consumed = ticket
        return true
    }

    public mutating func markOpened(ticket: UInt64) {
        consumed = max(consumed, ticket)
    }
}
