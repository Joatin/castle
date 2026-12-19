// Exports exactly one signing identity, chosen by its certificate's SHA-1, from
// the login keychain as a .p12, protected by the password already saved in
// <out>.pass. macOS asks you to allow access to the private key.
//
//   swift scripts/export-identity.swift 2EEDB928D596330DDDD7EB1F9A910F4362217799 ~/.config/castle/mac-bridge/apple-development.p12
import Foundation
import Security
import CryptoKit

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: export-identity <SHA-1> <out.p12>\n".data(using: .utf8)!)
    exit(2)
}
let want = args[1].uppercased()
let out = URL(fileURLWithPath: (args[2] as NSString).expandingTildeInPath)
let pass = try! String(contentsOf: URL(fileURLWithPath: out.path + ".pass"), encoding: .utf8)

var query: [String: Any] = [
    kSecClass as String: kSecClassIdentity,
    kSecMatchLimit as String: kSecMatchLimitAll,
    kSecReturnRef as String: true,
]
// EXPORT_KEYCHAIN (a path) searches that keychain alone: used to test this script.
if let path = ProcessInfo.processInfo.environment["EXPORT_KEYCHAIN"] {
    var kc: SecKeychain?
    SecKeychainOpen(path, &kc)
    query[kSecMatchSearchList as String] = [kc!]
}
var found: CFTypeRef?
guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
      let identities = found as? [SecIdentity] else {
    print("no identities in the keychain"); exit(1)
}

var match: SecIdentity?
for identity in identities {
    var cert: SecCertificate?
    SecIdentityCopyCertificate(identity, &cert)
    guard let cert else { continue }
    let der = SecCertificateCopyData(cert) as Data
    let sha1 = Insecure.SHA1.hash(data: der).map { String(format: "%02X", $0) }.joined()
    if sha1 == want { match = identity }
}
guard let match else { print("no identity with SHA-1 \(want)"); exit(1) }

// The passphrase must outlive the call: a temporary CFString is freed before
// SecItemExport reads it, which fails as "parameters were not valid".
let passphrase: CFString = pass as CFString
var params = SecItemImportExportKeyParameters()
params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION)
params.passphrase = Unmanaged.passRetained(passphrase as CFTypeRef)
var data: CFData?
let status = withExtendedLifetime(passphrase) {
    SecItemExport(match, .formatPKCS12, [], &params, &data)
}
guard status == errSecSuccess, let data else {
    print("export failed: \(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"); exit(1)
}
try! (data as Data).write(to: out, options: .atomic)
try! FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: out.path)
print("wrote \(out.path): identity \(want)")
