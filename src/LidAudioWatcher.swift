// LidAudioWatcher.swift — event-driven lid-state EQ switcher for macOS
//
// Replaces the old 1-second polling loop (lid-audio.sh). It sleeps in the run
// loop and only wakes up when something actually changes:
//
//   * IOKit general-interest notification on IOPMrootDomain  -> lid (clamshell)
//     state changes, sleep/wake, power-source changes
//   * Core Audio property listeners on the system object     -> default output
//     device changes, device list changes (BlackHole loaded, headphones plug)
//   * NSWorkspace notifications                              -> SystemEQ for Mac
//     launched / terminated, display sleep/wake, screen reconfiguration
//
// Behaviour (identical to the polling watcher):
//   Lid closed -> make sure SystemEQ for Mac is running with the closed-lid EQ
//                 curve. The app (BlackHole backend) claims "BlackHole 2ch" as
//                 default output and renders EQ -> physical output. Right after
//                 it claims BlackHole the watcher points the default output at
//                 the built-in speakers once, which makes the app re-route its
//                 physical output to the built-in speakers (its own automatic
//                 choice can otherwise be an HDMI display).
//   Lid open   -> quit SystemEQ (it hands the default output back); if
//                 BlackHole is still the default output, switch back to speakers.
//   External output (AirPods, headphones, HDMI, DAC) -> never redirected and
//                 never EQ'd: quit/keep-off SystemEQ.
//
// Usage:
//   lid-audio-watcher            run the watcher (what launchd runs)
//   lid-audio-watcher --once     evaluate the current state once and exit
//   lid-audio-watcher --status   print diagnostics and exit
//
// Testing hook: LID_AUDIO_TEST_LID=Yes|No overrides the IOKit lid reading.

import Foundation
import AppKit
import CoreAudio
import IOKit
import IOKit.ps

private func audioAddress(
    _ selector: AudioObjectPropertySelector,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain
) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
}

final class LidAudioWatcher {
    // MARK: - Configuration
    static let eqAppName = "SystemEQ for Mac"
    static let eqAppBundleID = "com.denzam.SystemEQ"
    static let closedDeviceName = "BlackHole 2ch"
    static let launchAgentLabel = "local.lid.audio"
    static let logMaxBytes = 262_144
    static let launchBackoff: TimeInterval = 5.0
    static let steerGrace: TimeInterval = 2.0
    static let followUpDelay: TimeInterval = 1.5
    static let quitFallbackDelay: TimeInterval = 4.0
    static let steerFallbackDelay: TimeInterval = 3.0
    static let idleAppRestartDelay: TimeInterval = 4.0

    // MARK: - Paths
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private var stateDir: URL { home.appendingPathComponent("Library/Application Support/lid-audio", isDirectory: true) }
    private var stateFile: URL { stateDir.appendingPathComponent("state") }
    private var logFile: URL { home.appendingPathComponent("Library/Logs/lid-audio.log") }
    private var diagnosticsFile: URL {
        home.appendingPathComponent("Library/Application Support/SystemEQ for Mac/diagnostics-session.json")
    }

    // MARK: - Notification plumbing (retained for the lifetime of the process)
    private var rootDomain: io_service_t = 0
    private var notifyPort: IONotificationPortRef?
    private var interestNotifier: io_object_t = 0
    private var powerSource: CFRunLoopSource?
    private var defaultOutputListener: AudioObjectPropertyListenerBlock?
    private var deviceListListener: AudioObjectPropertyListenerBlock?
    private var signalSources: [DispatchSourceSignal] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var defaultCenterObserver: NSObjectProtocol?

