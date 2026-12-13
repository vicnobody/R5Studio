import Foundation

/// Manages mutual exclusion and automatic 60-second idle unloading for large MLX / Core ML models
/// (e.g. `qwen2.5-vl-7b` vs `flux-fill` / `sd-inpaint`) so unified memory stays bounded on Apple Silicon.
public actor MLXModelLifecycle {
    public static let shared = MLXModelLifecycle()

    /// Canonical identifiers for large memory-intensive models that are mutually exclusive.
    public enum LargeModelID {
        public static let qwenVL7B = "qwen2.5-vl-7b"
        public static let fluxFill = "flux-fill"
        public static let sdInpaint = "sd-inpaint"

        public static let mutuallyExclusiveGroup: Set<String> = [
            qwenVL7B,
            "qwen2.5-vl-7b-4bit",
            fluxFill,
            sdInpaint,
            "realistic-vision-inpaint"
        ]
    }

    public private(set) var activeLargeModelID: String?
    public private(set) var lastUsedDate: Date?
    public var idleTimeoutSeconds: TimeInterval

    private var unloadHandlers: [String: @Sendable () async -> Void] = [:]
    private var idleTask: Task<Void, Never>?

    public init(idleTimeoutSeconds: TimeInterval = 60.0) {
        self.idleTimeoutSeconds = max(1.0, idleTimeoutSeconds)
    }

    /// Registers an async unload callback for a given large model identifier.
    public func registerUnloadHandler(for modelID: String, handler: @escaping @Sendable () async -> Void) {
        unloadHandlers[modelID] = handler
    }

    /// Unregisters an unload callback.
    public func unregisterUnloadHandler(for modelID: String) {
        unloadHandlers.removeValue(forKey: modelID)
    }

    /// Activates `modelID`, unloading any conflicting active large model first, and schedules
    /// automatic unloading after `idleTimeoutSeconds` of inactivity.
    public func activateModel(_ modelID: String) async {
        if let current = activeLargeModelID, current != modelID {
            let shouldUnload = LargeModelID.mutuallyExclusiveGroup.contains(current)
                || LargeModelID.mutuallyExclusiveGroup.contains(modelID)
                || true // Always enforce single active large model at a time
            if shouldUnload {
                await invokeUnloadHandler(for: current)
                activeLargeModelID = nil
            }
        }

        activeLargeModelID = modelID
        lastUsedDate = Date()
        scheduleIdleTimer()
    }

    /// Refreshes the last-used timestamp for `modelID` if it is currently active,
    /// or activates it if no model is active.
    public func touch(modelID: String) async {
        if activeLargeModelID == modelID {
            lastUsedDate = Date()
            scheduleIdleTimer()
        } else {
            await activateModel(modelID)
        }
    }

    /// Immediately unloads the currently active large model (if any).
    public func unloadActiveModel() async {
        idleTask?.cancel()
        idleTask = nil
        guard let current = activeLargeModelID else {
            lastUsedDate = nil
            return
        }
        activeLargeModelID = nil
        lastUsedDate = nil
        await invokeUnloadHandler(for: current)
    }

    /// Unloads the active model if `idleTimeoutSeconds` have elapsed since `lastUsedDate`.
    public func unloadIfIdle() async {
        guard let current = activeLargeModelID, let lastUsed = lastUsedDate else { return }
        if Date().timeIntervalSince(lastUsed) >= idleTimeoutSeconds {
            activeLargeModelID = nil
            lastUsedDate = nil
            idleTask?.cancel()
            idleTask = nil
            await invokeUnloadHandler(for: current)
        }
    }

    /// Synchronous bridge for non-async rendering pipelines (e.g. Core Image / `AppleSiliconAIEngine`).
    /// Never call from the MainActor if avoidable; uses a detached task so it cannot deadlock actor hops.
    public nonisolated func activateModelSync(_ modelID: String) {
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await self.activateModel(modelID)
            semaphore.signal()
        }
        semaphore.wait()
    }

    private func invokeUnloadHandler(for modelID: String) async {
        if let handler = unloadHandlers[modelID] {
            await handler()
        }
    }

    private func scheduleIdleTimer() {
        idleTask?.cancel()
        let timeout = idleTimeoutSeconds
        idleTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.unloadIfIdle()
        }
    }
}
