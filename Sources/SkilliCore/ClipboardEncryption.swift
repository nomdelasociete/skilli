import CryptoKit
import Foundation

/// Only an explicit conversion to encrypted storage may create a key.
public protocol ClipboardKeyProvider: Sendable {
    func key(createIfMissing: Bool) throws -> SymmetricKey
}

public enum ClipboardProtectionError: LocalizedError {
    case keyMissing, keyUnavailable, authentication, incomplete, closed, busy, conflict, damagedMedia

    public var errorDescription: String? {
        switch self {
        case .keyMissing: "The original clipboard key is missing. Restore it in Keychain, then retry."
        case .keyUnavailable: "Unlock your login keychain and allow access to the clipboard key, then retry."
        case .authentication: "The key or a history file has changed. Check the original key and files before retrying."
        case .incomplete: "The clipboard files are incomplete. Check your backup before retrying."
        case .conflict: "A readable history.sqlite sits beside history.sqlite.enc. Move history.sqlite and its sidecars to a safe location, then retry."
        case .damagedMedia: "A picture or link preview is damaged. Restore it from a backup or delete the affected copy before converting."
        case .busy: "Another copy of skil.li has this history open. Close it and retry."
        case .closed: "The clipboard history is closed."
        }
    }
}

/// SKCE1 NUL | kind | flags | nonce (12) | ciphertext | GCM tag (16).
/// The authenticated basename lets a whole history move to another folder.
public struct ClipboardEncryption: Sendable {
    public enum Kind: UInt8, Sendable {
        case database = 1, image, preview

        fileprivate var header: Data { Data([0x53, 0x4b, 0x43, 0x45, 0x31, 0, rawValue, 0]) }
    }

    private let key: SymmetricKey

    public init(provider: any ClipboardKeyProvider, createIfMissing: Bool = false) throws {
        key = try provider.key(createIfMissing: createIfMissing)
        guard key.bitCount == 256 else { throw ClipboardProtectionError.keyUnavailable }
        // Verify that the key we will need on the next launch was stored.
        if createIfMissing, try provider.key(createIfMissing: false) != key {
            throw ClipboardProtectionError.keyUnavailable
        }
    }

    public func seal(_ data: Data, kind: Kind, basename: String) throws -> Data {
        let header = kind.header
        let box = try AES.GCM.seal(data, using: key, authenticating: header + Data(basename.utf8))
        guard let combined = box.combined else { throw ClipboardProtectionError.authentication }
        return header + combined
    }

    public func open(_ data: Data, kind: Kind, basename: String) throws -> Data {
        let header = kind.header
        guard data.starts(with: header), data.count >= header.count + 28,
              let box = try? AES.GCM.SealedBox(combined: data.dropFirst(header.count)),
              let clear = try? AES.GCM.open(box, using: key, authenticating: header + Data(basename.utf8))
        else { throw ClipboardProtectionError.authentication }
        return clear
    }
}
