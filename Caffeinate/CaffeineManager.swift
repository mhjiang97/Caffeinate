import AppKit
import LocalAuthentication
import Security
import SwiftUI

enum CaffeineMode: String, CaseIterable, Identifiable {
    case idle
    case display
    case system
    case lid

    var id: Self { self }

    var title: String {
        switch self {
        case .idle: return "Prevent Idle Sleep"
        case .display: return "Prevent Display Sleep"
        case .system: return "Prevent System Sleep"
        case .lid: return "Prevent Lid-Close Sleep"
        }
    }

    var flag: String? {
        switch self {
        case .idle: return "-i"
        case .display: return "-d"
        case .system: return "-s"
        case .lid: return nil
        }
    }

    var icon: String {
        switch self {
        case .idle: return "moon.zzz"
        case .display: return "display"
        case .system: return "lock.slash"
        case .lid: return "laptopcomputer"
        }
    }

    var subtitle: String {
        switch self {
        case .idle: return "Keeps the Mac awake; display may sleep"
        case .display: return "Keeps the display on"
        case .system: return "Prevents system sleep (AC power only)"
        case .lid: return "Keeps the Mac awake with lid closed"
        }
    }

    var tint: Color {
        switch self {
        case .idle: return .blue
        case .display: return .orange
        case .system: return .red
        case .lid: return .purple
        }
    }
}

@MainActor
@Observable
final class CaffeineManager {
    private static let sudoersPath = "/private/etc/sudoers.d/caffeinate"
    private static let sleepDisabledDefaultsKey = "sleepDisabledByCaffeinate"

    private(set) var isActive = false
    private(set) var timeRemaining: Int?
    private(set) var hasLidPermission = FileManager.default.fileExists(atPath: sudoersPath)
    private(set) var isAuthorizing = false

    var modes: Set<CaffeineMode> {
        didSet { UserDefaults.standard.set(modes.map(\.rawValue), forKey: "modes") }
    }

    var timerDuration: Int? {
        didSet { UserDefaults.standard.set(timerDuration ?? 0, forKey: "timerDuration") }
    }

    /// The highest-priority selected mode, in declaration order.
    var primaryMode: CaffeineMode? {
        CaffeineMode.allCases.first(where: modes.contains)
    }

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private var sleepDisabledActive = false
    @ObservationIgnored private var guardProcess: Process?
    @ObservationIgnored private var guardPipe: Pipe?
    @ObservationIgnored private var terminationObserver: NSObjectProtocol?

