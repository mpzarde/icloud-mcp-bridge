import BridgeCore
import Foundation
import SwiftMail
import UniformTypeIdentifiers

/// The Mail tools: IMAP reads and changes, drafts, and sending over SMTP.
final class MailStore: @unchecked Sendable {
    let client: MailClient
    private let settings: @Sendable () -> MailSettings

    /// Attachments travel inside the tool response, like drive_read.
    static let attachmentLimit = 25_000_000

    init(settings: @escaping @Sendable () -> MailSettings) {
        self.settings = settings
        client = MailClient(settings: settings)
    }

    // MARK: - Mailboxes

    func mailboxes(_ args: Args) async throws -> [String: Any] {
        let counts = args.bool("counts") ?? true
        let list: [[String: Any]] = try await client.withIMAP { server in
            let all = try await server.listMailboxes()
            _ = try? await server.listSpecialUseMailboxes()
            // One mailbox per role: the one SwiftMail resolves, which is where
            // mail_move's trash/archive/junk and drafts/sent copies go. (iCloud
            // can flag more than one, e.g. both "Trash" and "Deleted Messages".)
            var roles: [String: String] = ["INBOX": "inbox"]
            if let name = try? await server.sentFolder.name { roles[name] = "sent" }
            if let name = try? await server.draftsFolder.name { roles[name] = "drafts" }
            if let name = try? await Self.trashName(server) { roles[name] = "trash" }
            if let name = try? await server.junkFolder.name { roles[name] = "junk" }
            if let name = try? await server.archiveFolder.name { roles[name] = "archive" }
            var result: [[String: Any]] = []
            for box in all where box.isSelectable {
                var entry: [String: Any] = ["name": box.name]
                if let role = roles[box.name] ?? (box.name.uppercased() == "INBOX" ? "inbox" : nil) { entry["role"] = role }
                if counts, let status = try? await server.mailboxStatus(box.name) {
                    entry["messages"] = status.messageCount ?? 0
                    entry["unread"] = status.unseenCount ?? 0
                }
                result.append(entry)
            }
            return result
        }
        return ["mailboxes": list]
    }

    /// iCloud's trash is "Deleted Messages" (what Apple's Mail apps use). An
    /// account can also have a "Trash" folder from another client, flagged as
    /// trash too, which SwiftMail may pick; prefer Apple's.
    static func trashName(_ server: IMAPServer) async throws -> String {
        if let boxes = try? await server.listMailboxes(), boxes.contains(where: { $0.name == "Deleted Messages" }) {
            return "Deleted Messages"
        }
        return try await server.trashFolder.name
    }

    // MARK: - Search

    func search(_ args: Args) async throws -> [String: Any] {
        let mailbox = nonEmpty(args.string("mailbox")) ?? "INBOX"
        let limit = min(max(args.int("limit") ?? 20, 1), 100)
        var criteria: [SearchCriteria] = []
        if let text = nonEmpty(args.string("query")) { criteria.append(.text(text)) }
        if let from = nonEmpty(args.string("from")) { criteria.append(.from(from)) }
        if let to = nonEmpty(args.string("to")) { criteria.append(.to(to)) }
        if let subject = nonEmpty(args.string("subject")) { criteria.append(.subject(subject)) }
        if let since = nonEmpty(args.string("since")) { criteria.append(.since(try DateUtil.parse(since, field: "since").date)) }
        if let before = nonEmpty(args.string("before")) { criteria.append(.before(try DateUtil.parse(before, field: "before").date)) }
        if let unread = args.bool("unread") { criteria.append(unread ? .unseen : .seen) }
        if let flagged = args.bool("flagged") { criteria.append(flagged ? .flagged : .unflagged) }
        if criteria.isEmpty { criteria.append(.all) }

        let finalCriteria = criteria
        return try await client.withIMAP { server in
            _ = try await server.examineMailbox(mailbox)
            let result: ExtendedSearchResult<UID> = try await server.extendedSearch(criteria: finalCriteria)
            let found = result.all ?? MessageIdentifierSet<UID>()
            let uids = Array(found.toArray().sorted { $0.value > $1.value }.prefix(limit))
            var infos: [MessageInfo] = []
            if !uids.isEmpty {
                infos = try await server.fetchMessageInfosBulk(using: MessageIdentifierSet<UID>(uids), options: .slim)
            }
            let messages = infos
                .sorted { ($0.uid?.value ?? 0) > ($1.uid?.value ?? 0) }
                .map { Self.summary($0, mailbox: mailbox) }
            return ["mailbox": mailbox, "total_matches": result.count ?? found.count, "returned": messages.count, "messages": messages]
        }
    }

