import AppKit
import ApplicationServices

struct DockItem: Equatable {
    let title: String
    let appURL: URL?
    /// Icon frame in Cocoa screen coordinates, when it was hovered.
    let frame: CGRect

    static func == (lhs: DockItem, rhs: DockItem) -> Bool {
        lhs.title == rhs.title && lhs.appURL?.standardizedFileURL == rhs.appURL?.standardizedFileURL
    }

    var runningApplication: NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications
        if let url = appURL?.standardizedFileURL,
           let match = apps.first(where: { $0.bundleURL?.standardizedFileURL == url }) {
            return match
        }
        return apps.first { $0.localizedName == title && $0.activationPolicy == .regular }
    }
}

enum DockOrientation {
    case bottom, left, right

    static var current: DockOrientation {
        switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") {
        case "left": return .left
        case "right": return .right
        default: return .bottom
        }
    }
}

/// Where to anchor the preview so it stays put while Dock magnification resizes and shifts the icons.
@MainActor
enum DockGeometry {
    /// How far the resting Dock sits from the screen edge (learned from the icons; about 5 pt).
    private static var restInset: CGFloat = 5
    private static let maxRestInset: CGFloat = 12

    /// The icon's frame at a fixed size, whatever magnification is doing at the moment it was read: the
    /// resting icon (`magnified: false`, where the preview is attached, right on top of the Dock) or the
    /// fully magnified icon (`magnified: true`, the area where the pointer still counts as on the icon).
    /// The reported frame is the icon plus ~4 pt across and ~20 pt along, for the running indicator.
    /// Coming out of auto-hide the Dock reports icons while still sliding in, i.e. too close to the edge,
    /// so the frame is also pushed out to where the resting Dock is.
    static func anchor(for reported: CGRect, magnified: Bool = false) -> CGRect {
        let frame = settled(reported)
        let dock = UserDefaults(suiteName: "com.apple.dock")
        let tileSize = CGFloat(dock?.double(forKey: "tilesize") ?? 0)
        let largeSize = magnified && dock?.bool(forKey: "magnification") == true
            ? CGFloat(dock?.double(forKey: "largesize") ?? 0) : 0
        let maxIcon = max(tileSize, largeSize)
        switch DockOrientation.current {
        case .bottom:
            let extent = frame.height - frame.width + maxIcon + 4
            return CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: extent)
        case .left:
            let extent = frame.width - frame.height + maxIcon + 4
            return CGRect(x: frame.minX, y: frame.minY, width: extent, height: frame.height)
        case .right:
            let extent = frame.width - frame.height + maxIcon + 4
            return CGRect(x: frame.maxX - extent, y: frame.minY, width: extent, height: frame.height)
        }
    }
}

extension DockGeometry {
    /// The screen whose edge the Dock is on, for a Dock icon frame. With displays stacked (or side by
    /// side, for a side Dock) more than one screen lines up with the icon, and while the Dock slides in the
    /// icon can still be inside the neighbouring screen: take the screen whose Dock edge is closest.
    static func screen(for frame: CGRect) -> NSScreen? {
        let orientation = DockOrientation.current
        let candidates = NSScreen.screens.filter { screen in
            switch orientation {
            case .bottom: return screen.frame.minX <= frame.midX && frame.midX < screen.frame.maxX
            case .left, .right: return screen.frame.minY <= frame.midY && frame.midY < screen.frame.maxY
            }
        }
        func distance(_ screen: NSScreen) -> CGFloat {
            switch orientation {
            case .bottom: return abs(frame.minY - screen.frame.minY)
            case .left: return abs(frame.minX - screen.frame.minX)
            case .right: return abs(screen.frame.maxX - frame.maxX)
            }
        }
        return candidates.min { distance($0) < distance($1) } ?? NSScreen.main
    }

    private static func settled(_ frame: CGRect) -> CGRect {
        let orientation = DockOrientation.current
        guard let edge = screen(for: frame)?.frame else { return frame }
        var result = frame
        let inset: CGFloat
        switch orientation {
        case .bottom: inset = frame.minY - edge.minY
        case .left: inset = frame.minX - edge.minX
        case .right: inset = edge.maxX - frame.maxX
        }
        // A resting Dock sits ~5 pt from the edge; larger readings come from odd Dock states and would
        // push every later preview up (the learned value never shrinks), so ignore them.
        if inset > restInset, inset <= maxRestInset { restInset = inset }
        guard inset < restInset else { return frame }
        let shift = restInset - inset
        switch orientation {
        case .bottom: result.origin.y += shift
        case .left: result.origin.x += shift
        case .right: result.origin.x -= shift
        }
        return result
    }
}

/// Watches the Dock's AX list: the Dock "selects" the item under the mouse while hovering.
@MainActor
final class DockWatcher {
    var onHoverChange: ((DockItem?) -> Void)?

    private var observer: AXObserver?
    private var dockList: AXUIElement?
    private var retryTimer: Timer?
    private nonisolated static let dockBundleID = "com.apple.dock"

    func start() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.bundleIdentifier == Self.dockBundleID else { return }
            // Dock was restarted (e.g. `killall Dock`): re-attach once it is ready.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                MainActor.assumeIsolated { self?.attach() }
            }
        }
        attach()
    }

    var isAttached: Bool { observer != nil }

    private func attach() {
        detach()
        guard Permissions.hasAccessibility,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: Self.dockBundleID).first
        else { return scheduleRetry() }

        let dockApp = AXUIElementCreateApplication(dock.processIdentifier)
        guard let list = dockApp.elements(kAXChildrenAttribute).first(where: { $0.role == kAXListRole })
        else { return scheduleRetry() }

        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<DockWatcher>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { watcher.selectionChanged() }
        }

        var newObserver: AXObserver?
        guard AXObserverCreate(dock.processIdentifier, callback, &newObserver) == .success, let newObserver
        else { return scheduleRetry() }

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(newObserver, list, kAXSelectedChildrenChangedNotification as CFString, refcon)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(newObserver), .defaultMode)

        observer = newObserver
        dockList = list
        retryTimer?.invalidate()
        retryTimer = nil
        Log.app.info("Attached to Dock (pid \(dock.processIdentifier))")
    }

    private func detach() {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        observer = nil
        dockList = nil
    }

    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        Log.app.info("Dock attach failed (accessibility: \(Permissions.hasAccessibility)); retrying")
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryTimer?.invalidate()
                self.retryTimer = nil
                self.attach()
            }
        }
    }

    private func selectionChanged() {
        guard let list = dockList,
              let selected = list.elements(kAXSelectedChildrenAttribute).first,
              selected.subrole == "AXApplicationDockItem",
              let axFrame = selected.axFrame
        else {
            onHoverChange?(nil)
            return
        }
        let item = DockItem(
            title: selected.title ?? "",
            appURL: selected.url(kAXURLAttribute),
            frame: ScreenGeometry.cocoaRect(fromAX: axFrame)
        )
        Log.app.debug("Hovering Dock item \(item.title, privacy: .public)")
        onHoverChange?(item)
    }
}
