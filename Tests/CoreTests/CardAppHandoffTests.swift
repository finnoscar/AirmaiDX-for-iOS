import XCTest
@testable import AirmaiDXRuntimeCore

final class CardAppHandoffTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let idm = Data([1, 2, 3, 4, 5, 6, 7, 8])

    func testEncryptedRoundTripAndOneShot() throws {
        var transaction = try CardAppHandoff.Transaction(ticket: 42, now: now)
        let request = try CardAppHandoff.Request(url: transaction.request.url(), now: now)
        XCTAssertEqual(request, transaction.request)
        let result = try CardAppHandoff.Result(status: .scanned, idm: idm)
        let url = try request.callback(for: result, now: now)
        XCTAssertFalse(url.absoluteString.contains("0102030405060708"))
        XCTAssertFalse(url.absoluteString.contains(idm.base64EncodedString()))
        XCTAssertEqual(try transaction.consume(url, currentTicket: 42, now: now), result)
        XCTAssertThrowsError(try transaction.consume(url, currentTicket: 42, now: now))
    }

    func testOtherRequestAndOtherPageCannotConsume() throws {
        var first = try CardAppHandoff.Transaction(ticket: 42, now: now)
        let second = try CardAppHandoff.Transaction(ticket: 42, now: now)
        let result = try CardAppHandoff.Result(status: .scanned, accessCode: "01234567890123456789")
        let foreign = try second.request.callback(for: result, now: now)
        XCTAssertThrowsError(try first.consume(foreign, currentTicket: 42, now: now))
        let own = try first.request.callback(for: result, now: now)
        XCTAssertThrowsError(try first.consume(own, currentTicket: 43, now: now))
        XCTAssertFalse(first.consumed)
        XCTAssertEqual(try first.consume(own, currentTicket: 42, now: now), result)
    }

    func testExpiryAndStrictRoutes() throws {
        let transaction = try CardAppHandoff.Transaction(ticket: 1, now: now)
        let url = transaction.request.url()
        XCTAssertThrowsError(try CardAppHandoff.Request(url: url, now: now.addingTimeInterval(121)))
        for extra in ["&id=another", "&callback=https://example.com", "#data"] {
            XCTAssertThrowsError(try CardAppHandoff.Request(url: URL(string: url.absoluteString + extra)!, now: now))
        }
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.host = "other"
        XCTAssertThrowsError(try CardAppHandoff.Request(url: parts.url!, now: now))
        XCTAssertThrowsError(try CardAppHandoff.Transaction(ticket: 0, now: now))
    }

    func testCiphertextTamperingAndExpiredReturn() throws {
        var transaction = try CardAppHandoff.Transaction(ticket: 1, now: now)
        let result = try CardAppHandoff.Result(status: .scanned, idm: idm)
        let url = try transaction.request.callback(for: result, now: now)
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        parts.queryItems = parts.queryItems!.map { item in
            guard item.name == "box", let value = item.value else { return item }
            return URLQueryItem(name: "box", value: (value.first == "A" ? "B" : "A") + value.dropFirst())
        }
        XCTAssertThrowsError(try transaction.consume(parts.url!, currentTicket: 1, now: now))
        XCTAssertThrowsError(try transaction.consume(url, currentTicket: 1, now: now.addingTimeInterval(121)))
        XCTAssertFalse(transaction.consumed)
    }

    func testCancelUnavailableAndInvalidCard() throws {
        for status in [CardAppHandoff.Result.Status.cancelled, .unavailable] {
            var transaction = try CardAppHandoff.Transaction(ticket: 1, now: now)
            let result = try CardAppHandoff.Result(status: status)
            let callback = try transaction.request.callback(for: result, now: now)
            XCTAssertEqual(try transaction.consume(callback, currentTicket: 1, now: now), result)
        }
        XCTAssertThrowsError(try CardAppHandoff.Result(status: .scanned, idm: Data(repeating: 0, count: 8)))
        XCTAssertThrowsError(try CardAppHandoff.Result(status: .scanned, accessCode: "１２３４５６７８９０１２３４５６７８９０"))
        XCTAssertThrowsError(try CardAppHandoff.Result(status: .scanned, idm: idm, accessCode: "01234567890123456789"))
        XCTAssertThrowsError(try CardAppHandoff.Result(status: .cancelled, idm: idm))
    }
}
