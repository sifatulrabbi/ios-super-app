import CommonCrypto
import Foundation
import ModuleKit
import Security

nonisolated protocol PINHashing: Sendable {
    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential
    func matches(pin: String, credential: PINCredential) throws -> Bool
}

nonisolated struct PBKDF2PINHasher: PINHashing {
    static let minimumRounds: UInt32 = 600_000
    static let maximumRounds: UInt32 = 5_000_000
    private let randomBytes: @Sendable (Int) throws -> Data

    init(randomBytes: @escaping @Sendable (Int) throws -> Data = { count in
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw LocalSetupError.invalidCredential
        }
        return Data(bytes)
    }) {
        self.randomBytes = randomBytes
    }

    func create(pin: String, workspaceID: String, createdAtMilliseconds: Int64) throws -> PINCredential {
        guard PINInput.isValid(pin), ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidPIN }
        let salt = try randomBytes(32)
        guard salt.count == 32 else { throw LocalSetupError.invalidCredential }
        let calibrated = CCCalibratePBKDF(CCPBKDFAlgorithm(kCCPBKDF2), 6, 32, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 32, 250)
        guard calibrated != UInt32.max else { throw LocalSetupError.invalidCredential }
        let rounds = min(Self.maximumRounds, max(Self.minimumRounds, calibrated))
        let verifier = try derive(pin: pin, salt: salt, rounds: rounds)
        return PINCredential(version: 1, workspaceID: workspaceID, salt: salt, rounds: rounds, derivedVerifier: verifier, createdAtMilliseconds: createdAtMilliseconds)
    }

    func matches(pin: String, credential: PINCredential) throws -> Bool {
        guard PINInput.isValid(pin) else { throw LocalSetupError.invalidPIN }
        guard credential.isWellFormed else { throw LocalSetupError.invalidCredential }
        let candidate = try derive(pin: pin, salt: credential.salt, rounds: credential.rounds)
        var difference: UInt8 = 0
        for index in candidate.indices { difference |= candidate[index] ^ credential.derivedVerifier[index] }
        return difference == 0
    }

    private func derive(pin: String, salt: Data, rounds: UInt32) throws -> Data {
        var output = [UInt8](repeating: 0, count: 32)
        let password = Array(pin.utf8CString)
        let result = password.withUnsafeBufferPointer { passwordBytes in
            salt.withUnsafeBytes { saltBytes in
                output.withUnsafeMutableBufferPointer { derived in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes.baseAddress, 6, saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds, derived.baseAddress, 32)
                }
            }
        }
        guard result == kCCSuccess else { throw LocalSetupError.invalidCredential }
        return Data(output)
    }
}

nonisolated enum PINLockoutPolicy {
    /// A lockout starts only when the failure count reaches a multiple of five: 5 → 30 s, 10 → 5 min, 15 and later → 30 min.
    static func lockoutMilliseconds(afterFailures failures: Int) -> Int64? {
        guard failures >= 5, failures % 5 == 0 else { return nil }
        switch failures {
        case 5: return 30_000
        case 10: return 300_000
        default: return 1_800_000
        }
    }
}

/// One reading of both clocks: the wall clock the user can change, and the boot ID with time since boot, which they cannot.
nonisolated struct ClockReading: Equatable, Sendable {
    let wallMilliseconds: Int64
    let bootID: String?
    let uptimeMilliseconds: Int64
}