    // MARK: - State machine (main thread only)
    private var lastSnapshot = ""
    private var steeredPID: pid_t = 0
    private var steerTime = Date.distantPast
    private var quitRequestedPID: pid_t = 0
    private var lastLaunchTime = Date.distantPast
    private var followUpWork: DispatchWorkItem?
    private var postSteerWork: DispatchWorkItem?
    private var launchRetryWork: DispatchWorkItem?
    private var quitFallbackWork: DispatchWorkItem?
    private var missingSpeakersLogged = false
    private var missingBlackHoleLogged = false
    /// Set when the user has chosen an external output (AirPods, headphones,
    /// HDMI, DAC, ...) while the lid is closed. While set, the watcher does not
    /// launch or steer SystemEQ, so the external device stays as the default
    /// output. Cleared when the lid opens, or when the user returns to the
    /// built-in speakers after the external device was in use.
    private var externalOutputActive = false
    /// The external device the user chose right before we quit SystemEQ. When
    /// SystemEQ quits it restores the built-in speakers as the default output;
    /// once it has exited we switch back to this device so the user's first
    /// selection sticks.
    private var externalDesiredID: AudioDeviceID?
    private var externalDesiredName = ""
    /// Output devices seen on the previous evaluation. Used to detect a freshly
    /// connected device (e.g. Bluetooth earbuds) appearing in the device list.
    private var knownOutputIDs: Set<AudioDeviceID>?
    /// The user's listening level to re-apply to BlackHole right before steering
    /// SystemEQ back to the built-in speakers. SystemEQ resets BlackHole's
    /// "virtual volume" to 100% (max) on every launch and forces the physical
    /// speakers to unity, so without this the first thing heard after re-arming
    /// is full blast. Captured from the speakers before a normal launch, or from
    /// BlackHole when leaving the chain for an external output; consumed once
    /// the steer is issued.
    private var steerVolume: (scalar: Float, muted: Bool)?
    private var pendingSteerPID: pid_t = 0
    private var pendingSteerSince = Date.distantPast
    private var idleAppPID: pid_t = 0
    private var idleAppSince = Date.distantPast
    private var emptyKindPID: pid_t = 0
    private var emptyKindSince = Date.distantPast

    // MARK: - Logging / state file

