import Foundation
import Security

/// Reads the running binary's code signing CDHash once per launch to detect post-upgrade / ad-hoc
/// re-signing Accessibility (TCC) drift without touching TCC databases.
enum AXIdentity {
    static let currentHash: Data? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }

        var info: CFDictionary?
        let flags = SecCSFlags(rawValue: UInt32(kSecCSSigningInformation))
        guard SecCodeCopySigningInformation(staticCode, flags, &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let hash = dict[kSecCodeInfoUnique as String] as? Data,
              !hash.isEmpty else { return nil }
        return hash
    }()

    static var currentHashHex: String {
        guard let h = currentHash else { return "unavailable" }
        return h.map { String(format: "%02x", $0) }.joined()
    }
}

enum AXPermissionState: Equatable {
    case checking
    case denied
    case granted
    case review
    case signatureChanged
    case unavailable
}
