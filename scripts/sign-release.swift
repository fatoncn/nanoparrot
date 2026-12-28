#!/usr/bin/env swift
import CryptoKit
import Foundation

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("sign-release: \(message)\n".utf8))
    exit(1)
}

private func decodeBase64(_ raw: String, expectedLength: Int, label: String) -> Data {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty,
          let data = Data(base64Encoded: trimmed),
          data.count == expectedLength else {
        fail("invalid \(label): expected \(expectedLength)-byte Base64 value")
    }
    return data
}

private func decodePublicKey(_ raw: String) -> Curve25519.Signing.PublicKey {
    let data = decodeBase64(raw, expectedLength: 32, label: "public key")
    guard data.contains(where: { $0 != 0 }) else {
        fail("invalid public key: all-zero key is not allowed")
    }
    do {
        return try Curve25519.Signing.PublicKey(rawRepresentation: data)
    } catch {
        fail("failed to parse public key: \(error)")
    }
}

private func readArchiveBytes(at path: String) -> Data {
    let url = URL(fileURLWithPath: path)
    do {
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else {
            fail("archive is empty: \(path)")
        }
        return data
    } catch {
        fail("failed to read archive \(path): \(error)")
    }
}

private func runSign(zipPath: String, expectedPublicKeyBase64: String) {
    let expectedPublicKey = decodePublicKey(expectedPublicKeyBase64)

    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    guard let stdinText = String(data: stdinData, encoding: .utf8) else {
        fail("no usable private key on stdin")
    }
    let trimmedKey = stdinText.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty else {
        fail("no usable private key on stdin")
    }

    let privateKeyData = decodeBase64(trimmedKey, expectedLength: 32, label: "private key")
    let privateKey: Curve25519.Signing.PrivateKey
    do {
        privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: privateKeyData)
    } catch {
        fail("failed to parse private key: \(error)")
    }

    guard privateKey.publicKey.rawRepresentation == expectedPublicKey.rawRepresentation else {
        fail("private key does not match the expected public key")
    }

    let payload = readArchiveBytes(at: zipPath)
    let signature: Data
    do {
        signature = try privateKey.signature(for: payload)
    } catch {
        fail("failed to sign archive: \(error)")
    }

    guard signature.count == 64,
          expectedPublicKey.isValidSignature(signature, for: payload) else {
        fail("self-verification of generated signature failed")
    }

    let sigURL = URL(fileURLWithPath: zipPath + ".sig")
    let sigContent = Data((signature.base64EncodedString() + "\n").utf8)
    do {
        try sigContent.write(to: sigURL, options: .atomic)
    } catch {
        fail("failed to write signature file \(sigURL.path): \(error)")
    }

    print("Signed \(zipPath) -> \(sigURL.path)")
}

private func runVerify(zipPath: String, sigPath: String, publicKeyBase64: String) {
    let publicKey = decodePublicKey(publicKeyBase64)

    let sigText: String
    do {
        sigText = try String(contentsOfFile: sigPath, encoding: .utf8)
    } catch {
        fail("failed to read signature file \(sigPath): \(error)")
    }

    let signature = decodeBase64(sigText, expectedLength: 64, label: "signature")
    let payload = readArchiveBytes(at: zipPath)

    guard publicKey.isValidSignature(signature, for: payload) else {
        fail("Ed25519 signature verification failed for \(zipPath)")
    }

    print("Verified Ed25519 signature for \(zipPath)")
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    fail("usage: sign-release.swift sign <zip> <expected-pub-b64> | verify <zip> <sig> <pub-b64>")
}

switch args[1] {
case "sign":
    guard args.count == 4 else {
        fail("usage: sign-release.swift sign <zip> <expected-pub-b64>")
    }
    runSign(zipPath: args[2], expectedPublicKeyBase64: args[3])
case "verify":
    guard args.count == 5 else {
        fail("usage: sign-release.swift verify <zip> <sig> <pub-b64>")
    }
    runVerify(zipPath: args[2], sigPath: args[3], publicKeyBase64: args[4])
default:
    fail("unknown command '\(args[1])'; expected 'sign' or 'verify'")
}
