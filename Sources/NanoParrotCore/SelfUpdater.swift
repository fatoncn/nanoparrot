import CryptoKit
import Darwin
import Foundation
import Security

public enum SelfUpdater {
    public static let releaseSigningPublicKeyBase64 = "gF25Wa6AhaBCfNtUYZQfdGji+FlWeuLOweDAbynUMsc="
    public static let expectedBundleIdentifier = "com.fatoncn.nanoparrot"
    public static let expectedAppName = "NanoParrot.app"
    private static let expectedExecutableName = "NanoParrot"
    private static let stagingPrefix = "nanoparrot-update-"
    public static let maxArchiveBytes = 50 * 1024 * 1024
    public static let maxSignatureBytes = 4 * 1024

    public enum Stage: Equatable, Sendable {
        case downloading
        case verifying
        case staging
        case restarting

        public var statusText: String {
            switch self {
            case .downloading: return "正在下载并验签…"
            case .verifying: return "正在校验安装包…"
            case .staging: return "正在准备替换…"
            case .restarting: return "正在重启应用…"
            }
        }
    }

    public enum Failure: Error, Equatable, Sendable, LocalizedError {
        case notRunningInAppBundle
        case unreadableCurrentVersion
        case missingReleaseAssets
        case disallowedURL(String)
        case downloadFailed(String)
        case responseTooLarge(Int)
        case invalidPublicKey
        case invalidSignature
        case stagingFailed(String)
        case extractFailed(String)
        case invalidArchiveLayout(String)
        case unsafeFileInBundle(String)
        case codesignVerificationFailed(String)
        case bundleIdentifierMismatch(String)
        case prereleaseRejected(String)
        case versionMismatch(expected: SemVer, actual: SemVer?)
        case notNewerVersion(current: SemVer, candidate: SemVer)
        case targetDirectoryPermissionDenied(String)
        case handoffLaunchFailed(String)
        case processTimedOut(String)
        case appDidNotExit
        case unexpected(String)

        public var isPermissionDenied: Bool {
            if case .targetDirectoryPermissionDenied = self { return true }
            return false
        }

        /// User-facing summary followed by the sanitized underlying cause, e.g. "解压更新包失败：…".
        public var errorDescription: String? {
            let cause = detail.map(Self.sanitized) ?? ""
            return cause.isEmpty ? summary : "\(summary)：\(cause)"
        }

        private var summary: String {
            switch self {
            case .notRunningInAppBundle: return "当前并非从 .app 应用包运行，无法自动更新"
            case .unreadableCurrentVersion: return "无法读取当前应用版本号，已跳过自动更新"
            case .missingReleaseAssets: return "当前 Release 缺少已签名安装包，无法自动更新"
            case .disallowedURL: return "下载地址未通过官方 HTTPS 域名白名单校验"
            case .downloadFailed: return "下载更新包失败，请检查网络连接"
            case .responseTooLarge: return "更新包体积超出安全上限"
            case .invalidPublicKey: return "内置验签公钥无效"
            case .invalidSignature: return "Ed25519 签名校验失败，已中止更新"
            case .stagingFailed: return "创建临时目录失败"
            case .extractFailed: return "解压更新包失败"
            case .invalidArchiveLayout: return "更新包结构异常，已拒绝安装"
            case .unsafeFileInBundle: return "更新包包含不受允许的符号链接或特殊文件"
            case .codesignVerificationFailed: return "新版本代码签名校验未通过"
            case .bundleIdentifierMismatch: return "新版本应用标识不匹配"
            case .prereleaseRejected: return "已拒绝安装预发布测试包"
            case .versionMismatch: return "新版本包内版本号与 Release 标签不一致"
            case .notNewerVersion: return "新版本不高于当前版本，已拒绝降级或重复安装"
            case .targetDirectoryPermissionDenied: return "无权写入当前应用所在目录，或被系统「App 管理」权限拦截"
            case .handoffLaunchFailed: return "启动替换重启脚本失败"
            case .processTimedOut: return "系统工具执行超时，已中止更新"
            case .appDidNotExit: return "应用未能自动退出，更新未完成，请重试"
            case .unexpected: return "自动更新失败"
            }
        }

