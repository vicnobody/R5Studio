import AppKit
import QuartzCore
import SwiftUI

// MARK: - Window-Wide Keyboard Shortcut Monitor

struct WindowKeyboardShortcutMonitor: NSViewRepresentable {
    let viewModel: LibraryViewModel

    func makeNSView(context: Context) -> KeyboardShortcutMonitorNSView {
        let view = KeyboardShortcutMonitorNSView()
        view.viewModel = viewModel
        return view
    }

    func updateNSView(_ nsView: KeyboardShortcutMonitorNSView, context: Context) {
        nsView.viewModel = viewModel
    }
}

final class KeyboardShortcutMonitorNSView: NSView {
    weak var viewModel: LibraryViewModel?
    nonisolated(unsafe) private var monitor: Any?
    nonisolated(unsafe) private var notificationObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var panTimer: Timer?
    private weak var observedWindow: NSWindow?

    // 60/120fps physics-based WASD pan state
    private var heldWASD: Set<Character> = []
    private var panVelocityX: CGFloat = 0
    private var panVelocityY: CGFloat = 0
    private var lastPanTickTime: CFTimeInterval = 0
    private var lastExpectedPanOffset: CGSize? = nil

    private static let baseAcceleration: CGFloat = 6500.0
    private static let baseMaxSpeed: CGFloat = 2600.0
    private static let baseInitialImpulse: CGFloat = 300.0
    private static let dampingRate: CGFloat = 16.0
    private static let stopSpeedThreshold: CGFloat = 1.0

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let win = window {
            if observedWindow !== win {
                tearDownObservers()
                installWindowObservers(for: win)
                observedWindow = win
            }
            if monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                    guard let self, let win = self.window, event.window === win else { return event }
                    guard let viewModel = self.viewModel else { return event }

                    if event.type == .keyUp {
                        let lower = (event.charactersIgnoringModifiers ?? "").lowercased()
                        let keyCode = event.keyCode
                        let consumed = MainActor.assumeIsolated {
                            self.handleKeyUp(lowerChars: lower, keyCode: keyCode)
                        }
                        return consumed ? nil : event
                    }

                    // Priority 1: Do not intercept typing in text fields or text views (e.g. caption TextEditor)
                    if let responder = win.firstResponder, responder is NSText || responder is NSTextView {
                        MainActor.assumeIsolated {
                            if !self.heldWASD.isEmpty || self.panTimer != nil {
                                self.resetWASDState()
                            }
                        }
                        return event
                    }

                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    let keyCode = event.keyCode
                    let chars = event.charactersIgnoringModifiers ?? ""

                    // Left Arrow (123) / Right Arrow (124) — with optional Shift to extend selection
                    if keyCode == 123 {
                        let allowedFlags: NSEvent.ModifierFlags = [.numericPad, .function]
                        let extra = flags.subtracting(allowedFlags)
                        if extra == .shift {
                            MainActor.assumeIsolated { viewModel.extendSelectionPrevious() }
                            return nil
                        } else if extra.isEmpty {
                            MainActor.assumeIsolated { viewModel.selectPreviousPhoto() }
                            return nil
                        }
                    } else if keyCode == 124 {
                        let allowedFlags: NSEvent.ModifierFlags = [.numericPad, .function]
                        let extra = flags.subtracting(allowedFlags)
                        if extra == .shift {
                            MainActor.assumeIsolated { viewModel.extendSelectionNext() }
                            return nil
                        } else if extra.isEmpty {
                            MainActor.assumeIsolated { viewModel.selectNextPhoto() }
                            return nil
                        }
                    }

                    // Cmd+A -> Select All Filtered Photos
                    if flags == .command && chars.lowercased() == "a" {
                        MainActor.assumeIsolated { viewModel.selectAllFiltered() }
                        return nil
                    }

                    // Quick develop parameter shortcuts (no modifiers, active in toolbar & photo edit):
                    // R/T: Exposure -/+, F/G: Contrast -/+, V/B: Temp -/+, Y/U: Tint -/+, H/J: Vibrance -/+, N/M: Saturation -/+
                    if flags.isEmpty {
                        let lower = chars.lowercased()
                        let handledEditKey: Bool = MainActor.assumeIsolated {
                            guard viewModel.primaryPhoto != nil else { return false }
                            switch lower {
                            case "r":
                                viewModel.updatePrimaryEdits(label: "曝光 -") { $0.exposure = max(-4.0, $0.exposure - 0.10) }
                                return true
                            case "t":
                                viewModel.updatePrimaryEdits(label: "曝光 +") { $0.exposure = min(4.0, $0.exposure + 0.10) }
                                return true
                            case "f":
                                viewModel.updatePrimaryEdits(label: "對比 -") { $0.contrast = max(-1.0, $0.contrast - 0.05) }
                                return true
                            case "g":
                                viewModel.updatePrimaryEdits(label: "對比 +") { $0.contrast = min(1.0, $0.contrast + 0.05) }
                                return true
                            case "v":
                                viewModel.updatePrimaryEdits(label: "色溫 -") { $0.temperatureShift = max(-2000, $0.temperatureShift - 100) }
                                return true
                            case "b":
                                viewModel.updatePrimaryEdits(label: "色溫 +") { $0.temperatureShift = min(2000, $0.temperatureShift + 100) }
                                return true
                            case "y":
                                viewModel.updatePrimaryEdits(label: "色調 -") { $0.tintShift = max(-150, $0.tintShift - 5) }
                                return true
                            case "u":
                                viewModel.updatePrimaryEdits(label: "色調 +") { $0.tintShift = min(150, $0.tintShift + 5) }
                                return true
                            case "h":
                                viewModel.updatePrimaryEdits(label: "鮮豔 -") { $0.vibrance = max(-1.0, $0.vibrance - 0.05) }
                                return true
                            case "j":
                                viewModel.updatePrimaryEdits(label: "鮮豔 +") { $0.vibrance = min(1.0, $0.vibrance + 0.05) }
                                return true
                            case "n":
                                viewModel.updatePrimaryEdits(label: "飽和 -") { $0.saturation = max(-1.0, $0.saturation - 0.05) }
                                return true
                            case "m":
                                viewModel.updatePrimaryEdits(label: "飽和 +") { $0.saturation = min(1.0, $0.saturation + 0.05) }
                                return true
                            case "[":
                                viewModel.adjustActiveBrushSize(delta: -6)
                                return viewModel.activeAITool == .healingBrush || viewModel.activeAITool == .inpaint
                            case "]":
                                viewModel.adjustActiveBrushSize(delta: 6)
                                return viewModel.activeAITool == .healingBrush || viewModel.activeAITool == .inpaint
                            case "\\":
                                viewModel.toggleBeforeAfter()
                                return true
                            default:
                                return false
                            }
                        }
                        if handledEditKey { return nil }
                    }

                    // Cmd+Delete / Cmd+Backspace -> Empty Trash prompt when viewing trash
                    if flags.subtracting([.numericPad, .function]) == .command && (keyCode == 51 || keyCode == 117) {
                        let handled = MainActor.assumeIsolated { () -> Bool in
                            guard viewModel.viewingTrash, !viewModel.trashedPhotos.isEmpty else { return false }
                            viewModel.showEmptyTrashAlert = true
                            return true
                        }
                        if handled { return nil }
                    }

                    // Zoom shortcuts: Ctrl/Cmd + (+/=), Ctrl/Cmd + (-), Ctrl/Cmd + 0
                    let baseFlags = flags.subtracting([.numericPad, .function])
                    let isZoomModifier = baseFlags == .control
                        || baseFlags == .command
                        || baseFlags == [.control, .shift]
                        || baseFlags == [.command, .shift]
                    if isZoomModifier {
                        // keyCode 24 = '=' / '+', keyCode 69 = keypad '+'
                        // keyCode 27 = '-' / '_', keyCode 78 = keypad '-'
                        // keyCode 29 = '0', keyCode 82 = keypad '0'
                        if chars == "+" || chars == "=" || keyCode == 24 || keyCode == 69 {
                            MainActor.assumeIsolated { viewModel.zoomIn() }
                            return nil
                        }
                        if chars == "-" || chars == "_" || keyCode == 27 || keyCode == 78 {
                            MainActor.assumeIsolated { viewModel.zoomOut() }
                            return nil
                        }
                        if chars == "0" || keyCode == 29 || keyCode == 82 {
                            MainActor.assumeIsolated { viewModel.resetZoom() }
                            return nil
                        }
                    }

                    // Unmodified single-key shortcuts: 0-5 star ratings, R crop, \ before/after, Delete/Backspace trash/restore, WASD smooth pan when zoomed
                    let cleanFlags = flags.subtracting([.capsLock, .numericPad, .function])
                    if cleanFlags.isEmpty {
                        if keyCode == 51 || keyCode == 117 {
                            MainActor.assumeIsolated {
                                if viewModel.viewingTrash {
                                    viewModel.restoreFromTrash()
                                } else {
                                    viewModel.moveToTrash()
                                }
                            }
                            return nil
                        }
                        let lower = chars.lowercased()
                        if let digit = Int(chars), (0...5).contains(digit) {
                            MainActor.assumeIsolated { viewModel.setRating(digit) }
                            return nil
                        }
                        if lower == "r" {
                            MainActor.assumeIsolated {
                                viewModel.isCropping.toggle()
                                viewModel.schedulePreviewRender()
                            }
                            return nil
                        }
                        if chars == "\\" {
                            MainActor.assumeIsolated { viewModel.toggleBeforeAfter() }
                            return nil
                        }
                        if let wasdKey = Self.wasdCharacter(for: lower, keyCode: keyCode) {
                            let handled = MainActor.assumeIsolated { () -> Bool in
                                // Priority 2: Pointer over filmstrip -> navigate previous/next photo
                                if viewModel.isPointerOverFilmstrip {
                                    self.resetWASDState()
                                    switch wasdKey {
                                    case "a", "w":
                                        viewModel.selectPreviousPhoto()
                                    case "d", "s":
                                        viewModel.selectNextPhoto()
                                    default:
                                        break
                                    }
                                    return true
                                }

                                // Priority 3: Pointer over photo canvas -> 120Hz smooth WASD pan when zoomed
                                if viewModel.zoomScale > 1.01 && !viewModel.isCropping {
                                    self.handleWASDKeyDown(wasdKey, isRepeat: event.isARepeat, viewModel: viewModel)
                                    return true
                                }

                                return false
                            }
                            if handled {
                                return nil
                            }
                        }
                    }

                    return event
                }
            }
        } else {
            resetWASDState()
            tearDownObservers()
            observedWindow = nil
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }

    private static func wasdCharacter(for lowerChars: String, keyCode: UInt16) -> Character? {
        if let first = lowerChars.first, first == "w" || first == "a" || first == "s" || first == "d" {
            return first
        }
        switch keyCode {
        case 13: return "w"
        case 0: return "a"
        case 1: return "s"
        case 2: return "d"
        default: return nil
        }
    }

    private func installWindowObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        let appResign = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetWASDState()
            }
        }
        let winResign = center.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resetWASDState()
            }
        }
        notificationObservers = [appResign, winResign]
    }

    private func tearDownObservers() {
        let center = NotificationCenter.default
        for token in notificationObservers {
            center.removeObserver(token)
        }
        notificationObservers.removeAll()
    }

    private func handleWASDKeyDown(_ key: Character, isRepeat: Bool, viewModel: LibraryViewModel) {
        let isFreshPress = heldWASD.insert(key).inserted
        if isFreshPress && !isRepeat {
            let zoomFactor = sqrt(max(1.0, viewModel.zoomScale))
            let impulse = Self.baseInitialImpulse * zoomFactor
            switch key {
            case "a":
                if panVelocityX >= -10 && panVelocityX < impulse { panVelocityX = impulse }
            case "d":
                if panVelocityX <= 10 && panVelocityX > -impulse { panVelocityX = -impulse }
            case "w":
                if panVelocityY >= -10 && panVelocityY < impulse { panVelocityY = impulse }
            case "s":
                if panVelocityY <= 10 && panVelocityY > -impulse { panVelocityY = -impulse }
            default:
                break
            }
        }
        startPanTimerIfNeeded()
    }

    private func handleKeyUp(lowerChars: String, keyCode: UInt16) -> Bool {
        guard !heldWASD.isEmpty else { return false }
        if let key = Self.wasdCharacter(for: lowerChars, keyCode: keyCode),
           heldWASD.remove(key) != nil {
            return true
        }
        return false
    }

    private func startPanTimerIfNeeded() {
        guard panTimer == nil else { return }
        lastPanTickTime = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepWASDPan()
            }
        }
        timer.tolerance = 0
        RunLoop.main.add(timer, forMode: .common)
        panTimer = timer
    }

    private func stopPanTimer() {
        panTimer?.invalidate()
        panTimer = nil
        lastPanTickTime = 0
    }

    private func resetWASDState() {
        heldWASD.removeAll()
        panVelocityX = 0
        panVelocityY = 0
        lastExpectedPanOffset = nil
        stopPanTimer()
    }

    private func stepWASDPan() {
        guard let viewModel = self.viewModel,
              !viewModel.isPointerOverFilmstrip,
              viewModel.zoomScale > 1.01,
              !viewModel.isCropping else {
            resetWASDState()
            return
        }

        if let responder = window?.firstResponder, responder is NSText || responder is NSTextView {
            resetWASDState()
            return
        }

        let now = CACurrentMediaTime()
        let rawDt = lastPanTickTime > 0 ? (now - lastPanTickTime) : (1.0 / 120.0)
        let dt = CGFloat(min(max(rawDt, 1.0 / 240.0), 1.0 / 30.0))
        lastPanTickTime = now

        // If ZoomablePhotoCanvas clamped panOffset against an image edge on the previous step,
        // zero out that axis's velocity so reversing direction has zero sticky lag.
        let currentPan = viewModel.panOffset
        if let expected = lastExpectedPanOffset {
            let diffX = expected.width - currentPan.width
            if abs(diffX) > 0.05 {
                if (diffX > 0 && panVelocityX > 0) || (diffX < 0 && panVelocityX < 0) {
                    panVelocityX = 0
                }
            }
            let diffY = expected.height - currentPan.height
            if abs(diffY) > 0.05 {
                if (diffY > 0 && panVelocityY > 0) || (diffY < 0 && panVelocityY < 0) {
                    panVelocityY = 0
                }
            }
        }

        // Compute normalized desired direction from currently held WASD keys
        var dirX: CGFloat = 0
        if heldWASD.contains("a") { dirX += 1 }
        if heldWASD.contains("d") { dirX -= 1 }
        var dirY: CGFloat = 0
        if heldWASD.contains("w") { dirY += 1 }
        if heldWASD.contains("s") { dirY -= 1 }

        let dirLen = hypot(dirX, dirY)
        if dirLen > 1.0 {
            dirX /= dirLen
            dirY /= dirLen
        }

        let zoomFactor = sqrt(max(1.0, viewModel.zoomScale))
        let accel = Self.baseAcceleration * zoomFactor
        let maxSpeed = Self.baseMaxSpeed * zoomFactor
        let damping = exp(-Self.dampingRate * dt)

        if dirX != 0 {
            let reversing = (dirX > 0 && panVelocityX < 0) || (dirX < 0 && panVelocityX > 0)
            panVelocityX += dirX * (reversing ? accel * 2.5 : accel) * dt
        } else {
            panVelocityX *= damping
            if abs(panVelocityX) < Self.stopSpeedThreshold { panVelocityX = 0 }
        }

        if dirY != 0 {
            let reversing = (dirY > 0 && panVelocityY < 0) || (dirY < 0 && panVelocityY > 0)
            panVelocityY += dirY * (reversing ? accel * 2.5 : accel) * dt
        } else {
            panVelocityY *= damping
            if abs(panVelocityY) < Self.stopSpeedThreshold { panVelocityY = 0 }
        }

        let speed = hypot(panVelocityX, panVelocityY)
        if speed > maxSpeed, speed > 0 {
            let scale = maxSpeed / speed
            panVelocityX *= scale
            panVelocityY *= scale
        }

        let dx = panVelocityX * dt
        let dy = panVelocityY * dt
        if abs(dx) > 0.001 || abs(dy) > 0.001 {
            let nextPan = CGSize(
                width: currentPan.width + dx,
                height: currentPan.height + dy
            )
            lastExpectedPanOffset = nextPan
            viewModel.panOffset = nextPan
        } else {
            lastExpectedPanOffset = nil
        }

        if heldWASD.isEmpty && hypot(panVelocityX, panVelocityY) <= Self.stopSpeedThreshold {
            panVelocityX = 0
            panVelocityY = 0
            lastExpectedPanOffset = nil
            stopPanTimer()
        }
    }

    deinit {
        panTimer?.invalidate()
        let center = NotificationCenter.default
        for token in notificationObservers {
            center.removeObserver(token)
        }
        if let monitor { NSEvent.removeMonitor(monitor) }
    }
}

