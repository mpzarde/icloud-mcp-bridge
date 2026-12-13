import CommonCrypto
import CryptoKit
import Foundation

/// Moving the bridge to another Mac with the same connector URL: the token, the
/// settings and the tunnel's credentials, sealed with a password.
public struct MigrationBundle: Codable, Sendable {
    public var format = 1
    public var createdAt = Date()
    public var fromMac: String
    public var version = BridgeInfo.version
    public var token: String
    public var settings: BridgeSettings
    /// Contents of ~/.cloudflared/<tunnel id>.json.
    public var tunnelCredentials: String?
    /// Contents of ~/.cloudflared/cert.pem (account sign-in; optional).
    public var cloudflareCert: String?

    public var hostname: String { settings.tunnel.hostname }
    public var connectorURL: String? { settings.publicBase.map { "\($0)/mcp/\(token)" } }

    /// Reads everything to move from this Mac.
    public static func collect(includeCert: Bool) throws -> MigrationBundle {
        guard let token = Tokens.read(Paths.tokenFile) else {
            throw ToolError("There's no token on this Mac yet (\(Paths.tokenFile.path)). Start the service once first.")
        }
        let settings = BridgeSettings.load()
        var credentials: String?
        if !settings.tunnel.id.isEmpty {
            let file = Cloudflared.credentialsFile(settings.tunnel.id)
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                throw ToolError("The tunnel's credentials (\(file.path)) aren't readable, so the tunnel couldn't run on the other Mac.")
            }
            credentials = text
        }
        let cert = includeCert ? try? String(contentsOf: Cloudflared.certFile, encoding: .utf8) : nil
        let mac = Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        return MigrationBundle(fromMac: mac, token: token, settings: settings, tunnelCredentials: credentials, cloudflareCert: cert)
    }

    public struct ImportResult: Sendable {
        public var backupDir: URL?
        public var notes: [String] = []
    }

    /// Writes the bundle's files on this Mac. What it replaces is copied to a backup folder first.
    public func install(runTunnel: Bool) throws -> ImportResult {
        let fm = FileManager.default
        var result = ImportResult()
        try Paths.ensureSupportDir()

        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backup = Paths.supportDir.appendingPathComponent("before-import-\(stamp)", isDirectory: true)
        for file in [Paths.tokenFile, Paths.settingsFile] where fm.fileExists(atPath: file.path) {
            try fm.createDirectory(at: backup, withIntermediateDirectories: true)
            try fm.copyItem(at: file, to: backup.appendingPathComponent(file.lastPathComponent))
            result.backupDir = backup
        }

        try Tokens.save(token, to: Paths.tokenFile)
        var settings = self.settings
        settings.tunnel.enabled = runTunnel && settings.tunnel.enabled && tunnelCredentials != nil
        try settings.save()

        if let credentials = tunnelCredentials, !settings.tunnel.id.isEmpty {
            try fm.createDirectory(at: Cloudflared.directory, withIntermediateDirectories: true)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Cloudflared.directory.path)
            try Self.writePrivate(credentials, to: Cloudflared.credentialsFile(settings.tunnel.id))
        }
        if let cert = cloudflareCert {
            if let existing = try? String(contentsOf: Cloudflared.certFile, encoding: .utf8) {
                if existing != cert {
                    result.notes.append("Kept this Mac's own Cloudflare sign-in (~/.cloudflared/cert.pem); it may be a different account. The tunnel runs without it.")
                }
            } else {
                try Self.writePrivate(cert, to: Cloudflared.certFile)
            }
        }
        if settings.tunnel.id.isEmpty {
            result.notes.append("The other Mac had no tunnel set up by the bridge; set one up in the Tunnel pane or enter your own tunnel's URL there.")
        } else if Cloudflared.locate() == nil {
            result.notes.append("cloudflared isn't installed on this Mac yet. Install it from step 1 of the Tunnel pane; the tunnel starts once it's there.")
        }
        return result
    }

    private static func writePrivate(_ text: String, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw ToolError("Couldn't write \(url.path)")
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
    }

    // MARK: - Sealed file

    /// "ICMB", format byte, PBKDF2 rounds (UInt32, big-endian), 16-byte salt, then AES-256-GCM (nonce + ciphertext + tag).
    private static let magic = Data("ICMB".utf8)
    private static let rounds: UInt32 = 600_000
    public static let fileExtension = "icloudbridge"
    public static let minimumPasswordLength = 8

    public func sealed(password: String) throws -> Data {
        guard password.count >= Self.minimumPasswordLength else {
            throw ToolError("Use a password of at least \(Self.minimumPasswordLength) characters.")
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let plain = try encoder.encode(self)
        var salt = Data(count: 16)
        let status = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) }
        guard status == errSecSuccess else { throw ToolError("Couldn't generate random bytes.") }
        let key = try Self.key(password: password, salt: salt, rounds: Self.rounds)
        guard let box = try AES.GCM.seal(plain, using: key).combined else { throw ToolError("Encryption failed.") }
        var out = Self.magic
        out.append(1)
        withUnsafeBytes(of: Self.rounds.bigEndian) { out.append(contentsOf: $0) }
        out.append(salt)
        out.append(box)
        return out
    }

    public static func open(_ data: Data, password: String) throws -> MigrationBundle {
        let header = magic.count + 1 + 4 + 16
        guard data.count > header, data.prefix(magic.count) == magic else {
            throw ToolError("This isn't an iCloud MCP Bridge export file.")
        }
        guard data[data.startIndex + magic.count] == 1 else {
            throw ToolError("This export was made by a newer version of iCloud MCP Bridge. Update the app on this Mac first.")
        }
        let roundsStart = data.startIndex + magic.count + 1
        let rounds = data[roundsStart..<roundsStart + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let salt = data[roundsStart + 4..<roundsStart + 20]
        let key = try Self.key(password: password, salt: Data(salt), rounds: rounds)
        let plain: Data
        do {
            plain = try AES.GCM.open(AES.GCM.SealedBox(combined: data[(data.startIndex + header)...]), using: key)
        } catch {
            throw ToolError("Wrong password, or the file is damaged.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bundle = try decoder.decode(MigrationBundle.self, from: plain)
        guard Tokens.isValid(bundle.token) else { throw ToolError("The export doesn't contain a valid token.") }
        return bundle
    }

    private static func key(password: String, salt: Data, rounds: UInt32) throws -> SymmetricKey {
        guard rounds >= 100_000 && rounds <= 10_000_000 else { throw ToolError("This export file is damaged.") }
        var derived = [UInt8](repeating: 0, count: 32)
        let pass = Array(password.utf8)
        let status = salt.withUnsafeBytes { saltBytes in
            CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), pass.map { Int8(bitPattern: $0) }, pass.count,
                                 saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                 CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, &derived, derived.count)
        }
        guard status == kCCSuccess else { throw ToolError("Key derivation failed.") }
        return SymmetricKey(data: derived)
    }
}
