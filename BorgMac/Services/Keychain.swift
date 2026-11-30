import Foundation
import Security

enum KeychainError: LocalizedError {
    case unhandled(OSStatus)
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .unhandled(let status):
            return "Keychain returned an error (\(status))"
        case .encodingFailed:
            return "Could not encode the passphrase"
        }
    }
}

/// Secrets in the user's login keychain: repository passphrases, BorgBase
/// and BorgBox tokens.
///
/// ## Why the items carry an explicit access list
///
/// These items live in the file-based login keychain. There,
/// `kSecAttrAccessible` has no effect: an item added without an explicit
/// `SecAccess` is readable without a prompt only by the exact binary that
/// created it, identified by its code signature. For an ad-hoc signed
/// build that signature changes with every rebuild, and the headless
/// `--run-backup` process started by launchd may be a different build
/// than the GUI that last wrote the item. The GUI then gets the "BorgMac
/// wants to use your confidential information" password dialog over and
/// over, and the launchd runner, which can't show a dialog, simply fails
/// with "passphrase not available in the keychain".
///
/// The old code made this worse by deleting and re-adding every item on
/// every read, so the item's owner flipped to whichever build read it
/// last.
///
/// Items are now written with an access list that lets BorgMac read them
/// without a prompt from any build, as long as the login keychain is
/// unlocked: the decrypt permission is not restricted to one binary.
/// Existing items are rewritten once (tagged with `aclMarker`) the first
/// time a read succeeds, and never again after that.
enum Keychain {
    private static let service = "com.carlos.BorgMac"

    /// Stored in `kSecAttrGeneric` on items written with the open access
    /// list, so legacy items can be told apart and migrated exactly once.
    private static let aclMarker = Data("borgmac-acl-v2".utf8)

    // MARK: - Repository passphrases

    static func setPassphrase(_ passphrase: String, for repoId: UUID) throws {
        try store(passphrase, service: service, account: repoId.uuidString,
                  label: "BorgMac repository passphrase")
    }

    /// Returns the stored passphrase without any biometric prompt. Kept
    /// `async` for source compatibility with call sites that awaited the
    /// old prompting variant.
    static func passphrase(for repoId: UUID, reason: String) async -> String? {
        read(service: service, account: repoId.uuidString,
             label: "BorgMac repository passphrase").value
    }

    /// Reads the passphrase without any prompt of BorgMac's own. Used by
    /// scheduled backups (launchd) where no user is at the keyboard.
    static func unattendedPassphrase(for repoId: UUID) -> String? {
        read(service: service, account: repoId.uuidString,
             label: "BorgMac repository passphrase").value
    }

    /// Like `unattendedPassphrase(for:)`, but on failure explains why in
    /// words the scheduled runner can put into the status file.
    static func unattendedPassphraseResult(for repoId: UUID) -> Result<String, KeychainReadError> {
        let (value, status) = read(service: service, account: repoId.uuidString,
                                   label: "BorgMac repository passphrase")
        if let value { return .success(value) }
        return .failure(KeychainReadError(status: status))
    }

    /// Reads every repository passphrase once so that items still written
    /// with the old, binary-bound access list are rewritten with the open
    /// one. Call from the GUI: a legacy item may need the user to confirm
    /// the system keychain dialog once, which the headless runner can't.
    static func migrateLegacyItems(repoIds: [UUID]) {
        for id in repoIds {
            _ = read(service: service, account: id.uuidString,
                     label: "BorgMac repository passphrase")
        }
    }

    /// No-op kept for source compatibility with older call sites.
    static func forgetAuthentication() {}

    static func delete(repoId: UUID) {
        remove(service: service, account: repoId.uuidString)
    }

    // MARK: - BorgBase API token

    private static let borgBaseService = "com.carlos.BorgMac.BorgBase"
    private static let borgBaseAccount = "api-token"

    static func setBorgBaseToken(_ token: String) throws {
        try store(token, service: borgBaseService, account: borgBaseAccount,
                  label: "BorgMac BorgBase token")
    }

    static func borgBaseToken() -> String? {
        read(service: borgBaseService, account: borgBaseAccount,
             label: "BorgMac BorgBase token").value
    }

    static func deleteBorgBaseToken() {
        remove(service: borgBaseService, account: borgBaseAccount)
    }

    // MARK: - BorgBox tokens (per-server, keyed by server UUID)

    private static let borgBoxService = "com.carlos.BorgMac.BorgBox"

