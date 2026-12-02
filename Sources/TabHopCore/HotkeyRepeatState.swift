import Foundation

/// Pure state machine driving hold-to-repeat navigation while a switcher session is active.
/// - Initial press schedules a one-shot delay (`defaultInitialDelay`, 0.4s).
/// - Each timer fire emits a repeat action for the held key and schedules the next step (`defaultRepeatInterval`, 0.1s).
/// - Releasing the held key, pressing a non-repeatable key (e.g. Escape), or ending the session
///   cancels any active timer so zero timers remain when idle.
public struct HotkeyRepeatState: Equatable, Sendable {
    public enum TimerSchedule: Equatable, Sendable {
        case none
        case cancel
        case scheduleInitial(delay: TimeInterval)
        case scheduleRepeat(interval: TimeInterval)
    }

    public struct FireResult: Equatable, Sendable {
        public let repeatKeyID: UInt32?
        public let nextSchedule: TimerSchedule

        public init(repeatKeyID: UInt32?, nextSchedule: TimerSchedule) {
            self.repeatKeyID = repeatKeyID
            self.nextSchedule = nextSchedule
        }
    }

    public static let defaultInitialDelay: TimeInterval = 0.4
    public static let defaultRepeatInterval: TimeInterval = 0.1

    public let initialDelay: TimeInterval
    public let repeatInterval: TimeInterval
    public private(set) var activeKeyID: UInt32?
    public private(set) var isRepeating: Bool = false

    public init(
        initialDelay: TimeInterval = HotkeyRepeatState.defaultInitialDelay,
        repeatInterval: TimeInterval = HotkeyRepeatState.defaultRepeatInterval
    ) {
        self.initialDelay = max(0.05, initialDelay)
        self.repeatInterval = max(0.02, repeatInterval)
    }

    public mutating func keyPressed(
        id: UInt32,
        isRepeatable: Bool,
        isSessionActive: Bool
    ) -> TimerSchedule {
        guard isSessionActive, isRepeatable else {
            let hadActive = activeKeyID != nil
            activeKeyID = nil
            isRepeating = false
            return hadActive ? .cancel : .none
        }
        activeKeyID = id
        isRepeating = false
        return .scheduleInitial(delay: initialDelay)
    }

    public mutating func keyReleased(id: UInt32) -> TimerSchedule {
        guard activeKeyID == id else { return .none }
        activeKeyID = nil
        isRepeating = false
        return .cancel
    }

    public mutating func timerFired(isSessionActive: Bool) -> FireResult {
        guard isSessionActive, let keyID = activeKeyID else {
            let hadActive = activeKeyID != nil
            activeKeyID = nil
            isRepeating = false
            return FireResult(repeatKeyID: nil, nextSchedule: hadActive ? .cancel : .none)
        }
        isRepeating = true
        return FireResult(repeatKeyID: keyID, nextSchedule: .scheduleRepeat(interval: repeatInterval))
    }

    public mutating func endSession() -> TimerSchedule {
        let hadActive = activeKeyID != nil
        activeKeyID = nil
        isRepeating = false
        return hadActive ? .cancel : .none
    }
}