// MARK: - Dual-Screen Photo Window Controller

@MainActor
public final class DualScreenWindowController: NSObject, NSWindowDelegate {
    public static let shared = DualScreenWindowController()

    private var photoWindow: NSWindow?
    private weak var boundViewModel: LibraryViewModel?
    private var photoScreenIndex: Int?
    private var isSwappingScreens: Bool = false

    private override init() {
        super.init()
    }

    public func sync(isDualScreenMode: Bool, viewModel: LibraryViewModel) {
        if isDualScreenMode {
            open(viewModel: viewModel)
        } else {
            close()
        }
    }

    public func open(viewModel: LibraryViewModel) {
        boundViewModel = viewModel

        if let existing = photoWindow {
            existing.contentView = NSHostingView(rootView: DualScreenPhotoOnlyView(viewModel: viewModel))
            positionWindowOnTargetScreen(existing)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        // Re-evaluate HDR display priority whenever entering dual-screen mode
        photoScreenIndex = nil

        let targetFrame = preferredPhotoWindowFrame()
        let window = NSWindow(
            contentRect: targetFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = L("VividStudio — 照片預覽 (雙螢幕)", "VividStudio — Photo Preview (Dual Screen)")
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .black
        window.isOpaque = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenPrimary]
        window.contentView = NSHostingView(rootView: DualScreenPhotoOnlyView(viewModel: viewModel))
        window.delegate = self

        positionWindowOnTargetScreen(window)
        window.makeKeyAndOrderFront(nil)
        self.photoWindow = window

        let screenCount = NSScreen.screens.count
        if screenCount > 1 {
            viewModel.statusMessage = L("已開啟雙螢幕模式：照片視窗已移至第二螢幕", "Dual-Screen Mode active: photo window moved to secondary display")
        } else {
            viewModel.statusMessage = L("已開啟雙螢幕模式：獨立照片視窗已開啟", "Dual-Screen Mode active: standalone photo window opened")
        }
    }

    public func close() {
        guard let window = photoWindow else { return }
        window.delegate = nil
        window.close()
        photoWindow = nil
    }

    @discardableResult
    public func swapScreens() -> String {
        let screens = NSScreen.screens
        guard screens.count >= 2 else {
            let msg = L("僅偵測到單一螢幕，無法交換螢幕", "Only one display detected; cannot swap screens")
            boundViewModel?.statusMessage = msg
            return msg
        }
        guard !isSwappingScreens else {
            return L("正在交換雙螢幕中…", "Swapping displays…")
        }

        let mainWin = controlWindow()
        let photoWin = photoWindow

        let currentPhotoScreen: NSScreen = {
            if let screen = photoWin?.screen { return screen }
            if let idx = photoScreenIndex, screens.indices.contains(idx) { return screens[idx] }
            return screens[1]
        }()

        let currentControlScreen: NSScreen = {
            if let screen = mainWin?.screen, screen != currentPhotoScreen { return screen }
            return screens.first(where: { $0 != currentPhotoScreen }) ?? screens[0]
        }()

        let targetPhotoScreen = currentControlScreen
        let targetControlScreen = currentPhotoScreen

        photoScreenIndex = screens.firstIndex(of: targetPhotoScreen)

        let photoWasFullScreen = photoWin?.styleMask.contains(.fullScreen) ?? false
        let mainWasFullScreen = mainWin?.styleMask.contains(.fullScreen) ?? false

        if photoWasFullScreen || mainWasFullScreen {
            isSwappingScreens = true
            if photoWasFullScreen { photoWin?.toggleFullScreen(nil) }
            if mainWasFullScreen { mainWin?.toggleFullScreen(nil) }

            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(550))
                guard let self else { return }
                photoWin?.setFrame(targetPhotoScreen.visibleFrame, display: true, animate: true)
                mainWin?.setFrame(targetControlScreen.visibleFrame, display: true, animate: true)
                try? await Task.sleep(for: .milliseconds(250))
                if photoWasFullScreen { photoWin?.toggleFullScreen(nil) }
                if mainWasFullScreen { mainWin?.toggleFullScreen(nil) }
                self.isSwappingScreens = false
            }
        } else {
            photoWin?.setFrame(targetPhotoScreen.visibleFrame, display: true, animate: true)
            mainWin?.setFrame(targetControlScreen.visibleFrame, display: true, animate: true)
        }

