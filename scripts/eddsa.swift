// Checks (or, for dry runs, makes) the EdDSA signatures Sparkle uses, without the private key.
//   swift eddsa.swift verify <public key> <signature> <file>
//   swift eddsa.swift sign-with-throwaway-key <file>     → prints "<public key> <signature>"
import CryptoKit
import Foundation

let arguments = CommandLine.arguments.dropFirst()
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

switch (arguments.first, arguments.count) {
case ("verify", 4):
    let values = Array(arguments)
    guard let keyData = Data(base64Encoded: values[1]), let signature = Data(base64Encoded: values[2]),
          let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
          let file = FileManager.default.contents(atPath: values[3])
    else { fail("invalid key, signature or file") }
    guard key.isValidSignature(signature, for: file) else { fail("signature does not match") }
    print("signature ok")
case ("sign-with-throwaway-key", 2):
    guard let file = FileManager.default.contents(atPath: Array(arguments)[1]) else { fail("can't read file") }
    let key = Curve25519.Signing.PrivateKey()
    let signature = try key.signature(for: file)
    print(key.publicKey.rawRepresentation.base64EncodedString(), signature.base64EncodedString())
default:
    fail("usage: eddsa.swift verify <public key> <signature> <file> | sign-with-throwaway-key <file>")
}
