import BridgeCore
import Foundation
import SwiftMail

/// One IMAP connection to iCloud Mail, reused across tool calls and opened on
/// demand. IMAP has a single selected mailbox per connection, so operations run
/// one at a time. SMTP connects per message.
actor MailClient {
    private let settings: @Sendable () -> MailSettings
    private var imap: IMAPServer?
    /// The settings and password the open connection was made with.
    private var connectedWith: String?
    private var lastUsed = Date.distantPast
    private var running = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Servers drop idle connections; reconnect rather than find out mid-command.
    private static let idleLimit: TimeInterval = 4 * 60

    init(settings: @escaping @Sendable () -> MailSettings) {
        self.settings = settings
    }

    static var password: String? { Secrets.get(module: "mail", name: "password") }

    struct Account {
        let settings: MailSettings
        let password: String
        var fingerprint: String {
            "\(settings.loginName)|\(password.hashValue)"
        }
    }

    /// The account, or why the module can't be used yet.
    func account() throws -> Account {
        let s = settings()
        guard s.isConfigured else { throw ToolError("Mail isn't set up: add the account in \(BridgeInfo.name) > Services > Mail.") }
        // A pasted password can carry a line break, which IMAP rejects ("CRLF disallowed in literal").
        guard let password = Self.password?.trimmingCharacters(in: .whitespacesAndNewlines), !password.isEmpty else {
            throw ToolError("Mail has no password: add an app-specific password in \(BridgeInfo.name) > Services > Mail.")
        }
        return Account(settings: s, password: password)
    }

    // MARK: - Serialized IMAP access

    private func acquire() async {
        if !running {
            running = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        if waiters.isEmpty { running = false } else { waiters.removeFirst().resume() }
    }

    /// Runs `body` with a signed-in connection. A failure that looks like a dead
    /// connection reconnects and tries once more.
    func withIMAP<T: Sendable>(_ body: @Sendable (IMAPServer) async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        let account = try account()
        do {
            let server = try await connection(for: account)
            let result = try await body(server)
            lastUsed = Date()
            return result
        } catch let error as ToolError {
            throw error
        } catch {
            guard imap != nil else { throw Self.friendly(error) }
            log("mail: IMAP error (\(error)); reconnecting")
            await drop()
            do {
                let server = try await connection(for: account)
                let result = try await body(server)
                lastUsed = Date()
                return result
            } catch {
                await drop()
                throw Self.friendly(error)
            }
        }
    }

    private func connection(for account: Account) async throws -> IMAPServer {
        if let imap, connectedWith == account.fingerprint, Date().timeIntervalSince(lastUsed) < Self.idleLimit {
            return imap
        }
        await drop()
        let server = IMAPServer(host: MailSettings.imapHost, port: MailSettings.imapPort)
        try await server.connect()
        do {
            try await server.login(username: account.settings.loginName, password: account.password)
        } catch {
            try? await server.disconnect()
            throw error
        }
        _ = try? await server.listSpecialUseMailboxes()
        imap = server
        connectedWith = account.fingerprint
        lastUsed = Date()
        return server
    }

    func drop() async {
        if let imap { try? await imap.disconnect() }
        imap = nil
        connectedWith = nil
    }

    /// Signs in from scratch (Test Connection, health checks).
    func testSignIn() async throws -> String {
        await acquire()
        defer { release() }
        let account = try account()
        await drop()
        do {
            let server = try await connection(for: account)
            let inbox = try await server.mailboxStatus("INBOX")
            return "\(inbox.messageCount ?? 0) messages in Inbox, \(inbox.unseenCount ?? 0) unread"
        } catch {
            await drop()
            throw Self.friendly(error)
        }
    }

    // MARK: - SMTP

    func send(_ email: Email) async throws {
        let account = try account()
        let smtp = SMTPServer(host: MailSettings.smtpHost, port: MailSettings.smtpPort)
        do {
            try await smtp.connect()
            try await smtp.login(username: account.settings.loginName, password: account.password)
            _ = try await smtp.sendEmail(email)
            try? await smtp.disconnect()
        } catch {
            try? await smtp.disconnect()
            throw Self.friendly(error, smtp: true)
        }
    }

    // MARK: - Errors

    static func friendly(_ error: Error, smtp: Bool = false) -> ToolError {
        if let error = error as? ToolError { return error }
        let text = "\(error)"
        let lower = text.lowercased()
        if lower.contains("auth") || lower.contains("login") || lower.contains("credentials") || lower.contains("535") {
            return ToolError("Mail sign-in failed (\(smtp ? "SMTP" : "IMAP")): check the app-specific password in \(BridgeInfo.name) > Services > Mail. Changing or resetting the Apple Account password revokes all app-specific passwords; if that happened, create a new one at account.apple.com and enter it there. With a custom-domain address, set Sign in as to your Apple Account or @icloud.com address. Server said: \(text)")
        }
        return ToolError("Mail (\(smtp ? "SMTP" : "IMAP")) failed: \(text)")
    }
}