    private static let logFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return df
    }()

    func log(_ message: String) {
        let fm = FileManager.default
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        if let attrs = try? fm.attributesOfItem(atPath: logFile.path),
           let size = attrs[.size] as? NSNumber, size.intValue > Self.logMaxBytes,
           let data = try? Data(contentsOf: logFile) {
            try? Data(data.suffix(data.count / 2)).write(to: logFile, options: .atomic)
        }
        if !fm.fileExists(atPath: logFile.path) {
            fm.createFile(atPath: logFile.path, contents: nil)
        }
        let line = "\(Self.logFormatter.string(from: Date())) [\(getpid())] \(message)\n"
        if let fh = try? FileHandle(forWritingTo: logFile) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: Data(line.utf8))
        }
    }

    private func writeStateFile(_ snapshot: String) {
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try? snapshot.write(to: stateFile, atomically: true, encoding: .utf8)
    }

    // MARK: - IOKit: clamshell state + root-domain interest notifications

    private func openRootDomain() -> io_service_t {
        if rootDomain == 0 {
            rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        }
        return rootDomain
    }

    /// Returns true when the lid is closed, false when open, nil when unreadable.
    func lidIsClosed() -> Bool? {
        if let override = ProcessInfo.processInfo.environment["LID_AUDIO_TEST_LID"], !override.isEmpty {
            return override == "Yes"
        }
        let service = openRootDomain()
        guard service != 0 else { return nil }
        guard let property = IORegistryEntryCreateCFProperty(
            service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return nil }
        if let value = property as? Bool { return value }
        if let value = property as? NSNumber { return value.boolValue }
        return nil
    }

    private func setupLidNotifications() {
        let service = openRootDomain()
        guard service != 0 else {
            log("ERROR: IOPMrootDomain not found; lid notifications unavailable")
            return
        }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            log("ERROR: IONotificationPortCreate failed")
            return
        }
        notifyPort = port
        if let source = IONotificationPortGetRunLoopSource(port)?.takeUnretainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceInterestCallback = { refCon, _, messageType, _ in
            guard let refCon else { return }
            let watcher = Unmanaged<LidAudioWatcher>.fromOpaque(refCon).takeUnretainedValue()
            watcher.rootDomainInterestChanged(messageType: messageType)
        }
        let kr = IOServiceAddInterestNotification(
            port, service, kIOGeneralInterest, callback, context, &interestNotifier
        )
        if kr != KERN_SUCCESS {
            log("ERROR: IOServiceAddInterestNotification failed (\(kr))")
        }

        // Power source changes (charger plug/unplug) are cheap to observe too.
        let powerCallback: IOPowerSourceCallbackType = { refCon in
            guard let refCon else { return }
            let watcher = Unmanaged<LidAudioWatcher>.fromOpaque(refCon).takeUnretainedValue()
            watcher.trigger("powerSourceChanged")
        }
        if let source = IOPSNotificationCreateRunLoopSource(powerCallback, context)?.takeRetainedValue() {
            powerSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    private func rootDomainInterestChanged(messageType: UInt32) {
        trigger("iokitRootDomain(0x\(String(messageType, radix: 16)))")
    }

    // MARK: - Core Audio helpers

    private var systemObject: AudioObjectID { AudioObjectID(kAudioObjectSystemObject) }

    func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = audioAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != kAudioObjectUnknown else { return nil }
        return deviceID
    }

    func allDeviceIDs() -> [AudioDeviceID] {
        var addr = audioAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    func deviceName(_ id: AudioDeviceID) -> String? {
        var addr = audioAddress(kAudioObjectPropertyName)
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &name) == noErr,
              let value = name?.takeRetainedValue() else { return nil }
        return value as String
    }

    private func transportType(_ id: AudioDeviceID) -> UInt32 {
        var addr = audioAddress(kAudioDevicePropertyTransportType)
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &transport) == noErr else { return 0 }
        return transport
    }

    private func isBluetoothTransport(_ id: AudioDeviceID) -> Bool {
        let transport = transportType(id)
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return true
        }
        #if LID_AUDIO_TEST
        // Test-only: let a runtime aggregate device stand in for Bluetooth so
        // the connect-detection path can be exercised without toggling real
        // Bluetooth hardware. Never compiled into the shipped binary.
        if ProcessInfo.processInfo.environment["LID_AUDIO_TEST_AGG_AS_BT"] == "1",
           transport == kAudioDeviceTransportTypeAggregate {
            return true
        }
        #endif
        return false
    }

    func outputChannelCount(_ id: AudioDeviceID) -> Int {
        var addr = audioAddress(kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    func outputDeviceNames() -> [String] {
        allDeviceIDs().filter { outputChannelCount($0) > 0 }.compactMap { deviceName($0) }
    }

    private func outputDeviceID(named name: String) -> AudioDeviceID? {
        allDeviceIDs().first { outputChannelCount($0) > 0 && deviceName($0) == name }
    }

    /// Resolve the remembered external device to a currently-valid output
    /// device. Prefers the same AudioDeviceID; falls back to a name match if the
    /// device reconnected and got a new ID.
    private func validExternalTarget(id: AudioDeviceID, name: String) -> AudioDeviceID? {
        if let currentName = deviceName(id), currentName == name, outputChannelCount(id) > 0 {
            return id
        }
        return allDeviceIDs().first { outputChannelCount($0) > 0 && deviceName($0) == name }
    }

    /// The built-in speakers (MacBook Pro Speakers / MacBook Air Speakers / Built-in Output).
    func speakersDeviceID() -> AudioDeviceID? {
        let ids = allDeviceIDs().filter { outputChannelCount($0) > 0 }
        if let id = ids.first(where: { transportType($0) == kAudioDeviceTransportTypeBuiltIn }) {
            return id
        }
        return ids.first { id in
            guard let name = deviceName(id) else { return false }
            return name.contains("Speakers") || name == "Built-in Output" || name == "Internal Speakers"
        }
    }

    private func setDefaultOutputDevice(_ id: AudioDeviceID) -> Bool {        var addr = audioAddress(kAudioHardwarePropertyDefaultOutputDevice)
        var deviceID = id
        let status = AudioObjectSetPropertyData(
            systemObject, &addr, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &deviceID
        )
        return status == noErr
    }

    private func volumeElements(_ id: AudioDeviceID) -> [AudioObjectPropertyElement] {
        var elements: [AudioObjectPropertyElement] = [kAudioObjectPropertyElementMain]
        let channels = outputChannelCount(id)
        if channels > 0 {
            for channel in 1...min(channels, 8) {
                elements.append(AudioObjectPropertyElement(channel))
            }
        }
        return elements
    }

    private func isSettable(_ id: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool {
        var addr = address
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(id, &addr, &settable)
        return status == noErr && settable.boolValue
    }

    func readVolume(_ id: AudioDeviceID) -> (scalar: Float, muted: Bool)? {
        for element in volumeElements(id) {
            var addr = audioAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
            var scalar: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &scalar) == noErr, scalar.isFinite else { continue }
            var muted = false
            var muteAddr = audioAddress(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
            var muteValue: UInt32 = 0
            var muteSize = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(id, &muteAddr, 0, nil, &muteSize, &muteValue) == noErr {
                muted = muteValue != 0
            }
            return (scalar, muted)
        }
        return nil
    }

    func writeVolume(_ id: AudioDeviceID, scalar: Float, muted: Bool) {
        for element in volumeElements(id) {
            var addr = audioAddress(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element)
            if isSettable(id, addr) {
                var value = scalar
                _ = AudioObjectSetPropertyData(id, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
            }
            var muteAddr = audioAddress(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, element: element)
            if isSettable(id, muteAddr) {
                var value: UInt32 = muted ? 1 : 0
                _ = AudioObjectSetPropertyData(id, &muteAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
            }
        }
    }

    private func setupCoreAudioListeners() {
        var defaultAddr = audioAddress(kAudioHardwarePropertyDefaultOutputDevice)
        let defaultBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.trigger("defaultOutputChanged")
        }
        defaultOutputListener = defaultBlock
        AudioObjectAddPropertyListenerBlock(systemObject, &defaultAddr, .main, defaultBlock)

        var devicesAddr = audioAddress(kAudioHardwarePropertyDevices)
        let devicesBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.trigger("deviceListChanged")
        }
        deviceListListener = devicesBlock
        AudioObjectAddPropertyListenerBlock(systemObject, &devicesAddr, .main, devicesBlock)
    }

    // MARK: - SystemEQ for Mac helpers

    private var eqPrefs: UserDefaults? { UserDefaults(suiteName: Self.eqAppBundleID) }

    func eqRunningApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == Self.eqAppBundleID && !$0.isTerminated
        }
    }

    /// Physical output kind SystemEQ is currently rendering to ("builtIn",
    /// "externalAudio", "usbAudio", ...), or "" when routing is not (yet)
    /// verified as active. Only the most recent session is considered, and a
    /// kind is reported only once the app's post-enable default-output check
    /// has succeeded — this is also the signal that the app is ready to be
    /// steered to the built-in speakers.
    func eqAppOutputKind() -> String {
        guard let data = try? Data(contentsOf: diagnosticsFile),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessions = root["sessions"] as? [[String: Any]],
              let session = sessions.last,
              let events = session["events"] as? [[String: Any]] else { return "" }
        var enabledKind = ""
        var verified = false
        for event in events {
            guard let name = event["name"] as? String else { continue }
            let details = event["details"] as? [String: Any] ?? [:]
            switch name {
            case "routing.enable.request", "routing.disable.request":
                enabledKind = ""
                verified = false
            case "routing.enable.succeeded":
                enabledKind = details["outputKind"] as? String ?? ""
                verified = false
            case "routing.defaultOutput.verified":
                verified = (details["result"] as? String) == "success"
            default:
                break
            }
        }
        return verified ? enabledKind : ""
    }

    private func ensureEqWasEnabled() {
        guard let prefs = eqPrefs else { return }
        if !prefs.bool(forKey: "eqWasEnabled") {
            prefs.set(true, forKey: "eqWasEnabled")
        }
    }

    private func setupWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let add: (NSNotification.Name, @escaping (Notification) -> Void) -> Void = { [weak self] name, handler in
            let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                handler(note)
                _ = self // keep self referenced for symmetry
            }
            self?.workspaceObservers.append(token)
        }

        add(NSWorkspace.didLaunchApplicationNotification) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.eqAppBundleID else { return }
            self?.trigger("eqAppLaunched")
        }
        add(NSWorkspace.didTerminateApplicationNotification) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.eqAppBundleID else { return }
            if self.quitRequestedPID == app.processIdentifier { self.quitRequestedPID = 0 }
            self.log("\(Self.eqAppName) terminated (pid \(app.processIdentifier))")
            self.trigger("eqAppTerminated")
        }
        add(NSWorkspace.willSleepNotification) { [weak self] _ in
            self?.log("system will sleep")
        }
        add(NSWorkspace.didWakeNotification) { [weak self] _ in
            self?.trigger("didWake")
        }
        add(NSWorkspace.screensDidSleepNotification) { [weak self] _ in
            self?.trigger("screensDidSleep")
        }
        add(NSWorkspace.screensDidWakeNotification) { [weak self] _ in
            self?.trigger("screensDidWake")
        }
        defaultCenterObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.trigger("displayReconfiguration")
        }
    }

    // MARK: - Actions

    /// Change the default output. `mirrorVolume` copies the level and mute state
    /// of the device being left onto the new one (used for the watcher's own
    /// fallback switches; SystemEQ does its own volume handoff when steering).
    @discardableResult
    private func switchOutput(to target: AudioDeviceID, from source: AudioDeviceID?, why: String, mirrorVolume: Bool) -> Bool {
        let volume = (mirrorVolume && source != nil) ? source.flatMap { readVolume($0) } : nil
        if setDefaultOutputDevice(target) {
            let name = deviceName(target) ?? "?"
            log("switched output -> \"\(name)\" (\(why))")
            if let volume { writeVolume(target, scalar: volume.scalar, muted: volume.muted) }
            return true
        }
        log("ERROR: failed to switch output to \"\(deviceName(target) ?? "?")\"")
        return false
    }

    private func launchAppIfAllowed() {
        if externalOutputActive {
            return   // user chose an external output; don't re-arm the EQ chain
        }
        guard outputDeviceNames().contains(Self.closedDeviceName) else {
            if !missingBlackHoleLogged {
                missingBlackHoleLogged = true
                log("WARNING: \"\(Self.closedDeviceName)\" is not available (driver not loaded); leaving output untouched")
            }
            return
        }
        missingBlackHoleLogged = false
        // Remember the user's listening level before SystemEQ takes over: its
        // startup resets BlackHole's virtual volume to 100% and forces the
        // physical speakers to unity. If a level was already saved when leaving
        // for an external output, keep that instead.
        if steerVolume == nil, let currentID = defaultOutputDeviceID(), let currentName = deviceName(currentID) {
            let speakersName = speakersDeviceID().flatMap { deviceName($0) } ?? ""
            if currentName == Self.closedDeviceName || (!speakersName.isEmpty && currentName == speakersName),
               let volume = readVolume(currentID) {
                steerVolume = volume
                log("saved system volume \(Int((volume.scalar * 100).rounded()))% from \"\(currentName)\"")
            }
        }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastLaunchTime)
        if elapsed < Self.launchBackoff {
            // Crash-loop protection: retry once the backoff window has passed.
            scheduleLaunchRetry(after: Self.launchBackoff - elapsed)
            return
        }
        lastLaunchTime = now
        ensureEqWasEnabled()
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.eqAppBundleID) else {
            log("ERROR: \(Self.eqAppName) is not installed (bundle \(Self.eqAppBundleID))")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    self.log("ERROR: failed to launch \(Self.eqAppName): \(error.localizedDescription)")
                } else {
                    self.log("launched \(Self.eqAppName)")
                    _ = app
                    self.scheduleEvaluate(after: 1.5, reason: "postLaunch")
                }
            }
        }
    }

    private func scheduleLaunchRetry(after delay: TimeInterval) {
        launchRetryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if case .some(true) = self.lidIsClosed() { self.evaluate(trigger: "launchBackoffElapsed") }
        }
        launchRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, delay), execute: work)
    }

    private func quitApp(_ app: NSRunningApplication, reason: String) {
        let pid = app.processIdentifier
        if quitRequestedPID == pid { return }
        quitRequestedPID = pid
        if app.terminate() {
            log("asked \(Self.eqAppName) to quit (\(reason))")
        } else {
            log("WARNING: terminate() request rejected for \(Self.eqAppName) (\(reason))")
        }
        // One-shot fallback: if graceful termination has not happened by now,
        // force-terminate (the app's output is restored by the failsafe in
        // evaluate() and on the terminate notification).
        quitFallbackWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let still = self.eqRunningApp(), still.processIdentifier == pid else { return }
            _ = still.forceTerminate()
            self.log("force-terminated \(Self.eqAppName) (\(reason))")
        }
        quitFallbackWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.quitFallbackDelay, execute: work)
    }

    // MARK: - Scheduling (debounced follow-up after event bursts)

    private func scheduleEvaluate(after delay: TimeInterval, reason: String) {
        followUpWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.evaluate(trigger: reason) }
        followUpWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func schedulePostSteerCheck() {
        postSteerWork?.cancel()
        let remaining = max(0.1, Self.steerGrace - Date().timeIntervalSince(steerTime) + 0.05)
        let work = DispatchWorkItem { [weak self] in self?.evaluate(trigger: "postSteerCheck") }
        postSteerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    /// Entry point for every notification: evaluate now and once more shortly
    /// after, because the app's own reaction (diagnostics, output re-claim)
    /// may lag the event that woke us up.
    func trigger(_ reason: String) {
        evaluate(trigger: reason)
        scheduleEvaluate(after: Self.followUpDelay, reason: "followup(\(reason))")
    }

    // MARK: - Decision logic

    /// Tracks which output devices exist and, when the lid is closed, switches
    /// to a freshly appeared Bluetooth output (AirPods, Bluetooth headphones,
    /// ...) while the current output is one we manage (the BlackHole EQ chain
    /// or the built-in speakers). This mirrors macOS's default "switch to
    /// newly connected headphones" behaviour, which is bypassed while SystemEQ
    /// owns the default output. Returns true if a switch was initiated.
    private func maybeAutoSwitchToFreshBluetooth(lidClosed: Bool, currentOutName: String, currentOutID: AudioDeviceID) -> Bool {
        let current = Set(allDeviceIDs().filter { outputChannelCount($0) > 0 })
        defer { knownOutputIDs = current }
        guard let known = knownOutputIDs else {
            // First evaluation after launch: seed the set, don't treat devices
            // that were already connected as fresh.
            return false
        }
        guard lidClosed else { return false }
        let fresh = current.subtracting(known)
        guard !fresh.isEmpty else { return false }

        // Only switch away from an output we control. Never yank audio from an
        // external device the user is already listening on.
        let speakersName = speakersDeviceID().flatMap { deviceName($0) } ?? ""
        guard currentOutName == Self.closedDeviceName || (currentOutName == speakersName && !speakersName.isEmpty) else {
            return false
        }

        // Prefer the fresh Bluetooth device with the most output channels
        // (Bluetooth headsets can expose a mono Hands-Free device alongside the
        // stereo A2DP device).
        let freshBluetooth = fresh.filter { isBluetoothTransport($0) }
        guard let target = freshBluetooth.max(by: { outputChannelCount($0) < outputChannelCount($1) }) else {
            return false
        }
        let name = deviceName(target) ?? "?"
        log("freshly connected Bluetooth output \"\(name)\" detected; switching to it")
        return switchOutput(to: target, from: currentOutID, why: "freshly connected Bluetooth output \"\(name)\"", mirrorVolume: false)
    }

    func evaluate(trigger: String) {
        guard let lidClosed = lidIsClosed() else { return }   // desktop Mac or transient error
        guard let outID = defaultOutputDeviceID(), let outName = deviceName(outID) else { return }

        if maybeAutoSwitchToFreshBluetooth(lidClosed: lidClosed, currentOutName: outName, currentOutID: outID) {
            // The default-output event will re-evaluate; schedule a fallback
            // in case it doesn't arrive.
            scheduleEvaluate(after: 0.5, reason: "postAutoSwitchToBluetooth")
            return
        }

        let app = eqRunningApp()
        let running = app != nil
        if !running {
            quitRequestedPID = 0
            pendingSteerPID = 0
            idleAppPID = 0
            emptyKindPID = 0
        }

        // Log/record only when the observed situation changes.
        let snapshot = "\(lidClosed ? "Yes" : "No")|\(outName)|\(running ? 1 : 0)"
        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            log("state: lid=\(lidClosed ? "Yes" : "No") output=\"\(outName)\" eq_app=\(running ? 1 : 0) (trigger=\(trigger))")
            writeStateFile(snapshot)
        }

        guard let speakersID = speakersDeviceID(), let speakersName = deviceName(speakersID) else {
            if !missingSpeakersLogged {
                missingSpeakersLogged = true
                log("ERROR: could not detect the built-in speakers")
            }
            return
        }
        missingSpeakersLogged = false

        if lidClosed {
            if outName == Self.closedDeviceName {
                if let app {
                    let pid = app.processIdentifier
                    if steeredPID != pid {
                        // SystemEQ reset BlackHole's virtual volume to 100% on
                        // launch; put the saved level back as soon as it claims
                        // BlackHole so the volume doesn't transiently read max.
                        if let volume = steerVolume {
                            writeVolume(outID, scalar: volume.scalar, muted: volume.muted)
                        }
                        // The app has claimed BlackHole. Wait until its routing
                        // is actually enabled (diagnostics reports an output
                        // kind) before steering: switching the default output
                        // while the app is still starting makes it see a
                        // mismatch and cancel routing. A fallback timer steers
                        // anyway if the diagnostics are unavailable.
                        let kind = eqAppOutputKind()
                        if pendingSteerPID != pid {
                            pendingSteerPID = pid
                            pendingSteerSince = Date()
                        }
                        let waited = Date().timeIntervalSince(pendingSteerSince)
                        if !kind.isEmpty || waited >= Self.steerFallbackDelay {
                            // SystemEQ reset BlackHole's virtual volume to 100%
                            // when it launched. Put the user's saved level back
                            // before steering so the hand-off (BlackHole ->
                            // speakers) and SystemEQ's virtual volume carry it
                            // instead of blasting at max.
                            if let volume = steerVolume {
                                writeVolume(outID, scalar: volume.scalar, muted: volume.muted)
                                steerVolume = nil
                                log("restored system volume \(Int((volume.scalar * 100).rounded()))% before steering")
                            }
                            // Point its physical output at the built-in speakers:
                            // the app sees the system output change and re-routes
                            // EQ -> speakers, then re-claims BlackHole.
                            switchOutput(to: speakersID, from: outID, why: "point EQ output at built-in speakers", mirrorVolume: false)
                            steeredPID = pid
                            steerTime = Date()
                            schedulePostSteerCheck()
                        } else {
                            scheduleEvaluate(after: 0.4, reason: "waitingForEqReady")
                        }
                    } else if Date().timeIntervalSince(steerTime) >= Self.steerGrace {
                        let kind = eqAppOutputKind()
                        if kind == "externalAudio" || kind == "usbAudio" {
                            // The user picked another device (AirPods, headphones,
                            // HDMI, DAC) while the lid is closed. Quit SystemEQ:
                            // it hands that device back as the default output.
                            if let volume = readVolume(outID) {
                                steerVolume = volume
                            }
                            quitApp(app, reason: "external device selected while lid is closed (output kind: \(kind))")
                            steeredPID = 0
                        } else if kind.isEmpty {
                            // Routing temporarily not verified (e.g. mid re-route)
                            // or the app stopped routing; check again shortly.
                            if emptyKindPID != pid { emptyKindPID = pid; emptyKindSince = Date() }
                            if Date().timeIntervalSince(emptyKindSince) > Self.steerFallbackDelay + 3.0 {
                                emptyKindPID = 0
                                quitApp(app, reason: "EQ routing stopped while lid is closed")
                                steeredPID = 0
                            } else {
                                scheduleEvaluate(after: 0.5, reason: "awaitingVerifiedRouting")
                            }
                        } else {
                            emptyKindPID = 0
                        }
                    } else {
                        schedulePostSteerCheck()   // grace period not over yet
                    }
                } else {
                    // EQ app died while BlackHole was still the default output:
                    // audio would be silent, so put the speakers back first.
                    switchOutput(to: speakersID, from: outID, why: "lid closed but EQ app was not running", mirrorVolume: true)
                    steeredPID = 0
                    pendingSteerPID = 0
                    idleAppPID = 0
                    launchAppIfAllowed()
                }
            } else if outName == speakersName {
                if externalOutputActive {
                    if let desiredID = externalDesiredID {
                        // SystemEQ restores the built-in speakers when it quits
                        // for the external device the user chose. Once the app
                        // has actually exited, switch back to that device so the
                        // user's first selection sticks.
                        if !running {
                            let target = validExternalTarget(id: desiredID, name: externalDesiredName)
                            externalDesiredID = nil
                            externalDesiredName = ""
                            if let target {
                                switchOutput(to: target, from: outID, why: "restore external output after EQ quit", mirrorVolume: false)
                            } else {
                                log("external output is no longer available; staying on the built-in speakers")
                            }
                            scheduleEvaluate(after: 0.5, reason: "postExternalRestore")
                        } else {
                            // App still terminating; check again shortly.
                            scheduleEvaluate(after: 0.5, reason: "awaitingEqQuitForExternal")
                        }
                    } else if !running {
                        // The user selected the built-in speakers after using an
                        // external device: re-arm the closed-lid EQ chain.
                        externalOutputActive = false
                        launchAppIfAllowed()
                    }
                } else if !running {
                    steeredPID = 0
                    pendingSteerPID = 0
                    idleAppPID = 0
                    launchAppIfAllowed()
                } else if let app, steeredPID != app.processIdentifier {
                    // Running but not on BlackHole yet = the app is starting.
                    // If it stays like that (its routing was cancelled, e.g.
                    // after a failed start), restart it so it tries again.
                    let pid = app.processIdentifier
                    if idleAppPID != pid {
                        idleAppPID = pid
                        idleAppSince = Date()
                    }
                    let idleFor = Date().timeIntervalSince(idleAppSince)
                    if idleFor >= Self.idleAppRestartDelay && eqAppOutputKind().isEmpty {
                        idleAppPID = 0
                        pendingSteerPID = 0
                        quitApp(app, reason: "EQ app is running but not routing; restarting")
                    } else if idleFor < Self.idleAppRestartDelay {
                        scheduleEvaluate(after: 1.0, reason: "idleAppCheck")
                    }
                }
            } else {
                // External device in use while the lid is closed (AirPods,
                // headphones, HDMI, USB DAC, ...). Quit SystemEQ immediately so
                // it releases BlackHole and stops fighting for the default
                // output. Don't relaunch until the user returns to the speakers.
                externalOutputActive = true
                if let app {
                    // Remember the user's listening level and chosen device:
                    // SystemEQ will restore the built-in speakers as it quits,
                    // and we switch back to this device once it has exited.
                    if let blackHoleID = outputDeviceID(named: Self.closedDeviceName),
                       let volume = readVolume(blackHoleID) {
                        steerVolume = volume
                    }
                    externalDesiredID = outID
                    externalDesiredName = outName
                    quitApp(app, reason: "external output \"\(outName)\" in use while lid is closed")
                    steeredPID = 0
                    pendingSteerPID = 0
                    scheduleEvaluate(after: Self.quitFallbackDelay, reason: "externalHandbackCheck")
                } else if externalDesiredID != nil {
                    // The app is already gone and the external device is still
                    // selected, so there was no speaker hand-back to undo.
                    externalDesiredID = nil
                    externalDesiredName = ""
                }
            }
        } else {
            // Lid open: bypass the EQ chain.
            externalOutputActive = false
            externalDesiredID = nil
            externalDesiredName = ""
            steerVolume = nil
            if let app {
                quitApp(app, reason: "lid opened")
                steeredPID = 0
                pendingSteerPID = 0
                idleAppPID = 0
            } else if outName == Self.closedDeviceName {
                switchOutput(to: speakersID, from: outID, why: "lid open; \"\(Self.closedDeviceName)\" was still the default output", mirrorVolume: true)
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        setupSignalHandlers()
        setupLidNotifications()
        setupCoreAudioListeners()
        setupWorkspaceObservers()
        log("watcher started (event-driven: IOKit clamshell, Core Audio output, SystemEQ lifecycle)")
        trigger("startup")
    }

    private func setupSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.log("watcher stopping")
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - --status

    private func row(_ label: String, _ value: String) {
        let padded = label.count >= 31 ? label : label + String(repeating: " ", count: 31 - label.count)
        print("\(padded) : \(value)")
    }

    private func settingRow(_ key: String) {
        let padded = key.count >= 22 ? key : key + String(repeating: " ", count: 22 - key.count)
        print("    \(padded) = \(prefString(key))")
    }

    private func prefString(_ key: String) -> String {
        guard let prefs = eqPrefs, let value = prefs.object(forKey: key) else { return "<unset>" }
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "1" : "0" }
            return number.stringValue
        }
        return "\(value)"
    }

    private func launchAgentPID() -> (loaded: Bool, pid: Int32?) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["print", "gui/\(getuid())/\(Self.launchAgentLabel)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (false, nil) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return (false, nil) }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("pid = "), let pid = Int32(trimmed.dropFirst("pid = ".count)) { return (true, pid) }
        }
        return (true, nil)
    }

    func printStatus() {
        let outID = defaultOutputDeviceID()
        let outName = outID.flatMap { deviceName($0) } ?? "<unknown>"
        let speakers = speakersDeviceID().flatMap { deviceName($0) }
        let lid = lidIsClosed().map { $0 ? "Yes" : "No" } ?? "<unreadable>"
        let app = eqRunningApp()
        row("Built-in speakers (open device)", speakers ?? "<not found>")
        row("Closed-lid device", Self.closedDeviceName)
        row("Lid state (AppleClamshellState)", lid)
        row("Current default output", outName)
        row("\(Self.eqAppName) running", app != nil ? "yes" : "no")
        if app != nil {
            row("SystemEQ physical output kind", eqAppOutputKind())
        }
        print("Output devices                  :")
        for name in outputDeviceNames() { print("    \(name)") }
        print("SystemEQ settings:")
        for key in ["audioRoutingBackend", "eqWasEnabled", "eqStartupMode", "hasCompletedSetup"] { settingRow(key) }
        let agent = launchAgentPID()
        if agent.loaded {
            if let pid = agent.pid {
                print("LaunchAgent                     : loaded (\(Self.launchAgentLabel), pid \(pid))")
            } else {
                print("LaunchAgent                     : loaded (\(Self.launchAgentLabel))")
            }
        } else {
            print("LaunchAgent                     : NOT loaded (\(Self.launchAgentLabel))")
        }
        let state = (try? String(contentsOf: stateFile, encoding: .utf8)) ?? "<none>"
        print("Last recorded state             : \(state.isEmpty ? "<none>" : state)")
        if let text = try? String(contentsOf: logFile, encoding: .utf8) {
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true).suffix(12)
            if !lines.isEmpty {
                print("Recent log (\(logFile.path)):")
                for line in lines { print("    \(line)") }
            }
        }
    }
}

// MARK: - Entry point

let arguments = Array(CommandLine.arguments.dropFirst())
let watcher = LidAudioWatcher()

switch arguments.first {
case "--status":
    watcher.printStatus()
case "--once":
    // Pump the run loop briefly so asynchronous steps (app launch, steering,
    // debounced follow-ups) complete before exiting.
    watcher.evaluate(trigger: "once")
    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { exit(0) }
    CFRunLoopRun()
case nil, "--daemon":
    watcher.start()
    CFRunLoopRun()
case "--help", "-h":
    print("usage: lid-audio-watcher [--once | --status]")
default:
    fputs("usage: lid-audio-watcher [--once | --status]\n", stderr)
    exit(2)
}