        let msg = L("已交換雙螢幕顯示位置", "Swapped dual-screen displays")
        boundViewModel?.statusMessage = msg
        return msg
    }

    public func windowWillClose(_ notification: Notification) {
        photoWindow = nil
        if let vm = boundViewModel, vm.isDualScreenMode {
            vm.isDualScreenMode = false
            vm.statusMessage = L("已返回單螢幕模式", "Returned to Single-Screen Mode")
        }
    }

    private func controlWindow() -> NSWindow? {
        if let main = NSApp.mainWindow, main !== photoWindow, !(main is NSPanel) {
            return main
        }
        if let visible = NSApp.windows.first(where: { $0 !== photoWindow && $0.isVisible && $0.canBecomeMain && !($0 is NSPanel) }) {
            return visible
        }
        return NSApp.windows.first(where: { $0 !== photoWindow && $0.canBecomeMain })
    }

    private func preferredPhotoScreen() -> NSScreen? {
        let screens = NSScreen.screens
        guard screens.count >= 2 else { return nil }
        if let idx = photoScreenIndex, screens.indices.contains(idx) {
            return screens[idx]
        }
        // Auto-select the display with highest HDR headroom (> 1.0) as the Photo Screen
        if let hdrScreen = screens.max(by: {
            $0.maximumPotentialExtendedDynamicRangeColorComponentValue < $1.maximumPotentialExtendedDynamicRangeColorComponentValue
        }), hdrScreen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 {
            photoScreenIndex = screens.firstIndex(of: hdrScreen)
            return hdrScreen
        }
        let controlScreen = controlWindow()?.screen ?? NSScreen.main
        if let secondary = screens.first(where: { $0 != controlScreen }) {
            photoScreenIndex = screens.firstIndex(of: secondary)
            return secondary
        }
        photoScreenIndex = 1
        return screens[1]
    }

    private func preferredPhotoWindowFrame() -> NSRect {
        if let target = preferredPhotoScreen() {
            return target.visibleFrame
        }
        let controlScreen = controlWindow()?.screen ?? NSScreen.main
        let base = controlScreen?.visibleFrame ?? NSRect(x: 120, y: 120, width: 1280, height: 800)
        let w = min(base.width * 0.78, 1280)
        let h = min(base.height * 0.82, 840)
        return NSRect(
            x: base.midX - w / 2 + 40,
            y: base.midY - h / 2 - 20,
            width: w,
            height: h
        )
    }

    private func positionWindowOnTargetScreen(_ window: NSWindow) {
        let screens = NSScreen.screens
        guard screens.count >= 2, let targetPhotoScreen = preferredPhotoScreen() else { return }
        window.setFrame(targetPhotoScreen.visibleFrame, display: true)
        if let mainWin = controlWindow(),
           mainWin.screen == targetPhotoScreen,
           let otherScreen = screens.first(where: { $0 != targetPhotoScreen }) {
            if mainWin.styleMask.contains(.fullScreen) {
                mainWin.toggleFullScreen(nil)
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(550))
                    mainWin.setFrame(otherScreen.visibleFrame, display: true, animate: true)
                    try? await Task.sleep(for: .milliseconds(250))
                    mainWin.toggleFullScreen(nil)
                }
            } else {
                mainWin.setFrame(otherScreen.visibleFrame, display: true, animate: true)
            }
        }
    }
}

