import CryptoKit
import Darwin
import Foundation

public enum SelfUpdater {
    public static let releaseSigningPublicKeyBase64 = "gF25Wa6AhaBCfNtUYZQfdGji+FlWeuLOweDAbynUMsc="
    public static let expectedBundleIdentifier = "com.fatoncn.nanoparrot"
    public static let expectedAppName = "NanoParrot.app"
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

        public var isPermissionDenied: Bool {
            if case .targetDirectoryPermissionDenied = self { return true }
            return false
        }

        public var errorDescription: String? {
            switch self {
            case .notRunningInAppBundle:
                return "当前并非从 .app 应用包运行，无法自动更新"
            case .unreadableCurrentVersion:
                return "无法读取当前应用版本号，已跳过自动更新"
            case .missingReleaseAssets:
                return "当前 Release 缺少已签名安装包，无法自动更新"
            case .disallowedURL:
                return "下载地址未通过官方 HTTPS 域名白名单校验"
            case .downloadFailed:
                return "下载更新包失败，请检查网络连接"
            case .responseTooLarge:
                return "更新包体积超出安全上限"
            case .invalidPublicKey:
                return "内置验签公钥无效"
            case .invalidSignature:
                return "Ed25519 签名校验失败，已中止更新"
            case .stagingFailed:
                return "创建临时目录失败"
            case .extractFailed:
                return "解压更新包失败"
            case .invalidArchiveLayout:
                return "更新包结构异常，已拒绝安装"
            case .unsafeFileInBundle:
                return "更新包包含不受允许的符号链接或特殊文件"
            case .codesignVerificationFailed:
                return "新版本代码签名校验未通过"
            case .bundleIdentifierMismatch:
                return "新版本应用标识不匹配"
            case .prereleaseRejected:
                return "已拒绝安装预发布测试包"
            case .versionMismatch:
                return "新版本包内版本号与 Release 标签不一致"
            case .notNewerVersion:
                return "新版本不高于当前版本，已拒绝降级或重复安装"
            case .targetDirectoryPermissionDenied:
                return "无权写入当前应用所在目录，或被系统「App 管理」权限拦截"
            case .handoffLaunchFailed:
                return "启动替换重启脚本失败"
            }
        }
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
            throw Failure.stagingFailed(error.localizedDescription)
        }

        let archiveURL = stagingDir.appendingPathComponent("archive.zip")
        do {
            try archiveData.write(to: archiveURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        } catch {
            throw Failure.stagingFailed(error.localizedDescription)
        }

        let extractDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
        do {
            try fm.createDirectory(at: extractDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            throw Failure.stagingFailed(error.localizedDescription)
        }

        let dittoResult = try runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: ["-x", "-k", archiveURL.path, extractDir.path]
        )
        guard dittoResult.status == 0 else {
            throw Failure.extractFailed(dittoResult.stderr)
        }

        let topEntries: [URL]
        do {
            topEntries = try fm.contentsOfDirectory(at: extractDir, includingPropertiesForKeys: nil, options: [])
        } catch {
            throw Failure.invalidArchiveLayout(error.localizedDescription)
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

        guard let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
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
    }

    public static func verifyCodeSignature(of appURL: URL) throws {
        let result = try runProcess(
            executablePath: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", "--all-architectures", appURL.path]
        )
        guard result.status == 0 else {
            throw Failure.codesignVerificationFailed(result.stderr)
        }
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
                throw Failure.targetDirectoryPermissionDenied(error.localizedDescription)
            }
        }

        let copyResult = try runProcess(
            executablePath: "/usr/bin/ditto",
            arguments: [stagedAppURL.path, newAppURL.path]
        )
        guard copyResult.status == 0 else {
            try? fm.removeItem(at: newAppURL)
            throw Failure.targetDirectoryPermissionDenied(copyResult.stderr)
        }

        do {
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
            throw Failure.handoffLaunchFailed(error.localizedDescription)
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
            .appendingPathComponent("nanoparrot-update-\(UUID().uuidString)", isDirectory: true)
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

    // MARK: - Startup Leftover Bundle Cleanup

    public static func isProcessAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        if Darwin.kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    public static func trashOrRemoveItem(at url: URL) throws {
        do {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
        } catch {
            try FileManager.default.removeItem(at: url)
        }
    }

    @discardableResult
    public static func cleanupLeftoverBundles(
        near targetAppURL: URL,
        currentPID: pid_t = getpid(),
        isProcessAlive: (pid_t) -> Bool = SelfUpdater.isProcessAlive,
        trashOrRemove: (URL) throws -> Void = SelfUpdater.trashOrRemoveItem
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

    public static func scheduleStartupCleanup(bundle: Bundle = .main) {
        let appURL = bundle.bundleURL
        guard appURL.pathExtension.lowercased() == "app" else { return }
        DispatchQueue.global(qos: .utility).async {
            let cleaned = cleanupLeftoverBundles(near: appURL)
            if !cleaned.isEmpty {
                NSLog(
                    "module=NanoParrot component=self_updater operation=startup_cleanup status=succeeded removed=%d",
                    cleaned.count
                )
            }
        }
    }

    // MARK: - Subprocess Helper

    private struct ProcessOutput {
        let status: Int32
        let stderr: String
    }

    private static func runProcess(executablePath: String, arguments: [String]) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.environment = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory()
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            throw Failure.stagingFailed("\(executablePath): \(error.localizedDescription)")
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = String(data: errData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ProcessOutput(status: process.terminationStatus, stderr: stderr)
    }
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
            finish(with: .failure(SelfUpdater.Failure.downloadFailed(error.localizedDescription)))
        } else {
            finish(with: .success(payload))
        }
    }
}