    static func summary(_ info: MessageInfo, mailbox: String) -> [String: Any] {
        var entry: [String: Any] = [
            "mailbox": mailbox,
            "uid": Int(info.uid?.value ?? 0),
            "subject": info.subject ?? "",
            "from": addresses(info.fromAddresses),
            "to": addresses(info.toAddresses),
            "unread": !info.flags.contains(.seen),
            "flagged": info.flags.contains(.flagged),
            "answered": info.flags.contains(.answered),
        ]
        if let date = info.date ?? info.internalDate { entry["date"] = DateUtil.iso(date) }
        if let size = info.size { entry["size"] = size }
        return entry
    }

    static func addresses(_ entries: [AddressListEntry]) -> [String] {
        entries.flatMap { entry -> [String] in
            switch entry {
            case .mailbox(let address): return [format(address)]
            case .group(_, let members): return members.map(format)
            case .invalid(let text): return [text]
            }
        }
    }

    static func format(_ address: EmailAddress) -> String {
        guard let name = nonEmpty(address.name) else { return address.address }
        return "\(name) <\(address.address)>"
    }

    // MARK: - Reading

    func get(_ args: Args) async throws -> [String: Any] {
        let mailbox = try args.requiredString("mailbox")
        let uid = try Self.uid(args)
        let maxChars = min(max(args.int("max_chars") ?? 20_000, 500), 200_000)
        let wantHTML = args.string("format") == "html"

        return try await client.withIMAP { server in
            _ = try await server.examineMailbox(mailbox)
            guard let info = try await server.fetchMessageInfo(for: uid) else {
                throw ToolError("No message with uid \(uid.value) in \(mailbox).")
            }
            let message = Message(header: info, parts: info.parts)
            var result = Self.summary(info, mailbox: mailbox)
            result["cc"] = Self.addresses(info.ccAddresses)
            if !info.replyToAddresses.isEmpty { result["reply_to"] = Self.addresses(info.replyToAddresses) }
            if let id = info.messageId { result["message_id"] = id.description }

            // Prefer plain text; fall back to HTML turned into text.
            let textPart = message.findTextBodyPart()
            let htmlPart = message.findHtmlBodyPart()
            var body = ""
            if wantHTML, let htmlPart {
                body = try await Self.text(of: htmlPart, info: info, server: server)
                result["body_format"] = "html"
            } else if let textPart {
                body = try await Self.text(of: textPart, info: info, server: server)
                result["body_format"] = "text"
            } else if let htmlPart {
                body = HTMLText.plainText(try await Self.text(of: htmlPart, info: info, server: server))
                result["body_format"] = "text (converted from HTML)"
            }
            if body.count > maxChars {
                result["body"] = String(body.prefix(maxChars))
                result["body_truncated"] = true
                result["body_length"] = body.count
            } else {
                result["body"] = body
            }
            result["attachments"] = message.attachments.map { part -> [String: Any] in
                var entry: [String: Any] = ["part": part.section.description, "mime_type": part.mimeType]
                entry["filename"] = part.suggestedFilename
                if let size = part.size { entry["size"] = size }
                return entry
            }
            return result
        }
    }

    private static func text(of part: MessagePart, info: MessageInfo, server: IMAPServer) async throws -> String {
        guard let uid = info.uid else { return "" }
        var filled = part
        filled.data = try await server.fetchPart(section: part.section, of: uid)
        return filled.textContent ?? ""
    }

    func attachment(_ args: Args) async throws -> [String: Any] {
        let mailbox = try args.requiredString("mailbox")
        let uid = try Self.uid(args)
        let section = try args.requiredString("part")

        return try await client.withIMAP { server in
            _ = try await server.examineMailbox(mailbox)
            guard let info = try await server.fetchMessageInfo(for: uid) else {
                throw ToolError("No message with uid \(uid.value) in \(mailbox).")
            }
            guard let part = info.parts.first(where: { $0.section.description == section }) else {
                let available = Message(header: info, parts: info.parts).attachments.map(\.section.description)
                throw ToolError("No part \(section) in that message. Attachments: \(available.joined(separator: ", ")).")
            }
            if let size = part.size, size > Self.attachmentLimit * 4 / 3 {
                throw ToolError("That attachment is \(size / 1_000_000) MB, over the \(Self.attachmentLimit / 1_000_000) MB limit.")
            }
            var filled = part
            filled.data = try await server.fetchPart(section: part.section, of: uid)
            guard let data = filled.decodedData() else { throw ToolError("Couldn't decode that attachment.") }
            if data.count > Self.attachmentLimit {
                throw ToolError("That attachment is \(data.count / 1_000_000) MB, over the \(Self.attachmentLimit / 1_000_000) MB limit.")
            }
            let filename = part.suggestedFilename
            let mime = part.mimeType
            let uri = "imap:///\(mailbox.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? mailbox)/\(uid.value)/\(section)"
            var resource: [String: Any] = ["uri": uri, "mimeType": mime]
            if mime.hasPrefix("text/"), let text = filled.textContent {
                resource["text"] = text
            } else {
                resource["blob"] = data.base64EncodedString()
            }
            return [
                "filename": filename, "mime_type": mime, "size": data.count,
                MCPContent.key: [MCPContent.resource(resource)],
            ]
        }
    }

