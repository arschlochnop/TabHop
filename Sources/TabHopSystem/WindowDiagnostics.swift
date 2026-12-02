#if DEBUG
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import TabHopCore
import TabHopPrivateAPI

public enum WindowDiagnostics {
    @MainActor
    public static func dumpCandidateWindows() {
        let bridge = PrivateWindowServerBridge()
        guard bridge.isFullModeAvailable,
              let spaces = bridge.managedSpaces(),
              let wsRows = bridge.allSpaceWindowRows(spaces: spaces)
        else {
            print("WindowDiagnostics: full mode unavailable (hasSymbols=\(bridge.hasRequiredSymbols))")
            return
        }

        let regularApps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        let appsByPID = Dictionary(regularApps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })

        let cgList = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]) ?? []
        var cgBoundsByWid: [CGWindowID: WindowRect] = [:]
        for info in cgList {
            guard let wid = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict)
            else { continue }
            cgBoundsByWid[CGWindowID(wid)] = WindowRect(
                x: Double(rect.origin.x),
                y: Double(rect.origin.y),
                width: Double(rect.size.width),
                height: Double(rect.size.height)
            )
        }

        // Build per-app AX handle map (published AX windows + remote-token probe).
        var axByWid: [CGWindowID: AXUIElement] = [:]
        var rowsByPID: [pid_t: [WindowServerWindowRow]] = [:]
        for row in wsRows where appsByPID[row.pid] != nil && row.level == 0 && row.parentWindowID == 0 {
            rowsByPID[row.pid, default: []].append(row)
        }

        for (pid, rows) in rowsByPID {
            let appEl = AXUIElementCreateApplication(pid)
            AXUtilities.setTimeout(appEl, seconds: 0.25)
            let (_, axWins) = AXUtilities.copyElementArray(appEl, attribute: kAXWindowsAttribute)
            for el in axWins {
                if let wid = bridge.windowID(for: el) {
                    axByWid[wid] = el
                }
            }
            let missing = Set(rows.map(\.windowID)).subtracting(axByWid.keys)
            if !missing.isEmpty {
                let scan = bridge.resolveMissingAXElements(
                    pid: pid,
                    missingWindowIDs: missing,
                    startElementID: 0,
                    timeBudgetSeconds: 0.25
                )
                for (wid, el) in scan.found {
                    axByWid[wid] = el
                }
            }
        }

        print("=== TabHop DEBUG --dump-windows (activeSpaces=\(spaces.activeSpaceIDs.sorted())) ===")
        for row in wsRows {
            guard let app = appsByPID[row.pid] else { continue }
            guard row.level == 0, row.parentWindowID == 0 else { continue }
            let bounds = cgBoundsByWid[row.windowID]
            let input = WindowCandidateInput(
                windowID: row.windowID,
                pid: row.pid,
                level: row.level,
                parentWindowID: row.parentWindowID,
                isDocumentSurface: row.isDocumentSurface,
                isOrderedIn: row.isOrderedIn,
                isMinimizedTag: row.isMinimizedTag,
                isHiddenAppTag: row.isHiddenAppTag,
                hasManagedDocumentTag: row.hasManagedDocumentTag,
                appIsHidden: app.isHidden,
                bounds: bounds
            )
            let passes = WindowCandidateFilter.shouldInclude(input, minimumWindowSize: 60.0)
            let spaceClass = spaces.classify(spaceIDs: row.spaceIDs)
            let el = axByWid[row.windowID]
            let axMin = el.flatMap { AXUtilities.copyBool($0, attribute: kAXMinimizedAttribute) }
            let axRole = el.flatMap { AXUtilities.copyString($0, attribute: kAXRoleAttribute) } ?? "-"
            let axSub = el.flatMap { AXUtilities.copyString($0, attribute: kAXSubroleAttribute) } ?? "-"
            let axTitle = el.flatMap { AXUtilities.copyString($0, attribute: kAXTitleAttribute) } ?? "-"
            let bStr = bounds.map { "\(Int($0.width))x\(Int($0.height))" } ?? "nil"

            print(String(
                format: "wid=%-6u app=%@ pid=%d lvl=%d par=%u tags=0x%016llx attr=0x%llx bounds=%@ cg=%@ spaces=%@(%@) pass=%@ hasAX=%@ axMin=%@ role=%@ sub=%@ title=\"%@\"",
                row.windowID,
                app.localizedName ?? "?",
                row.pid,
                row.level,
                row.parentWindowID,
                row.tags,
                row.attributes,
                bStr,
                bounds != nil ? "Y" : "N",
                "\(row.spaceIDs)",
                "\(spaceClass)",
                passes ? "Y" : "N",
                el != nil ? "Y" : "N",
                axMin.map { $0 ? "true" : "false" } ?? "nil",
                axRole,
                axSub,
                axTitle
            ))
        }
    }
}
#endif
