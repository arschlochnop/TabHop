import ApplicationServices
import CoreGraphics
import Foundation

public enum AXUtilities {
    public static let defaultTimeout: Float = 0.2

    public static func setTimeout(_ element: AXUIElement, seconds: Float = defaultTimeout) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    public static func setSystemWideTimeout(seconds: Float = defaultTimeout) {
        let systemWide = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemWide, seconds)
    }

    public static func copyRawAttribute(_ element: AXUIElement, attribute: String) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (error, value)
    }

    public static func copyString(_ element: AXUIElement, attribute: String) -> String? {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success else { return nil }
        return value as? String
    }

    public static func copyBool(_ element: AXUIElement, attribute: String) -> Bool? {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success else { return nil }
        if let number = value as? NSNumber {
            return number.boolValue
        }
        return nil
    }

    public static func copyCGPoint(_ element: AXUIElement, attribute: String) -> CGPoint? {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    public static func copyCGSize(_ element: AXUIElement, attribute: String) -> CGSize? {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success, let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    public static func copyElement(_ element: AXUIElement, attribute: String) -> (AXError, AXUIElement?) {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return (error, nil)
        }
        return (.success, (value as! AXUIElement))
    }

    public static func copyElementArray(_ element: AXUIElement, attribute: String) -> (AXError, [AXUIElement]) {
        let (error, value) = copyRawAttribute(element, attribute: attribute)
        guard error == .success else {
            return (error, [])
        }
        if let elements = value as? [AXUIElement] {
            return (.success, elements)
        }
        return (.success, [])
    }

    @discardableResult
    public static func setBool(_ element: AXUIElement, attribute: String, value: Bool) -> AXError {
        AXUIElementSetAttributeValue(element, attribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    @discardableResult
    public static func performAction(_ element: AXUIElement, action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    public static func isFullScreen(_ window: AXUIElement) -> Bool {
        copyBool(window, attribute: "AXFullScreen") ?? false
    }
}
