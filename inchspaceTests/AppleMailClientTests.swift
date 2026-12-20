import Foundation
import XCTest
@testable import inchspace

@MainActor
final class AppleMailClientTests: XCTestCase {
    // Compile against the system dictionary, but never execute the live handlers in tests.
    func testMailDictionaryAndUsageDescription() throws {
        let script = try XCTUnwrap(NSAppleScript(source: AppleMailClient.source))
        var error: NSDictionary?
        XCTAssertTrue(script.compileAndReturnError(&error), String(describing: error))
        let description = Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription") as? String
        XCTAssertTrue(description?.contains("邮件") == true)
    }

    func testDescriptorRoundTripWithSyntheticHandlersOnly() async throws {
        let client = AppleMailClient(source: """
        on recentmail(sinceDate, previousCount)
            if previousCount is 2 then return {2}
            return {2, {12, 13}}
        end recentmail
        on readheader(localID)
            if localID is 12 then return {"a", "iCloud", "林   晓", "会议" & linefeed & "提醒", current date}
            return {"b", "Outlook", "", missing value, current date}
        end readheader
        on handlemessage(localID, expectedAccount, sendToTrash)
            if localID is 12 and expectedAccount is "a" and not sendToTrash then return true
            if localID is 13 and expectedAccount is "b" and sendToTrash then return true
            error number -1728
        end handlemessage
        on openmailapp()
            return true
        end openmailapp
        """)
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let ids = try await client.unreadIDs(since: since)
        XCTAssertEqual(ids, [12, 13])
        var messages: [PetMailMessage] = []
        for id in try XCTUnwrap(ids) { messages.append(try await client.header(id: id)) }
        let first = try XCTUnwrap(messages.first), last = try XCTUnwrap(messages.last)
        XCTAssertLessThan(abs(first.receivedAt.timeIntervalSinceNow), 5)
        XCTAssertEqual(messages, [
            PetMailMessage(id: 12, accountID: "a", account: "iCloud", sender: "林 晓", subject: "会议 提醒", receivedAt: first.receivedAt),
            PetMailMessage(id: 13, accountID: "b", account: "Outlook", sender: "未知发件人", subject: "（无主题）", receivedAt: last.receivedAt)
        ])
        try await client.perform(.read, on: first)
        try await client.perform(.trash, on: last)
        try await client.perform(.dismiss, on: last)
        try await client.openMail()
        do { try await client.perform(.trash, on: first); XCTFail("Expected a stale reference") }
        catch PetMailError.missingMessage {}
        let unchanged = try await client.unreadIDs(since: since)
        XCTAssertNil(unchanged)
    }

    func testPermissionAndMissingTrashErrorsAreRecognizedWithoutMailAccess() async throws {
        let client = AppleMailClient(source: """
        on recentmail(sinceDate, previousCount)
            error number -1743
        end recentmail
        on handlemessage(localID, expectedAccount, sendToTrash)
            error number -2701
        end handlemessage
        """)
        do { _ = try await client.unreadIDs(since: .now); XCTFail() }
        catch PetMailError.denied {}
        let message = PetMailMessage(id: 14, accountID: "a", account: "iCloud", sender: "示例", subject: "通知")
        do { try await client.perform(.trash, on: message); XCTFail() }
        catch PetMailError.missingTrash {}
    }
}
