import CryptoKit
import Foundation
import ModuleKit

public enum BrowserStoreIDError: Error, Equatable, Sendable {
    /// The workspace ID isn't a ULID, even after its case is normalized. Carries no data.
    case invalidWorkspaceID
}

/// Which WebKit data store belongs to an account. Each account (workspace) gets its own persistent store, so cookies,
/// logins, caches and site storage are never shared between accounts. The identifier is derived, never saved, so the
/// account erase can find the store from the account's IDs alone.
public enum BrowserStoreID {
    static let prefix = "browser-store|"
    /// The VPN's pages have a store of their own (ISA-92), so its cookies never mix with those of the regular internet and
    /// a store never changes from one way to the other.
    static let vpnPrefix = "browser-store|vpn|"

    /// The first 16 bytes of SHA-256("browser-store|" + the workspace ID), as raw bytes. The workspace ID's case is
    /// normalized first (ASCII only), per the repo's ULID rule, so a lowercase copy of the ID reaches the same store.
    public static func uuid(forWorkspaceID workspaceID: String, vpn: Bool = false) throws(BrowserStoreIDError) -> UUID {
        guard workspaceID.allSatisfy(\.isASCII) else { throw .invalidWorkspaceID }
        let normalized = workspaceID.uppercased()
        guard ULID.isCanonical(normalized) else { throw .invalidWorkspaceID }
        return try uuid(fromDigest: Array(SHA256.hash(data: Data(((vpn ? vpnPrefix : prefix) + normalized).utf8))))
    }

    /// WebKit raises an exception for an all-zero identifier, which would stop the app, so that one is refused.
    static func uuid(fromDigest digest: [UInt8]) throws(BrowserStoreIDError) -> UUID {
        let b = Array(digest.prefix(16))
        guard b.count == 16, b.contains(where: { $0 != 0 }) else { throw .invalidWorkspaceID }
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