        private var detail: String? {
            switch self {
            case .notRunningInAppBundle, .unreadableCurrentVersion, .missingReleaseAssets,
                 .invalidPublicKey, .invalidSignature, .appDidNotExit:
                return nil
            case .disallowedURL(let raw):
                // Release asset URLs carry signed query tokens; only scheme and host are safe to show or log.
                guard let url = URLComponents(string: raw), let host = url.host else { return nil }
                return "\(url.scheme ?? "")://\(host)"
            case .responseTooLarge(let limit):
                return "上限 \(limit) 字节"
            case .versionMismatch(let expected, let actual):
                return "期望 v\(expected)，实际 \(actual.map { "v\($0)" } ?? "无法识别")"
            case .notNewerVersion(let current, let candidate):
                return "当前 v\(current)，候选 v\(candidate)"
            case .downloadFailed(let text), .stagingFailed(let text), .extractFailed(let text),
                 .invalidArchiveLayout(let text), .unsafeFileInBundle(let text),
                 .codesignVerificationFailed(let text), .bundleIdentifierMismatch(let text),
                 .prereleaseRejected(let text), .targetDirectoryPermissionDenied(let text),
                 .handoffLaunchFailed(let text), .processTimedOut(let text), .unexpected(let text):
                return text
            }
        }

        /// Single line, home directory collapsed to `~`, http(s) URLs reduced to `scheme://host`, bounded length.
        private static func sanitized(_ text: String) -> String {
            let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
                .replacingOccurrences(
                    of: #"(https?)://(?:[^\s/?#"<>]*@)?(\[[^\]\s]*\]|[^\s/?#:"<>]*)[^\s"<>]*"#,
                    with: "$1://$2",
                    options: [.regularExpression, .caseInsensitive]
                )
            return line.count > 300 ? line.prefix(300) + "…" : line
        }
    }