    init() {
        let defaults = UserDefaults.standard
        let storedModes = (defaults.stringArray(forKey: "modes") ?? []).compactMap(CaffeineMode.init(rawValue:))
        modes = storedModes.isEmpty ? [.idle, .display] : Set(storedModes)
        let storedDuration = defaults.integer(forKey: "timerDuration")
        timerDuration = storedDuration > 0 ? storedDuration : nil

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stop()
            }
        }

        if defaults.bool(forKey: Self.sleepDisabledDefaultsKey) {
            _ = Self.runSudoPmset(disableSleep: false)
            defaults.set(false, forKey: Self.sleepDisabledDefaultsKey)
        }

        if defaults.bool(forKey: "activateOnLaunch") {
            start()
        }
    }

    func refreshLidPermission() {
        hasLidPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
    }

    func installLidPermission() async -> Bool {
        guard !isAuthorizing else { return false }
        isAuthorizing = true
        defer {
            isAuthorizing = false
            refreshLidPermission()
        }

        let uid = getuid()
        let script = """
        /bin/mkdir -p /private/etc/sudoers.d || exit 1
        /usr/sbin/chown root:wheel /private/etc/sudoers.d || exit 1
        /bin/chmod 0755 /private/etc/sudoers.d || exit 1
        tmp=$(/usr/bin/mktemp /private/etc/sudoers.d/.caffeinate.XXXXXX) || exit 1
        /usr/bin/printf '%s\\n' '%admin, #\(uid) ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1' > "$tmp" || { /bin/rm -f "$tmp"; exit 1; }
        /usr/sbin/chown root:wheel "$tmp" || { /bin/rm -f "$tmp"; exit 1; }
        /bin/chmod 0440 "$tmp" || { /bin/rm -f "$tmp"; exit 1; }
        if /usr/sbin/visudo -cf "$tmp" >/dev/null 2>&1; then
            /bin/mv -f "$tmp" /private/etc/sudoers.d/caffeinate
        else
            /bin/rm -f "$tmp"
            exit 1
        fi
        """
        let ok = await Self.runAdminShellScript(
            script,
            prompt: "Allow Caffeinate to toggle closed-lid sleep without asking each time.\n\n"
        )
        return ok && FileManager.default.fileExists(atPath: Self.sudoersPath)
    }

    func revokeLidPermission() async -> Bool {
        guard !isAuthorizing else { return false }
        if isActive, modes.contains(.lid) {
            stop()
        }
        if modes.contains(.lid) {
            var updated = modes
            updated.remove(.lid)
            if updated.isEmpty { updated.insert(.idle) }
            modes = updated
        }

        isAuthorizing = true
        defer {
            isAuthorizing = false
            refreshLidPermission()
        }

        let ok = await Self.runAdminShellScript(
            "/usr/bin/pmset -a disablesleep 0; /bin/rm -f /private/etc/sudoers.d/caffeinate",
            prompt: "Remove Caffeinate's closed-lid sleep permission.\n\n"
        )
        if ok {
            UserDefaults.standard.set(false, forKey: Self.sleepDisabledDefaultsKey)
        }
        return !FileManager.default.fileExists(atPath: Self.sudoersPath)
    }

    func toggle() {
        isActive ? stop() : start()
    }

    func start() {
        stop()

        if modes.contains(.lid), !enableLidSleepPrevention() {
            refreshLidPermission()
            Task {
                if await installLidPermission() {
                    start()
                }
            }
            return
        }

        var args = CaffeineMode.allCases.filter(modes.contains).compactMap(\.flag)
        if args.isEmpty { args = ["-i"] }
        // Tie caffeinate's lifetime to ours so it never outlives a quit or crash.
        args += ["-w", "\(ProcessInfo.processInfo.processIdentifier)"]
        if let timerDuration {
            args += ["-t", "\(timerDuration)"]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = args
        let id = ObjectIdentifier(p)
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor [weak self] in
                // Ignore late notifications from a process that was already replaced or stopped.
                guard let self, let current = self.process, ObjectIdentifier(current) == id else { return }
                self.stop()
            }
        }

        do {
            try p.run()
        } catch {
            disableLidSleepPrevention()
            return
        }

        process = p
        isActive = true

        if let timerDuration {
            let end = Date.now.addingTimeInterval(TimeInterval(timerDuration))
            timeRemaining = timerDuration
            countdown = Task { [weak self] in
                while true {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled, let self else { return }
                    // Derive from the end date so the countdown doesn't drift.
                    let remaining = Int(end.timeIntervalSinceNow.rounded(.up))
                    if remaining > 0 {
                        self.timeRemaining = remaining
                    } else {
                        self.stop()
                        return
                    }
                }
            }
        }
    }

    func stop() {
        countdown?.cancel()
        countdown = nil
        timeRemaining = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        disableLidSleepPrevention()
        isActive = false
    }

    private func enableLidSleepPrevention() -> Bool {
        UserDefaults.standard.set(true, forKey: Self.sleepDisabledDefaultsKey)
        guard Self.runSudoPmset(disableSleep: true) else {
            UserDefaults.standard.set(false, forKey: Self.sleepDisabledDefaultsKey)
            return false
        }
        sleepDisabledActive = true
        startCrashGuard()
        return true
    }

    private func disableLidSleepPrevention() {
        if let gp = guardProcess {
            if gp.isRunning {
                kill(gp.processIdentifier, SIGKILL)
                gp.waitUntilExit()
            }
            guardProcess = nil
        }
        try? guardPipe?.fileHandleForWriting.close()
        guardPipe = nil

        if sleepDisabledActive {
            sleepDisabledActive = false
            _ = Self.runSudoPmset(disableSleep: false)
            UserDefaults.standard.set(false, forKey: Self.sleepDisabledDefaultsKey)
        }
    }

    private func startCrashGuard() {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)

        let gp = Process()
        gp.executableURL = URL(fileURLWithPath: "/bin/sh")
        gp.arguments = ["-c", "read _; /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0 >/dev/null 2>&1"]
        gp.standardInput = pipe.fileHandleForReading

        do {
            try gp.run()
            try? pipe.fileHandleForReading.close()
            guardPipe = pipe
            guardProcess = gp
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
    }

    private static func runSudoPmset(disableSleep: Bool) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        p.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disableSleep ? "1" : "0"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runAdminShellScript(_ script: String, prompt: String) async -> Bool {
        NSApp.activate()

        if isSudoTouchIDEnabled, LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometricsOrCompanion, error: nil) {
            let result = await runSudoWithTouchID(script)
            if result.succeeded { return true }
            if !result.notInSudoers { return false }
        }

        return await Task.detached {
            executeWithAuthorizationServices(script: script, prompt: prompt)
        }.value
    }

    private nonisolated static var isSudoTouchIDEnabled: Bool {
        for path in ["/etc/pam.d/sudo_local", "/etc/pam.d/sudo"] {
            guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
            for line in contents.split(whereSeparator: \.isNewline) {
                let trimmed = line.drop(while: \.isWhitespace)
                if !trimmed.hasPrefix("#"), trimmed.contains("pam_tid.so") {
                    return true
                }
            }
        }
        return false
    }

    private static func runSudoWithTouchID(_ script: String) async -> (succeeded: Bool, notInSudoers: Bool) {
        await withCheckedContinuation { continuation in
            let p = Process()
            let errPipe = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            p.arguments = ["-k", "-S", "/bin/sh", "-c", script]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            p.standardError = errPipe
            p.terminationHandler = { proc in
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(data: errData, encoding: .utf8) ?? ""
                continuation.resume(returning: (proc.terminationStatus == 0, errText.contains("sudoers")))
            }
            do {
                try p.run()
            } catch {
                continuation.resume(returning: (false, false))
            }
        }
    }

    private nonisolated static func executeWithAuthorizationServices(script: String, prompt: String) -> Bool {
        typealias AEWPFunc = @convention(c) (
            AuthorizationRef,
            UnsafePointer<CChar>,
            AuthorizationFlags,
            UnsafePointer<UnsafeMutablePointer<CChar>?>,
            UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?
        ) -> OSStatus

        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else {
            return false
        }
        let executeWithPrivileges = unsafeBitCast(sym, to: AEWPFunc.self)

        var authRef: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &authRef) == errAuthorizationSuccess, let authRef else {
            return false
        }
        defer { AuthorizationFree(authRef, [.destroyRights]) }

        let shPath = "/bin/sh"
        let copyStatus = kAuthorizationRightExecute.withCString { rightName in
            shPath.withCString { shCStr in
                kAuthorizationEnvironmentPrompt.withCString { promptTag in
                    prompt.withCString { promptCStr in
                        var rightItem = AuthorizationItem(
                            name: rightName,
                            valueLength: strlen(shCStr),
                            value: UnsafeMutableRawPointer(mutating: shCStr),
                            flags: 0
                        )
                        var envItem = AuthorizationItem(
                            name: promptTag,
                            valueLength: strlen(promptCStr),
                            value: UnsafeMutableRawPointer(mutating: promptCStr),
                            flags: 0
                        )
                        return withUnsafeMutablePointer(to: &rightItem) { rightPtr in
                            withUnsafeMutablePointer(to: &envItem) { envPtr in
                                var rights = AuthorizationRights(count: 1, items: rightPtr)
                                var env = AuthorizationEnvironment(count: 1, items: envPtr)
                                return AuthorizationCopyRights(
                                    authRef,
                                    &rights,
                                    &env,
                                    [.interactionAllowed, .extendRights, .preAuthorize],
                                    nil
                                )
                            }
                        }
                    }
                }
            }
        }
        guard copyStatus == errAuthorizationSuccess else { return false }

        let sentinel = "__CAFFEINATE_AUTH_OK__"
        let wrappedScript = "(\(script)) && /bin/echo \(sentinel)"
        guard let cFlag = strdup("-c"), let cScript = strdup(wrappedScript) else { return false }
        defer {
            free(cFlag)
            free(cScript)
        }

        var args: [UnsafeMutablePointer<CChar>?] = [cFlag, cScript, nil]
        var commPipe: UnsafeMutablePointer<FILE>?
        let execStatus = shPath.withCString { shCStr in
            args.withUnsafeMutableBufferPointer { buf in
                executeWithPrivileges(authRef, shCStr, [], buf.baseAddress!, &commPipe)
            }
        }
        guard execStatus == errAuthorizationSuccess, let commPipe else { return false }
        defer { fclose(commPipe) }

        var output = ""
        var buffer = [CChar](repeating: 0, count: 256)
        while fgets(&buffer, Int32(buffer.count), commPipe) != nil {
            let chunk = buffer.withUnsafeBufferPointer { ptr in
                String(cString: ptr.baseAddress!)
            }
            output.append(chunk)
        }
        return output.contains(sentinel)
    }
}
