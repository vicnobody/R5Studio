import Foundation
import Observation

@MainActor
@Observable
public final class ModelDownloader {
    public static let shared = ModelDownloader()

    public var downloadProgress: [String: Double] = [:]
    public var isDownloading: Set<String> = []
    public var errors: [String: String] = [:]

    private let modelsDirectory: URL
    private var activeTasks: [String: URLSessionDownloadTask] = [:]
    private var activeSessions: [String: URLSession] = [:]
    private var activeDirectoryTasks: [String: Task<Void, Never>] = [:]

    public init(modelsDirectory: URL = ModelRegistry.modelsDirectory) {
        self.modelsDirectory = modelsDirectory
    }

    public func localURL(for spec: AIModelSpec) -> URL {
        modelsDirectory.appendingPathComponent(spec.fileName)
    }

    public func isInstalled(_ spec: AIModelSpec) -> Bool {
        if spec.isBuiltIn || spec.fileName.isEmpty {
            return true
        }
        guard isPackageInstalled(fileName: spec.fileName) else {
            return false
        }
        for extraPath in spec.additionalDirectoryPaths {
            guard isPackageInstalled(fileName: extraPath) else {
                return false
            }
        }
        return true
    }

    private func isPackageInstalled(fileName: String) -> Bool {
        let primary = modelsDirectory.appendingPathComponent(fileName)
        if isValidInstalledItem(at: primary) {
            return true
        }
        if fileName.hasSuffix(".mlpackage") {
            let compiledName = String(fileName.dropLast(".mlpackage".count)) + ".mlmodelc"
            let compiledURL = modelsDirectory.appendingPathComponent(compiledName)
            if isValidInstalledItem(at: compiledURL) {
                return true
            }
        }
        return false
    }

