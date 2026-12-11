import AppKit
import ApplicationServices
import ScreenCaptureKit

struct WindowEntry: Identifiable {
    let id: CGWindowID
    let pid: pid_t
    let title: String
    let size: CGSize
    let isMinimized: Bool
    var thumbnail: NSImage?
}

/// The system's window list, kept ready so a preview can open the moment a Dock icon is hovered
/// (fetching it takes long enough to notice). Refreshed while the pointer is near the Dock.
@MainActor
enum ShareableContentCache {
    private(set) static var content: SCShareableContent?
    private static var fetchedAt = Date.distantPast
    private static var inFlight: Task<SCShareableContent?, Never>?

    static var age: TimeInterval { Date().timeIntervalSince(fetchedAt) }

    @discardableResult
    static func refresh() async -> SCShareableContent? {
        if let inFlight { return await inFlight.value }
        let task = Task { try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
        inFlight = task
        let result = await task.value
        inFlight = nil
        if let result {
            content = result
            fetchedAt = Date()
        }
        return result
    }
}

typealias WindowList = (entries: [WindowEntry], scWindows: [CGWindowID: SCWindow])

@MainActor
enum WindowProvider {
    /// Lists the "real" windows of an app: on-screen ones, minimized ones and titled ones on other Spaces.
    static func windows(
        for app: NSRunningApplication,
        in content: SCShareableContent,
        includeMinimized: Bool,
        includeOtherSpaces: Bool
    ) -> WindowList {
        let pid = app.processIdentifier
        let appHidden = app.isHidden
        let axWindows = axWindowStates(pid: pid)
        let visibleSpaces = WindowSpaces.visibleSpaceIDs()

        var entries: [WindowEntry] = []
        var map: [CGWindowID: SCWindow] = [:]
        for window in content.windows {
            guard window.owningApplication?.processID == pid,
                  window.windowLayer == 0,
                  window.frame.width >= 100, window.frame.height >= 60
            else { continue }

            let axState = axWindows[window.windowID]
            let title = window.title ?? ""
            // Off-screen windows without AX presence and without a title are usually internal helpers.
            guard window.isOnScreen || axState != nil || !title.isEmpty else { continue }

            let minimizedOrHidden = !window.isOnScreen && axState != nil && (axState?.minimized == true || appHidden)
            // AX only reports windows of the current Space, so off-screen + no AX = another Space... unless
            // the window is on no Space at all (created, never shown) or on a Space that is showing right
            // now (an invisible helper, e.g. an app's context-menu overlay): those never open anything.
            let onOtherSpace = !window.isOnScreen && axState == nil
            if onOtherSpace, let visibleSpaces, let spaces = WindowSpaces.spaceIDs(of: window.windowID),
               spaces.isEmpty || !spaces.isDisjoint(with: visibleSpaces) {
                continue
            }
            if minimizedOrHidden && !includeMinimized { continue }
            if onOtherSpace && !includeOtherSpaces { continue }

            entries.append(WindowEntry(
                id: window.windowID,
                pid: pid,
                title: title.isEmpty ? (app.localizedName ?? "") : title,
                size: window.frame.size,
                isMinimized: minimizedOrHidden
            ))
            map[window.windowID] = window
        }
        // Keep the AX (front-to-back) order when available, then the remaining ones.
        entries.sort { lhs, rhs in
            let l = axWindows[lhs.id]?.index ?? Int.max
            let r = axWindows[rhs.id]?.index ?? Int.max
            return l == r ? lhs.id < rhs.id : l < r
        }
        return (entries, map)
    }