    static func setBorgBoxToken(_ token: String, for serverId: UUID) throws {
        try store(token, service: borgBoxService, account: serverId.uuidString,
                  label: "BorgMac BorgBox token")
    }

    static func borgBoxToken(for serverId: UUID) -> String? {
        read(service: borgBoxService, account: serverId.uuidString,
             label: "BorgMac BorgBox token").value
    }

    static func deleteBorgBoxToken(for serverId: UUID) {
        remove(service: borgBoxService, account: serverId.uuidString)
    }

    // MARK: - BorgBox repo passphrases
    //
    // The borg passphrase for each BorgBox repo, persisted so that the panel
    // doesn't have to prompt the user every time they open a submenu (Check,
    // Prune, Compact, Archives). Keyed by `<serverUUID>.<repoName>` so the
    // same repo on two different servers gets independent entries.

    private static let borgBoxRepoPassService = "com.carlos.BorgMac.BorgBox.repo"

    private static func borgBoxRepoAccount(serverId: UUID, repo: String) -> String {
        "\(serverId.uuidString).\(repo)"
    }

    static func setBorgBoxRepoPassphrase(_ passphrase: String, serverId: UUID, repo: String) throws {
        try store(passphrase, service: borgBoxRepoPassService,
                  account: borgBoxRepoAccount(serverId: serverId, repo: repo),
                  label: "BorgMac BorgBox repository passphrase")
    }

    static func borgBoxRepoPassphrase(serverId: UUID, repo: String) -> String? {
        read(service: borgBoxRepoPassService,
             account: borgBoxRepoAccount(serverId: serverId, repo: repo),
             label: "BorgMac BorgBox repository passphrase").value
    }

    static func deleteBorgBoxRepoPassphrase(serverId: UUID, repo: String) {
        remove(service: borgBoxRepoPassService,
               account: borgBoxRepoAccount(serverId: serverId, repo: repo))
    }

    // MARK: - Generic item storage

    private static func store(_ value: String, service: String, account: String, label: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        remove(service: service, account: account)

        var attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: label,
            kSecAttrGeneric as String: aclMarker,
            kSecValueData as String: data,
        ]
        if let access = openAccess(label: label) {
            attrs[kSecAttrAccess as String] = access
        }
        let status = SecItemAdd(attrs as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.unhandled(status)
        }
    }

    /// Reads an item. If it was written before the open access list
    /// existed, rewrites it once with that list.
    private static func read(service: String, account: String, label: String) -> (value: String?, status: OSStatus) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess,
              let dict = item as? [String: Any],
              let data = dict[kSecValueData as String] as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return (nil, status == errSecSuccess ? errSecDecode : status)
        }
        if (dict[kSecAttrGeneric as String] as? Data) != aclMarker {
            do {
                try store(value, service: service, account: account, label: label)
            } catch {
                NSLog("%@", "BorgMac: could not migrate keychain item \(service)/\(account): \(error.localizedDescription)")
            }
        }
        return (value, errSecSuccess)
    }

    private static func remove(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    /// An access list whose decrypt permission is not tied to one binary,
    /// so every BorgMac build (GUI and launchd runner alike) can read the
    /// item without a dialog while the login keychain is unlocked. Changing
    /// the access list itself stays restricted to the creating app.
    ///
    /// Uses the legacy SecAccess API on purpose: it is the only way to set
    /// an access list on file-keychain items, and the data protection
    /// keychain needs a provisioning profile that ad-hoc builds don't have.
    private static func openAccess(label: String) -> SecAccess? {
        var access: SecAccess?
        guard SecAccessCreate(label as CFString, nil, &access) == errSecSuccess,
              let access else { return nil }
        if let acls = SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt) as? [SecACL] {
            for acl in acls {
                // nil application list = any application, no prompt.
                SecACLSetContents(acl, nil, label as CFString, [])
            }
        }
        return access
    }
}

/// Why a passphrase couldn't be read, phrased for the schedule status.
struct KeychainReadError: Error {
    let status: OSStatus

    var message: String {
        switch status {
        case errSecItemNotFound:
            return "no passphrase stored in the keychain for this repository. Open BorgMac and set it via \"Update passphrase\"."
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            return "macOS didn't let the background backup read the passphrase (keychain locked, or the entry still belongs to another BorgMac build). Open BorgMac once so it can update the entry, then run the backup again."
        default:
            return "the keychain returned error \(status) while reading the passphrase"
        }
    }
}