// MARK: - Photo-Only Screen View (Secondary Display)

public struct DualScreenPhotoOnlyView: View {
    @Bindable var viewModel: LibraryViewModel
    @State private var isHoveringTopBar = false

    public init(viewModel: LibraryViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ZStack(alignment: .top) {
            (viewModel.hdrPreviewEnabled
                ? Color.black
                : Color(red: 0.14, green: 0.14, blue: 0.15))
                .ignoresSafeArea()

            if let ciImage = viewModel.previewCIImage {
                ZoomablePhotoCanvas(
                    ciImage: ciImage,
                    beforeCIImage: viewModel.beforeCIImage,
                    showBeforeAfter: viewModel.showBeforeAfter,
                    hdrEnabled: viewModel.hdrPreviewEnabled,
                    zoomScale: $viewModel.zoomScale,
                    panOffset: $viewModel.panOffset,
                    showSpatialGuides: $viewModel.showSpatialGuides,
                    isCropping: $viewModel.isCropping,
                    isRotatingGeometry: viewModel.isRotatingGeometry,
                    originalAspectRatio: {
                        guard let p = viewModel.primaryPhoto, p.width > 0, p.height > 0 else { return 1.5 }
                        let turns = ((p.edits.quarterTurns % 2) + 2) % 2
                        return turns == 1
                            ? CGFloat(p.height) / CGFloat(p.width)
                            : CGFloat(p.width) / CGFloat(p.height)
                    }(),
                    cropRect: Binding(
                        get: { viewModel.primaryPhoto?.edits.cropRect },
                        set: { newRect in
                            viewModel.updatePrimaryEdits { $0.cropRect = newRect }
                        }
                    ),
                    cropAspectRatio: viewModel.primaryPhoto?.edits.cropAspectRatio ?? .free,
                    activeAITool: viewModel.activeAITool,
                    activeMaskOverlay: viewModel.activeMaskOverlayCIImage,
                    aiMaskBrushSize: viewModel.aiMaskBrushSize,
                    aiMaskStrokes: $viewModel.aiMaskStrokes,
                    aiMaskBox: $viewModel.aiMaskBox,
                    onApplyGeometry: { rotDelta, perspVDelta, perspHDelta in
                        viewModel.updatePrimaryEdits { edits in
                            edits.rotationDegrees = max(-45, min(45, edits.rotationDegrees + rotDelta))
                            edits.perspectiveVertical = max(-1, min(1, edits.perspectiveVertical + perspVDelta))
                            edits.perspectiveHorizontal = max(-1, min(1, edits.perspectiveHorizontal + perspHDelta))
                        }
                    },
                    onCommitCrop: {
                        viewModel.schedulePreviewRender()
                    },
                    onZoomChanged: {
                        viewModel.scheduleHighResZoomRender()
                    },
                    onDoubleClickPhoto: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            viewModel.showCaptionEditor.toggle()
                        }
                    },
                    onDisplayedPhotoWidthChanged: { width in
                        if width > 10, abs(viewModel.displayedPhotoWidth - width) > 1 {
                            viewModel.displayedPhotoWidth = width
                        }
                    },
                    rotationDegrees: viewModel.primaryPhoto?.edits.rotationDegrees ?? 0.0,
                    isPickingFocusPoint: viewModel.isPickingFocusPoint,
                    focusPoint: viewModel.primaryPhoto.map { CGPoint(x: $0.edits.lensBlur.focusX, y: $0.edits.lensBlur.focusY) },
                    onPickFocusPoint: { viewModel.pickFocusPoint(at: $0) },
                    isSelectingSAMObject: viewModel.isSelectingSAMObject,
                    onSAMSelectPoint: { pt in
                        viewModel.selectSAMObject(points: [(point: pt, label: 1)], box: nil)
                    },
                    onSAMSelectBox: { rect in
                        viewModel.selectSAMObject(points: [], box: rect)
                    },
                    onCancelSAMSelection: {
                        viewModel.isSelectingSAMObject = false
                    },
                    healingStrokes: viewModel.primaryPhoto?.edits.healingStrokes ?? [],
                    healingBrushMode: viewModel.healingBrushMode,
                    healingBrushSize: viewModel.healingBrushSize,
                    photoPixelWidth: CGFloat(viewModel.primaryPhoto?.width ?? 0),
                    healingBrushFeather: viewModel.healingBrushFeather,
                    healingBrushOpacity: viewModel.healingBrushOpacity,
                    selectedHealingStrokeID: viewModel.selectedHealingStrokeID,
                    customHealingSourcePoint: viewModel.customHealingSourcePoint,
                    onAddHealingStroke: { stroke in
                        viewModel.addHealingStroke(stroke)
                    },
                    onUpdateHealingStrokeSource: { id, offset in
                        viewModel.updateHealingStrokeSourceOffset(id: id, newOffset: offset)
                    },
                    onSelectHealingStroke: { id in
                        viewModel.selectedHealingStrokeID = id
                    },
                    onDeleteHealingStroke: { id in
                        viewModel.deleteHealingStroke(id: id)
                    },
                    onSetCustomHealingSource: { pt in
                        viewModel.customHealingSourcePoint = pt
                    },
                    showHealingBrushCenterPreview: viewModel.showHealingBrushCenterPreview,
                    isSD15HealingAvailable: viewModel.isSD15InpaintAvailable,
                    healingSD15Steps: viewModel.healingSD15Steps,
                    isQwenHealingAvailable: viewModel.isQwenImageAvailable,
                    healingQwenSteps: viewModel.healingQwenSteps,
                    isSAMClickHealActive: viewModel.isSAMClickHealActive,
                    onSAMClickHeal: { pt in viewModel.handleSAMClickHeal(at: pt) },
                    onSAMSmartBrush: { pts in viewModel.handleSAMSmartBrush(points: pts) },
                    samSelectionOverlayImage: viewModel.samSelectionPhotoID == viewModel.primaryPhotoID ? viewModel.samSelectionOverlayImage : nil,
                    sam3SelectionBox: viewModel.samSelectionPhotoID == viewModel.primaryPhotoID ? viewModel.samSelectionBox : nil,
                    showHealingMaskOverlay: viewModel.showHealingMaskOverlay,
                    showSD15ROIBox: viewModel.isAdjustingSD15ROI,
                    pendingSD15Strokes: viewModel.pendingSD15StrokesForPrimaryPhoto,
                    activeSD15StrokeID: viewModel.sd15ActiveJob?.stroke.id,
                    onUpdateSD15ROIScale: { scale, reroll in
                        viewModel.updateSelectedSD15ROIScale(scale, reroll: reroll)
                    }
                )
                .ignoresSafeArea()
            } else if viewModel.photos.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "camera.aperture")
                        .font(.system(size: 52))
                        .foregroundStyle(.secondary)
                    Text("等待照片載入")
                        .foregroundStyle(.secondary)
                }
            } else {
                ProgressView()
                    .controlSize(.large)
            }

            if viewModel.isProcessingSD15Healing {
                VStack {
                    Spacer()
                    SD15QueueStatusToast(viewModel: viewModel)
                        .padding(.bottom, 18)
                }
            }

            // Minimal hover-only top bar (zero permanent chrome)
            VStack(spacing: 0) {
                if isHoveringTopBar {
                    HStack(spacing: 12) {
                        if let photo = viewModel.primaryPhoto {
                            Text(photo.fileName)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        if viewModel.showBeforeAfter {
                            Text(L("原圖對比", "Before / After"))
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor, in: Capsule())
                        }
                        if viewModel.hdrPreviewEnabled {
                            Text("EDR HDR")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.yellow)
                        }
                        Text("\(Int(viewModel.zoomScale * 100))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)

                        Button {
                            viewModel.swapDualScreens()
                        } label: {
                            Label(L("交換雙螢幕", "Swap Screens"), systemImage: "rectangle.2.swap")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button {
                            viewModel.isDualScreenMode = false
                        } label: {
                            Label(L("退出雙螢幕", "Exit Dual Screen"), systemImage: "rectangle.on.rectangle.slash")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: 72, alignment: .top)
            .contentShape(Rectangle())
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.18)) {
                    isHoveringTopBar = hovering
                }
            }

            WindowKeyboardShortcutMonitor(viewModel: viewModel)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            ToastHUDView(message: viewModel.toastMessage, icon: viewModel.toastIcon)
                .padding(.bottom, 28)
        }
        .frame(minWidth: 640, minHeight: 420)
    }
}

