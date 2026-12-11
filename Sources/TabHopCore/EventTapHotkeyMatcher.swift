import Foundation

/// Actions dispatched by the `CGEventTap` hotkey engine (mirrors `HotkeyController.Action`).
public enum EventTapHotkeyAction: Equatable, Hashable, Sendable {
    case primaryForward
    case primaryBackward
    case moveForward
    case moveBackward
    case moveUp
    case moveDown
    case cancel
}

/// Decision returned by `EventTapHotkeyMatcher` for an intercepted `keyDown` event.
public enum EventTapKeyDownDecision: Equatable, Sendable {
    /// Do not intercept; pass the event through untouched to macOS and the frontmost app.
    case passThrough
    /// Swallow the event (`return nil` from CGEventTap) and trigger `action` (unless `isAutoRepeat`).
    case consume(action: EventTapHotkeyAction, isAutoRepeat: Bool)
}

/// Pure, testable matcher used by the `CGEventTap` hotkey engine (for shortcuts such as `⌘Tab`
/// that macOS Dock reserves ahead of Carbon `RegisterEventHotKey`).
public enum EventTapHotkeyMatcher {
    public static let leftArrowKeyCode: UInt32 = 123
    public static let rightArrowKeyCode: UInt32 = 124
    public static let downArrowKeyCode: UInt32 = 125
    public static let upArrowKeyCode: UInt32 = 126
    public static let escapeKeyCode: UInt32 = 53

    public static func matchKeyDown(
        keyCode: UInt32,
        modifiers: ShortcutModifiers,
        isAutoRepeat: Bool,
        shortcut: ShortcutSpec,
        isSessionActive: Bool
    ) -> EventTapKeyDownDecision {
        // Primary forward trigger (e.g. ⌘Tab)
        if keyCode == shortcut.keyCode && modifiers == shortcut.modifiers {
            return .consume(action: .primaryForward, isAutoRepeat: isAutoRepeat)
        }

        // Primary backward trigger (e.g. ⌘⇧Tab when primary shortcut does not include Shift)
        if !shortcut.modifiers.contains(.shift),
           keyCode == shortcut.keyCode,
           modifiers == shortcut.modifiers.union(.shift)
        {
            return .consume(action: .primaryBackward, isAutoRepeat: isAutoRepeat)
        }

        // Session-only navigation & cancel keys (active ONLY while switcher session is open)
        guard isSessionActive else {
            return .passThrough
        }

        let primaryMods = shortcut.modifiers.subtracting(.shift)
        if keyCode == escapeKeyCode && (modifiers == primaryMods || modifiers.isEmpty) {
            return .consume(action: .cancel, isAutoRepeat: isAutoRepeat)
        }

        if modifiers == primaryMods {
            switch keyCode {
            case leftArrowKeyCode:
                return .consume(action: .moveBackward, isAutoRepeat: isAutoRepeat)
            case rightArrowKeyCode:
                return .consume(action: .moveForward, isAutoRepeat: isAutoRepeat)
            case upArrowKeyCode:
                return .consume(action: .moveUp, isAutoRepeat: isAutoRepeat)
            case downArrowKeyCode:
                return .consume(action: .moveDown, isAutoRepeat: isAutoRepeat)
            default:
                break
            }
        }

        return .passThrough
    }

    /// Returns `true` if a `keyUp` event belongs to a key we intercept (so we cancel hold-to-repeat
    /// and avoid leaking orphan `keyUp` events during an active session).
    public static func shouldConsumeKeyUp(
        keyCode: UInt32,
        shortcut: ShortcutSpec,
        isSessionActive: Bool
    ) -> Bool {
        if keyCode == shortcut.keyCode && isSessionActive {
            return true
        }
        guard isSessionActive else { return false }
        switch keyCode {
        case leftArrowKeyCode, rightArrowKeyCode, upArrowKeyCode, downArrowKeyCode, escapeKeyCode:
            return true
        default:
            return false
        }
    }

    /// Returns `true` when all required non-Shift primary modifiers of `shortcut` are still pressed.
    public static func arePrimaryModifiersHeld(
        modifiers: ShortcutModifiers,
        shortcut: ShortcutSpec
    ) -> Bool {
        let required = shortcut.modifiers.subtracting(.shift)
        return required.isSubset(of: modifiers)
    }
}