/// An active lockout. Within one boot only time since boot counts; otherwise the wall clock is the only reference left.
nonisolated struct PINLockout: Equatable, Sendable {
    let startedAt: ClockReading
    let durationMilliseconds: Int64

    func elapsedMilliseconds(at now: ClockReading) -> Int64 {
        if let bootID = now.bootID, startedAt.bootID == bootID, now.uptimeMilliseconds >= startedAt.uptimeMilliseconds {
            return now.uptimeMilliseconds - startedAt.uptimeMilliseconds
        }
        // A backward wall clock counts as no time passed, which restarts the lockout.
        return max(0, now.wallMilliseconds - startedAt.wallMilliseconds)
    }

    func remainingMilliseconds(at now: ClockReading) -> Int64 {
        durationMilliseconds - elapsedMilliseconds(at: now)
    }

    /// The same lockout expressed against `now`'s boot, so later checks in this boot use time since boot.
    /// With a boot ID, the saved wall-clock start never moves earlier, so a clock set back and later restored does not
    /// count as time passed after a reboot. Without one the wall clock is the only reference, so a backward clock moves
    /// the start to now; otherwise the lockout would never count down.
    func reanchored(at now: ClockReading) -> PINLockout {
        let elapsed = elapsedMilliseconds(at: now)
        let wallStart = now.wallMilliseconds - elapsed
        return PINLockout(
            startedAt: ClockReading(wallMilliseconds: now.bootID == nil ? wallStart : max(startedAt.wallMilliseconds, wallStart), bootID: now.bootID, uptimeMilliseconds: now.uptimeMilliseconds - elapsed),
            durationMilliseconds: durationMilliseconds
        )
    }
}

/// Time since boot, which the user cannot change, plus an ID for the current boot.
nonisolated struct BootClock: Sendable {
    let bootID: @Sendable () -> String?
    let uptimeMilliseconds: @Sendable () -> Int64

    static let system = BootClock(
        bootID: {
            var size = 0
            guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: size)
            guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
            let value = String(cString: buffer)
            return value.isEmpty ? nil : value
        },
        // CLOCK_MONOTONIC_RAW keeps counting while the device sleeps, so a lockout still runs out overnight.
        uptimeMilliseconds: { Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000) }
    )
}

nonisolated enum PINInput {
    static func isValid(_ pin: String) -> Bool {
        let bytes = Array(pin.utf8)
        return bytes.count == 6 && bytes.allSatisfy { $0 >= 48 && $0 <= 57 }
    }
}

extension PINCredential {
    /// The one check for a saved PIN: it must belong to this workspace and be well formed.
    nonisolated func validated(for workspaceID: String) throws -> PINCredential {
        guard self.workspaceID == workspaceID, isWellFormed else { throw LocalSetupError.invalidCredential }
        return self
    }

    nonisolated var isWellFormed: Bool {
        version == 1 && ULID.isCanonical(workspaceID) && salt.count == 32 &&
            rounds >= PBKDF2PINHasher.minimumRounds && rounds <= PBKDF2PINHasher.maximumRounds &&
            derivedVerifier.count == 32 && createdAtMilliseconds >= 0
    }
}

nonisolated struct KeychainPINCredentialStore: PINCredentialStoring {
    private let service = "com.sifatulrabbi.iossuperapp"

    func load(workspaceID: String) throws -> PINCredential? {
        guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pin.\(workspaceID)",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PINKeychainError(status: status) }
        guard let credential = try? JSONDecoder().decode(PINCredential.self, from: data) else {
            throw LocalSetupError.invalidCredential
        }
        return try credential.validated(for: workspaceID)
    }

    func add(_ credential: PINCredential) throws {
        guard credential.isWellFormed else { throw LocalSetupError.invalidCredential }
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pin.\(credential.workspaceID)",
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(credential)
        ]
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { throw LocalSetupError.credentialAlreadyExists }
        guard status == errSecSuccess else { throw PINKeychainError(status: status) }
    }

    /// One `SecItemUpdate` swaps the item's data in place, so a crash leaves either the old verifier or the new one.
    func replace(_ credential: PINCredential) throws {
        guard credential.isWellFormed else { throw LocalSetupError.invalidCredential }
        let selector: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pin.\(credential.workspaceID)"
        ]
        let data = try JSONEncoder().encode(credential)
        let status = SecItemUpdate(selector as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound { return try add(credential) }
        guard status == errSecSuccess else { throw PINKeychainError(status: status) }
    }

    /// Erasing an account only; a missing item is already gone.
    func remove(workspaceID: String) throws {
        guard ULID.isCanonical(workspaceID) else { throw LocalSetupError.invalidWorkspaceID }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "pin.\(workspaceID)"
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PINKeychainError(status: status) }
    }
}

private nonisolated struct PINKeychainError: Error { let status: OSStatus }