    // MARK: - Changes

    func mark(_ args: Args) async throws -> [String: Any] {
        let mailbox = try args.requiredString("mailbox")
        let uids = try Self.uids(args)
        let read = args.bool("read")
        let flagged = args.bool("flagged")
        guard read != nil || flagged != nil else { throw ToolError("Pass read and/or flagged.") }
        try await client.withIMAP { server in
            _ = try await server.selectMailbox(mailbox)
            if let read { try await server.store(flags: [.seen], on: uids, operation: read ? .add : .remove) }
            if let flagged { try await server.store(flags: [.flagged], on: uids, operation: flagged ? .add : .remove) }
        }
        return ["updated": uids.count, "mailbox": mailbox]
    }

    func move(_ args: Args) async throws -> [String: Any] {
        let mailbox = try args.requiredString("mailbox")
        let uids = try Self.uids(args)
        let target = try args.requiredString("to")
        let destination: String = try await client.withIMAP { server in
            _ = try await server.selectMailbox(mailbox)
            let name: String
            switch target.lowercased() {
            case "trash": name = try await Self.trashName(server)
            case "archive": name = try await server.archiveFolder.name
            case "junk", "spam": name = try await server.junkFolder.name
            case "inbox": name = "INBOX"
            default: name = target
            }
            _ = try await server.move(messages: uids, to: name)
            return name
        }
        return ["moved": uids.count, "from": mailbox, "to": destination]
    }

    // MARK: - Composing

    /// Builds the message from the compose arguments, including reply threading.
    func compose(_ args: Args) async throws -> (Email, reply: (mailbox: String, uid: UID)?) {
        let account = try await client.account()
        let s = account.settings
        let me = EmailAddress(name: nonEmpty(s.name), address: s.address)

        var to = try Self.parseAddresses(args.stringArray("to") ?? [])
        let cc = try Self.parseAddresses(args.stringArray("cc") ?? [])
        let bcc = try Self.parseAddresses(args.stringArray("bcc") ?? [])
        var subject = args.string("subject") ?? ""
        let body = args.string("body") ?? ""
        var headers: [String: String] = [:]
        var reply: (mailbox: String, uid: UID)?

        if let replyMailbox = nonEmpty(args.string("reply_to_mailbox")), let replyUID = args.int("reply_to_uid") {
            let uid = UID(UInt32(replyUID))
            reply = (replyMailbox, uid)
            let original: MessageInfo = try await client.withIMAP { server in
                _ = try await server.examineMailbox(replyMailbox)
                guard let info = try await server.fetchMessageInfo(for: uid, options: .slim) else {
                    throw ToolError("No message with uid \(replyUID) in \(replyMailbox) to reply to.")
                }
                return info
            }
            if let id = original.messageId {
                headers["In-Reply-To"] = id.description
                let refs = (original.references ?? []).map(\.description) + [id.description]
                headers["References"] = refs.joined(separator: " ")
            }
            if subject.isEmpty {
                let base = original.subject ?? ""
                subject = base.lowercased().hasPrefix("re:") ? base : "Re: \(base)"
            }
            if to.isEmpty {
                let replyTargets = original.replyToAddresses.isEmpty ? original.fromAddresses : original.replyToAddresses
                to = Self.mailboxes(replyTargets)
            }
        }
        guard !(to.isEmpty && cc.isEmpty && bcc.isEmpty) else { throw ToolError("Add at least one recipient (to, cc or bcc).") }

        var email = Email(sender: me, recipients: to, ccRecipients: cc, bccRecipients: bcc, subject: subject, textBody: body)
        if !headers.isEmpty { email.additionalHeaders = headers }
        return (email, reply)
    }

    func saveDraft(_ args: Args) async throws -> [String: Any] {
        let (email, _) = try await compose(args)
        let result = try await client.withIMAP { server in
            let appended = try await server.createDraft(from: email)
            return (try? await server.draftsFolder.name, appended.firstUID.map { Int($0.value) })
        }
        var out = Self.preview(email)
        out["saved_to"] = result.0 ?? "Drafts"
        if let uid = result.1 { out["uid"] = uid }
        return out
    }