    private func isValidInstalledItem(at url: URL) -> Bool {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        if !isDirectory.boolValue {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return size >= 1024
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        var totalSize: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                totalSize += Int64(values?.fileSize ?? 0)
                if totalSize >= 1024 {
                    return true
                }
            }
        }
        return false
    }

    public func download(_ spec: AIModelSpec) {
        guard !spec.isBuiltIn, let url = spec.downloadURL else { return }
        guard !isDownloading.contains(spec.id) else { return }

        errors.removeValue(forKey: spec.id)
        downloadProgress[spec.id] = 0.0
        isDownloading.insert(spec.id)

        let destinationURL = localURL(for: spec)
        let specID = spec.id

        if let repoDirectoryPath = spec.repoDirectoryPath {
            let repoID = spec.repoID
            var targets: [DirectoryDownloadTarget] = []
            if !isPackageInstalled(fileName: spec.fileName) {
                targets.append(DirectoryDownloadTarget(
                    repoDirectoryPath: repoDirectoryPath,
                    treeURL: url,
                    destinationURL: destinationURL
                ))
            }
            for extraPath in spec.additionalDirectoryPaths where !isPackageInstalled(fileName: extraPath) {
                if let encodedPath = extraPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                   let extraTreeURL = URL(string: "https://huggingface.co/api/models/\(repoID)/tree/main/\(encodedPath)?recursive=true") {
                    targets.append(DirectoryDownloadTarget(
                        repoDirectoryPath: extraPath,
                        treeURL: extraTreeURL,
                        destinationURL: modelsDirectory.appendingPathComponent(extraPath)
                    ))
                }
            }
            if targets.isEmpty {
                isDownloading.remove(specID)
                downloadProgress[specID] = 1.0
                return
            }
            let task = Task { [weak self] in
                guard let self else { return }
                await self.downloadDirectories(
                    specID: specID,
                    repoID: repoID,
                    targets: targets
                )
            }
            activeDirectoryTasks[specID] = task
            return
        }

        let isZipArchive = url.pathExtension.lowercased() == "zip"

        let delegate = DownloadDelegateBridge(
            onProgress: { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.isDownloading.contains(specID) else { return }
                    self.downloadProgress[specID] = progress
                }
            },
            onComplete: { [weak self] tempURL, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.finishDownload(
                        specID: specID,
                        tempURL: tempURL,
                        error: error,
                        destinationURL: destinationURL,
                        isZipArchive: isZipArchive
                    )
                }
            }
        )

        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.downloadTask(with: url)

        activeSessions[specID] = session
        activeTasks[specID] = task
        task.resume()
    }

    public func cancel(_ id: String) {
        activeDirectoryTasks[id]?.cancel()
        activeDirectoryTasks.removeValue(forKey: id)
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        activeSessions[id]?.invalidateAndCancel()
        activeSessions.removeValue(forKey: id)
        isDownloading.remove(id)
        downloadProgress.removeValue(forKey: id)
    }

    public func remove(_ spec: AIModelSpec) {
        guard !spec.isBuiltIn, !spec.fileName.isEmpty else { return }
        cancel(spec.id)
        errors.removeValue(forKey: spec.id)

        let fm = FileManager.default
        let primary = localURL(for: spec)
        try? fm.removeItem(at: primary)

        if spec.fileName.hasSuffix(".mlpackage") {
            let compiledName = String(spec.fileName.dropLast(".mlpackage".count)) + ".mlmodelc"
            let compiledURL = modelsDirectory.appendingPathComponent(compiledName)
            try? fm.removeItem(at: compiledURL)
        }

        for extraPath in spec.additionalDirectoryPaths {
            let extraURL = modelsDirectory.appendingPathComponent(extraPath)
            try? fm.removeItem(at: extraURL)
            if extraPath.hasSuffix(".mlpackage") {
                let compiledName = String(extraPath.dropLast(".mlpackage".count)) + ".mlmodelc"
                let compiledURL = modelsDirectory.appendingPathComponent(compiledName)
                try? fm.removeItem(at: compiledURL)
            }
        }
    }

    private func finishDownload(
        specID: String,
        tempURL: URL?,
        error: Error?,
        destinationURL: URL,
        isZipArchive: Bool
    ) {
        activeTasks.removeValue(forKey: specID)
        activeSessions[specID]?.finishTasksAndInvalidate()
        activeSessions.removeValue(forKey: specID)

        if let error {
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                isDownloading.remove(specID)
                downloadProgress.removeValue(forKey: specID)
                return
            }
            errors[specID] = error.localizedDescription
            isDownloading.remove(specID)
            downloadProgress.removeValue(forKey: specID)
            return
        }

        guard let tempURL else {
            errors[specID] = "Download completed without a temporary file."
            isDownloading.remove(specID)
            downloadProgress.removeValue(forKey: specID)
            return
        }

        // Move or extract on a background task so the main actor stays responsive.
        let stagedTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("r5model-\(specID)-\(UUID().uuidString)")
        do {
            try FileManager.default.moveItem(at: tempURL, to: stagedTemp)
        } catch {
            errors[specID] = error.localizedDescription
            isDownloading.remove(specID)
            downloadProgress.removeValue(forKey: specID)
            return
        }

        Task.detached(priority: .utility) {
            let result: Result<Void, Error> = Result {
                let fm = FileManager.default
                let parentDir = destinationURL.deletingLastPathComponent()
                try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)
                if fm.fileExists(atPath: destinationURL.path) {
                    try fm.removeItem(at: destinationURL)
                }

                if isZipArchive {
                    let extractDir = fm.temporaryDirectory
                        .appendingPathComponent("r5extract-\(specID)-\(UUID().uuidString)", isDirectory: true)
                    try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
                    defer {
                        try? fm.removeItem(at: extractDir)
                        try? fm.removeItem(at: stagedTemp)
                    }

                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                    process.arguments = ["-xk", stagedTemp.path, extractDir.path]
                    try process.run()
                    process.waitUntilExit()

                    guard process.terminationStatus == 0 else {
                        throw NSError(
                            domain: "VividStudio.ModelDownloader",
                            code: Int(process.terminationStatus),
                            userInfo: [NSLocalizedDescriptionKey: "Failed to extract archive (status \(process.terminationStatus))."]
                        )
                    }

                    let items = try fm.contentsOfDirectory(
                        at: extractDir,
                        includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles]
                    )
                    if let target = items.first(where: { $0.lastPathComponent == destinationURL.lastPathComponent })
                        ?? items.first(where: { $0.pathExtension == "mlpackage" || $0.pathExtension == "mlmodelc" })
                        ?? items.first {
                        try fm.moveItem(at: target, to: destinationURL)
                    } else {
                        throw NSError(
                            domain: "VividStudio.ModelDownloader",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "Downloaded archive was empty."]
                        )
                    }
                } else {
                    try fm.moveItem(at: stagedTemp, to: destinationURL)
                }
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isDownloading.remove(specID)
                switch result {
                case .success:
                    self.downloadProgress[specID] = 1.0
                    self.errors.removeValue(forKey: specID)
                case .failure(let err):
                    self.downloadProgress.removeValue(forKey: specID)
                    self.errors[specID] = err.localizedDescription
                }
            }
        }
    }

    private struct DirectoryDownloadTarget: Sendable {
        let repoDirectoryPath: String
        let treeURL: URL
        let destinationURL: URL
    }

    private func downloadDirectories(
        specID: String,
        repoID: String,
        targets: [DirectoryDownloadTarget]
    ) async {
        var stagingDirs: [URL] = []

        do {
            let treeConfig = URLSessionConfiguration.default
            treeConfig.waitsForConnectivity = true
            let treeSession = URLSession(configuration: treeConfig)
            defer { treeSession.finishTasksAndInvalidate() }

            var targetFiles: [(target: DirectoryDownloadTarget, stagingDir: URL, files: [HFTreeEntry])] = []
            for target in targets {
                try Task.checkCancellation()
                let (data, response) = try await treeSession.data(from: target.treeURL)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw httpStatusError(http.statusCode)
                }

                let entries = try JSONDecoder().decode([HFTreeEntry].self, from: data)
                let files = entries.filter {
                    $0.type == "file"
                        && !$0.path.hasSuffix("/.DS_Store")
                        && $0.path != ".DS_Store"
                        && $0.path != ".gitattributes"
                }
                guard !files.isEmpty else {
                    throw NSError(
                        domain: "VividStudio.ModelDownloader",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: "遠端模型目錄為空或不存在。"]
                    )
                }

                let stagingDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("r5dir-\(specID)-\(UUID().uuidString)", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                stagingDirs.append(stagingDir)
                targetFiles.append((target: target, stagingDir: stagingDir, files: files))
            }

            let allFiles = targetFiles.flatMap { $0.files }
            let totalBytes = allFiles.reduce(Int64(0)) { $0 + max(0, $1.size ?? 0) }
            let totalFiles = allFiles.count
            var completedBytes: Int64 = 0
            var completedFileCount = 0

            guard let baseResolveURL = URL(string: "https://huggingface.co/\(repoID)/resolve/main") else {
                throw NSError(
                    domain: "VividStudio.ModelDownloader",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "無效的模型倉庫路徑：\(repoID)"]
                )
            }

            let fm = FileManager.default

            for item in targetFiles {
                let prefix = item.target.repoDirectoryPath.isEmpty
                    ? ""
                    : (item.target.repoDirectoryPath.hasSuffix("/") ? item.target.repoDirectoryPath : item.target.repoDirectoryPath + "/")

                for entry in item.files {
                    try Task.checkCancellation()

                    let relativePath: String
                    if entry.path.hasPrefix(prefix) {
                        relativePath = String(entry.path.dropFirst(prefix.count))
                    } else {
                        relativePath = entry.path
                    }
                    guard !relativePath.isEmpty, !relativePath.contains("..") else { continue }

                    var fileURL = baseResolveURL
                    for component in entry.path.split(separator: "/") {
                        fileURL.appendPathComponent(String(component))
                    }

                    let fileExpectedBytes = max(0, entry.size ?? 0)
                    let baseBytes = completedBytes
                    let fileIndex = completedFileCount

                    let tempFileURL = try await Self.downloadFileWithProgress(from: fileURL) { [weak self] fraction in
                        Task { @MainActor [weak self] in
                            guard let self, self.isDownloading.contains(specID) else { return }
                            let overall: Double
                            if totalBytes > 0 {
                                let current = Double(baseBytes) + Double(fileExpectedBytes) * fraction
                                overall = min(0.99, max(0.0, current / Double(totalBytes)))
                            } else if totalFiles > 0 {
                                overall = min(0.99, max(0.0, (Double(fileIndex) + fraction) / Double(totalFiles)))
                            } else {
                                overall = 0.0
                            }
                            self.downloadProgress[specID] = overall
                        }
                    }
                    defer { try? fm.removeItem(at: tempFileURL) }

                    try Task.checkCancellation()

                    let fileDest = item.stagingDir.appendingPathComponent(relativePath)
                    try fm.createDirectory(at: fileDest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: fileDest.path) {
                        try fm.removeItem(at: fileDest)
                    }
                    try fm.moveItem(at: tempFileURL, to: fileDest)

                    completedBytes += fileExpectedBytes
                    completedFileCount += 1
                    if totalBytes == 0 && totalFiles > 0 {
                        downloadProgress[specID] = min(0.99, Double(completedFileCount) / Double(totalFiles))
                    }
                }
            }

            try Task.checkCancellation()

            let moves = targetFiles.map { (stagingDir: $0.stagingDir, destinationURL: $0.target.destinationURL) }
            try await Task.detached(priority: .utility) {
                let fm = FileManager.default
                for move in moves {
                    try fm.createDirectory(at: move.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if fm.fileExists(atPath: move.destinationURL.path) {
                        try fm.removeItem(at: move.destinationURL)
                    }
                    try fm.moveItem(at: move.stagingDir, to: move.destinationURL)
                }
            }.value

            activeDirectoryTasks.removeValue(forKey: specID)
            isDownloading.remove(specID)
            downloadProgress[specID] = 1.0
            errors.removeValue(forKey: specID)
        } catch {
            for stagingDir in stagingDirs {
                try? FileManager.default.removeItem(at: stagingDir)
            }
            activeDirectoryTasks.removeValue(forKey: specID)

            let nsError = error as NSError
            if error is CancellationError || (nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled) {
                isDownloading.remove(specID)
                downloadProgress.removeValue(forKey: specID)
                return
            }

            isDownloading.remove(specID)
            downloadProgress.removeValue(forKey: specID)
            errors[specID] = error.localizedDescription
        }
    }

    private nonisolated static func downloadFileWithProgress(
        from url: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        let taskBox = SendableTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = DownloadDelegateBridge(
                    onProgress: onProgress,
                    onComplete: { tempURL, error in
                        taskBox.finishSession()
                        if let error {
                            continuation.resume(throwing: error)
                        } else if let tempURL {
                            continuation.resume(returning: tempURL)
                        } else {
                            continuation.resume(throwing: NSError(
                                domain: "VividStudio.ModelDownloader",
                                code: -1,
                                userInfo: [NSLocalizedDescriptionKey: "Download completed without a temporary file."]
                            ))
                        }
                    }
                )
                let config = URLSessionConfiguration.default
                config.waitsForConnectivity = true
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                taskBox.set(task: task, session: session)
                if Task.isCancelled {
                    taskBox.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            taskBox.cancel()
        }
    }
}

