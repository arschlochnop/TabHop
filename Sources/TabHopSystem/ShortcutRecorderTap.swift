import CoreGraphics
import Foundation
import TabHopCore

/// Short-lived `CGEventTap` active ONLY while the Settings shortcut recorder is listening,
/// allowing the user to press `⌘Tab` directly without macOS Dock intercepting it and switching apps.
@MainActor
public final class ShortcutRecorderTap {
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onKeyDown: ((UInt32, ShortcutModifiers) -> Void)?

    public init() {}

    isolated deinit {
        stop()
    }

    @discardableResult
    public func start(onKeyDown: @escaping (UInt32, ShortcutModifiers) -> Void) -> Bool {
        stop()
        self.onKeyDown = onKeyDown

        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: recorderEventTapCallback,
            userInfo: refcon
        ) else {
            self.onKeyDown = nil
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tapPort = tap
        self.runLoopSource = source
        return true
    }

    public func stop() {
        onKeyDown = nil
        if let tap = tapPort {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
            tapPort = nil
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
    }

    fileprivate func handleEvent(
        type: CGEventType,
        keyCode: UInt32,
        flags: CGEventFlags
    ) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tapPort {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return false
        }

        guard type == .keyDown else {
            return false
        }

        var mods: ShortcutModifiers = []
        if flags.contains(.maskAlternate) { mods.insert(.option) }
        if flags.contains(.maskCommand) { mods.insert(.command) }
        if flags.contains(.maskControl) { mods.insert(.control) }
        if flags.contains(.maskShift) { mods.insert(.shift) }

        let callback = onKeyDown
        DispatchQueue.main.async {
            callback?(keyCode, mods)
        }
        return true
    }
}

private func recorderEventTapCallback(
    _ proxy: CGEventTapProxy,
    _ type: CGEventType,
    _ event: CGEvent,
    _ userData: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userData else {
        return Unmanaged.passUnretained(event)
    }
    let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    let recorder = Unmanaged<ShortcutRecorderTap>.fromOpaque(userData).takeUnretainedValue()
    let shouldSwallow = MainActor.assumeIsolated {
        recorder.handleEvent(type: type, keyCode: keyCode, flags: flags)
    }
    return shouldSwallow ? nil : Unmanaged.passUnretained(event)
}