    func send(_ args: Args) async throws -> [String: Any] {
        var (email, reply) = try await compose(args)
        let domain = email.sender.address.split(separator: "@").last.map(String.init) ?? "localhost"
        let messageID = "<\(UUID().uuidString.lowercased())@\(domain)>"
        var headers = email.additionalHeaders ?? [:]
        headers["Message-ID"] = messageID
        email.additionalHeaders = headers

        try await client.send(email)
        var out = Self.preview(email)
        out["sent"] = true
        out["message_id"] = messageID
        log("mail: sent \"\(email.subject)\" to \((email.recipients + email.ccRecipients + email.bccRecipients).count) recipient(s)")

        // Follow-ups: never fail the send because of them.
        var notes: [String] = []
        if let reply {
            do {
                try await client.withIMAP { server in
                    _ = try await server.selectMailbox(reply.mailbox)
                    try await server.store(flags: [.answered], on: MessageIdentifierSet<UID>(reply.uid), operation: .add)
                }
            } catch { notes.append("Couldn't mark the original as answered: \(error)") }
        }
        do {
            if let saved = try await saveSentCopy(email, messageID: messageID) { out["saved_to"] = saved }
        } catch { notes.append("Sent, but couldn't save a copy in Sent: \(error)") }
        if !notes.isEmpty { out["notes"] = notes }
        return out
    }

    /// Appends the sent message to Sent unless the server already filed it there.
    private func saveSentCopy(_ email: Email, messageID: String) async throws -> String? {
        try await Task.sleep(for: .seconds(2))
        return try await client.withIMAP { server in
            let sent = try await server.sentFolder.name
            _ = try await server.examineMailbox(sent)
            let existing: ExtendedSearchResult<UID> = try await server.searchCount(criteria: [.header("Message-ID", messageID)])
            if (existing.count ?? 0) > 0 { return sent }
            _ = try await server.append(email: email, to: sent, flags: [.seen])
            return sent
        }
    }

    static func preview(_ email: Email) -> [String: Any] {
        var out: [String: Any] = [
            "from": format(email.sender),
            "to": email.recipients.map(format),
            "subject": email.subject,
        ]
        if !email.ccRecipients.isEmpty { out["cc"] = email.ccRecipients.map(format) }
        if !email.bccRecipients.isEmpty { out["bcc"] = email.bccRecipients.map(format) }
        return out
    }

    // MARK: - Argument helpers

    static func uid(_ args: Args) throws -> UID {
        guard let value = args.int("uid"), value > 0 else { throw ToolError("'uid' is required (from mail_search).") }
        return UID(UInt32(value))
    }

    static func uids(_ args: Args) throws -> MessageIdentifierSet<UID> {
        var values = args.intArray("uids") ?? []
        if let one = args.int("uid") { values.append(one) }
        let uids = values.filter { $0 > 0 }.map { UID(UInt32($0)) }
        guard !uids.isEmpty else { throw ToolError("'uids' is required (from mail_search).") }
        return MessageIdentifierSet<UID>(uids)
    }

    static func parseAddresses(_ values: [String]) throws -> [EmailAddress] {
        var result: [EmailAddress] = []
        for value in values {
            let entries = AddressParser.parseAddressList(value)
            let parsed = mailboxes(entries)
            guard !parsed.isEmpty, !entries.contains(where: { if case .invalid = $0 { return true } else { return false } }) else {
                throw ToolError("Not an email address: \(value)")
            }
            result += parsed
        }
        return result
    }

    static func mailboxes(_ entries: [AddressListEntry]) -> [EmailAddress] {
        entries.flatMap { entry -> [EmailAddress] in
            switch entry {
            case .mailbox(let address): return [address]
            case .group(_, let members): return members
            case .invalid: return []
            }
        }
    }
}

private extension MessagePart {
    var suggestedFilename: String {
        if let name = nonEmpty(filename) { return name }
        return "part-\(section.description)"
    }

    /// The content type without parameters; for a generic type
    /// (application/octet-stream), the type the file extension implies.
    var mimeType: String {
        let base = contentType.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if base.isEmpty || base == "application/octet-stream",
           let ext = filename.map({ ($0 as NSString).pathExtension }), !ext.isEmpty,
           let inferred = UTType(filenameExtension: ext)?.preferredMIMEType {
            return inferred
        }
        return base.isEmpty ? "application/octet-stream" : base
    }
}