private struct HFTreeEntry: Decodable, Sendable {
    let type: String
    let path: String
    let size: Int64?
}

private func httpStatusError(_ statusCode: Int) -> NSError {
    NSError(
        domain: "VividStudio.ModelDownloader",
        code: statusCode,
        userInfo: [NSLocalizedDescriptionKey: "HTTP \(statusCode)：遠端模型檔案不存在或無法存取"]
    )
}

private final class SendableTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDownloadTask?
    private var session: URLSession?
    private var isCancelled = false

    func set(task: URLSessionDownloadTask, session: URLSession) {
        lock.lock()
        let alreadyCancelled = isCancelled
        self.task = task
        self.session = session
        lock.unlock()
        if alreadyCancelled {
            task.cancel()
            session.invalidateAndCancel()
        }
    }

    func finishSession() {
        lock.lock()
        let activeSession = session
        session = nil
        task = nil
        lock.unlock()
        activeSession?.finishTasksAndInvalidate()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let activeTask = task
        let activeSession = session
        task = nil
        session = nil
        lock.unlock()
        activeTask?.cancel()
        activeSession?.invalidateAndCancel()
    }
}

private final class DownloadDelegateBridge: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let onComplete: @Sendable (URL?, Error?) -> Void
    private var didComplete = false
    private let lock = NSLock()

    init(
        onProgress: @escaping @Sendable (Double) -> Void,
        onComplete: @escaping @Sendable (URL?, Error?) -> Void
    ) {
        self.onProgress = onProgress
        self.onComplete = onComplete
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        onProgress(fraction)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            completeOnce(url: nil, error: httpStatusError(http.statusCode))
            return
        }

        // Copy out of URLSession's ephemeral location before this delegate method returns.
        let copyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("r5dl-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: location, to: copyURL)
            completeOnce(url: copyURL, error: nil)
        } catch {
            completeOnce(url: nil, error: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        if let error {
            completeOnce(url: nil, error: error)
        }
    }

    private func completeOnce(url: URL?, error: Error?) {
        lock.lock()
        guard !didComplete else {
            lock.unlock()
            return
        }
        didComplete = true
        lock.unlock()
        onComplete(url, error)
    }
}