    /// Localized message plus domain/code of the error and its underlying cause, so logs identify the real system failure.
    public static func describe(_ error: Error) -> String {
        let ns = error as NSError
        var codes = "\(ns.domain) \(ns.code)"
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            codes += " ← \(underlying.domain) \(underlying.code)"
        }
        return "\(error.localizedDescription) [\(codes)]"
    }

    public struct ExecutionEnvironment: Sendable {
        public let targetAppURL: URL
        public let currentVersion: SemVer?
        public let currentPID: pid_t
        public let publicKeyBase64: String
        public let downloader: @Sendable (URL, Int) async throws -> Data
        public let terminateApp: @Sendable () async -> Void
        public let openCommand: String
        public let maxWaitTenths: Int

        public init(
            targetAppURL: URL,
            currentVersion: SemVer?,
            currentPID: pid_t = getpid(),
            publicKeyBase64: String = SelfUpdater.releaseSigningPublicKeyBase64,
            downloader: (@Sendable (URL, Int) async throws -> Data)? = nil,
            terminateApp: @escaping @Sendable () async -> Void,
            openCommand: String = "/usr/bin/open",
            maxWaitTenths: Int = 100
        ) {
            self.targetAppURL = targetAppURL
            self.currentVersion = currentVersion
            self.currentPID = currentPID
            self.publicKeyBase64 = publicKeyBase64
            self.downloader = downloader ?? { url, maxBytes in
                try await SelfUpdater.downloadData(from: url, maxBytes: maxBytes)
            }
            self.terminateApp = terminateApp
            self.openCommand = openCommand
            self.maxWaitTenths = maxWaitTenths
        }
    }

    public static func canSelfUpdate(bundle: Bundle = .main) -> Bool {
        guard bundle.bundleURL.pathExtension.lowercased() == "app",
              bundle.bundleIdentifier == expectedBundleIdentifier else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: bundle.bundlePath, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        return UpdateChecker.bundleVersion(bundle: bundle) != nil
    }

    // MARK: - Cryptographic Verification

    public static func decodePublicKey(
        base64: String = releaseSigningPublicKeyBase64
    ) throws -> Curve25519.Signing.PublicKey {
        let trimmed = base64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = Data(base64Encoded: trimmed),
              data.count == 32,
              data.contains(where: { $0 != 0 }) else {
            throw Failure.invalidPublicKey
        }
        do {
            return try Curve25519.Signing.PublicKey(rawRepresentation: data)
        } catch {
            throw Failure.invalidPublicKey
        }
    }

    public static func verifySignature(
        archiveData: Data,
        signatureBase64: String,
        publicKeyBase64: String = releaseSigningPublicKeyBase64
    ) throws {
        let publicKey = try decodePublicKey(base64: publicKeyBase64)
        let trimmedSig = signatureBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedSig.isEmpty,
              let sigData = Data(base64Encoded: trimmedSig),
              sigData.count == 64 else {
            throw Failure.invalidSignature
        }
        guard publicKey.isValidSignature(sigData, for: archiveData) else {
            throw Failure.invalidSignature
        }
    }

    // MARK: - Strict Credential-Free Ephemeral Download

    public static func makeEphemeralConfiguration(
        timeout: TimeInterval = 120,
        protocolClasses: [AnyClass]? = nil
    ) -> URLSessionConfiguration {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.httpCookieStorage = nil
        cfg.urlCredentialStorage = nil
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = min(30, timeout)
        cfg.timeoutIntervalForResource = timeout
        if let protocolClasses {
            cfg.protocolClasses = protocolClasses
        }
        return cfg
    }

    public static func downloadData(
        from url: URL,
        maxBytes: Int,
        timeout: TimeInterval = 120,
        protocolClasses: [AnyClass]? = nil
    ) async throws -> Data {
        guard let validURL = UpdateChecker.validatedDownloadURL(url) else {
            throw Failure.disallowedURL(url.absoluteString)
        }
        var request = URLRequest(url: validURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: min(30, timeout))
        request.setValue("NanoParrot/\(UpdateChecker.currentVersion().description)", forHTTPHeaderField: "User-Agent")
        return try await downloadData(
            request: request,
            maxBytes: maxBytes,
            timeout: timeout,
            protocolClasses: protocolClasses
        )
    }

    public static func downloadData(
        request: URLRequest,
        maxBytes: Int,
        timeout: TimeInterval = 120,
        protocolClasses: [AnyClass]? = nil
    ) async throws -> Data {
        guard let initialURL = request.url, UpdateChecker.validatedDownloadURL(initialURL) != nil else {
            throw Failure.disallowedURL(request.url?.absoluteString ?? "")
        }
        let cfg = makeEphemeralConfiguration(timeout: timeout, protocolClasses: protocolClasses)
        let delegate = StrictDownloadDelegate(maxBytes: maxBytes)
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, continuation: continuation)
            }
        } onCancel: {
            task.cancel()
        }
    }

    // MARK: - Unpack & Bundle Pre-Flight Validation (Steps 4-7)

    public static func extractAndValidateArchive(
        _ archiveData: Data,
        into stagingDir: URL,
        expectedVersion: SemVer,
        currentVersion: SemVer
    ) throws -> URL {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stagingDir.path)
        } catch {
            throw Failure.stagingFailed(describe(error))
        }

        let archiveURL = stagingDir.appendingPathComponent("archive.zip")
        do {
            try archiveData.write(to: archiveURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        } catch {
            throw Failure.stagingFailed(describe(error))
        }

        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.stagingFailed(describe(error))
        }

        let dittoResult = try runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: ["-x", "-k", archiveURL.path, extractDir.path],
            timeout: 30
        )
        guard dittoResult.status == 0 else {
            throw Failure.extractFailed(dittoResult.output)
        }

        let topEntries: [URL]
        do {
            topEntries = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw Failure.invalidArchiveLayout(describe(error))
        }

        guard topEntries.count == 1, topEntries[0].lastPathComponent == expectedAppName else {
            let names = topEntries.map(\.lastPathComponent).sorted().joined(separator: ", ")
            throw Failure.invalidArchiveLayout("expected only \(expectedAppName), got [\(names)]")
        }

        let appURL = topEntries[0]
        try validateBundleTree(at: appURL)
        try verifyCodeSignature(of: appURL)
        try validateBundleMetadata(at: appURL, expectedVersion: expectedVersion, currentVersion: currentVersion)
        return appURL
    }

    public static func validateBundleTree(at appURL: URL) throws {
        var rootStat = stat()
        guard lstat(appURL.path, &rootStat) == 0 else {
            throw Failure.invalidArchiveLayout("cannot lstat \(appURL.lastPathComponent)")
        }
        guard (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            throw Failure.unsafeFileInBundle(appURL.lastPathComponent)
        }

        // Without an error handler the enumerator silently skips unreadable subdirectories.
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: [],
            errorHandler: { _, error in
                enumerationError = error
                return false
            }
        ) else {
            throw Failure.invalidArchiveLayout("cannot enumerate extracted bundle")
        }

        for case let entryURL as URL in enumerator {
            var st = stat()
            guard lstat(entryURL.path, &st) == 0 else {
                throw Failure.unsafeFileInBundle(entryURL.lastPathComponent)
            }
            let fileType = st.st_mode & S_IFMT
            if fileType == S_IFLNK {
                throw Failure.unsafeFileInBundle("symlink: \(entryURL.lastPathComponent)")
            }
            if fileType != S_IFREG && fileType != S_IFDIR {
                throw Failure.unsafeFileInBundle("special file: \(entryURL.lastPathComponent)")
            }
            if let values = try? entryURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
               values.isSymbolicLink == true {
                throw Failure.unsafeFileInBundle("symlink: \(entryURL.lastPathComponent)")
            }
        }
        if let enumerationError {
            throw Failure.invalidArchiveLayout("cannot enumerate extracted bundle: \(describe(enumerationError))")
        }
    }

    public static func verifyCodeSignature(of appURL: URL) throws {
        let result = try runProcess(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "--all-architectures", appURL.path],
            timeout: 20
        )
        guard result.status == 0 else {
            throw Failure.codesignVerificationFailed(result.output)
        }
        try verifyHardenedRuntime(of: appURL.appendingPathComponent("Contents/MacOS/\(expectedExecutableName)"))
    }

    /// Requires hardened runtime and no `get-task-allow` on every slice of the main executable.
    /// Uses Security.framework because `/usr/bin/lipo` only works where Xcode command line tools are installed.
    static func verifyHardenedRuntime(of executableURL: URL) throws {
        for (cpuType, cpuSubtype) in try machOArchitectures(of: executableURL) {
            let label = "cputype \(cpuType)"
            var code: SecStaticCode?
            var status = SecStaticCodeCreateWithPathAndAttributes(
                executableURL as CFURL,
                [],
                [
                    kSecCodeAttributeArchitecture: cpuType,
                    kSecCodeAttributeSubarchitecture: cpuSubtype
                ] as CFDictionary,
                &code
            )
            guard status == errSecSuccess, let code else {
                throw Failure.codesignVerificationFailed("cannot open signature (\(label), OSStatus \(status))")
            }
            var rawInfo: CFDictionary?
            status = SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &rawInfo)
            guard status == errSecSuccess, let info = rawInfo as? [String: Any],
                  let flags = (info[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value else {
                throw Failure.codesignVerificationFailed("cannot read signing information (\(label), OSStatus \(status))")
            }
            guard SecCodeSignatureFlags(rawValue: flags).contains(.runtime) else {
                throw Failure.codesignVerificationFailed("missing hardened runtime (\(label))")
            }
            let entitlements = info[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
            guard entitlements != nil || info[kSecCodeInfoEntitlements as String] == nil else {
                throw Failure.codesignVerificationFailed("unreadable entitlements (\(label))")
            }
            let debugKeys = ["com.apple.security.get-task-allow", "get-task-allow"]
            guard !debugKeys.contains(where: { entitlements?[$0] != nil }) else {
                throw Failure.codesignVerificationFailed("get-task-allow entitlement present (\(label))")
            }
        }
    }

    /// Reads the thin or universal Mach-O header; anything unrecognized is rejected.
    private static func machOArchitectures(of url: URL) throws -> [(cpuType: Int32, cpuSubtype: Int32)] {
        let name = url.lastPathComponent
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw Failure.codesignVerificationFailed("missing main executable \(name)")
        }
        let header: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            header = try handle.read(upToCount: 4096) ?? Data()
        } catch {
            throw Failure.codesignVerificationFailed(describe(error))
        }
        func word(_ index: Int, bigEndian: Bool) -> UInt32? {
            let start = index * 4
            guard start + 4 <= header.count else { return nil }
            let bytes = header[start..<(start + 4)]
            return (bigEndian ? Array(bytes) : bytes.reversed()).reduce(0) { $0 << 8 | UInt32($1) }
        }

        var archs: [(cpuType: Int32, cpuSubtype: Int32)] = []
        if word(0, bigEndian: false) == MH_MAGIC_64 {
            if let type = word(1, bigEndian: false), let subtype = word(2, bigEndian: false) {
                archs.append((Int32(bitPattern: type), Int32(bitPattern: subtype & 0x00FF_FFFF)))
            }
        } else if let magic = word(0, bigEndian: true), magic == FAT_MAGIC || magic == FAT_MAGIC_64,
                  let count = word(1, bigEndian: true), (1...16).contains(count) {
            let stride = magic == FAT_MAGIC ? 5 : 8
            for index in 0..<Int(count) {
                guard let type = word(2 + index * stride, bigEndian: true),
                      let subtype = word(3 + index * stride, bigEndian: true) else {
                    throw Failure.codesignVerificationFailed("truncated Mach-O header in \(name)")
                }
                archs.append((Int32(bitPattern: type), Int32(bitPattern: subtype & 0x00FF_FFFF)))
            }
        }
        guard !archs.isEmpty else {
            throw Failure.codesignVerificationFailed("unrecognized Mach-O header in \(name)")
        }
        return archs
    }

    public static func validateBundleMetadata(
        at appURL: URL,
        expectedVersion: SemVer,
        currentVersion: SemVer
    ) throws {
        let plistURL = appURL.appendingPathComponent("Contents/Info.plist")
        let plistData: Data
        do {
            plistData = try Data(contentsOf: plistURL)
        } catch {
            throw Failure.invalidArchiveLayout("missing Contents/Info.plist")
        }
        guard let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            throw Failure.invalidArchiveLayout("malformed Contents/Info.plist")
        }

        let bundleID = plist["CFBundleIdentifier"] as? String ?? ""
        guard bundleID == expectedBundleIdentifier else {
            throw Failure.bundleIdentifierMismatch(bundleID)
        }

        // The hardened-runtime check covers this executable, so it must be the one the system launches.
        let executable = plist["CFBundleExecutable"] as? String ?? ""
        guard executable == expectedExecutableName else {
            throw Failure.invalidArchiveLayout("unexpected CFBundleExecutable: \(executable)")
        }

        if let displayVersion = plist["NanoParrotDisplayVersion"] {
            throw Failure.prereleaseRejected(String(describing: displayVersion))
        }

        let rawShortVersion = plist["CFBundleShortVersionString"] as? String ?? ""
        guard let candidateVersion = SemVer(rawShortVersion), candidateVersion == expectedVersion else {
            throw Failure.versionMismatch(expected: expectedVersion, actual: SemVer(rawShortVersion))
        }

        guard candidateVersion > currentVersion else {
            throw Failure.notNewerVersion(current: currentVersion, candidate: candidateVersion)
        }
    }

    // MARK: - Pre-Exit Same-Directory Staging (Step 8)

    public static func stageInTargetParentDirectory(
        stagedAppURL: URL,
        targetAppURL: URL,
        pid: pid_t = getpid()
    ) throws -> URL {
        let parentDir = targetAppURL.deletingLastPathComponent()
        let newAppURL = parentDir.appendingPathComponent(".\(expectedAppName).new.\(pid)", isDirectory: true)
        let fm = FileManager.default

        var st = stat()
        if lstat(newAppURL.path, &st) == 0 {
            do {
                try fm.removeItem(at: newAppURL)
            } catch {
                throw Failure.targetDirectoryPermissionDenied(describe(error))
            }
        }

        do {
            let copyResult = try runProcess(
                executablePath: "/usr/bin/ditto",
                arguments: [stagedAppURL.path, newAppURL.path],
                timeout: 30
            )
            guard copyResult.status == 0 else {
                throw Failure.targetDirectoryPermissionDenied(copyResult.output)
            }
            try verifyCodeSignature(of: newAppURL)
        } catch {
            try? fm.removeItem(at: newAppURL)
            throw error
        }

        return newAppURL
    }

    // MARK: - Detached Replacement Script (Step 9)

    public static func replacementScript(
        maxWaitTenths: Int = 100
    ) -> String {
        """
        old_pid="$1"
        target_app="$2"
        new_app="$3"
        old_app="$4"
        staging_dir="$5"
        open_cmd="${6:-/usr/bin/open}"
        i=0
        while /bin/kill -0 "$old_pid" 2>/dev/null; do
          if [ "$i" -ge \(maxWaitTenths) ]; then
            /bin/rm -rf "$new_app" "$staging_dir" 2>/dev/null || true
            exit 1
          fi
          /bin/sleep 0.1
          i=$((i + 1))
        done
        if [ -e "$old_app" ] || [ -L "$old_app" ]; then
          /bin/rm -rf "$old_app" 2>/dev/null || true
        fi
        if /bin/mv "$target_app" "$old_app" && /bin/mv "$new_app" "$target_app"; then
          /bin/rm -rf "$staging_dir" 2>/dev/null || true
          if "$open_cmd" -g "$target_app" 2>/dev/null; then
            exit 0
          fi
          /bin/sleep 0.5
          if "$open_cmd" -g "$target_app" 2>/dev/null; then
            exit 0
          fi
          err_msg="NanoParrot updater: relaunch failed after retry for $target_app; backup preserved at $old_app"
          printf '%s\\n' "$err_msg" >&2
          /usr/bin/logger -t NanoParrot.updater "$err_msg" 2>/dev/null || true
          exit 1
        else
          if [ -e "$old_app" ] && [ ! -e "$target_app" ]; then
            /bin/mv "$old_app" "$target_app" 2>/dev/null || true
          fi
          /bin/rm -rf "$new_app" "$staging_dir" 2>/dev/null || true
          "$open_cmd" -g "$target_app" 2>/dev/null || { /bin/sleep 0.5; "$open_cmd" -g "$target_app" 2>/dev/null || true; }
          exit 1
        fi
        """
    }

    @discardableResult
    public static func launchReplacementScript(
        oldPID: pid_t,
        targetAppURL: URL,
        newAppURL: URL,
        oldAppURL: URL,
        stagingDir: URL,
        openCommand: String = "/usr/bin/open",
        maxWaitTenths: Int = 100,
        standardError: Any? = nil
    ) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            replacementScript(maxWaitTenths: maxWaitTenths),
            "nanoparrot-updater",
            String(oldPID),
            targetAppURL.path,
            newAppURL.path,
            oldAppURL.path,
            stagingDir.path,
            openCommand
        ]
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory()
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = standardError ?? FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw Failure.handoffLaunchFailed(describe(error))
        }
        return process
    }

    // MARK: - Full 9-Step Update Orchestration

    @discardableResult
    public static func performUpdate(
        update: AvailableUpdate,
        environment: ExecutionEnvironment,
        onProgress: (@Sendable (Stage) -> Void)? = nil
    ) async throws -> Process {
        // Step 1: Confirm running inside a .app bundle with readable version & signed release assets
        guard environment.targetAppURL.pathExtension.lowercased() == "app" else {
            throw Failure.notRunningInAppBundle
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: environment.targetAppURL.path, isDirectory: &isDir),
              isDir.boolValue else {
            throw Failure.notRunningInAppBundle
        }
        guard let currentVersion = environment.currentVersion else {
            throw Failure.unreadableCurrentVersion
        }
        guard let archiveURL = update.archiveURL, let signatureURL = update.signatureURL else {
            throw Failure.missingReleaseAssets
        }
        guard let validArchiveURL = UpdateChecker.validatedDownloadURL(archiveURL) else {
            throw Failure.disallowedURL(archiveURL.absoluteString)
        }
        guard let validSignatureURL = UpdateChecker.validatedDownloadURL(signatureURL) else {
            throw Failure.disallowedURL(signatureURL.absoluteString)
        }

        // Step 2: Credential-free ephemeral download into memory
        onProgress?(.downloading)
        let sigData = try await environment.downloader(validSignatureURL, maxSignatureBytes)
        guard sigData.count <= maxSignatureBytes,
              let sigString = String(data: sigData, encoding: .utf8) else {
            throw Failure.invalidSignature
        }
        let zipData = try await environment.downloader(validArchiveURL, maxArchiveBytes)
        guard zipData.count <= maxArchiveBytes else {
            throw Failure.responseTooLarge(maxArchiveBytes)
        }

        // Step 3: Verify Ed25519 signature over raw .zip bytes BEFORE unpacking
        onProgress?(.verifying)
        try verifySignature(
            archiveData: zipData,
            signatureBase64: sigString,
            publicKeyBase64: environment.publicKeyBase64
        )

        // Steps 4-7: Extract into 0700 staging dir & validate layout, symlinks, codesign, Info.plist
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)", isDirectory: true)
        var handedOff = false
        var stagedTargetNewURL: URL?
        defer {
            if !handedOff {
                if let stagedTargetNewURL {
                    try? FileManager.default.removeItem(at: stagedTargetNewURL)
                }
                try? FileManager.default.removeItem(at: stagingDir)
            }
        }

        let stagedAppURL = try extractAndValidateArchive(
            zipData,
            into: stagingDir,
            expectedVersion: update.version,
            currentVersion: currentVersion
        )

        // Step 8: Stage into target parent directory BEFORE terminating current app
        onProgress?(.staging)
        let newAppURL = try stageInTargetParentDirectory(
            stagedAppURL: stagedAppURL,
            targetAppURL: environment.targetAppURL,
            pid: environment.currentPID
        )
        stagedTargetNewURL = newAppURL

        // Step 9: Launch detached replacement script with minimal clean env, then terminate gracefully
        onProgress?(.restarting)
        let parentDir = environment.targetAppURL.deletingLastPathComponent()
        let oldAppURL = parentDir.appendingPathComponent(
            ".\(expectedAppName).old.\(environment.currentPID)",
            isDirectory: true
        )
        let process = try launchReplacementScript(
            oldPID: environment.currentPID,
            targetAppURL: environment.targetAppURL,
            newAppURL: newAppURL,
            oldAppURL: oldAppURL,
            stagingDir: stagingDir,
            openCommand: environment.openCommand,
            maxWaitTenths: environment.maxWaitTenths
        )
        handedOff = true
        NSLog(
            "module=NanoParrot component=self_updater operation=handoff status=succeeded target_version=%@",
            update.version.description
        )
        await environment.terminateApp()
        return process
    }

    /// Call after `performUpdate` returns. If the app is still alive, waits for the replacement script to give up
    /// (it stops on its own after `maxWaitTenths`), killing it past `timeout` so that a retry never races with it.
    public static func waitForHandoffToSettle(_ process: Process, timeout: TimeInterval = 20) async {
        func waitForExit(upTo limit: TimeInterval) async {
            let deadline = ProcessInfo.processInfo.systemUptime + limit
            while process.isRunning, ProcessInfo.processInfo.systemUptime < deadline {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        await waitForExit(upTo: timeout)
        // Safe to kill: the script only touches the installed app once this process is gone.
        if process.isRunning {
            Darwin.kill(process.processIdentifier, SIGKILL)
            await waitForExit(upTo: 2)
        }
    }

    // MARK: - Startup Leftover Bundle Cleanup

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    public static func trashOrRemoveItem(
        at url: URL,
        trashItem: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) throws {
        do {
            try trashItem(url)
        } catch {
            try FileManager.default.removeItem(at: url)
        }
    }

    @discardableResult
    public static func cleanupLeftoverBundles(
        near targetAppURL: URL,
        currentPID: pid_t = getpid(),
        isProcessAlive: (pid_t) -> Bool = SelfUpdater.isProcessAlive,
        trashOrRemove: (URL) throws -> Void = { try SelfUpdater.trashOrRemoveItem(at: $0) }
    ) -> [URL] {
        guard targetAppURL.pathExtension.lowercased() == "app" else { return [] }
        let parentDir = targetAppURL.deletingLastPathComponent()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: parentDir,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return []
        }

        let oldPrefix = ".\(expectedAppName).old."
        let newPrefix = ".\(expectedAppName).new."
        var cleaned: [URL] = []

        for entry in entries {
            let name = entry.lastPathComponent
            let shouldRemove: Bool
            if name.hasPrefix(oldPrefix) {
                let suffix = name.dropFirst(oldPrefix.count)
                if let pid = parsePositiveASCIIPID(suffix), pid != currentPID {
                    shouldRemove = isOwnedUpdaterRemnant(at: entry, isNewStaging: false)
                } else {
                    shouldRemove = false
                }
            } else if name.hasPrefix(newPrefix) {
                let suffix = name.dropFirst(newPrefix.count)
                if let pid = parsePositiveASCIIPID(suffix), pid != currentPID, !isProcessAlive(pid) {
                    shouldRemove = isOwnedUpdaterRemnant(at: entry, isNewStaging: true)
                } else {
                    shouldRemove = false
                }
            } else {
                shouldRemove = false
            }

            if shouldRemove {
                do {
                    try trashOrRemove(entry)
                    cleaned.append(entry)
                } catch {
                    NSLog(
                        "module=NanoParrot component=self_updater operation=startup_cleanup status=warning item=%@ error=%@",
                        name,
                        error.localizedDescription
                    )
                }
            }
        }
        return cleaned
    }

    private static func parsePositiveASCIIPID(_ raw: Substring) -> pid_t? {
        guard !raw.isEmpty,
              let first = raw.first, first >= "1" && first <= "9",
              raw.allSatisfy({ $0 >= "0" && $0 <= "9" }),
              let pid = pid_t(raw), pid > 0 else {
            return nil
        }
        return pid
    }

    private static func isOwnedUpdaterRemnant(at url: URL, isNewStaging: Bool) -> Bool {
        var rootStat = stat()
        guard lstat(url.path, &rootStat) == 0,
              (rootStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }

        let contentsURL = url.appendingPathComponent("Contents", isDirectory: true)
        var contentsStat = stat()
        guard lstat(contentsURL.path, &contentsStat) == 0,
              (contentsStat.st_mode & S_IFMT) == S_IFDIR else {
            return false
        }

        let plistURL = contentsURL.appendingPathComponent("Info.plist")
        var plistStat = stat()
        if lstat(plistURL.path, &plistStat) == 0 {
            guard (plistStat.st_mode & S_IFMT) == S_IFREG,
                  let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  (plist["CFBundleIdentifier"] as? String) == expectedBundleIdentifier else {
                return false
            }
            return true
        }

        guard isNewStaging,
              let topEntries = try? FileManager.default.contentsOfDirectory(
                  at: url,
                  includingPropertiesForKeys: nil,
                  options: []
              ),
              topEntries.count == 1,
              topEntries[0].lastPathComponent == "Contents" else {
            return false
        }
        return true
    }

    /// Removes `nanoparrot-update-<UUID>` staging directories orphaned by a crash. Only real directories owned by the
    /// current user and untouched for over `maxAge` qualify, so an update in progress is never affected.
    @discardableResult
    public static func cleanupOrphanedStagingDirectories(
        in temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        now: Date = Date(),
        maxAge: TimeInterval = 3600
    ) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: temporaryDirectory.path) else { return [] }
        var cleaned: [URL] = []
        for name in names where name.hasPrefix(stagingPrefix) {
            guard UUID(uuidString: String(name.dropFirst(stagingPrefix.count))) != nil else { continue }
            let url = temporaryDirectory.appendingPathComponent(name, isDirectory: true)
            var st = stat()
            guard lstat(url.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid(),
                  now.timeIntervalSince1970 - TimeInterval(st.st_mtimespec.tv_sec) > maxAge else { continue }
            do {
                try fm.removeItem(at: url)
                cleaned.append(url)
            } catch {
                NSLog(
                    "module=NanoParrot component=self_updater operation=staging_cleanup status=warning item=%@ error=%@",
                    name,
                    describe(error)
                )
            }
        }
        return cleaned
    }

    public static func scheduleStartupCleanup(bundle: Bundle = .main) {
        let appURL = bundle.bundleURL
        guard appURL.pathExtension.lowercased() == "app" else { return }
        DispatchQueue.global(qos: .utility).async {
            let cleaned = cleanupLeftoverBundles(near: appURL) + cleanupOrphanedStagingDirectories()
            if !cleaned.isEmpty {
                NSLog(
                    "module=NanoParrot component=self_updater operation=startup_cleanup status=succeeded removed=%d",
                    cleaned.count
                )
            }
        }
    }

    // MARK: - Subprocess Helper

    struct ProcessOutput {
        let status: Int32
        let output: String
    }

    /// Runs a system tool with combined stdout/stderr. Past `timeout` the child is killed, reaped, and reported as a failure.
    static func runProcess(executablePath: String, arguments: [String], timeout: TimeInterval) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory()
        ]
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            throw Failure.unexpected("\(executablePath): \(describe(error))")
        }

        // Drain concurrently so a chatty child cannot block on a full pipe.
        let output = LockedData()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            output.set((try? pipe.fileHandleForReading.readToEnd()) ?? Data())
            drained.signal()
        }

        // Draining gets its own grace period: a child that exits just before the deadline has not timed out.
        guard exited.wait(timeout: .now() + timeout) == .success, drained.wait(timeout: .now() + 2) == .success else {
            if process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 2)
            }
            let tool = (executablePath as NSString).lastPathComponent
            throw Failure.processTimedOut("\(tool) 超过 \(Int(timeout)) 秒未完成")
        }
        let text = String(decoding: output.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ProcessOutput(status: process.terminationStatus, output: text)
    }
}

