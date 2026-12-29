import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import NanoParrot
@testable import NanoParrotCore

final class SelfUpdaterTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs.reversed() {
            restorePermissions(under: dir)
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        StubURLProtocol.reset()
        super.tearDown()
    }

    private func makeTempDir(_ label: String = "selfupdate") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nanoparrot-test-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    private func restorePermissions(under root: URL) {
        let fm = FileManager.default
        _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        if let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator {
                _ = try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            }
        }
    }

    @discardableResult
    private func runTool(_ path: String, _ args: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        return p.terminationStatus
    }

    /// Creates a minimal ad-hoc signed NanoParrot.app inside `parentDir` for isolated filesystem tests.
    private func createMockAppBundle(
        in parentDir: URL,
        appName: String = "NanoParrot.app",
        bundleID: String = SelfUpdater.expectedBundleIdentifier,
        shortVersion: String = "0.3.0",
        displayVersion: String? = nil,
        executableName: String = "NanoParrot",
        markerText: String = "v0.3.0",
        addSymlink: Bool = false,
        sign: Bool = true,
        tamperAfterSigning: Bool = false
    ) throws -> URL {
        let fm = FileManager.default
        let appURL = parentDir.appendingPathComponent(appName, isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: resDir, withIntermediateDirectories: true)

        let execURL = macOSDir.appendingPathComponent("NanoParrot")
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: execURL)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

        let markerURL = resDir.appendingPathComponent("marker.txt")
        try Data(markerText.utf8).write(to: markerURL)

        var plistDict: [String: Any] = [
            "CFBundleName": "NanoParrot",
            "CFBundleIdentifier": bundleID,
            "CFBundleExecutable": executableName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": shortVersion,
            "CFBundleVersion": shortVersion,
            "LSMinimumSystemVersion": "14.0",
            "LSUIElement": true
        ]
        if let displayVersion {
            plistDict["NanoParrotDisplayVersion"] = displayVersion
        }
        let plistData = try PropertyListSerialization.data(fromPropertyList: plistDict, format: .xml, options: 0)
        try plistData.write(to: appURL.appendingPathComponent("Contents/Info.plist"))

        if addSymlink {
            let linkURL = resDir.appendingPathComponent("escape-link")
            try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: "/etc/hosts")
        }

        if sign {
            let rc = try runTool("/usr/bin/codesign", ["--force", "--deep", "--options", "runtime", "-s", "-", appURL.path])
            XCTAssertEqual(rc, 0, "codesign should succeed for mock bundle")
        }

        if tamperAfterSigning {
            try Data("tampered".utf8).write(to: markerURL)
        }

        return appURL
    }

    private func zipDirectory(_ sourceDir: URL, to zipURL: URL) throws -> Data {
        let rc = try runTool("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", sourceDir.path, zipURL.path])
        XCTAssertEqual(rc, 0, "ditto zip should succeed")
        return try Data(contentsOf: zipURL)
    }

    private func signArchive(_ data: Data, with privateKey: Curve25519.Signing.PrivateKey) throws -> String {
        let sig = try privateKey.signature(for: data)
        return sig.base64EncodedString() + "\n"
    }

    // MARK: - 1. Built-in Public Key & Ed25519 Verification

    func testBuiltInPublicKeyIsValidAndNonZero() throws {
        let key = try SelfUpdater.decodePublicKey()
        XCTAssertEqual(key.rawRepresentation.count, 32)
        XCTAssertTrue(key.rawRepresentation.contains(where: { $0 != 0 }))
        XCTAssertEqual(
            key.rawRepresentation.base64EncodedString(),
            "gF25Wa6AhaBCfNtUYZQfdGji+FlWeuLOweDAbynUMsc="
        )

        let zeroB64 = Data(repeating: 0, count: 32).base64EncodedString()
        XCTAssertThrowsError(try SelfUpdater.decodePublicKey(base64: zeroB64)) { error in
            XCTAssertEqual(error as? SelfUpdater.Failure, .invalidPublicKey)
        }
    }

    func testEd25519SignatureVerificationRejectsTamperingAndWrongKey() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let pubB64 = privateKey.publicKey.rawRepresentation.base64EncodedString()
        let otherKey = Curve25519.Signing.PrivateKey()
        let otherPubB64 = otherKey.publicKey.rawRepresentation.base64EncodedString()

        let payload = Data("NanoParrot archive bytes for ed25519 verification".utf8)
        let validSigB64 = try signArchive(payload, with: privateKey)

        // Valid signature (including surrounding whitespace/newline)
        XCTAssertNoThrow(
            try SelfUpdater.verifySignature(
                archiveData: payload,
                signatureBase64: "  \(validSigB64)\r\n",
                publicKeyBase64: pubB64
            )
        )

        // Tampered archive byte
        var tamperedPayload = payload
        tamperedPayload[0] ^= 0x01
        XCTAssertThrowsError(
            try SelfUpdater.verifySignature(archiveData: tamperedPayload, signatureBase64: validSigB64, publicKeyBase64: pubB64)
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .invalidSignature) }

        // Tampered signature byte
        var sigBytes = try XCTUnwrap(Data(base64Encoded: validSigB64.trimmingCharacters(in: .whitespacesAndNewlines)))
        sigBytes[10] ^= 0x80
        XCTAssertThrowsError(
            try SelfUpdater.verifySignature(
                archiveData: payload,
                signatureBase64: sigBytes.base64EncodedString(),
                publicKeyBase64: pubB64
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .invalidSignature) }

        // Wrong public key
        XCTAssertThrowsError(
            try SelfUpdater.verifySignature(archiveData: payload, signatureBase64: validSigB64, publicKeyBase64: otherPubB64)
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .invalidSignature) }

        // Truncated / empty signature
        XCTAssertThrowsError(
            try SelfUpdater.verifySignature(archiveData: payload, signatureBase64: "", publicKeyBase64: pubB64)
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .invalidSignature) }
        XCTAssertThrowsError(
            try SelfUpdater.verifySignature(archiveData: payload, signatureBase64: Data(repeating: 1, count: 63).base64EncodedString(), publicKeyBase64: pubB64)
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .invalidSignature) }
    }

    // MARK: - 2. UpdateChecker Assets, Cooldown Bypass & Redirect Whitelist

    func testUpdateCheckerAssetParsingAndManualBypass() throws {
        let current = SemVer(major: 0, minor: 2, patch: 0)
        let jsonWithBothAssets = Data("""
        {
          "tag_name": "v0.3.0",
          "html_url": "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "NanoParrot-v0.3.0-macos-universal.zip",
              "browser_download_url": "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"
            },
            {
              "name": "NanoParrot-v0.3.0-macos-universal.zip.sig",
              "browser_download_url": "https://release-assets.githubusercontent.com/assets/NanoParrot-v0.3.0-macos-universal.zip.sig"
            }
          ]
        }
        """.utf8)

        let update = try XCTUnwrap(UpdateChecker.parseAvailableUpdate(data: jsonWithBothAssets, current: current))
        XCTAssertTrue(update.canSelfUpdate)
        XCTAssertEqual(update.archiveURL?.host, "github.com")
        XCTAssertEqual(update.signatureURL?.host, "release-assets.githubusercontent.com")

        // Missing .sig -> update available for browser download, but self-update disabled
        let jsonWithoutSig = Data("""
        {
          "tag_name": "v0.3.0",
          "html_url": "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "NanoParrot-v0.3.0-macos-universal.zip",
              "browser_download_url": "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"
            }
          ]
        }
        """.utf8)
        let noSigUpdate = try XCTUnwrap(UpdateChecker.parseAvailableUpdate(data: jsonWithoutSig, current: current))
        XCTAssertFalse(noSigUpdate.canSelfUpdate)

        // Non-whitelisted asset domain -> self-update disabled
        let jsonBadHost = Data("""
        {
          "tag_name": "v0.3.0",
          "html_url": "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "NanoParrot-v0.3.0-macos-universal.zip",
              "browser_download_url": "https://evil.example.com/NanoParrot-v0.3.0-macos-universal.zip"
            },
            {
              "name": "NanoParrot-v0.3.0-macos-universal.zip.sig",
              "browser_download_url": "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"
            }
          ]
        }
        """.utf8)
        let badHostUpdate = try XCTUnwrap(UpdateChecker.parseAvailableUpdate(data: jsonBadHost, current: current))
        XCTAssertFalse(badHostUpdate.canSelfUpdate)

        // Manual check bypasses 30-day cooldown
        let suiteName = "com.fatoncn.nanoparrot.selfupdate.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        UpdateChecker.recordPrompt(at: now, defaults: defaults)
        XCTAssertFalse(UpdateChecker.shouldCheck(now: now, defaults: defaults))
        XCTAssertTrue(UpdateChecker.shouldCheck(now: now, defaults: defaults, ignoreCooldown: true))

        // Up-to-date outcome
        XCTAssertEqual(
            UpdateChecker.parseUpdateOutcome(data: jsonWithBothAssets, current: SemVer(major: 0, minor: 3, patch: 0)),
            .upToDate
        )
    }

    func testBundleVersionRequiresOfficialBundleIdentifier() throws {
        // Real test host bundle (xctest) must not leak host version or qualify for self-update
        XCTAssertNil(UpdateChecker.bundleVersion(bundle: .main))
        XCTAssertEqual(UpdateChecker.currentVersion(bundle: .main), UpdateChecker.fallbackVersion)
        XCTAssertFalse(SelfUpdater.canSelfUpdate(bundle: .main))

        // External Bundle ID with 2-part version ("16.0") -> nil / fallback / cannot self-update
        let ext2Dir = try makeTempDir("bundle-ext2")
        let ext2URL = try createMockAppBundle(in: ext2Dir, bundleID: "com.example.host", shortVersion: "16.0", sign: false)
        let ext2Bundle = try XCTUnwrap(Bundle(url: ext2URL))
        XCTAssertNil(UpdateChecker.bundleVersion(bundle: ext2Bundle))
        XCTAssertEqual(UpdateChecker.currentVersion(bundle: ext2Bundle), UpdateChecker.fallbackVersion)
        XCTAssertFalse(SelfUpdater.canSelfUpdate(bundle: ext2Bundle))

        // External Bundle ID with 3-part version ("16.0.1") -> nil / fallback / cannot self-update
        let ext3Dir = try makeTempDir("bundle-ext3")
        let ext3URL = try createMockAppBundle(in: ext3Dir, bundleID: "com.example.host", shortVersion: "16.0.1", sign: false)
        let ext3Bundle = try XCTUnwrap(Bundle(url: ext3URL))
        XCTAssertNil(UpdateChecker.bundleVersion(bundle: ext3Bundle))
        XCTAssertEqual(UpdateChecker.currentVersion(bundle: ext3Bundle), UpdateChecker.fallbackVersion)
        XCTAssertFalse(SelfUpdater.canSelfUpdate(bundle: ext3Bundle))

        // Official Bundle ID with official 3-part SemVer ("0.2.1") -> accepted & eligible
        let officialDir = try makeTempDir("bundle-official")
        let officialURL = try createMockAppBundle(in: officialDir, shortVersion: "0.2.1", sign: false)
        let officialBundle = try XCTUnwrap(Bundle(url: officialURL))
        XCTAssertEqual(UpdateChecker.bundleVersion(bundle: officialBundle), SemVer(major: 0, minor: 2, patch: 1))
        XCTAssertEqual(UpdateChecker.currentVersion(bundle: officialBundle), SemVer(major: 0, minor: 2, patch: 1))
        XCTAssertTrue(SelfUpdater.canSelfUpdate(bundle: officialBundle))

        // Official Bundle ID with prerelease DisplayVersion -> bundleVersion nil & cannot self-update
        let preDir = try makeTempDir("bundle-pre")
        let preURL = try createMockAppBundle(in: preDir, shortVersion: "0.2.1", displayVersion: "0.2.1-beta.1", sign: false)
        let preBundle = try XCTUnwrap(Bundle(url: preURL))
        XCTAssertNil(UpdateChecker.bundleVersion(bundle: preBundle))
        XCTAssertFalse(SelfUpdater.canSelfUpdate(bundle: preBundle))
    }

    func testDownloadRejectsDisallowedRedirectHTTPDowngradeAndOversize() async throws {
        let initialURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/test.zip"))

        // 1. Non-whitelisted redirect host -> rejected before contacting target
        var evilContacted = false
        StubURLProtocol.setHandler { request in
            if request.url?.host == "evil.example.com" {
                evilContacted = true
            }
            let redirect = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "https://evil.example.com/payload.zip"]
            )!
            return (redirect, Data())
        }
        do {
            _ = try await SelfUpdater.downloadData(from: initialURL, maxBytes: 1024, protocolClasses: [StubURLProtocol.self])
            XCTFail("Expected disallowed redirect error")
        } catch let err as SelfUpdater.Failure {
            if case .disallowedURL(let bad) = err {
                XCTAssertTrue(bad.contains("evil.example.com"))
            } else {
                XCTFail("Unexpected failure: \(err)")
            }
        }
        XCTAssertFalse(evilContacted, "Disallowed redirect host must never be contacted")

        // 2. HTTP downgrade redirect -> rejected
        StubURLProtocol.setHandler { request in
            let redirect = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": "http://objects.githubusercontent.com/payload.zip"]
            )!
            return (redirect, Data())
        }
        do {
            _ = try await SelfUpdater.downloadData(from: initialURL, maxBytes: 1024, protocolClasses: [StubURLProtocol.self])
            XCTFail("Expected HTTP downgrade rejection")
        } catch let err as SelfUpdater.Failure {
            if case .disallowedURL(let bad) = err {
                XCTAssertTrue(bad.hasPrefix("http://"))
            } else {
                XCTFail("Unexpected failure: \(err)")
            }
        }

        // 3. Allowed HTTPS redirect to release-assets.githubusercontent.com -> succeeds
        StubURLProtocol.setHandler { request in
            if request.url?.host == "github.com" {
                let redirect = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 302,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Location": "https://release-assets.githubusercontent.com/final.zip"]
                )!
                return (redirect, Data())
            }
            let ok = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "5"]
            )!
            return (ok, Data("hello".utf8))
        }
        let okData = try await SelfUpdater.downloadData(from: initialURL, maxBytes: 1024, protocolClasses: [StubURLProtocol.self])
        XCTAssertEqual(okData, Data("hello".utf8))

        // 4. Oversized streaming response -> rejected
        StubURLProtocol.setHandler { request in
            let ok = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            return (ok, Data(repeating: 0x41, count: 2048))
        }
        do {
            _ = try await SelfUpdater.downloadData(from: initialURL, maxBytes: 1024, protocolClasses: [StubURLProtocol.self])
            XCTFail("Expected oversize rejection")
        } catch let err as SelfUpdater.Failure {
            XCTAssertEqual(err, .responseTooLarge(1024))
        }
    }

    // MARK: - 3. Pre-Flight Rejection Cases (Steps 4-7)

    func testPreFlightRejectsInvalidBundles() throws {
        let current = SemVer(major: 0, minor: 2, patch: 0)
        let expected = SemVer(major: 0, minor: 3, patch: 0)

        func makeArchive(
            setup: (URL) throws -> Void
        ) throws -> Data {
            let src = try makeTempDir("src")
            try setup(src)
            let zipURL = try makeTempDir("zip").appendingPathComponent("candidate.zip")
            return try zipDirectory(src, to: zipURL)
        }

        // Valid baseline passes
        let validZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.3.0")
        }
        let validStaging = try makeTempDir("stage-valid")
        let validApp = try SelfUpdater.extractAndValidateArchive(
            validZip, into: validStaging, expectedVersion: expected, currentVersion: current
        )
        XCTAssertEqual(validApp.lastPathComponent, "NanoParrot.app")

        // 1. Downgrade rejected
        let downgradeZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.1.0")
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                downgradeZip, into: try makeTempDir("stage-down"),
                expectedVersion: SemVer(major: 0, minor: 1, patch: 0), currentVersion: current
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .notNewerVersion(current: current, candidate: SemVer(major: 0, minor: 1, patch: 0))) }

        // 2. Same version rejected
        let sameZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.2.0")
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                sameZip, into: try makeTempDir("stage-same"),
                expectedVersion: current, currentVersion: current
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .notNewerVersion(current: current, candidate: current)) }

        // 3. Tag/version mismatch rejected
        let mismatchZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.2.5")
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                mismatchZip, into: try makeTempDir("stage-mismatch"),
                expectedVersion: expected, currentVersion: current
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .versionMismatch(expected: expected, actual: SemVer(major: 0, minor: 2, patch: 5))) }

        // 4. Prerelease marker rejected
        let prereleaseZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.3.0", displayVersion: "0.3.0-beta.1")
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                prereleaseZip, into: try makeTempDir("stage-pre"),
                expectedVersion: expected, currentVersion: current
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .prereleaseRejected("0.3.0-beta.1")) }

        // 5. Wrong Bundle ID rejected
        let wrongIDZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, bundleID: "com.example.other", shortVersion: "0.3.0")
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                wrongIDZip, into: try makeTempDir("stage-id"),
                expectedVersion: expected, currentVersion: current
            )
        ) { XCTAssertEqual($0 as? SelfUpdater.Failure, .bundleIdentifierMismatch("com.example.other")) }

        // 6. Extra top-level file rejected
        let extraTopZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.3.0")
            try Data("extra".utf8).write(to: src.appendingPathComponent("README.txt"))
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                extraTopZip, into: try makeTempDir("stage-extra"),
                expectedVersion: expected, currentVersion: current
            )
        ) { error in
            guard case .invalidArchiveLayout = error as? SelfUpdater.Failure else {
                return XCTFail("Expected invalidArchiveLayout, got \(error)")
            }
        }

        // 7. Symlink inside bundle rejected
        let symlinkZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.3.0", addSymlink: true, sign: false)
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                symlinkZip, into: try makeTempDir("stage-link"),
                expectedVersion: expected, currentVersion: current
            )
        ) { error in
            guard case .unsafeFileInBundle = error as? SelfUpdater.Failure else {
                return XCTFail("Expected unsafeFileInBundle, got \(error)")
            }
        }

        // 8. Broken code signature rejected
        let badSignZip = try makeArchive { src in
            _ = try createMockAppBundle(in: src, shortVersion: "0.3.0", sign: true, tamperAfterSigning: true)
        }
        XCTAssertThrowsError(
            try SelfUpdater.extractAndValidateArchive(
                badSignZip, into: try makeTempDir("stage-badsig"),
                expectedVersion: expected, currentVersion: current
            )
        ) { error in
            guard case .codesignVerificationFailed = error as? SelfUpdater.Failure else {
                return XCTFail("Expected codesignVerificationFailed, got \(error)")
            }
        }
    }

    // MARK: - 4. Pre-Exit Read-Only Target Parent Directory (0555)

    func testReadOnlyTargetParentDirectoryFailsWithoutExitingOrCorruptingOriginalApp() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()

        // Create installed v0.2.0 app inside parentDir
        let parentDir = try makeTempDir("readonly-parent")
        let installedApp = try createMockAppBundle(in: parentDir, shortVersion: "0.2.0", markerText: "installed-v0.2.0")

        // Build signed v0.3.0 archive
        let srcDir = try makeTempDir("readonly-src")
        _ = try createMockAppBundle(in: srcDir, shortVersion: "0.3.0", markerText: "new-v0.3.0")
        let zipData = try zipDirectory(srcDir, to: try makeTempDir("readonly-zip").appendingPathComponent("v0.3.0.zip"))
        let sigData = Data(try signArchive(zipData, with: key).utf8)

        // Lock parentDir to 0555 (no write permission)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: parentDir.path)

        let archiveURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let update = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: archiveURL, signatureURL: sigURL)

        let terminateCalled = LockedFlag()
        let env = SelfUpdater.ExecutionEnvironment(
            targetAppURL: installedApp,
            currentVersion: SemVer(major: 0, minor: 2, patch: 0),
            publicKeyBase64: pubB64,
            downloader: { url, _ in
                url.pathExtension == "sig" ? sigData : zipData
            },
            terminateApp: {
                terminateCalled.set()
            },
            openCommand: "/usr/bin/true",
            maxWaitTenths: 5
        )

        do {
            _ = try await SelfUpdater.performUpdate(update: update, environment: env)
            XCTFail("Expected targetDirectoryPermissionDenied")
        } catch let failure as SelfUpdater.Failure {
            XCTAssertTrue(failure.isPermissionDenied, "Expected permission denied failure, got \(failure)")
        }

        XCTAssertFalse(terminateCalled.value, "App must NOT terminate when pre-exit target staging fails")
        let marker = try String(contentsOf: installedApp.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8)
        XCTAssertEqual(marker, "installed-v0.2.0", "Original app bundle must remain intact")
        let entries = try FileManager.default.contentsOfDirectory(atPath: parentDir.path)
        XCTAssertEqual(entries, ["NanoParrot.app"], "No leftover .new bundle should remain")
    }

    func testMissingBundleVersionRefusesSelfUpdateWithoutDownloading() async throws {
        let parentDir = try makeTempDir("no-version")
        let installedApp = try createMockAppBundle(in: parentDir, shortVersion: "0.2.0", sign: false)
        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let archiveURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let update = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: archiveURL, signatureURL: sigURL)

        let downloadCalled = LockedFlag()
        let terminateCalled = LockedFlag()
        let env = SelfUpdater.ExecutionEnvironment(
            targetAppURL: installedApp,
            currentVersion: nil,
            downloader: { _, _ in
                downloadCalled.set()
                return Data()
            },
            terminateApp: {
                terminateCalled.set()
            },
            openCommand: "/usr/bin/true"
        )

        do {
            _ = try await SelfUpdater.performUpdate(update: update, environment: env)
            XCTFail("Expected unreadableCurrentVersion")
        } catch let failure as SelfUpdater.Failure {
            XCTAssertEqual(failure, .unreadableCurrentVersion)
        }
        XCTAssertFalse(downloadCalled.value)
        XCTAssertFalse(terminateCalled.value)
    }

    func testEndToEndPerformUpdateSwapsAppAndCallsTerminate() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let pubB64 = key.publicKey.rawRepresentation.base64EncodedString()

        let parentDir = try makeTempDir("e2e-parent")
        let installedApp = try createMockAppBundle(in: parentDir, shortVersion: "0.2.0", markerText: "old-v0.2.0")

        let srcDir = try makeTempDir("e2e-src")
        _ = try createMockAppBundle(in: srcDir, shortVersion: "0.3.0", markerText: "new-v0.3.0")
        let zipData = try zipDirectory(srcDir, to: try makeTempDir("e2e-zip").appendingPathComponent("v0.3.0.zip"))
        let sigData = Data(try signArchive(zipData, with: key).utf8)

        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["5"]
        try sleeper.run()
        defer {
            if sleeper.isRunning {
                sleeper.terminate()
                sleeper.waitUntilExit()
            }
        }

        let releaseURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/tag/v0.3.0"))
        let archiveURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"))
        let sigURL = try XCTUnwrap(URL(string: "https://github.com/fatoncn/nanoparrot/releases/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip.sig"))
        let update = AvailableUpdate(version: SemVer(major: 0, minor: 3, patch: 0), url: releaseURL, archiveURL: archiveURL, signatureURL: sigURL)

        let terminateCalled = LockedFlag()
        let env = SelfUpdater.ExecutionEnvironment(
            targetAppURL: installedApp,
            currentVersion: SemVer(major: 0, minor: 2, patch: 0),
            currentPID: sleeper.processIdentifier,
            publicKeyBase64: pubB64,
            downloader: { url, _ in
                url.pathExtension == "sig" ? sigData : zipData
            },
            terminateApp: {
                terminateCalled.set()
                sleeper.terminate()
            },
            openCommand: "/usr/bin/true",
            maxWaitTenths: 50
        )

        let updaterProcess = try await SelfUpdater.performUpdate(update: update, environment: env)
        sleeper.waitUntilExit()
        updaterProcess.waitUntilExit()

        XCTAssertTrue(terminateCalled.value)
        XCTAssertEqual(updaterProcess.terminationStatus, 0)
        let marker = try String(contentsOf: installedApp.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8)
        XCTAssertEqual(marker, "new-v0.3.0")
        XCTAssertNoThrow(try SelfUpdater.verifyCodeSignature(of: installedApp))
    }

    // MARK: - 5. Replacement Script: Normal Swap, Rollback, and Live-PID Protection

    func testReplacementScriptNormalSwapRollbackAndTimeoutProtection() throws {
        let fm = FileManager.default

        func makeOpenRecorder(in dir: URL) throws -> (scriptPath: String, logURL: URL) {
            let logURL = dir.appendingPathComponent("open-calls.log")
            let scriptURL = dir.appendingPathComponent("fake-open.sh")
            let body = """
            #!/bin/sh
            printf '%s\\n' "$*" >> "\(logURL.path)"
            """
            try Data(body.utf8).write(to: scriptURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
            return (scriptURL.path, logURL)
        }

        // 5a. Normal swap after old process exits
        do {
            let work = try makeTempDir("swap-ok")
            let target = try createMockAppBundle(in: work, shortVersion: "0.2.0", markerText: "v0.2.0")
            let newApp = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.4242", shortVersion: "0.3.0", markerText: "v0.3.0")
            let oldApp = work.appendingPathComponent(".NanoParrot.app.old.4242", isDirectory: true)
            let staging = try makeTempDir("swap-ok-staging")
            let recorder = try makeOpenRecorder(in: work)

            let sleeper = Process()
            sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            sleeper.arguments = ["0.2"]
            try sleeper.run()

            let updater = try SelfUpdater.launchReplacementScript(
                oldPID: sleeper.processIdentifier,
                targetAppURL: target,
                newAppURL: newApp,
                oldAppURL: oldApp,
                stagingDir: staging,
                openCommand: recorder.scriptPath,
                maxWaitTenths: 30
            )
            sleeper.waitUntilExit()
            updater.waitUntilExit()

            XCTAssertEqual(updater.terminationStatus, 0)
            XCTAssertEqual(
                try String(contentsOf: target.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.3.0"
            )
            XCTAssertEqual(
                try String(contentsOf: oldApp.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.2.0"
            )
            XCTAssertFalse(fm.fileExists(atPath: newApp.path))
            XCTAssertFalse(fm.fileExists(atPath: staging.path))
            let log = try String(contentsOf: recorder.logURL, encoding: .utf8)
            XCTAssertTrue(log.contains("-g \(target.path)"))
        }

        // 5b. Failure rollback (newApp missing -> mv target old succeeds, mv new target fails -> rollback restores v0.2.0)
        do {
            let work = try makeTempDir("swap-rollback")
            let target = try createMockAppBundle(in: work, shortVersion: "0.2.0", markerText: "v0.2.0")
            let missingNew = work.appendingPathComponent(".NanoParrot.app.new.4243", isDirectory: true)
            let oldApp = work.appendingPathComponent(".NanoParrot.app.old.4243", isDirectory: true)
            let staging = try makeTempDir("swap-rollback-staging")
            let recorder = try makeOpenRecorder(in: work)

            // Use an already-exited PID
            let doneProc = Process()
            doneProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try doneProc.run()
            doneProc.waitUntilExit()

            let updater = try SelfUpdater.launchReplacementScript(
                oldPID: doneProc.processIdentifier,
                targetAppURL: target,
                newAppURL: missingNew,
                oldAppURL: oldApp,
                stagingDir: staging,
                openCommand: recorder.scriptPath,
                maxWaitTenths: 10
            )
            updater.waitUntilExit()

            XCTAssertEqual(updater.terminationStatus, 1)
            XCTAssertEqual(
                try String(contentsOf: target.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.2.0",
                "Rollback must restore original v0.2.0 bundle"
            )
            XCTAssertFalse(fm.fileExists(atPath: oldApp.path), "Rollback must move oldApp back to target")
            XCTAssertFalse(fm.fileExists(atPath: staging.path))
            let log = try String(contentsOf: recorder.logURL, encoding: .utf8)
            XCTAssertTrue(log.contains("-g \(target.path)"), "Rollback must relaunch restored original app")
        }

        // 5c. Old process does not exit within timeout -> abort safely without touching targetApp
        do {
            let work = try makeTempDir("swap-timeout")
            let target = try createMockAppBundle(in: work, shortVersion: "0.2.0", markerText: "v0.2.0")
            let newApp = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.4244", shortVersion: "0.3.0", markerText: "v0.3.0")
            let oldApp = work.appendingPathComponent(".NanoParrot.app.old.4244", isDirectory: true)
            let staging = try makeTempDir("swap-timeout-staging")
            let recorder = try makeOpenRecorder(in: work)

            let stubborn = Process()
            stubborn.executableURL = URL(fileURLWithPath: "/bin/sleep")
            stubborn.arguments = ["30"]
            try stubborn.run()
            defer {
                stubborn.terminate()
                stubborn.waitUntilExit()
            }

            let updater = try SelfUpdater.launchReplacementScript(
                oldPID: stubborn.processIdentifier,
                targetAppURL: target,
                newAppURL: newApp,
                oldAppURL: oldApp,
                stagingDir: staging,
                openCommand: recorder.scriptPath,
                maxWaitTenths: 4
            )
            updater.waitUntilExit()

            XCTAssertEqual(updater.terminationStatus, 1)
            XCTAssertEqual(
                try String(contentsOf: target.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.2.0",
                "Original app must not be touched when old process stays alive"
            )
            XCTAssertFalse(fm.fileExists(atPath: newApp.path), "Timed-out script must clean up .new")
            XCTAssertFalse(fm.fileExists(atPath: oldApp.path))
            XCTAssertFalse(fm.fileExists(atPath: staging.path))
            XCTAssertFalse(fm.fileExists(atPath: recorder.logURL.path), "Timed-out script must not relaunch while old process is alive")
        }
    }

    func testReplacementScriptRelaunchRetryAndTerminalFailurePreservesOldBackup() throws {
        let fm = FileManager.default

        func exitedPID() throws -> pid_t {
            let doneProc = Process()
            doneProc.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try doneProc.run()
            doneProc.waitUntilExit()
            return doneProc.processIdentifier
        }

        // Verify replacementScript uses positional $6 instead of interpolating openCommand
        let script = SelfUpdater.replacementScript()
        XCTAssertTrue(script.contains(#"open_cmd="${6:-/usr/bin/open}""#))

        // 1. First open fails, second retry after 0.5s succeeds -> exit 0
        do {
            let work = try makeTempDir("open-retry-ok")
            let target = try createMockAppBundle(in: work, shortVersion: "0.2.0", markerText: "v0.2.0")
            let newApp = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.5101", shortVersion: "0.3.0", markerText: "v0.3.0")
            let oldApp = work.appendingPathComponent(".NanoParrot.app.old.5101", isDirectory: true)
            let staging = try makeTempDir("open-retry-ok-staging")
            let counterURL = work.appendingPathComponent("calls.log")
            let flakyOpen = work.appendingPathComponent("flaky-open.sh")
            let body = """
            #!/bin/sh
            printf 'call:%s\\n' "$*" >> "\(counterURL.path)"
            count=$(/usr/bin/wc -l < "\(counterURL.path)" | /usr/bin/tr -d ' ')
            if [ "$count" -eq 1 ]; then
              exit 1
            fi
            exit 0
            """
            try Data(body.utf8).write(to: flakyOpen)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: flakyOpen.path)

            let updater = try SelfUpdater.launchReplacementScript(
                oldPID: try exitedPID(),
                targetAppURL: target,
                newAppURL: newApp,
                oldAppURL: oldApp,
                stagingDir: staging,
                openCommand: flakyOpen.path,
                maxWaitTenths: 10
            )
            updater.waitUntilExit()

            XCTAssertEqual(updater.terminationStatus, 0)
            let calls = try String(contentsOf: counterURL, encoding: .utf8)
                .split(separator: "\n")
            XCTAssertEqual(calls.count, 2, "open should be retried once after initial failure")
            XCTAssertEqual(
                try String(contentsOf: target.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.3.0"
            )
            XCTAssertTrue(fm.fileExists(atPath: oldApp.path))
            XCTAssertFalse(fm.fileExists(atPath: staging.path))
        }

        // 2. Both open attempts fail -> non-zero exit, .old.<pid> preserved, traceable error on stderr
        do {
            let work = try makeTempDir("open-retry-fail")
            let target = try createMockAppBundle(in: work, shortVersion: "0.2.0", markerText: "v0.2.0")
            let newApp = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.5102", shortVersion: "0.3.0", markerText: "v0.3.0")
            let oldApp = work.appendingPathComponent(".NanoParrot.app.old.5102", isDirectory: true)
            let staging = try makeTempDir("open-retry-fail-staging")
            let counterURL = work.appendingPathComponent("calls.log")
            let failingOpen = work.appendingPathComponent("failing-open.sh")
            let body = """
            #!/bin/sh
            printf 'call:%s\\n' "$*" >> "\(counterURL.path)"
            exit 1
            """
            try Data(body.utf8).write(to: failingOpen)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failingOpen.path)

            let errPipe = Pipe()
            let updater = try SelfUpdater.launchReplacementScript(
                oldPID: try exitedPID(),
                targetAppURL: target,
                newAppURL: newApp,
                oldAppURL: oldApp,
                stagingDir: staging,
                openCommand: failingOpen.path,
                maxWaitTenths: 10,
                standardError: errPipe
            )
            let stderrText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            updater.waitUntilExit()

            XCTAssertNotEqual(updater.terminationStatus, 0, "Terminal relaunch failure must not exit 0")
            let calls = try String(contentsOf: counterURL, encoding: .utf8)
                .split(separator: "\n")
            XCTAssertEqual(calls.count, 2, "open should be attempted twice before failing")
            XCTAssertEqual(
                try String(contentsOf: target.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.3.0"
            )
            XCTAssertEqual(
                try String(contentsOf: oldApp.appendingPathComponent("Contents/Resources/marker.txt"), encoding: .utf8),
                "v0.2.0",
                "Backup .old.<pid> must remain intact on relaunch failure"
            )
            XCTAssertTrue(stderrText.contains("relaunch failed after retry"), "Expected traceable error on stderr, got: \(stderrText)")
            XCTAssertTrue(stderrText.contains(oldApp.path), "Expected backup path in stderr, got: \(stderrText)")
        }
    }

    func testPkgPostinstallSkipsOpenWhenOldProcessStillAliveAndOpensWhenExited() throws {
        let fm = FileManager.default
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let buildScript = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/build-app.sh"),
            encoding: .utf8
        )
        let startMarker = "cat > \"$pkg_work/scripts/postinstall\" <<'POSTINSTALL'\n"
        let endMarker = "\nPOSTINSTALL"
        guard let startRange = buildScript.range(of: startMarker),
              let endRange = buildScript.range(of: endMarker, range: startRange.upperBound..<buildScript.endIndex) else {
            return XCTFail("Could not locate postinstall heredoc in scripts/build-app.sh")
        }
        let rawPostinstall = String(buildScript[startRange.upperBound..<endRange.lowerBound])

        func runPostinstallScenario(
            label: String,
            pgrepOutput: String,
            psCommForApp: (URL) -> String
        ) throws -> (exitCode: Int32, stdout: String, events: [String]) {
            let work = try makeTempDir("postinstall-\(label)")
            let stubs = work.appendingPathComponent("stubs", isDirectory: true)
            let fakeHome = work.appendingPathComponent("home", isDirectory: true)
            let fakeApp = work.appendingPathComponent("NanoParrot.app", isDirectory: true)
            let fakeConsole = work.appendingPathComponent("console")
            let logFile = work.appendingPathComponent("events.log")
            try fm.createDirectory(at: stubs, withIntermediateDirectories: true)
            try fm.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            try fm.createDirectory(at: fakeApp, withIntermediateDirectories: true)
            try Data().write(to: fakeConsole)

            func writeStub(_ name: String, body: String) throws -> String {
                let url = stubs.appendingPathComponent(name)
                try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                return url.path
            }

            let statStub = try writeStub("stat", body: """
            if [ "$2" = "%Su" ]; then echo "desktopuser"; exit 0; fi
            if [ "$2" = "%u" ]; then echo "501"; exit 0; fi
            exit 1
            """)
            let idStub = try writeStub("id", body: "echo 501")
            let dsclStub = try writeStub("dscl", body: "echo plist")
            let plutilStub = try writeStub("plutil", body: "echo '\(fakeHome.path)'")
            let chownStub = try writeStub("chown", body: "printf 'chown:%s\\n' \"$*\" >> '\(logFile.path)'")
            let pgrepStub = try writeStub("pgrep", body: pgrepOutput.isEmpty ? "exit 1" : "printf '%s\\n' '\(pgrepOutput)'")
            let psStub = try writeStub("ps", body: "printf '%s\\n' '\(psCommForApp(fakeApp))'")
            let openStub = try writeStub("open", body: "printf 'open:%s\\n' \"$*\" >> '\(logFile.path)'")
            let sudoStub = try writeStub("sudo", body: """
            shift 3
            exec "$@"
            """)
            let launchctlStub = try writeStub("launchctl", body: """
            printf 'launchctl:%s\\n' "$*" >> '\(logFile.path)'
            shift 2
            exec "$@"
            """)

            var patched = rawPostinstall
            let replacements: [(String, String)] = [
                ("/Applications/NanoParrot.app", fakeApp.path),
                ("/dev/console", fakeConsole.path),
                ("/usr/bin/stat", statStub),
                ("/usr/bin/id", idStub),
                ("/usr/bin/dscl", dsclStub),
                ("/usr/bin/plutil", plutilStub),
                ("/usr/sbin/chown", chownStub),
                ("/usr/bin/pgrep", pgrepStub),
                ("/bin/ps", psStub),
                ("/bin/launchctl", launchctlStub),
                ("/usr/bin/sudo", sudoStub),
                ("/usr/bin/open", openStub)
            ]
            for (from, to) in replacements {
                patched = patched.replacingOccurrences(of: from, with: to)
            }

            let scriptURL = work.appendingPathComponent("postinstall")
            try Data(patched.utf8).write(to: scriptURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

            let proc = Process()
            proc.executableURL = scriptURL
            proc.arguments = ["pkg", "dest", "/"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = outPipe
            try proc.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()

            let stdout = String(data: outData, encoding: .utf8) ?? ""
            let events = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
            return (proc.terminationStatus, stdout, events)
        }

        // 1. Old process exited -> chown and background open -g both execute
        let exitedResult = try runPostinstallScenario(label: "exited", pgrepOutput: "") { _ in "" }
        XCTAssertEqual(exitedResult.exitCode, 0)
        XCTAssertTrue(exitedResult.events.contains { $0.hasPrefix("chown:-R 501 ") })
        XCTAssertTrue(exitedResult.events.contains { $0.hasPrefix("open:-g ") }, "Expected open -g when old process exited")

        // 2. Old process still alive at target APP_EXEC -> chown runs, open -g skipped, exit 0
        let aliveResult = try runPostinstallScenario(label: "alive", pgrepOutput: "4242") { app in
            app.appendingPathComponent("Contents/MacOS/NanoParrot").path
        }
        XCTAssertEqual(aliveResult.exitCode, 0)
        XCTAssertTrue(aliveResult.events.contains { $0.hasPrefix("chown:-R 501 ") })
        XCTAssertFalse(
            aliveResult.events.contains { $0.hasPrefix("launchctl:") || $0.hasPrefix("open:") },
            "postinstall must skip background reopen when old instance is still alive"
        )
        XCTAssertTrue(
            aliveResult.stdout.contains("still running, skipping background reopen"),
            "Expected skip log, got: \(aliveResult.stdout)"
        )

        // 3. Same-name process running from another path does NOT suppress open -g
        let otherPathResult = try runPostinstallScenario(label: "other-path", pgrepOutput: "4243") { _ in
            "/tmp/other-build/NanoParrot.app/Contents/MacOS/NanoParrot"
        }
        XCTAssertEqual(otherPathResult.exitCode, 0)
        XCTAssertTrue(
            otherPathResult.events.contains { $0.hasPrefix("open:-g ") },
            "Unrelated NanoParrot process at a different path must not block open -g"
        )
    }

    // MARK: - 6. Startup Background Cleanup of Leftover .old.* and Stale .new.*

    func testStartupCleanupRemovesOldAndStaleNewBundlesPreservesLiveNewAndOtherFiles() throws {
        let fm = FileManager.default
        let work = try makeTempDir("cleanup")
        let appURL = try createMockAppBundle(in: work, shortVersion: "0.3.0", sign: false)

        // Legitimate updater remnants that MUST be cleaned:
        let oldBundle = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.11111", shortVersion: "0.2.0", sign: false)
        let staleNew = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.22222", shortVersion: "0.3.0", sign: false)
        let partialStaleNew = work.appendingPathComponent(".NanoParrot.app.new.22227", isDirectory: true)
        try fm.createDirectory(at: partialStaleNew.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true)

        // Entries that MUST be preserved:
        let liveNew = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.33333", shortVersion: "0.3.0", sign: false)
        let selfNew = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.\(getpid())", shortVersion: "0.3.0", sign: false)
        let selfOld = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.\(getpid())", shortVersion: "0.2.0", sign: false)
        let manualBackup = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.backup", shortVersion: "0.2.0", sign: false)
        let leadingZeroOld = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.0123", shortVersion: "0.2.0", sign: false)
        let foreignOld = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.11112", bundleID: "com.example.other", shortVersion: "0.2.0", sign: false)
        let foreignNew = try createMockAppBundle(in: work, appName: ".NanoParrot.app.new.22224", bundleID: "com.example.other", shortVersion: "0.3.0", sign: false)
        let oldWithoutPlist = work.appendingPathComponent(".NanoParrot.app.old.11113", isDirectory: true)
        try fm.createDirectory(at: oldWithoutPlist.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true)
        let emptyNewDir = work.appendingPathComponent(".NanoParrot.app.new.22225", isDirectory: true)
        try fm.createDirectory(at: emptyNewDir, withIntermediateDirectories: true)
        let unexpectedTopNewDir = work.appendingPathComponent(".NanoParrot.app.new.22226", isDirectory: true)
        try fm.createDirectory(at: unexpectedTopNewDir.appendingPathComponent("Contents", isDirectory: true), withIntermediateDirectories: true)
        try Data("user-note".utf8).write(to: unexpectedTopNewDir.appendingPathComponent("notes.txt"))
        let regularOldFile = work.appendingPathComponent(".NanoParrot.app.old.11114")
        let regularNewFile = work.appendingPathComponent(".NanoParrot.app.new.22228")
        try Data("plain".utf8).write(to: regularOldFile)
        try Data("plain".utf8).write(to: regularNewFile)
        let symlinkOld = work.appendingPathComponent(".NanoParrot.app.old.11115")
        let symlinkNew = work.appendingPathComponent(".NanoParrot.app.new.22229")
        try fm.createSymbolicLink(atPath: symlinkOld.path, withDestinationPath: appURL.path)
        try fm.createSymbolicLink(atPath: symlinkNew.path, withDestinationPath: appURL.path)
        let unrelated = work.appendingPathComponent(".unrelated-file")
        try Data("keep".utf8).write(to: unrelated)

        var trashed: [URL] = []
        let cleaned = SelfUpdater.cleanupLeftoverBundles(
            near: appURL,
            currentPID: getpid(),
            isProcessAlive: { pid in pid == 33333 },
            trashOrRemove: { url in
                trashed.append(url)
                try fm.removeItem(at: url)
            }
        )

        let expectedCleaned: Set<String> = [
            ".NanoParrot.app.old.11111",
            ".NanoParrot.app.new.22222",
            ".NanoParrot.app.new.22227"
        ]
        XCTAssertEqual(Set(cleaned.map(\.lastPathComponent)), expectedCleaned)
        XCTAssertEqual(Set(trashed.map(\.lastPathComponent)), expectedCleaned)
        XCTAssertFalse(fm.fileExists(atPath: oldBundle.path))
        XCTAssertFalse(fm.fileExists(atPath: staleNew.path))
        XCTAssertFalse(fm.fileExists(atPath: partialStaleNew.path))

        let mustPreserve: [URL] = [
            appURL, liveNew, selfNew, selfOld, manualBackup, leadingZeroOld,
            foreignOld, foreignNew, oldWithoutPlist, emptyNewDir, unexpectedTopNewDir,
            regularOldFile, regularNewFile, symlinkOld, symlinkNew, unrelated
        ]
        for kept in mustPreserve {
            var st = stat()
            XCTAssertEqual(lstat(kept.path, &st), 0, "Entry must be preserved: \(kept.lastPathComponent)")
        }

        // Trash path, exercised against an isolated trash directory instead of the user's real one.
        let fakeTrash = try makeTempDir("trash")
        let trashProbe = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.55555", shortVersion: "0.2.0", sign: false)
        try SelfUpdater.trashOrRemoveItem(at: trashProbe) { url in
            try fm.moveItem(at: url, to: fakeTrash.appendingPathComponent(url.lastPathComponent))
        }
        XCTAssertFalse(fm.fileExists(atPath: trashProbe.path))
        XCTAssertTrue(fm.fileExists(atPath: fakeTrash.appendingPathComponent(trashProbe.lastPathComponent).path))

        // Trash unavailable -> falls back to direct removal.
        let removeProbe = try createMockAppBundle(in: work, appName: ".NanoParrot.app.old.55556", shortVersion: "0.2.0", sign: false)
        try SelfUpdater.trashOrRemoveItem(at: removeProbe) { _ in throw CocoaError(.featureUnsupported) }
        XCTAssertFalse(fm.fileExists(atPath: removeProbe.path))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: fakeTrash.path), [trashProbe.lastPathComponent])
    }

    func testStartupCleanupRemovesOnlyOrphanedStagingDirectoriesOlderThanOneHour() throws {
        let fm = FileManager.default
        let tmp = try makeTempDir("orphans")
        let now = Date()

        func entry(_ name: String, age: TimeInterval, directory: Bool = true) throws -> URL {
            let url = tmp.appendingPathComponent(name)
            if directory {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
                try Data("zip".utf8).write(to: url.appendingPathComponent("archive.zip"))
            } else {
                try Data("file".utf8).write(to: url)
            }
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            return url
        }

        let orphan = try entry("nanoparrot-update-\(UUID().uuidString)", age: 3700)
        let kept = [
            try entry("nanoparrot-update-\(UUID().uuidString)", age: 3500),
            try entry("nanoparrot-update-\(UUID().uuidString)", age: -7200),
            try entry("nanoparrot-update-notes", age: 90_000),
            try entry("other-update-\(UUID().uuidString)", age: 90_000),
            try entry("nanoparrot-update-\(UUID().uuidString)", age: 90_000, directory: false)
        ]
        // A symlink with a matching name must never be followed or removed.
        let link = tmp.appendingPathComponent("nanoparrot-update-\(UUID().uuidString)")
        try fm.createSymbolicLink(at: link, withDestinationURL: kept[3])

        let cleaned = SelfUpdater.cleanupOrphanedStagingDirectories(in: tmp, now: now.addingTimeInterval(1))
        XCTAssertEqual(cleaned.map(\.lastPathComponent), [orphan.lastPathComponent])
        XCTAssertFalse(fm.fileExists(atPath: orphan.path))
        for url in kept + [link] {
            var st = stat()
            XCTAssertEqual(lstat(url.path, &st), 0, "Entry must be preserved: \(url.lastPathComponent)")
        }

        // Aging the link itself past the limit still must not qualify it.
        XCTAssertEqual(
            SelfUpdater.cleanupOrphanedStagingDirectories(in: tmp, now: now.addingTimeInterval(1), maxAge: -10_000)
                .contains { $0.lastPathComponent == link.lastPathComponent },
            false
        )
        XCTAssertTrue(fm.fileExists(atPath: kept[3].path))
    }

    // MARK: - 7. Fail-Closed Validation & Bounded Subprocesses

    func testValidateBundleTreeFailsClosedOnUnreadableSubdirectory() throws {
        let work = try makeTempDir("unreadable")
        let app = try createMockAppBundle(in: work, sign: false)
        XCTAssertNoThrow(try SelfUpdater.validateBundleTree(at: app))

        let hidden = app.appendingPathComponent("Contents/Resources/hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: hidden.appendingPathComponent("link").path, withDestinationPath: "/etc/hosts"
        )
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: hidden.path)
        XCTAssertThrowsError(try SelfUpdater.validateBundleTree(at: app)) { error in
            guard case .invalidArchiveLayout(let detail) = error as? SelfUpdater.Failure else {
                return XCTFail("Expected invalidArchiveLayout, got \(error)")
            }
            XCTAssertTrue(detail.contains("cannot enumerate"), detail)
        }
    }

    func testCodeSignatureRequiresHardenedRuntimeAndRejectsGetTaskAllow() throws {
        let work = try makeTempDir("hardened")
        let entitlements = work.appendingPathComponent("debug.plist")
        try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.get-task-allow": true], format: .xml, options: 0
        ).write(to: entitlements)

        func assertRejected(_ app: URL, _ reason: String, line: UInt = #line) {
            XCTAssertThrowsError(try SelfUpdater.verifyCodeSignature(of: app), line: line) { error in
                guard case .codesignVerificationFailed(let detail) = error as? SelfUpdater.Failure else {
                    return XCTFail("Expected codesignVerificationFailed, got \(error)", line: line)
                }
                XCTAssertTrue(detail.contains(reason), detail, line: line)
            }
        }

        let app = try createMockAppBundle(in: work)
        XCTAssertNoThrow(try SelfUpdater.verifyCodeSignature(of: app))

        XCTAssertEqual(try runTool("/usr/bin/codesign", ["--force", "-s", "-", app.path]), 0)
        assertRejected(app, "missing hardened runtime")

        XCTAssertEqual(try runTool("/usr/bin/codesign", [
            "--force", "--options", "runtime", "--entitlements", entitlements.path, "-s", "-", app.path
        ]), 0)
        assertRejected(app, "get-task-allow")

        // A universal header announcing more slices than it contains must be rejected, not partially checked.
        let truncated = work.appendingPathComponent("truncated")
        let words: [UInt32] = [0xCAFE_BABE, 2, 0x0100_0007, 3, 0x4000, 0x1000, 14]
        try Data(words.flatMap { word in (0..<4).map { UInt8(truncatingIfNeeded: word >> (24 - 8 * $0)) } }).write(to: truncated)
        XCTAssertThrowsError(try SelfUpdater.verifyHardenedRuntime(of: truncated)) { error in
            XCTAssertEqual(
                error as? SelfUpdater.Failure, .codesignVerificationFailed("truncated Mach-O header in truncated")
            )
        }

        // A non-Mach-O main executable has no slices to vouch for and must be rejected.
        let script = work.appendingPathComponent("NanoParrot")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        XCTAssertThrowsError(try SelfUpdater.verifyHardenedRuntime(of: script))
    }

    func testBundleMetadataRequiresExpectedExecutableName() throws {
        let app = try createMockAppBundle(in: try makeTempDir("executable"), executableName: "Other", sign: false)
        XCTAssertThrowsError(try SelfUpdater.validateBundleMetadata(
            at: app,
            expectedVersion: SemVer(major: 0, minor: 3, patch: 0),
            currentVersion: SemVer(major: 0, minor: 2, patch: 0)
        )) { error in
            XCTAssertEqual(error as? SelfUpdater.Failure, .invalidArchiveLayout("unexpected CFBundleExecutable: Other"))
        }
    }

    func testRunProcessAllowsOutputToDrainAfterChildExitsBeforeDeadline() throws {
        // The shell exits at once; its background child keeps the pipe open past the 1 s process deadline.
        let result = try SelfUpdater.runProcess(
            executablePath: "/bin/sh", arguments: ["-c", "(/bin/sleep 1.5; echo late) & echo early"], timeout: 1
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "early\nlate")
    }

    func testRunProcessKillsHungChildAndCapturesLargeOutput() throws {
        let pidFile = try makeTempDir("hung").appendingPathComponent("pid")
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertThrowsError(try SelfUpdater.runProcess(
            executablePath: "/bin/sh",
            arguments: ["-c", "trap '' TERM; echo $$ > \"$1\"; while :; do :; done", "sh", pidFile.path],
            timeout: 1
        )) { error in
            guard case .processTimedOut(let detail) = error as? SelfUpdater.Failure else {
                return XCTFail("Expected processTimedOut, got \(error)")
            }
            XCTAssertTrue(detail.contains("sh"), detail)
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 10)
        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertFalse(SelfUpdater.isProcessAlive(pid), "Hung child must be killed and reaped")

        // Output larger than the pipe buffer must neither deadlock nor be lost.
        let large = try SelfUpdater.runProcess(
            executablePath: "/bin/sh",
            arguments: ["-c", "/usr/bin/head -c 300000 /dev/zero | /usr/bin/tr '\\0' x; echo oops >&2; exit 3"],
            timeout: 20
        )
        XCTAssertEqual(large.status, 3)
        XCTAssertGreaterThan(large.output.count, 300_000)
        XCTAssertTrue(large.output.hasSuffix("oops"))
    }

    func testFailureDescriptionsKeepUnderlyingCauseWithoutSensitiveParts() {
        let posix = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let cocoa = NSError(domain: NSCocoaErrorDomain, code: 640, userInfo: [NSUnderlyingErrorKey: posix])
        let staging = SelfUpdater.Failure.stagingFailed(SelfUpdater.describe(cocoa)).localizedDescription
        XCTAssertTrue(staging.hasPrefix("创建临时目录失败："), staging)
        XCTAssertTrue(staging.contains("NSCocoaErrorDomain 640"), staging)
        XCTAssertTrue(staging.contains("NSPOSIXErrorDomain 28"), staging)

        XCTAssertEqual(
            SelfUpdater.Failure.extractFailed("ditto:\n  \(NSHomeDirectory())/a.zip: bad").localizedDescription,
            "解压更新包失败：ditto: ~/a.zip: bad"
        )
        XCTAssertEqual(
            SelfUpdater.Failure.disallowedURL("https://cdn.example.com/a.zip?X-Amz-Signature=secret").localizedDescription,
            "下载地址未通过官方 HTTPS 域名白名单校验：https://cdn.example.com"
        )
        XCTAssertEqual(
            SelfUpdater.Failure.downloadFailed(
                "GET \"https://user:pass@cdn.example.com:8443/a.zip?X-Amz-Signature=secret\" via HTTPS://b.example.com?t=1 failed"
            ).localizedDescription,
            "下载更新包失败，请检查网络连接：GET \"https://cdn.example.com\" via HTTPS://b.example.com failed"
        )
        XCTAssertEqual(
            SelfUpdater.Failure.unexpected("https:///a?sig=secret").localizedDescription, "自动更新失败：https://"
        )
        XCTAssertLessThan(SelfUpdater.Failure.extractFailed(String(repeating: "x", count: 5000)).localizedDescription.count, 400)
        XCTAssertEqual(SelfUpdater.Failure.invalidSignature.localizedDescription, "Ed25519 签名校验失败，已中止更新")
    }

    // MARK: - 8. Install State: Retry, Ordering, Hand-Off Recovery, SIGTERM

    private func makeSignedUpdate() throws -> AvailableUpdate {
        let base = "https://github.com/fatoncn/nanoparrot/releases"
        let zip = "\(base)/download/v0.3.0/NanoParrot-v0.3.0-macos-universal.zip"
        return AvailableUpdate(
            version: SemVer(major: 0, minor: 3, patch: 0),
            url: try XCTUnwrap(URL(string: "\(base)/tag/v0.3.0")),
            archiveURL: try XCTUnwrap(URL(string: zip)),
            signatureURL: try XCTUnwrap(URL(string: "\(zip).sig"))
        )
    }

    @MainActor
    func testFailedInstallPublishesProgressInOrderThenFailureAndCanBeRetried() async throws {
        let update = try makeSignedUpdate()
        let attempts = LockedCounter()
        let lateProgress = LockedBox<UpdateInstallCoordinator.ProgressHandler>()
        var states: [UpdateUIState] = []
        let coordinator = UpdateInstallCoordinator(
            publish: { states.append($0) },
            install: { _, onProgress in
                attempts.increment()
                lateProgress.set(onProgress)
                for stage in [SelfUpdater.Stage.downloading, .verifying, .staging] { onProgress(stage) }
                throw SelfUpdater.Failure.targetDirectoryPermissionDenied("denied by system")
            }
        )

        for attempt in 1...10 {
            states.removeAll()
            var reported: SelfUpdater.Failure?
            let task = try XCTUnwrap(coordinator.start(update) { reported = $0 })
            XCTAssertTrue(coordinator.isUpdating)
            XCTAssertNil(coordinator.start(update) { _ in XCTFail("Concurrent install must be rejected") })
            await task.value

            let message = SelfUpdater.Failure.targetDirectoryPermissionDenied("denied by system").localizedDescription
            let expected: [UpdateUIState] = [
                .updating(SelfUpdater.Stage.downloading.statusText),
                .updating(SelfUpdater.Stage.downloading.statusText),
                .updating(SelfUpdater.Stage.verifying.statusText),
                .updating(SelfUpdater.Stage.staging.statusText),
                .failed(message, fallbackURL: update.url, retryUpdate: update)
            ]
            XCTAssertEqual(states, expected)
            XCTAssertEqual(reported, .targetDirectoryPermissionDenied("denied by system"))
            XCTAssertFalse(coordinator.isUpdating)
            XCTAssertEqual(attempts.value, attempt)

            // Progress arriving after the failure must be dropped.
            lateProgress.get()?(.restarting)
            await Task.yield()
            XCTAssertEqual(states, expected)
        }
    }

    @MainActor
    func testHandoffWithoutExitRecoversToRetryableStateAndLeavesNoRemnants() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let parentDir = try makeTempDir("handoff-parent")
        let installedApp = try createMockAppBundle(in: parentDir, shortVersion: "0.2.0", markerText: "installed")
        let srcDir = try makeTempDir("handoff-src")
        _ = try createMockAppBundle(in: srcDir, shortVersion: "0.3.0")
        let zipData = try zipDirectory(srcDir, to: try makeTempDir("handoff-zip").appendingPathComponent("a.zip"))
        let sigData = Data(try signArchive(zipData, with: key).utf8)
        let update = try makeSignedUpdate()

        // currentPID defaults to this test process, which stays alive like an app that refused to quit.
        let environment = SelfUpdater.ExecutionEnvironment(
            targetAppURL: installedApp,
            currentVersion: SemVer(major: 0, minor: 2, patch: 0),
            publicKeyBase64: key.publicKey.rawRepresentation.base64EncodedString(),
            downloader: { url, _ in url.pathExtension == "sig" ? sigData : zipData },
            terminateApp: {},
            openCommand: "/usr/bin/true",
            maxWaitTenths: 3
        )
        var states: [UpdateUIState] = []
        let coordinator = UpdateInstallCoordinator(
            publish: { states.append($0) },
            install: { update, onProgress in
                let handoff = try await SelfUpdater.performUpdate(update: update, environment: environment, onProgress: onProgress)
                await SelfUpdater.waitForHandoffToSettle(handoff)
            }
        )
        for _ in 1...2 {
            var reported: SelfUpdater.Failure?
            await coordinator.start(update) { reported = $0 }?.value
            XCTAssertEqual(reported, .appDidNotExit)
            XCTAssertFalse(coordinator.isUpdating)
            XCTAssertEqual(states.suffix(2), [
                .updating(SelfUpdater.Stage.restarting.statusText),
                .failed(SelfUpdater.Failure.appDidNotExit.localizedDescription, fallbackURL: update.url, retryUpdate: update)
            ])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: parentDir.path), ["NanoParrot.app"])
        }

        // A script that never gives up is killed at the deadline.
        let stuck = Process()
        stuck.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stuck.arguments = ["30"]
        try stuck.run()
        await SelfUpdater.waitForHandoffToSettle(stuck, timeout: 0.3)
        guard !stuck.isRunning else { return XCTFail("Stuck script must be killed and reaped on return") }
        XCTAssertEqual(stuck.terminationReason, .uncaughtSignal)
    }

    @MainActor
    func testSIGTERMIsHandledWhileFailureAlertIsOpen() throws {
        let update = try makeSignedUpdate()
        var signalReceived = false
        let source = MainRunLoop.onSIGTERM { signalReceived = true }
        defer {
            source.cancel()
            signal(SIGTERM, SIG_DFL)
        }

        var handledWhileOpen: Bool?
        let coordinator = UpdateInstallCoordinator(
            publish: { _ in },
            install: { _, _ in throw SelfUpdater.Failure.invalidSignature }
        )
        coordinator.start(update) { _ in
            MainRunLoop.present {
                // Stands in for NSAlert.runModal(): a nested main run loop that has not returned yet.
                kill(getpid(), SIGTERM)
                let deadline = Date().addingTimeInterval(3)
                while !signalReceived, Date() < deadline {
                    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
                }
                handledWhileOpen = signalReceived
            }
        }
        let deadline = Date().addingTimeInterval(10)
        while handledWhileOpen == nil, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(handledWhileOpen, true, "SIGTERM must be handled before the alert is dismissed")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    func set(_ value: Value) { lock.withLock { stored = value } }
    func get() -> Value? { lock.withLock { stored } }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?

    static func setHandler(_ block: @escaping (URLRequest) -> (HTTPURLResponse, Data)) {
        lock.lock()
        handler = block
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let block = Self.handler
        Self.lock.unlock()

        guard let block else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = block(request)
        if (300..<400).contains(response.statusCode),
           let location = response.value(forHTTPHeaderField: "Location"),
           let targetURL = URL(string: location) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: targetURL), redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !data.isEmpty {
            client?.urlProtocol(self, didLoad: data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
