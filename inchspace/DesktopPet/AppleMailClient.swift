import Carbon
import Foundation

/// Keep synchronous Apple events, including the Automation prompt, off the UI actor.
/// Arguments and results are typed descriptors. No mail text becomes script source.
actor AppleMailClient: PetMailClient {
    private let source: String
    private lazy var script = NSAppleScript(source: source)
    private var lastCheck: (time: Date, unread: Int32)?

    init(source: String = AppleMailClient.source) { self.source = source }

    func unreadIDs(since: Date) throws -> [Int]? {
        // A normal poll needs only the unread count. Recheck periodically even if an
        // arrival and a read offset each other. Never skip a check after a restart.
        var previous: Int32 = -1
        if let lastCheck, lastCheck.time >= since, Date().timeIntervalSince(lastCheck.time) < 60 {
            previous = lastCheck.unread
        }
        let result = try call("recentmail", [.init(date: since), .init(int32: previous)])
        guard let count = result.atIndex(1)?.int32Value else { throw PetMailError.unavailable }
        if count == previous, result.numberOfItems == 1 { return nil }
        guard let ids = result.atIndex(2), ids.descriptorType == typeAEList else { throw PetMailError.unavailable }
        lastCheck = (Date(), count)
        return (0..<ids.numberOfItems).compactMap { index in
            guard let id = ids.atIndex(index + 1)?.int32Value, id > 0 else { return nil }
            return Int(id)
        }
    }

    func header(id: Int) throws -> PetMailMessage {
        guard let localID = Int32(exactly: id), localID > 0 else { throw PetMailError.missingMessage }
        let row = try call("readheader", [.init(int32: localID)])
        guard let accountID = row.atIndex(1)?.stringValue, !accountID.isEmpty,
              let date = row.atIndex(5)?.dateValue else { throw PetMailError.missingMessage }
        return PetMailMessage(id: id, accountID: accountID,
                              account: Self.label(row.atIndex(2), fallback: "邮件"),
                              sender: Self.label(row.atIndex(3), fallback: "未知发件人"),
                              subject: Self.label(row.atIndex(4), fallback: "（无主题）"), receivedAt: date)
    }

    func perform(_ action: PetMailAction, on message: PetMailMessage) throws {
        guard action != .dismiss else { return }
        guard let id = Int32(exactly: message.id), id > 0, !message.accountID.isEmpty else {
            throw PetMailError.missingMessage
        }
        _ = try call("handlemessage", [.init(int32: id), .init(string: message.accountID), .init(boolean: action == .trash)])
    }

    func openMail() async throws {
        _ = try call("openmailapp", [])
    }

    private static func label(_ item: NSAppleEventDescriptor?, fallback: String) -> String {
        guard let item, item.descriptorType != typeType, let value = item.stringValue else { return fallback }
        let text = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return text.isEmpty ? fallback : String(text.prefix(300))
    }

    private func call(_ handler: String, _ arguments: [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor {
        try Task.checkCancellation()
        guard let script else { throw PetMailError.unavailable }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(.init(string: handler), forKeyword: AEKeyword(keyASSubroutineName))
        let parameters = NSAppleEventDescriptor.list()
        for (index, argument) in arguments.enumerated() { parameters.insert(argument, at: index + 1) }
        event.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let error {
            // Raw AppleScript diagnostics can contain private mail data.
            switch (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue {
            case -600: throw PetMailError.notRunning
            case -1743: throw PetMailError.denied
            case -1728: throw PetMailError.missingMessage
            case -2701: throw PetMailError.missingTrash
            default: throw PetMailError.unavailable
            }
        }
        return result
    }

    nonisolated static let source = """
    on recentmail(sinceDate, previousCount)
        if application id "com.apple.mail" is not running then error number -600
        with timeout of 8 seconds
            tell application id "com.apple.mail"
                set unreadTotal to unread count of inbox
                if unreadTotal is previousCount then return {unreadTotal}
                set mailIDs to get id of (messages of inbox whose date received > sinceDate and read status is false and deleted status is false)
                return {unreadTotal, mailIDs}
            end tell
        end timeout
    end recentmail

    on requiremessage(localID)
        if application id "com.apple.mail" is not running then error number -600
        with timeout of 8 seconds
            tell application id "com.apple.mail"
                set targetMessage to get (first message of inbox whose id is localID)
                if (id of targetMessage is not localID) or (deleted status of targetMessage) then error number -1728
                return targetMessage
            end tell
        end timeout
    end requiremessage

    on readheader(localID)
        set targetMessage to my requiremessage(localID)
        with timeout of 8 seconds
            tell application id "com.apple.mail"
                if read status of targetMessage then error number -1728
                set ownerAccount to account of mailbox of targetMessage
                return {id of ownerAccount, name of ownerAccount, sender of targetMessage, subject of targetMessage, date received of targetMessage}
            end tell
        end timeout
    end readheader

    on openmailapp()
        tell application id "com.apple.mail" to activate
    end openmailapp

    on handlemessage(localID, expectedAccount, sendToTrash)
        set targetMessage to my requiremessage(localID)
        with timeout of 8 seconds
            tell application id "com.apple.mail"
                if (id of account of mailbox of targetMessage) is not expectedAccount then error number -1728
                if not sendToTrash then
                    open targetMessage
                    activate
                    return
                end if
                if read status of targetMessage then error number -1728

                -- Mail's delete command can permanently remove mail. Only move to a
                -- confirmed Trash for this account, independent of language or provider.
                set destinations to {}
                set candidates to get mailboxes of trash mailbox
                if candidates is {} then set candidates to {trash mailbox}
                repeat with box in candidates
                    try
                        if (id of account of box) is expectedAccount then set end of destinations to contents of box
                    end try
                end repeat
                if (count of destinations) is not 1 then error number -2701
                move targetMessage to (item 1 of destinations)
            end tell
        end timeout
    end handlemessage
    """
}
