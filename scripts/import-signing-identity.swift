// Read one locally generated PEM key pair and certificate from a private pipe.
// A traditional login keychain is required for /usr/bin/codesign.
import Foundation
import Security

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func check(_ status: OSStatus) {
    if status != errSecSuccess {
        fail(SecCopyErrorMessageString(status, nil) as String? ?? "Security error \(status)")
    }
}

let pem = FileHandle.standardInput.readDataToEndOfFile()
guard pem.starts(with: Data("-----BEGIN ".utf8)),
      pem.range(of: Data("-----END CERTIFICATE-----".utf8)) != nil else {
    fail("Local signing certificate generation failed.")
}
let path = NSHomeDirectory() + "/Library/Keychains/login.keychain-db"
var keychain: SecKeychain?
check(SecKeychainOpen(path, &keychain))
var signer: SecTrustedApplication?
check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &signer))
var access: SecAccess?
check(SecAccessCreate("XRealDesk Local Signing" as CFString, [signer!] as CFArray, &access))

var format = SecExternalFormat.formatPEMSequence
var kind = SecExternalItemType.itemTypeAggregate
let usage = [kSecAttrCanSign] as CFArray
let attributes = [kSecAttrIsPermanent, kSecAttrIsSensitive] as CFArray
var parameters = SecItemImportExportKeyParameters()
parameters.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
parameters.accessRef = Unmanaged.passUnretained(access!)
parameters.keyUsage = Unmanaged.passUnretained(usage)
// Explicitly omit kSecAttrIsExtractable.
parameters.keyAttributes = Unmanaged.passUnretained(attributes)
withExtendedLifetime((access, usage, attributes)) {
    check(SecItemImport(pem as CFData, nil, &format, &kind, [], &parameters, keychain, nil))
}