    nonisolated static func thumbnail(for window: SCWindow, fitting maxSize: CGSize, scale: CGFloat) async -> NSImage? {
        let ratio = min(maxSize.width / window.frame.width, maxSize.height / window.frame.height, 1)
        let config = SCStreamConfiguration()
        config.width = max(1, Int(window.frame.width * ratio * scale))
        config.height = max(1, Int(window.frame.height * ratio * scale))
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true

        let filter = SCContentFilter(desktopIndependentWindow: window)
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: CGFloat(image.width) / scale,
                                                    height: CGFloat(image.height) / scale))
    }

    private struct AXWindowState { let index: Int; let minimized: Bool }

    private static func axWindowStates(pid: pid_t) -> [CGWindowID: AXWindowState] {
        let app = AXUIElementCreateApplication(pid)
        var result: [CGWindowID: AXWindowState] = [:]
        for (index, window) in app.elements(kAXWindowsAttribute).enumerated() {
            guard let id = window.windowID else { continue }
            result[id] = AXWindowState(index: index, minimized: window.bool(kAXMinimizedAttribute) ?? false)
        }
        return result
    }
}

/// Which Spaces windows are on (private SkyLight calls, as used by window managers). Every function returns
/// nil when the calls are unavailable, and the callers then keep their previous behavior.
@MainActor
enum WindowSpaces {
    private typealias MainConnectionFunction = @convention(c) () -> Int32
    private typealias CopySpacesForWindowsFunction = @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
    private typealias CopyManagedDisplaySpacesFunction = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let functions: (connection: Int32, spacesForWindows: CopySpacesForWindowsFunction,
                                   displaySpaces: CopyManagedDisplaySpacesFunction)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let main = dlsym(handle, "CGSMainConnectionID"),
              let spaces = dlsym(handle, "CGSCopySpacesForWindows"),
              let displays = dlsym(handle, "CGSCopyManagedDisplaySpaces")
        else { return nil }
        return (unsafeBitCast(main, to: MainConnectionFunction.self)(),
                unsafeBitCast(spaces, to: CopySpacesForWindowsFunction.self),
                unsafeBitCast(displays, to: CopyManagedDisplaySpacesFunction.self))
    }()

    /// The Space shown on each display right now.
    static func visibleSpaceIDs() -> Set<UInt64>? {
        guard let functions,
              let displays = functions.displaySpaces(functions.connection)?.takeRetainedValue() as? [[String: Any]]
        else { return nil }
        let ids = displays.compactMap { display in
            ((display["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? NSNumber)?.uint64Value
        }
        return ids.isEmpty ? nil : Set(ids)
    }

    /// The Spaces a window is on (empty: on none).
    static func spaceIDs(of windowID: CGWindowID) -> Set<UInt64>? {
        guard let functions,
              let spaces = functions.spacesForWindows(functions.connection, 7, [windowID] as CFArray)?
                .takeRetainedValue() as? [NSNumber]
        else { return nil }
        return Set(spaces.map(\.uint64Value))
    }
}

@MainActor
enum WindowActions {
    static func axWindow(pid: pid_t, id: CGWindowID) -> AXUIElement? {
        AXUIElementCreateApplication(pid).elements(kAXWindowsAttribute).first { $0.windowID == id }
    }

    static func focus(_ entry: WindowEntry) {
        let app = NSRunningApplication(processIdentifier: entry.pid)
        let window = axWindow(pid: entry.pid, id: entry.id)
        if let window, window.bool(kAXMinimizedAttribute) == true {
            window.set(kAXMinimizedAttribute, kCFBooleanFalse)
        }
        app?.activate()
        guard let window else { return }
        raise(window)
        // Activation may bring another window forward right after; raise again.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { raise(window) }
    }

    private nonisolated static func raise(_ window: AXUIElement) {
        window.set(kAXMainAttribute, kCFBooleanTrue)
        window.perform(kAXRaiseAction)
    }

    @discardableResult
    static func close(_ entry: WindowEntry) -> Bool {
        guard let window = axWindow(pid: entry.pid, id: entry.id),
              let button = window.element(kAXCloseButtonAttribute)
        else { return false }
        return button.perform(kAXPressAction)
    }
}