private final class LockedData: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func set(_ value: Data) { lock.withLock { data = value } }
    func get() -> Data { lock.withLock { data } }
}

private final class StrictDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let maxRedirects = 10
    private let lock = NSLock()
    private var buffer = Data()
    private var redirectCount = 0
    private var finished = false
    private var failure: SelfUpdater.Failure?
    private var continuation: CheckedContinuation<Data, Error>?

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<Data, Error>) {
        lock.lock()
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    private func finish(with result: Result<Data, Error>) {
        lock.lock()
        guard !finished, let cont = continuation else {
            lock.unlock()
            return
        }
        finished = true
        continuation = nil
        lock.unlock()
        cont.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        let count = redirectCount
        redirectCount += 1
        lock.unlock()

        guard count < maxRedirects,
              let nextURL = request.url,
              UpdateChecker.validatedDownloadURL(nextURL) != nil else {
            let bad = request.url?.absoluteString ?? ""
            lock.lock()
            if failure == nil { failure = .disallowedURL(bad) }
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            finish(with: .failure(SelfUpdater.Failure.disallowedURL(bad)))
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            let err = SelfUpdater.Failure.downloadFailed("non-HTTP response")
            lock.lock()
            if failure == nil { failure = err }
            lock.unlock()
            completionHandler(.cancel)
            finish(with: .failure(err))
            return
        }
        if let finalURL = http.url, UpdateChecker.validatedDownloadURL(finalURL) == nil {
            let err = SelfUpdater.Failure.disallowedURL(finalURL.absoluteString)
            lock.lock()
            if failure == nil { failure = err }
            lock.unlock()
            completionHandler(.cancel)
            finish(with: .failure(err))
            return
        }
        guard http.statusCode == 200 else {
            let err = SelfUpdater.Failure.downloadFailed("HTTP \(http.statusCode)")
            lock.lock()
            if failure == nil { failure = err }
            lock.unlock()
            completionHandler(.cancel)
            finish(with: .failure(err))
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            let err = SelfUpdater.Failure.responseTooLarge(maxBytes)
            lock.lock()
            if failure == nil { failure = err }
            lock.unlock()
            completionHandler(.cancel)
            finish(with: .failure(err))
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maxBytes {
            let err = SelfUpdater.Failure.responseTooLarge(maxBytes)
            if failure == nil { failure = err }
            lock.unlock()
            dataTask.cancel()
            finish(with: .failure(err))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let recordedFailure = failure
        let payload = buffer
        lock.unlock()

        if let recordedFailure {
            finish(with: .failure(recordedFailure))
        } else if let error {
            finish(with: .failure(SelfUpdater.Failure.downloadFailed(SelfUpdater.describe(error))))
        } else {
            finish(with: .success(payload))
        }
    }
}
