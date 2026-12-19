import AppKit
import ApplicationServices
import CoreGraphics

/// Detects whether the pointer is hovering over a supported app tab and can
/// simulate a middle-click to close that specific tab without switching to it first.
///
/// Supported apps include major browsers plus VS Code-based editors such as
/// Visual Studio Code, Cursor, Windsurf, Trae, and Antigravity.
/// When the pointer is not over a tab, the caller should fall back to the
/// normal close-window or quit-application action.
@MainActor
enum BrowserTabProbe {
    enum TabHostFamily {
        case webKit
        case generic
    }

    struct TabAncestryNode: Equatable {
        let role: String
        let subrole: String
        let title: String
        let matchedTabElement: Bool
    }

    private struct CachedHostSupport {
        let identity: HostCacheIdentity
        let isSupported: Bool
        let description: String
        let family: TabHostFamily
    }

    private struct HostCacheIdentity: Equatable {
        let bundleIdentifier: String?
        let bundleURL: URL?
        let executableURL: URL?
        let localizedName: String?

        init(application: NSRunningApplication) {
            bundleIdentifier = application.bundleIdentifier
            bundleURL = application.bundleURL
            executableURL = application.executableURL
            localizedName = application.localizedName
        }
    }

    // MARK: - Public API

    /// Returns `true` if the element at `appKitPoint` belongs to a supported tab host
    /// and appears to be a tab UI element.
    static func isBrowserTab(
        at appKitPoint: CGPoint,
        processIdentifier: pid_t
    ) -> Bool {
        guard
            let hostSupport = hostSupport(processIdentifier: processIdentifier),
            hostSupport.isSupported
        else {
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe skipped unsupported tab host pid=\(processIdentifier) at \(NSStringFromPoint(appKitPoint))"
            )
            return false
        }

        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return false
        }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        let initialAXPoint = geometry.axPoint(fromAppKitPoint: appKitPoint)
        var inspectedElements: [(element: AXUIElement, role: String)] = []
        let initialResult = inspectAXElementForTab(
            at: appKitPoint,
            axPoint: initialAXPoint,
            processIdentifier: processIdentifier,
            hostFamily: hostSupport.family,
            inspectedElements: &inspectedElements,
            allowSubtreeFallback: true
        )
        if initialResult.isTab {
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe result pid=\(processIdentifier) host=\(hostSupport.description) point=\(NSStringFromPoint(appKitPoint)) => tab"
            )
            return true
        }

        if initialResult.skipProximity {
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe result pid=\(processIdentifier) host=\(hostSupport.description) point=\(NSStringFromPoint(appKitPoint)) => not-tab (skipped proximity)"
            )
            return false
        }

        // AX frames can be slightly smaller than visual tab bounds (padding,
        // rounded corners). Retry with small offsets around the original point,
        // without re-running full-window subtree BFS fallbacks.
        let margin: CGFloat = 4
        for offset in proximityOffsets {
            let candidate = CGPoint(
                x: appKitPoint.x + offset.x * margin,
                y: appKitPoint.y + offset.y * margin
            )
            if inspectAXElementForTab(
                at: candidate,
                axPoint: geometry.axPoint(fromAppKitPoint: candidate),
                processIdentifier: processIdentifier,
                hostFamily: hostSupport.family,
                inspectedElements: &inspectedElements,
                allowSubtreeFallback: false
            ).isTab {
                DebugLog.debug(
                    DebugLog.dock,
                    "BrowserTabProbe result pid=\(processIdentifier) host=\(hostSupport.description) point=\(NSStringFromPoint(appKitPoint)) => tab (proximity hit at offset \(offset.x * margin), \(offset.y * margin))"
                )
                return true
            }
        }

        DebugLog.debug(
            DebugLog.dock,
            "BrowserTabProbe result pid=\(processIdentifier) host=\(hostSupport.description) point=\(NSStringFromPoint(appKitPoint)) => not-tab"
        )
        return false
    }

    private static let proximityOffsets: [CGPoint] = [
        CGPoint(x: 1, y: 0), CGPoint(x: -1, y: 0),
        CGPoint(x: 0, y: 1), CGPoint(x: 0, y: -1),
        CGPoint(x: 1, y: 1), CGPoint(x: -1, y: -1),
        CGPoint(x: 1, y: -1), CGPoint(x: -1, y: 1),
    ]

    /// Sends a synthetic middle-click (button 3) at the given AppKit coordinate.
    /// This closes the tab under the pointer in every major browser.
    @discardableResult
    static func simulateMiddleClick(at appKitPoint: CGPoint) -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty else {
            return false
        }
        let geometry = ScreenGeometry(screenFrames: screens.map(\.frame))
        let cgPoint = geometry.axPoint(fromAppKitPoint: appKitPoint)

        guard
            let mouseDown = CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseDown,
                mouseCursorPosition: cgPoint,
                mouseButton: .center
            ),
            let mouseUp = CGEvent(
                mouseEventSource: nil,
                mouseType: .otherMouseUp,
                mouseCursorPosition: cgPoint,
                mouseButton: .center
            )
        else {
            DebugLog.error(DebugLog.dock, "Failed to create CGEvent for middle-click at \(NSStringFromPoint(appKitPoint))")
            return false
        }

        mouseDown.flags = []
        mouseUp.flags = []
        mouseDown.post(tap: .cghidEventTap)
        mouseUp.post(tap: .cghidEventTap)

        DebugLog.info(
            DebugLog.dock,
            "Simulated middle-click at CG point \(NSStringFromPoint(cgPoint)) (AppKit \(NSStringFromPoint(appKitPoint)))"
        )

        return true
    }

    /// Sends a synthetic middle-click at the current mouse location.
    @discardableResult
    static func simulateMiddleClickAtMouseLocation() -> Bool {
        simulateMiddleClick(at: NSEvent.mouseLocation)
    }

    // MARK: - Supported App Identification

    private static let knownBrowserBundleIdentifiers: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.microsoft.edgemac",
        "org.mozilla.firefox",
        "org.mozilla.firefoxdeveloperedition",
        "org.mozilla.nightly",
        "company.thebrowser.Browser",       // Arc
        "com.brave.Browser",
        "com.brave.Browser.beta",
        "com.brave.Browser.nightly",
        "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera",
        "com.operasoftware.OperaGX",
        "com.kagi.kagimacOS",               // Orion
        "org.chromium.Chromium",
        "com.nickvision.nickelchrome",       // Nickel
    ]

    private static let webKitBrowserBundleIdentifiers: Set<String> = [
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
        "com.kagi.kagimacOS",               // Orion
    ]

    private static let knownEditorBundleIdentifiers: Set<String> = [
        "com.microsoft.VSCode",
        "com.microsoft.VSCodeInsiders",
        "com.vscodium",
        "org.vscodium",
        "com.google.antigravity",
    ]

    private static let knownTabCloseBundleIdentifiers = knownBrowserBundleIdentifiers
        .union(knownEditorBundleIdentifiers)

    private static let knownEditorNames: Set<String> = [
        "visual studio code",
        "visual studio code - insiders",
        "vscodium",
        "code - oss",
        "cursor",
        "windsurf",
        "trae",
        "antigravity",
        "void",
        "pearai",
        "kiro",
    ]

    /// Cache resolved host support per PID to avoid repeated lookups.
    private static var hostSupportCache: [pid_t: CachedHostSupport] = [:]

    static func supportsTabCloseHost(bundleIdentifier: String?, localizedName: String?) -> Bool {
        if let bundleIdentifier, knownTabCloseBundleIdentifiers.contains(bundleIdentifier) {
            return true
        }

        guard let localizedName else {
            return false
        }

        let normalizedName = localizedName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return knownEditorNames.contains(normalizedName)
    }

    private static func hostSupport(processIdentifier: pid_t) -> CachedHostSupport? {
        guard let app = NSRunningApplication(processIdentifier: processIdentifier) else {
            hostSupportCache.removeValue(forKey: processIdentifier)
            return nil
        }

        let identity = HostCacheIdentity(application: app)
        if let cached = hostSupportCache[processIdentifier], cached.identity == identity {
            return cached
        }

        let isSupported = supportsTabCloseHost(
            bundleIdentifier: app.bundleIdentifier,
            localizedName: app.localizedName
        )
        let support = CachedHostSupport(
            identity: identity,
            isSupported: isSupported,
            description: hostDescription(for: app),
            family: tabHostFamily(bundleIdentifier: app.bundleIdentifier)
        )
        hostSupportCache[processIdentifier] = support
        return support
    }

    private static func hostDescription(for app: NSRunningApplication) -> String {
        let description = [app.localizedName, app.bundleIdentifier]
            .compactMap { $0 }
            .joined(separator: " / ")
        return description.isEmpty ? "<unknown>" : description
    }

    private static func tabHostFamily(bundleIdentifier: String?) -> TabHostFamily {
        guard
            let bundleIdentifier,
            webKitBrowserBundleIdentifiers.contains(bundleIdentifier)
        else {
            return .generic
        }

        return .webKit
    }

    // MARK: - AX Tab Detection

    /// Known AX roles and subroles that indicate a tab element in various browsers.
    private static let tabRoles: Set<String> = [
        "AXTab",           // Chrome, Chromium-based
        "AXRadioButton",   // Safari (with AXTabButton subrole)
    ]

    private static let tabSubroles: Set<String> = [
        "AXTabButton",  // Safari
    ]

    private static let browserChromeContainerRoles: Set<String> = [
        "AXToolbar",
        "AXTabGroup",
    ]

    private static let pageContentRoles: Set<String> = [
        "AXWebArea",
        "AXDocument",
        "AXDocumentArticle",
    ]

    private static let pageContentSubroles: Set<String> = [
        "AXTabPanel",
    ]

    private static let flattenedTabContainerRoles: Set<String> = [
        "AXGroup",
        "AXTabGroup",
        "AXToolbar",
        "AXWindow",
        "<nil>",
    ]

    private static func inspectAXElementForTab(
        at appKitPoint: CGPoint,
        axPoint: CGPoint,
        processIdentifier: pid_t,
        hostFamily: TabHostFamily,
        inspectedElements: inout [(element: AXUIElement, role: String)],
        allowSubtreeFallback: Bool
    ) -> (isTab: Bool, skipProximity: Bool) {
        guard let element = AXAttributeReader.hitElement(atAXPoint: axPoint) else {
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe hit-test failed at AX point \(NSStringFromPoint(axPoint)) (AppKit \(NSStringFromPoint(appKitPoint)))"
            )
            return (false, false)
        }
        if let hitPID = AXAttributeReader.processIdentifier(of: element), hitPID != processIdentifier {
            // Another app's overlay/popover covers this point; do not probe ±4px behind it.
            return (false, true)
        }

        if let existing = inspectedElements.first(where: { AXAttributeReader.sameElement($0.element, element) }) {
            guard allowSubtreeFallback, flattenedTabContainerRoles.contains(existing.role) else {
                return (false, false)
            }
            return (
                windowSubtreeContainsTab(
                    for: element,
                    at: axPoint,
                    hostFamily: hostFamily
                ),
                false
            )
        }

        // Walk the element and its ancestors, then validate the full ancestry so
        // page-level ARIA tab widgets do not masquerade as browser chrome tabs.
        var current: AXUIElement? = element
        let maxDepth = 10
        var ancestry: [TabAncestryNode] = []
        let includeTitlesInLog = DebugLog.isEnabled
        var interruptionReason: String?

        for _ in 0..<maxDepth {
            guard let node = current else { break }

            let role = AXAttributeReader.string(kAXRoleAttribute as CFString, from: node) ?? "<nil>"
            let subrole = AXAttributeReader.string(kAXSubroleAttribute as CFString, from: node) ?? "<nil>"
            let title = includeTitlesInLog
                ? AXAttributeReader.string(kAXTitleAttribute as CFString, from: node) ?? "<nil>"
                : ""
            let matchedTabElement = isTabElement(
                node,
                role: role,
                subrole: subrole,
                at: axPoint,
                hostFamily: hostFamily
            )
            ancestry.append(
                TabAncestryNode(
                    role: role,
                    subrole: subrole,
                    title: title,
                    matchedTabElement: matchedTabElement
                )
            )

            guard let parent = AXAttributeReader.element(kAXParentAttribute as CFString, from: node) else {
                interruptionReason = "stopped parent walk"
                break
            }

            current = parent
        }

        let hitRole = ancestry.first?.role ?? "<nil>"
        inspectedElements.append((element: element, role: hitRole))

        if logAndReturnAncestryVerdict(
            ancestry,
            hostFamily: hostFamily,
            axPoint: axPoint,
            appKitPoint: appKitPoint,
            interruptionReason: interruptionReason
        ) {
            return (true, false)
        }

        let inPageContent = isInsidePageContentScrollArea(ancestry)
        if inPageContent {
            return (false, true)
        }

        guard allowSubtreeFallback else {
            return (false, false)
        }

        let subtreeMatched = windowSubtreeContainsTab(
            for: element,
            at: axPoint,
            hostFamily: hostFamily
        )
        return (subtreeMatched, false)
    }

    private static func axFrame(of element: AXUIElement) -> CGRect? {
        if let rect = AXAttributeReader.rect("AXFrame" as CFString, from: element) {
            return rect
        }
        guard
            let position = AXAttributeReader.point(kAXPositionAttribute as CFString, from: element),
            let size = AXAttributeReader.size(kAXSizeAttribute as CFString, from: element)
        else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private static func windowSubtreeContainsTab(
        for element: AXUIElement,
        at axPoint: CGPoint,
        hostFamily: TabHostFamily
    ) -> Bool {
        guard let window = AXAttributeReader.window(containing: element) else {
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe could not resolve a window for subtree fallback at AX point \(NSStringFromPoint(axPoint))"
            )
            return false
        }

        let subtreeMatched = containsTab(
            at: axPoint,
            in: window,
            hostFamily: hostFamily,
            frame: { axFrame(of: $0) },
            role: { AXAttributeReader.string(kAXRoleAttribute as CFString, from: $0) ?? "<nil>" },
            subrole: { AXAttributeReader.string(kAXSubroleAttribute as CFString, from: $0) ?? "<nil>" },
            title: { AXAttributeReader.string(kAXTitleAttribute as CFString, from: $0) ?? "" },
            supportsPressAction: { AXAttributeReader.actionNames(of: $0).contains("AXPress") },
            children: { AXAttributeReader.elements(kAXChildrenAttribute as CFString, from: $0) }
        )
        DebugLog.debug(
            DebugLog.dock,
            "BrowserTabProbe window subtree fallback at AX point \(NSStringFromPoint(axPoint)) => \(subtreeMatched ? "tab" : "not-tab")"
        )
        return subtreeMatched
    }

    private static func isInsidePageContentScrollArea(_ ancestry: [TabAncestryNode]) -> Bool {
        for (index, node) in ancestry.enumerated() where pageContentRoles.contains(node.role) {
            if index + 1 < ancestry.count, ancestry[index + 1].role == "AXScrollArea" {
                return true
            }
            if node.role == "AXWebArea" {
                return true
            }
        }
        return false
    }

    static func acceptsMatchedTabAncestry(
        _ ancestry: [TabAncestryNode],
        hostFamily: TabHostFamily
    ) -> Bool {
        guard ancestry.contains(where: \.matchedTabElement) else {
            return false
        }

        if ancestry.contains(where: isPageContentMarker) {
            return false
        }

        guard containsSafariStyleTabButton(ancestry) else {
            return true
        }

        return hostFamily == .webKit ||
            ancestry.contains(where: isBrowserChromeContainer)
    }

    static func containsTab<Node>(
        at point: CGPoint,
        in root: Node,
        hostFamily: TabHostFamily,
        maxDepth: Int = 12,
        maxVisitedNodes: Int = 256,
        frame: (Node) -> CGRect?,
        role: (Node) -> String,
        subrole: (Node) -> String,
        title: (Node) -> String = { _ in "" },
        supportsPressAction: (Node) -> Bool = { _ in false },
        children: (Node) -> [Node]
    ) -> Bool {
        var queue: [(node: Node, depth: Int, ancestors: [TabAncestryNode])] = [
            (root, 0, []),
        ]
        var nextIndex = 0
        var visitedNodes = 0

        while nextIndex < queue.count, visitedNodes < maxVisitedNodes {
            let (node, depth, ancestors) = queue[nextIndex]
            nextIndex += 1
            visitedNodes += 1

            let nodeRole = role(node)
            let nodeSubrole = subrole(node)
            let matchedTabElement = isTabElement(
                role: nodeRole,
                subrole: nodeSubrole
            ) || (
                nodeRole == "AXGroup" &&
                    ancestors.contains { $0.role == "AXTabGroup" } &&
                    !title(node).isEmpty &&
                    supportsPressAction(node)
            )
            let ancestry = [
                TabAncestryNode(
                    role: nodeRole,
                    subrole: nodeSubrole,
                    title: "",
                    matchedTabElement: matchedTabElement
                ),
            ] + ancestors

            if matchedTabElement,
               acceptsMatchedTabAncestry(ancestry, hostFamily: hostFamily),
               let nodeFrame = frame(node),
               nodeFrame.contains(point)
            {
                return true
            }

            if isPageContentMarker(ancestry[0]) {
                continue
            }

            guard depth < maxDepth else {
                continue
            }

            for child in children(node) {
                if let childFrame = frame(child), !childFrame.contains(point) {
                    continue
                }
                queue.append((child, depth + 1, ancestry))
            }
        }

        return false
    }

    private static func logAndReturnAncestryVerdict(
        _ ancestry: [TabAncestryNode],
        hostFamily: TabHostFamily,
        axPoint: CGPoint,
        appKitPoint: CGPoint,
        interruptionReason: String? = nil
    ) -> Bool {
        let ancestrySummary = formattedAncestry(ancestry)

        if ancestry.contains(where: \.matchedTabElement) {
            let isAccepted = acceptsMatchedTabAncestry(
                ancestry,
                hostFamily: hostFamily
            )
            let interruptionSuffix = interruptionReason.map { " after \($0)" } ?? ""
            DebugLog.debug(
                DebugLog.dock,
                "BrowserTabProbe \(isAccepted ? "matched" : "rejected") tab ancestry at AX point \(NSStringFromPoint(axPoint))\(interruptionSuffix): [\(ancestrySummary)]"
            )
            return isAccepted
        }

        let interruptionPrefix = interruptionReason.map { "\($0); " } ?? ""
        DebugLog.debug(
            DebugLog.dock,
            "BrowserTabProbe \(interruptionPrefix)no tab match at AX point \(NSStringFromPoint(axPoint)) (AppKit \(NSStringFromPoint(appKitPoint))); ancestry [\(ancestrySummary)]"
        )
        return false
    }

    private static func formattedAncestry(_ ancestry: [TabAncestryNode]) -> String {
        ancestry.enumerated()
            .map { depth, node in
                let matchedPrefix = node.matchedTabElement ? "*" : ""
                return "d\(depth):\(matchedPrefix)\(node.role)/\(node.subrole)/\(node.title)"
            }
            .joined(separator: " -> ")
    }

    private static func isPageContentMarker(_ node: TabAncestryNode) -> Bool {
        pageContentRoles.contains(node.role) ||
            pageContentSubroles.contains(node.subrole) ||
            node.subrole.hasPrefix("AXLandmark")
    }

    private static func containsSafariStyleTabButton(_ ancestry: [TabAncestryNode]) -> Bool {
        ancestry.contains { node in
            node.matchedTabElement &&
                node.role == "AXRadioButton" &&
                tabSubroles.contains(node.subrole)
        }
    }

    private static func isBrowserChromeContainer(_ node: TabAncestryNode) -> Bool {
        browserChromeContainerRoles.contains(node.role)
    }

    private static func isTabElement(
        _ element: AXUIElement,
        role: String,
        subrole: String,
        at axPoint: CGPoint,
        hostFamily: TabHostFamily
    ) -> Bool {
        guard role != "<nil>" else {
            return false
        }

        // Chromium may expose a top-level AXTabGroup for the full strip, so we
        // only treat it as a tab hit when a point-contained child looks like a tab.
        if role == "AXTabGroup" {
            return tabGroupContainsTab(
                at: axPoint,
                within: element,
                hostFamily: hostFamily
            )
        }

        return isTabElement(
            role: role,
            subrole: subrole
        )
    }

    static func isTabElement(
        role: String,
        subrole: String
    ) -> Bool {
        // Direct tab role match (Chrome, Chromium-based).
        if tabRoles.contains(role) {
            // For AXRadioButton, further verify the subrole is AXTabButton (Safari).
            if role == "AXRadioButton" {
                return tabSubroles.contains(subrole)
            }
            return true
        }

        // Some browsers expose tab groups; check subrole on other roles too.
        return tabSubroles.contains(subrole)
    }

    private static func tabGroupContainsTab(
        at axPoint: CGPoint,
        within tabGroup: AXUIElement,
        hostFamily: TabHostFamily
    ) -> Bool {
        containsTab(
            at: axPoint,
            in: tabGroup,
            hostFamily: hostFamily,
            maxDepth: 3,
            frame: { axFrame(of: $0) },
            role: { AXAttributeReader.string(kAXRoleAttribute as CFString, from: $0) ?? "" },
            subrole: { AXAttributeReader.string(kAXSubroleAttribute as CFString, from: $0) ?? "" },
            title: { AXAttributeReader.string(kAXTitleAttribute as CFString, from: $0) ?? "" },
            supportsPressAction: { AXAttributeReader.actionNames(of: $0).contains("AXPress") },
            children: { AXAttributeReader.elements(kAXChildrenAttribute as CFString, from: $0) }
        )
    }

    // MARK: - Cache Maintenance

    static func clearCache() {
        hostSupportCache.removeAll()
    }
}
