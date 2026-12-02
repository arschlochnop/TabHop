import AppKit
import Carbon.HIToolbox
import Foundation
import TabHopCore

/// Registers global shortcuts via Carbon `RegisterEventHotKey` (public API, no CGEventTap).
/// While a switcher session is active, temporarily registers navigation/cancel hotkeys
/// (Left, Right, Escape) and monitors primary modifier release via `flagsChanged` plus a
/// short 25ms `CGEventSource.flagsState` fallback. When idle, zero timers or monitors exist.
@MainActor
public final class HotkeyController {
    public enum Action: Sendable {
        case primaryForward
        case primaryBackward
        case moveForward
        case moveBackward
        case moveUp
        case moveDown
        case cancel
    }

    private static let signature: OSType = 0x54484F50 // "THOP"

    private enum HotKeyID: UInt32 {
        case primaryForward = 1
        case primaryBackward = 2
        case sessionLeft = 10
        case sessionRight = 11
        case sessionEscapeWithModifier = 12
        case sessionEscapeBare = 13
        case sessionUp = 14
        case sessionDown = 15
    }

    public var onAction: ((Action) -> Void)?
    public var onModifiersReleased: (() -> Void)?

    private var currentShortcut: ShortcutSpec = .defaultShortcut
    private var eventHandlerRef: EventHandlerRef?
    private var primaryHotKeyRefs: [EventHotKeyRef] = []
    private var sessionHotKeyRefs: [EventHotKeyRef] = []

    private var globalFlagsMonitor: Any?
    private var localFlagsMonitor: Any?
    private var modifierPollTimer: Timer?
    private var repeatTimer: Timer?
    private var repeatState = HotkeyRepeatState()
    private var isTrackingSession = false

    public init() {
        installEventHandler()
    }

    isolated deinit {
        unregisterAll()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    @discardableResult
    public func register(shortcut: ShortcutSpec) -> Bool {
        unregisterAll()
        currentShortcut = shortcut

        guard shortcut.isValidForSwitcher else {
            return false
        }

        let carbonMods = carbonModifiers(from: shortcut.modifiers)
        guard let forwardRef = registerSingleHotKey(
            id: .primaryForward,
            keyCode: shortcut.keyCode,
            modifiers: carbonMods
        ) else {
            return false
        }
        primaryHotKeyRefs.append(forwardRef)

        if !shortcut.modifiers.contains(.shift) {
            if let backwardRef = registerSingleHotKey(
                id: .primaryBackward,
                keyCode: shortcut.keyCode,
                modifiers: carbonMods | UInt32(shiftKey)
            ) {
                primaryHotKeyRefs.append(backwardRef)
            }
        }

        return true
    }

    public func unregisterAll() {
        endSessionTracking()
        for ref in primaryHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        primaryHotKeyRefs.removeAll()
    }

    public func beginSessionTracking() {
        guard !isTrackingSession else { return }
        isTrackingSession = true

        let primaryMods = carbonModifiers(from: currentShortcut.modifiers.subtracting(.shift))

        let sessionDefs: [(HotKeyID, UInt32, UInt32)] = [
            (.sessionLeft, UInt32(kVK_LeftArrow), primaryMods),
            (.sessionRight, UInt32(kVK_RightArrow), primaryMods),
            (.sessionUp, UInt32(kVK_UpArrow), primaryMods),
            (.sessionDown, UInt32(kVK_DownArrow), primaryMods),
            (.sessionEscapeWithModifier, UInt32(kVK_Escape), primaryMods),
            (.sessionEscapeBare, UInt32(kVK_Escape), 0),
        ]

        for (id, keyCode, mods) in sessionDefs {
            if let ref = registerSingleHotKey(id: id, keyCode: keyCode, modifiers: mods) {
                sessionHotKeyRefs.append(ref)
            }
        }

        globalFlagsMonitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.checkModifierFlags(event.modifierFlags)
            }
        }

        localFlagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            Task { @MainActor [weak self] in
                self?.checkModifierFlags(event.modifierFlags)
            }
            return event
        }

        // Short fallback timer ONLY during active switcher session to catch modifier release
        // even under Secure Input or menu-bar event tracking (must be in `.common` RunLoop mode).
        let timer = Timer(timeInterval: 0.025, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.checkHardwareModifierState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        modifierPollTimer = timer

        // Handle ultra-fast taps where modifier was already released before hotkey callback ran.
        if !arePrimaryModifiersCurrentlyHeld() {
            DispatchQueue.main.async { [weak self] in
                self?.checkHardwareModifierState()
            }
        }
    }

    public func endSessionTracking() {
        guard isTrackingSession else { return }
        isTrackingSession = false

        for ref in sessionHotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        sessionHotKeyRefs.removeAll()

        if let globalFlagsMonitor {
            NSEvent.removeMonitor(globalFlagsMonitor)
            self.globalFlagsMonitor = nil
        }
        if let localFlagsMonitor {
            NSEvent.removeMonitor(localFlagsMonitor)
            self.localFlagsMonitor = nil
        }
        modifierPollTimer?.invalidate()
        modifierPollTimer = nil
        applyRepeatSchedule(repeatState.endSession())
    }

    // MARK: - Hold-to-Repeat Support

    private func cancelRepeatTimer() {
        repeatTimer?.invalidate()
        repeatTimer = nil
    }

    private func applyRepeatSchedule(_ schedule: HotkeyRepeatState.TimerSchedule) {
        switch schedule {
        case .none:
            break
        case .cancel:
            cancelRepeatTimer()
        case .scheduleInitial(let delay):
            scheduleRepeatTimer(interval: delay)
        case .scheduleRepeat(let interval):
            scheduleRepeatTimer(interval: interval)
        }
    }

    private func scheduleRepeatTimer(interval: TimeInterval) {
        cancelRepeatTimer()
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleRepeatTimerFired()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        repeatTimer = timer
    }

    private func handleRepeatTimerFired() {
        repeatTimer = nil
        guard isTrackingSession else {
            _ = repeatState.endSession()
            return
        }
        if !arePrimaryModifiersCurrentlyHeld() {
            triggerModifiersReleased()
            return
        }

        let fire = repeatState.timerFired(isSessionActive: isTrackingSession)
        if let rawID = fire.repeatKeyID, let id = HotKeyID(rawValue: rawID) {
            dispatchAction(for: id)
        }
        if isTrackingSession {
            applyRepeatSchedule(fire.nextSchedule)
        } else {
            _ = repeatState.endSession()
        }
    }

    private func isRepeatable(_ id: HotKeyID) -> Bool {
        switch id {
        case .primaryForward, .primaryBackward, .sessionLeft, .sessionRight, .sessionUp, .sessionDown:
            return true
        case .sessionEscapeWithModifier, .sessionEscapeBare:
            return false
        }
    }

    private func dispatchAction(for id: HotKeyID) {
        switch id {
        case .primaryForward:
            onAction?(.primaryForward)
        case .primaryBackward:
            onAction?(.primaryBackward)
        case .sessionLeft:
            onAction?(.moveBackward)
        case .sessionRight:
            onAction?(.moveForward)
        case .sessionUp:
            onAction?(.moveUp)
        case .sessionDown:
            onAction?(.moveDown)
        case .sessionEscapeWithModifier, .sessionEscapeBare:
            onAction?(.cancel)
        }
    }

    // MARK: - Modifier Checks

    public func arePrimaryModifiersCurrentlyHeld() -> Bool {
        let flags = CGEventSource.flagsState(.combinedSessionState)
        let required = currentShortcut.modifiers.subtracting(.shift)
        if required.contains(.option) && !flags.contains(.maskAlternate) {
            return false
        }
        if required.contains(.command) && !flags.contains(.maskCommand) {
            return false
        }
        if required.contains(.control) && !flags.contains(.maskControl) {
            return false
        }
        return true
    }

    private func checkModifierFlags(_ flags: NSEvent.ModifierFlags) {
        guard isTrackingSession else { return }
        let required = currentShortcut.modifiers.subtracting(.shift)
        let stillHeld =
            (!required.contains(.option) || flags.contains(.option))
            && (!required.contains(.command) || flags.contains(.command))
            && (!required.contains(.control) || flags.contains(.control))

        if !stillHeld {
            triggerModifiersReleased()
        }
    }

    private func checkHardwareModifierState() {
        guard isTrackingSession else { return }
        if !arePrimaryModifiersCurrentlyHeld() {
            triggerModifiersReleased()
        }
    }

    private func triggerModifiersReleased() {
        guard isTrackingSession else { return }
        endSessionTracking()
        onModifiersReleased?()
    }

    // MARK: - Carbon Event Plumbing

    private func installEventHandler() {
        var eventSpecs = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            ),
        ]
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var handler: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            carbonHotKeyHandler,
            eventSpecs.count,
            &eventSpecs,
            refcon,
            &handler
        )
        if status == noErr {
            eventHandlerRef = handler
        }
    }

    private func registerSingleHotKey(
        id: HotKeyID,
        keyCode: UInt32,
        modifiers: UInt32
    ) -> EventHotKeyRef? {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr else { return nil }
        return ref
    }

    fileprivate func handleCarbonHotKeyPressed(id rawID: UInt32) {
        guard let id = HotKeyID(rawValue: rawID) else { return }
        dispatchAction(for: id)
        let schedule = repeatState.keyPressed(
            id: rawID,
            isRepeatable: isRepeatable(id),
            isSessionActive: isTrackingSession
        )
        applyRepeatSchedule(schedule)
    }

    fileprivate func handleCarbonHotKeyReleased(id rawID: UInt32) {
        let schedule = repeatState.keyReleased(id: rawID)
        applyRepeatSchedule(schedule)
    }

    private func carbonModifiers(from modifiers: ShortcutModifiers) -> UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }
}

private func carbonHotKeyHandler(
    _ nextHandler: EventHandlerCallRef?,
    _ event: EventRef?,
    _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else {
        return OSStatus(eventNotHandledErr)
    }

    var hotKeyID = EventHotKeyID()
    let status = GetEventParameter(
        event,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &hotKeyID
    )
    guard status == noErr else {
        return status
    }

    let eventKind = GetEventKind(event)
    let controller = Unmanaged<HotkeyController>.fromOpaque(userData).takeUnretainedValue()
    let capturedID = hotKeyID.id
    MainActor.assumeIsolated {
        if eventKind == UInt32(kEventHotKeyPressed) {
            controller.handleCarbonHotKeyPressed(id: capturedID)
        } else if eventKind == UInt32(kEventHotKeyReleased) {
            controller.handleCarbonHotKeyReleased(id: capturedID)
        }
    }
    return noErr
}