// MARK: - Control Screen Workspace (Primary Display in Dual-Screen Mode)

struct DualScreenControlWorkspace<Filmstrip: View>: View {
    @Bindable var viewModel: LibraryViewModel
    @ViewBuilder var filmstrip: () -> Filmstrip

    var body: some View {
        GeometryReader { outerGeo in
            let wScale = min(max(outerGeo.size.width / 1280.0, 0.92), 1.35)
            let hScale = min(max(outerGeo.size.height / 760.0, 0.92), 1.30)
            let uiScale = min(wScale, hScale)
            let topBarRowHeight = max(28, min(36, 30 * uiScale))
            let sidebarWidth = max(195, min(280, outerGeo.size.width * 0.175))

            VStack(spacing: 0) {
                // Top Control Bar (Quick Actions + Dual-Screen Status — Star Filter lives in top .toolbar)
                HStack(spacing: max(8, 10 * uiScale)) {
                    Button {
                        viewModel.toggleBeforeAfter()
                    } label: {
                        Label(L("原圖對比", "Before/After"), systemImage: "eye")
                            .font(.system(size: 12 * uiScale, weight: .medium))
                            .frame(minHeight: topBarRowHeight - 6)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                    .disabled(viewModel.primaryPhoto == nil)

                    Button {
                        viewModel.isCropping.toggle()
                        viewModel.schedulePreviewRender()
                    } label: {
                        Label(L("裁切", "Crop"), systemImage: "crop")
                            .font(.system(size: 12 * uiScale, weight: .medium))
                            .frame(minHeight: topBarRowHeight - 6)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)
                    .disabled(viewModel.primaryPhoto == nil)

                    Button {
                        viewModel.showSpatialGuides.toggle()
                    } label: {
                        Label(L("參考線", "Guides"), systemImage: "grid")
                            .font(.system(size: 12 * uiScale, weight: .medium))
                            .frame(minHeight: topBarRowHeight - 6)
                    }
                    .controlSize(.regular)
                    .buttonStyle(.bordered)

                    Spacer()

                    Text(L("\(viewModel.activeScopeLabel) · 顯示 \(viewModel.filteredPhotos.count) / \(viewModel.viewingTrash ? viewModel.trashedPhotos.count : viewModel.activePhotoCount) 張", "\(viewModel.activeScopeLabel) · \(viewModel.filteredPhotos.count) / \(viewModel.viewingTrash ? viewModel.trashedPhotos.count : viewModel.activePhotoCount)"))
                        .font(.system(size: 12 * uiScale, weight: .medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    HStack(spacing: max(6, 8 * uiScale)) {
                        Image(systemName: "rectangle.split.2x1.fill")
                            .font(.system(size: 13 * uiScale))
                            .foregroundStyle(Color.accentColor)
                        Text(L("雙螢幕控制面板", "Dual-Screen Controls"))
                            .font(.system(size: 12 * uiScale, weight: .semibold))
                        Button {
                            viewModel.swapDualScreens()
                        } label: {
                            Label(L("交換雙螢幕", "Swap"), systemImage: "rectangle.2.swap")
                                .font(.system(size: 12 * uiScale, weight: .medium))
                        }
                        .controlSize(.regular)
                        .buttonStyle(.bordered)
                        Button {
                            viewModel.isDualScreenMode = false
                        } label: {
                            Text(L("退出雙螢幕", "Exit"))
                                .font(.system(size: 12 * uiScale, weight: .medium))
                        }
                        .controlSize(.regular)
                        .buttonStyle(.bordered)
                    }
                    .padding(.horizontal, max(10, 12 * uiScale))
                    .padding(.vertical, max(4, 5 * uiScale))
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                }
                .padding(.horizontal, max(12, 16 * uiScale))
                .padding(.vertical, max(6, 8 * uiScale))
                .background(.bar)

                Divider()

                if viewModel.activeAITool != .none || viewModel.hasStagedAIEdits {
                    ActiveAIToolStrip(viewModel: viewModel)
                    Divider()
                }

                // Main Spread-Out Control Area (Zero ScrollViews: Dynamic GeometryReader layout)
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        if viewModel.showSidebar {
                            DualScreenLibraryColumn(
                                viewModel: viewModel,
                                availableHeight: geo.size.height,
                                uiScale: uiScale
                            )
                            .frame(width: sidebarWidth, height: geo.size.height, alignment: .topLeading)
                        }

                        EdgeCollapseBar(
                            edge: .left,
                            isExpanded: $viewModel.showSidebar,
                            tooltip: viewModel.showSidebar ? "收合左側面板" : "展開左側面板"
                        )

                        DevelopInspectorView(viewModel: viewModel, layoutMode: .dualScreenSpread)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                }
                .overlay(alignment: .bottom) {
                    ToastHUDView(message: viewModel.toastMessage, icon: viewModel.toastIcon)
                        .padding(.bottom, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Always-Visible Compact Bar + 3-Column Metadata, 3-Line Caption & Edit Summary Panel
                if let photo = viewModel.primaryPhoto {
                    DualScreenMetadataCaptionPanel(
                        photo: photo,
                        fileSizeText: viewModel.fileSizeText(for: photo),
                        caption: Binding(
                            get: { viewModel.primaryPhoto?.caption ?? "" },
                            set: { viewModel.updatePrimaryCaption($0) }
                        ),
                        editSummary: viewModel.editSummaryItems(for: photo.edits),
                        statusMessage: viewModel.statusMessage,
                        uiScale: uiScale,
                        onSetRating: { viewModel.setRating($0) }
                    )
                }

                // Bottom Filmstrip Collapse Bar + Filmstrip
                EdgeCollapseBar(
                    edge: .bottom,
                    isExpanded: $viewModel.showFilmstrip,
                    tooltip: viewModel.showFilmstrip ? "收合下方膠片列" : "展開下方膠片列"
                )

                if viewModel.showFilmstrip {
                    filmstrip()
                        .onHover { hovering in
                            viewModel.isPointerOverFilmstrip = hovering
                        }
                        .onDisappear {
                            viewModel.isPointerOverFilmstrip = false
                        }
                }
            }
            .frame(width: outerGeo.size.width, height: outerGeo.size.height, alignment: .topLeading)
        }
    }
}

/// Always-visible compact bar + 3-column Metadata, 3-line Caption TextEditor, and Edit Summary panel for Dual-Screen control workspace.
private struct DualScreenMetadataCaptionPanel: View {
    let photo: PhotoAsset
    let fileSizeText: String?
    @Binding var caption: String
    let editSummary: [String]
    let statusMessage: String?
    let uiScale: CGFloat
    let onSetRating: (Int) -> Void

    private static let captureDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    private var fileFormatLabel: String {
        let ext = (photo.fileName as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "RAW" : ext
    }

    private var exposureLine: String {
        var parts: [String] = []
        if let focal = photo.focalLength {
            parts.append(String(format: "%.0fmm", focal))
        }
        if let aperture = photo.aperture {
            parts.append(String(format: "f/%.1f", aperture))
        }
        if let shutter = photo.shutterSpeed {
            parts.append(shutter)
        }
        if let iso = photo.iso {
            parts.append("ISO \(iso)")
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private var dimensionsLabel: String {
        (photo.width > 0 && photo.height > 0) ? "\(photo.width)×\(photo.height)" : "—"
    }

    var body: some View {
        let fontBase = max(10.5, min(12.5, 11 * uiScale))
        let panelHeight = max(68, min(84, 72 * uiScale))
        let editorHeight = panelHeight - 14

        VStack(spacing: 0) {
            Divider()

            // Compact top bar: File Name, Star Rating, Status Message
            HStack(spacing: 10) {
                Text(photo.fileName)
                    .font(.system(size: fontBase, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 2) {
                    ForEach(1...5, id: \.self) { star in
                        Button {
                            onSetRating(photo.rating == star ? 0 : star)
                        } label: {
                            Image(systemName: star <= photo.rating ? "star.fill" : "star")
                                .font(.system(size: fontBase))
                                .foregroundStyle(star <= photo.rating ? Color.yellow : Color.secondary.opacity(0.6))
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer(minLength: 8)

                if let statusMessage, !statusMessage.isEmpty {
                    Text(statusMessage)
                        .font(.system(size: fontBase - 0.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(.bar)

            Divider()

            // Always-visible 3-column Metadata + 3-line Caption TextEditor + Edit Summary
            GeometryReader { geo in
                let totalW = max(360, geo.size.width - 28 - 18)
                let leftW = totalW * 0.28
                let midW = totalW * 0.44
                let rightW = totalW * 0.28

                HStack(alignment: .top, spacing: 8) {
                    // Left Column: Metadata
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(Self.captureDateFormatter.string(from: photo.captureDate))
                                .font(.system(size: fontBase - 0.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(fileFormatLabel)
                                .font(.system(size: max(9, fontBase - 1.5), weight: .bold))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.16), in: RoundedRectangle(cornerRadius: 3))
                                .foregroundStyle(Color.accentColor)
                            if let fileSizeText {
                                Text(fileSizeText)
                                    .font(.system(size: max(9.5, fontBase - 1), design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }

                        Text([photo.cameraModel ?? "Canon EOS R5", photo.lensModel].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: fontBase - 0.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        HStack(spacing: 4) {
                            Text(exposureLine)
                                .font(.system(size: fontBase - 0.5, design: .monospaced))
                                .foregroundStyle(.primary.opacity(0.9))
                                .lineLimit(1)
                            Spacer(minLength: 2)
                            Text(dimensionsLabel)
                                .font(.system(size: max(9.5, fontBase - 1), design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    .frame(width: leftW, alignment: .leading)

                    Divider()

                    // Middle Column: Always-visible 3-line Photo Caption Editor
                    ZStack(alignment: .topLeading) {
                        TextEditor(text: $caption)
                            .font(.system(size: max(11.5, fontBase + 0.5)))
                            .scrollContentBackground(.hidden)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)

                        if caption.isEmpty {
                            Text(L("輸入照片說明（匯出時將寫入 IPTC / EXIF Metadata）...", "Enter photo caption (embedded into IPTC / EXIF metadata on export)..."))
                                .font(.system(size: max(11, fontBase)))
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(width: midW, height: editorHeight)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color.accentColor.opacity(0.45), lineWidth: 1)
                    )

                    Divider()

                    // Right Column: Edit Parameters Summary
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("編輯參數", "Edit Parameters"))
                            .font(.system(size: max(9.5, fontBase - 1), weight: .semibold))
                            .foregroundStyle(.secondary)

                        if editSummary.isEmpty {
                            Text(L("尚未編輯", "No Edits"))
                                .font(.system(size: fontBase - 0.5))
                                .foregroundStyle(.tertiary)
                                .padding(.top, 2)
                        } else {
                            ScrollView(.vertical, showsIndicators: false) {
                                Text(editSummary.joined(separator: " · "))
                                    .font(.system(size: fontBase - 0.5, design: .monospaced))
                                    .foregroundStyle(.primary.opacity(0.9))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(width: rightW, alignment: .leading)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
            }
            .frame(height: panelHeight)
            .background(.bar)
        }
    }
}

/// Non-scrolling compact library column for Dual-Screen control workspace.
private struct DualScreenLibraryColumn: View {
    @Bindable var viewModel: LibraryViewModel
    let availableHeight: CGFloat
    let uiScale: CGFloat

    var body: some View {
        let isTight = availableHeight < 680
        let rowHeight = max(24, min(32, availableHeight * 0.036))
        let labelFontSize = max(11.5, min(13.5, 11.5 * uiScale))
        let secondaryFontSize = max(10.5, min(12.5, 10.5 * uiScale))
        let maxVisibleDates = max(4, Int((availableHeight - 300) / (rowHeight + 4)))
        let visibleDates = Array(viewModel.dateFolders.prefix(maxVisibleDates))
        let overflowDates = viewModel.dateFolders.count > maxVisibleDates
            ? Array(viewModel.dateFolders.dropFirst(maxVisibleDates))
            : []

        VStack(alignment: .leading, spacing: isTight ? 8 : 12) {
            CompactSectionCard(title: "拍攝日期 (\(viewModel.activeScopeLabel))", compact: isTight) {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        viewModel.selectDateScope(nil)
                    } label: {
                        HStack {
                            Label("全部 (所有日期)", systemImage: "photo.on.rectangle")
                                .font(.system(size: labelFontSize))
                                .lineLimit(1)
                            Spacer()
                            Text("\(viewModel.activePhotoCount)")
                                .font(.system(size: secondaryFontSize).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: rowHeight)
                        .padding(.horizontal, 6)
                        .background(
                            (!viewModel.viewingTrash && viewModel.selectedDateFolder == nil) ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                    }
                    .buttonStyle(.plain)
                    .fontWeight((!viewModel.viewingTrash && viewModel.selectedDateFolder == nil) ? .semibold : .regular)

                    ForEach(visibleDates, id: \.self) { dateStr in
                        Button {
                            viewModel.selectDateScope(dateStr)
                        } label: {
                            HStack {
                                Label(dateStr, systemImage: "calendar")
                                    .font(.system(size: labelFontSize))
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(viewModel.datePhotoCounts[dateStr, default: 0])")
                                    .font(.system(size: secondaryFontSize).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(minHeight: rowHeight)
                            .padding(.horizontal, 6)
                            .background(
                                (!viewModel.viewingTrash && viewModel.selectedDateFolder == dateStr) ? Color.accentColor.opacity(0.16) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 6)
                            )
                        }
                        .buttonStyle(.plain)
                        .fontWeight((!viewModel.viewingTrash && viewModel.selectedDateFolder == dateStr) ? .semibold : .regular)
                    }

                    if !overflowDates.isEmpty {
                        Menu("更多日期 (+\(overflowDates.count))") {
                            ForEach(overflowDates, id: \.self) { dateStr in
                                Button(dateStr) {
                                    viewModel.selectDateScope(dateStr)
                                }
                            }
                        }
                        .controlSize(.regular)
                        .font(.system(size: labelFontSize))
                    }
                }
            }

            CompactSectionCard(title: "垃圾桶", compact: isTight) {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        viewModel.enterTrashView()
                    } label: {
                        HStack {
                            Label("垃圾桶", systemImage: viewModel.trashedPhotos.isEmpty ? "trash" : "trash.fill")
                                .font(.system(size: labelFontSize))
                                .lineLimit(1)
                            Spacer()
                            if !viewModel.trashedPhotos.isEmpty {
                                Text(String(format: "%d (%.1f MB)", viewModel.trashedPhotos.count, viewModel.trashedSizeMB))
                                    .font(.system(size: secondaryFontSize).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("0")
                                    .font(.system(size: secondaryFontSize).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(minHeight: rowHeight)
                        .padding(.horizontal, 6)
                        .background(
                            viewModel.viewingTrash ? Color.accentColor.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                    }
                    .buttonStyle(.plain)
                    .fontWeight(viewModel.viewingTrash ? .semibold : .regular)

                    if viewModel.viewingTrash || !viewModel.trashedPhotos.isEmpty {
                        HStack(spacing: 6) {
                            if viewModel.viewingTrash && !viewModel.selectedPhotoIDs.isEmpty {
                                Button("復原所選") {
                                    viewModel.restoreFromTrash()
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                            if !viewModel.trashedPhotos.isEmpty {
                                Button("清空垃圾桶", role: .destructive) {
                                    viewModel.showEmptyTrashAlert = true
                                }
                                .controlSize(.small)
                                .buttonStyle(.bordered)
                            }
                        }
                    }
                }
            }

            Spacer(minLength: 0)

            Text("VividStudio \(AppInfo.displayVersion)")
                .font(.system(size: secondaryFontSize))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
        }
        .padding(isTight ? 8 : 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

// MARK: - Edge Collapse Arrow Bar (Left / Right / Bottom)

enum CollapseBarEdge {
    case left
    case right
    case bottom
}

struct EdgeCollapseBar: View {
    let edge: CollapseBarEdge
    @Binding var isExpanded: Bool
    let tooltip: String

    @State private var isHovering = false

    private var iconName: String {
        switch edge {
        case .left:
            return isExpanded ? "chevron.left" : "chevron.right"
        case .right:
            return isExpanded ? "chevron.right" : "chevron.left"
        case .bottom:
            return isExpanded ? "chevron.down" : "chevron.up"
        }
    }

    var body: some View {
        switch edge {
        case .left, .right:
            ZStack {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.6))
                    .frame(width: 1)

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: iconName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovering ? .primary : .secondary)
                        .frame(width: 14, height: 34)
                        .background(
                            Capsule()
                                .fill(isHovering ? Color.accentColor.opacity(0.22) : Color(nsColor: .controlBackgroundColor).opacity(0.9))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help(tooltip)
            }
            .frame(width: 14)
            .frame(maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.4))
            .onHover { isHovering = $0 }

        case .bottom:
            ZStack {
                Rectangle()
                    .fill(Color(nsColor: .separatorColor).opacity(0.6))
                    .frame(height: 1)

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Image(systemName: iconName)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovering ? .primary : .secondary)
                        .frame(width: 38, height: 14)
                        .background(
                            Capsule()
                                .fill(isHovering ? Color.accentColor.opacity(0.22) : Color(nsColor: .controlBackgroundColor).opacity(0.9))
                        )
                        .overlay(
                            Capsule()
                                .stroke(Color(nsColor: .separatorColor), lineWidth: 0.5)
                        )
                }
                .buttonStyle(.plain)
                .help(tooltip)
            }
            .frame(height: 14)
            .frame(maxWidth: .infinity)
            .background(Color(nsColor: .windowBackgroundColor).opacity(0.4))
            .onHover { isHovering = $0 }
        }
    }
}
