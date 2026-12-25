import Foundation
import Combine

/// 單一下載項目的狀態
struct DownloadItem: Identifiable, Codable, Equatable {
    enum Status: String, Codable {
        case queued, downloading, paused, verifying, completed, failed
    }

    let id: UUID
    let url: URL
    var fileName: String
    var status: Status = .queued
    var bytesWritten: Int64 = 0
    var totalBytes: Int64 = 0
    var errorMessage: String?
    /// 目前對應的 URLSessionTask id（重啟後會重新對應）
    var taskIdentifier: Int?
    /// 目前下載速度（bytes/s），只用來顯示
    var speed: Double?
    /// 遇到 Google Drive 確認頁後自動重送的次數（避免無限循環）
    var htmlRetries: Int?
    /// 從內建瀏覽器攔截到的下載要帶的 header（Cookie、Referer、User-Agent）
    var headers: [String: String]?
    var retryCount: Int?
    /// Highest confirmed progress when retry budget was last charged/reset.
    var retryHighWaterBytes: Int64?
    var verificationProgress: Double?

    var progress: Double {
        status == .verifying ? (verificationProgress ?? 0) : (totalBytes > 0 ? min(1, max(0, Double(bytesWritten) / Double(totalBytes))) : 0)
    }

    init(url: URL) {
        self.id = UUID()
        self.url = url
        self.fileName = DownloadManager.defaultFileName(for: url)
    }
}

/// 背景下載管理器：
/// - 使用 background URLSession，App 進背景或被系統終止後仍會繼續下載
/// - 中斷（取消、斷網、系統錯誤）時儲存 resumeData，之後可續傳
/// - 下載清單與 resumeData 都會持久化到磁碟，重啟後恢復
final class DownloadManager: NSObject, ObservableObject {

    static let shared = DownloadManager()
    static let sessionIdentifier = "com.john62036203.backgrounddownloader.session"

    @Published private(set) var items: [DownloadItem] = []
    // Only this array is mutated on stateQueue; UI receives immutable snapshots.
    private var stateItems: [DownloadItem] = []
    private let verificationQueue = DispatchQueue(label: "DownloadManager.verify", qos: .utility)
    private var verifyingIDs = Set<UUID>()
    private var pauseRequested = Set<UUID>()
    private let maxAutomaticRetries = 5

    /// 由 AppDelegate 在 handleEventsForBackgroundURLSession 傳入
    var backgroundCompletionHandler: (() -> Void)?

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        config.isDiscretionary = false          // 不要等系統「方便」時才下載
        config.sessionSendsLaunchEvents = true   // App 被殺後，下載完成仍會喚醒 App
        config.allowsCellularAccess = true
        config.timeoutIntervalForRequest = 120
        config.timeoutIntervalForResource = 60 * 60 * 24 * 7 // 大檔案允許較長連線期限
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    private let fileManager = FileManager.default
    private let stateQueue = DispatchQueue(label: "DownloadManager.state")

    // MARK: - GitHub 設定

    static let githubTokenKey = "github_token"

    /// GitHub Personal Access Token（存在 Keychain）
    /// 快取在記憶體，避免每次 SwiftUI 重繪都去讀 Keychain
    private lazy var cachedGithubToken: String = Keychain.get(Self.githubTokenKey) ?? ""

    var githubToken: String {
        get { cachedGithubToken }
        set {
            let cleaned = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            cachedGithubToken = cleaned
            Keychain.set(cleaned, for: Self.githubTokenKey)
            DispatchQueue.main.async { self.objectWillChange.send() }
        }
    }

    // MARK: - 進度節流

    /// 計算速度用的上一次取樣（只在 stateQueue 上存取）
    private var speedSamples: [UUID: (time: Date, bytes: Int64)] = [:]

    private var progressPublishPending = false
    private var lastProgressPublish = Date.distantPast
    private let progressInterval: TimeInterval = 0.5
    private var lastProgressSave = Date.distantPast

    /// 進度更新只送 UI、不寫磁碟，而且最多每 0.25 秒一次（必須在 stateQueue 上呼叫）
    private func publishProgressThrottled() {
        let now = Date()
        if now.timeIntervalSince(lastProgressPublish) >= progressInterval {
            lastProgressPublish = now
            let snapshot = stateItems
            DispatchQueue.main.async { self.items = snapshot }
        } else if !progressPublishPending {
            progressPublishPending = true
            stateQueue.asyncAfter(deadline: .now() + progressInterval) {
                self.progressPublishPending = false
                self.lastProgressPublish = Date()
                let snapshot = self.stateItems
                DispatchQueue.main.async { self.items = snapshot }
            }
        }
    }

    /// 解析 GitHub Actions artifact 網頁連結
    /// https://github.com/OWNER/REPO/actions/runs/RUN/artifacts/ID
    private static func parseGitHubArtifact(_ url: URL) -> (owner: String, repo: String, id: String)? {
        guard let host = url.host?.lowercased(), host == "github.com" || host == "www.github.com" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        // [OWNER, REPO, "actions", "runs", RUN, "artifacts", ID]
        guard parts.count >= 7, parts[2] == "actions", parts[3] == "runs", parts[5] == "artifacts",
              Int(parts[6]) != nil else { return nil }
        return (parts[0], parts[1], parts[6])
    }

    /// 使用者看到的是原始網址，實際發出的請求可能被改寫（GitHub artifact 需要走 API 並帶 token）
    func makeRequest(for url: URL) -> URLRequest {
        if let driveURL = Self.googleDriveDirectURL(url) {
            var request = URLRequest(url: driveURL)
            GoogleAuth.authorize(&request)
            return request
        }
        if GoogleAuth.isGoogleHost(url) {
            var request = URLRequest(url: url)
            GoogleAuth.authorize(&request)
            return request
        }
        if let artifact = Self.parseGitHubArtifact(url) {
            let token = githubToken
            if !token.isEmpty {
                var request = URLRequest(url: URL(string:
                    "https://api.github.com/repos/\(artifact.owner)/\(artifact.repo)/actions/artifacts/\(artifact.id)/zip")!)
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
                request.setValue("BackgroundDownloader-iOS", forHTTPHeaderField: "User-Agent")
                return request
            }
            // 沒有 token：公開 repo 可以走 nightly.link 代理（私有 repo 會失敗）
            return URLRequest(url: URL(string:
                "https://nightly.link/\(artifact.owner)/\(artifact.repo)/actions/artifacts/\(artifact.id).zip")!)
        }
        return URLRequest(url: url)
    }

    static func isGoogleDrive(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        return host == "drive.google.com" || host == "drive.usercontent.google.com" || host == "docs.google.com"
    }

    /// Google Drive 連結 → 直接下載網址，並加上 confirm=t 跳過大檔案的「無法掃描病毒」警告頁
    /// 支援：/file/d/ID/view、open?id=ID、uc?id=ID、drive.usercontent.google.com/download?id=ID
    static func googleDriveDirectURL(_ url: URL) -> URL? {
        guard isGoogleDrive(url), url.host?.lowercased() != "docs.google.com" else { return nil }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var id = comps?.queryItems?.first(where: { $0.name == "id" })?.value
        if id == nil {
            let parts = url.pathComponents
            if let d = parts.firstIndex(of: "d"), d + 1 < parts.count { id = parts[d + 1] }
        }
        guard let fileID = id, !fileID.isEmpty else { return nil }
        var out = URLComponents(string: "https://drive.usercontent.google.com/download")!
        var items = [URLQueryItem(name: "id", value: fileID),
                     URLQueryItem(name: "export", value: "download"),
                     URLQueryItem(name: "confirm", value: "t")]
        if let rk = comps?.queryItems?.first(where: { $0.name == "resourcekey" })?.value {
            items.append(URLQueryItem(name: "resourcekey", value: rk))
        }
        out.queryItems = items
        return out.url
    }

    /// 判斷某個 task 是否屬於這個項目（原始網址或改寫後的網址都算）
    private func task(_ task: URLSessionTask, matches item: DownloadItem) -> Bool {
        guard let taskURL = task.originalRequest?.url ?? task.currentRequest?.url else { return false }
        if taskURL == item.url { return true }
        if taskURL == makeRequest(for: item.url).url { return true }
        return false
    }

    /// 預設檔名：GitHub artifact 連結本身沒有副檔名，先給 artifact-ID.zip，之後會被 Content-Disposition 覆蓋
    static func defaultFileName(for url: URL) -> String {
        if let artifact = parseGitHubArtifact(url) { return "artifact-\(artifact.id).zip" }
        if isGoogleDrive(url) { return "download" }
        let last = url.lastPathComponent
        return (last.isEmpty || last == "/") ? "download" : last
    }

    // MARK: - 路徑

    private var supportDirectory: URL {
        let dir = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private var stateFileURL: URL { supportDirectory.appendingPathComponent("state.json") }

    private func resumeDataURL(for id: UUID) -> URL {
        supportDirectory.appendingPathComponent("\(id.uuidString).resume")
    }

    private func pendingURL(for id: UUID) -> URL {
        supportDirectory.appendingPathComponent("\(id.uuidString).pending")
    }

    /// 下載完成的檔案存放在 Documents，使用者可透過「檔案」App 看到
    var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    func fileURL(for item: DownloadItem) -> URL {
        documentsDirectory.appendingPathComponent(item.fileName)
    }

    // MARK: - 初始化 / 恢復

    private override init() {
        super.init()
        loadState()
        // 觸發 lazy session 建立，並把仍在系統中跑的 task 重新對應回來
        reattachRunningTasks()
    }

    private func reattachRunningTasks() {
        session.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.stateQueue.async {
                var running = Set<Int>()
                for task in tasks {
                    let id = task.taskDescription.flatMap(UUID.init(uuidString:))
                    if let index = self.stateItems.firstIndex(where: {
                        ($0.status == .downloading || $0.status == .queued || $0.status == .paused) &&
                        (id == $0.id || (id == nil && $0.taskIdentifier == task.taskIdentifier))
                    }) {
                        if let existing = self.stateItems[index].taskIdentifier,
                           existing != task.taskIdentifier,
                           tasks.contains(where: { $0.taskIdentifier == existing }) {
                            task.cancel()
                            continue
                        }
                        self.stateItems[index].taskIdentifier = task.taskIdentifier
                        running.insert(task.taskIdentifier)
                        if self.stateItems[index].status != .paused {
                            self.stateItems[index].status = .downloading
                            if task.state == .suspended { task.resume() }
                        }
                    }
                }
                for index in self.stateItems.indices {
                    let id = self.stateItems[index].id
                    if self.stateItems[index].status == .verifying {
                        self.verifyPending(id: id)
                    } else if self.stateItems[index].status == .downloading || self.stateItems[index].status == .queued {
                        if let tid = self.stateItems[index].taskIdentifier, running.contains(tid) { continue }
                        self.stateItems[index].taskIdentifier = nil
                        self.stateItems[index].status = .paused
                        if self.hasResumeData(id) {
                            self.startAttempt(index: index, allowRestart: false)
                        } else {
                            self.stateItems[index].errorMessage = "系統未保留續傳資料，需手動重新下載"
                        }
                    }
                }
                self.publish()
            }
        }
    }

    // MARK: - 公開操作

    /// 內建瀏覽器攔截到的下載：帶著網頁的 cookie / referer 一起交給背景下載
    func add(url: URL, headers: [String: String], suggestedName: String?) {
        var item = DownloadItem(url: url)
        item.headers = headers
        if let name = suggestedName, !name.isEmpty { item.fileName = Self.sanitize(name) }
        stateQueue.async {
            self.stateItems.insert(item, at: 0)
            self.publish()
        }
        start(item: item)
    }

    /// 依項目產生請求（加上它自己帶的 header）
    private func request(for item: DownloadItem) -> URLRequest {
        var request = makeRequest(for: item.url)
        for (k, v) in item.headers ?? [:] { request.setValue(v, forHTTPHeaderField: k) }
        return request
    }

    func add(urlString: String) {
        guard let url = URL(string: urlString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let item = DownloadItem(url: url)
        stateQueue.async {
            self.stateItems.append(item)
            self.publish()
        }
        start(item: item)
    }

    func pause(id: UUID) {
        stateQueue.async {
            guard let index = self.stateItems.firstIndex(where: { $0.id == id }),
                  let tid = self.stateItems[index].taskIdentifier,
                  self.stateItems[index].status == .downloading else { return }
            self.pauseRequested.insert(id)
            self.stateItems[index].status = .paused
            self.stateItems[index].speed = nil
            self.publish()
            self.session.getAllTasks { tasks in
                guard let task = tasks.first(where: { $0.taskIdentifier == tid }) else { return }
                self.stateQueue.async {
                    if let current = self.stateItems.first(where: { $0.id == id }),
                       current.taskIdentifier == tid, current.status == .paused {
                        if task.state != .suspended { task.suspend() }
                    }
                }
            }
        }
    }

    func resume(id: UUID) {
        stateQueue.async {
            guard let index = self.stateItems.firstIndex(where: { $0.id == id }) else { return }
            let item = self.stateItems[index]
            guard item.status == .paused || item.status == .failed else { return }
            self.pauseRequested.remove(id)
            if let tid = item.taskIdentifier {
                self.stateItems[index].status = .downloading
                self.stateItems[index].errorMessage = nil
                self.publish()
                self.session.getAllTasks { tasks in
                    self.stateQueue.async {
                        guard let i = self.stateItems.firstIndex(where: { $0.id == id }),
                              self.stateItems[i].taskIdentifier == tid,
                              self.stateItems[i].status == .downloading else { return }
                        if let task = tasks.first(where: { $0.taskIdentifier == tid }) {
                            if task.state == .suspended { task.resume() }
                        } else {
                            self.stateItems[i].taskIdentifier = nil
                            self.startAttempt(index: i, allowRestart: true)
                        }
                    }
                }
            } else {
                self.stateItems[index].retryCount = 0
                self.stateItems[index].htmlRetries = 0
                self.startAttempt(index: index, allowRestart: true)
            }
        }
    }

    private func hasResumeData(_ id: UUID) -> Bool {
        guard let data = try? Data(contentsOf: resumeDataURL(for: id)) else { return false }
        return !data.isEmpty
    }

    private func startAttempt(index: Int, allowRestart: Bool, delay: TimeInterval = 0) {
        let item = stateItems[index]
        let task: URLSessionDownloadTask
        if let data = try? Data(contentsOf: resumeDataURL(for: item.id)), !data.isEmpty {
            task = session.downloadTask(withResumeData: data)
            try? fileManager.removeItem(at: resumeDataURL(for: item.id))
        } else {
            guard allowRestart || item.bytesWritten == 0 else {
                stateItems[index].status = .failed
                stateItems[index].errorMessage = "無可用續傳資料，需手動重新下載"
                publish()
                return
            }
            try? fileManager.removeItem(at: pendingURL(for: item.id))
            stateItems[index].bytesWritten = 0
            stateItems[index].totalBytes = 0
            stateItems[index].retryHighWaterBytes = nil
            task = session.downloadTask(with: request(for: item))
        }
        task.taskDescription = item.id.uuidString
        if delay > 0 { task.earliestBeginDate = Date().addingTimeInterval(delay) }
        stateItems[index].taskIdentifier = task.taskIdentifier
        stateItems[index].status = .downloading
        stateItems[index].errorMessage = delay > 0 ? "連線中斷，自動重試 \(stateItems[index].retryCount ?? 0)/\(maxAutomaticRetries)" : nil
        stateItems[index].speed = nil
        speedSamples[item.id] = nil
        pauseRequested.remove(item.id)
        publish()
        task.resume()
    }

    func remove(id: UUID) {
        stateQueue.async {
            guard let index = self.stateItems.firstIndex(where: { $0.id == id }) else { return }
            let item = self.stateItems[index]
            if let tid = item.taskIdentifier {
                self.session.getAllTasks { tasks in
                    tasks.first(where: { $0.taskIdentifier == tid })?.cancel()
                }
            }
            try? self.fileManager.removeItem(at: self.resumeDataURL(for: id))
            try? self.fileManager.removeItem(at: self.pendingURL(for: id))
            self.pauseRequested.remove(id)
            if item.status == .completed {
                try? self.fileManager.removeItem(at: self.fileURL(for: item))
            }
            self.stateItems.remove(at: index)
            self.publish()
        }
    }

    // MARK: - 內部

    private func start(item: DownloadItem) {
        stateQueue.async {
            guard let index = self.stateItems.firstIndex(where: { $0.id == item.id }) else { return }
            self.startAttempt(index: index, allowRestart: true)
        }
    }

    private func itemIndex(for task: URLSessionTask) -> Int? {
        // Ignore callbacks from a previous attempt with the same UUID.
        stateItems.firstIndex {
            $0.taskIdentifier == task.taskIdentifier &&
            (task.taskDescription == nil || task.taskDescription == $0.id.uuidString)
        }
    }

    // MARK: - 檔名 / 類型判斷

    /// 決定最終檔名：
    /// 1. 伺服器 Content-Disposition 指定的檔名
    /// 2. 網址本身帶副檔名的檔名
    /// 3. iOS 的 suggestedFilename
    /// 最後用檔頭 magic bytes 校正副檔名（例如伺服器誤報 text/plain 導致變成 .txt）
    private func resolveFileName(urlFileName: String, response: HTTPURLResponse?, fileAt location: URL) -> String {
        var name: String?

        if let disposition = response?.value(forHTTPHeaderField: "Content-Disposition"),
           let parsed = Self.fileName(fromContentDisposition: disposition) {
            name = parsed
        }
        if name == nil, !(urlFileName as NSString).pathExtension.isEmpty {
            name = urlFileName
        }
        if name == nil, let suggested = response?.suggestedFilename, !suggested.isEmpty, suggested != "Unknown" {
            name = suggested
        }
        var fileName = name ?? (urlFileName.isEmpty ? "download" : urlFileName)

        // 用檔頭校正副檔名
        if let sniffed = Self.sniffExtension(of: location) {
            let current = (fileName as NSString).pathExtension.lowercased()
            // 這些副檔名是「伺服器亂給」或「沒有」的情況，一律以檔頭為準
            let untrusted: Set<String> = ["", "txt", "bin", "dat", "html", "htm", "php", "aspx", "asp", "jsp", "cgi", "tmp", "download"]
            if untrusted.contains(current) {
                let base = current.isEmpty ? fileName : (fileName as NSString).deletingPathExtension
                fileName = "\(base).\(sniffed)"
            }
        }
        return fileName
    }

    private static func fileName(fromContentDisposition header: String) -> String? {
        // filename*=UTF-8''%E6%AA%94.zip 優先，其次 filename="xxx.zip"
        for part in header.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename*=") {
                var value = String(trimmed.dropFirst("filename*=".count))
                if let range = value.range(of: "''") { value = String(value[range.upperBound...]) }
                if let decoded = value.removingPercentEncoding, !decoded.isEmpty { return sanitize(decoded) }
            }
        }
        for part in header.components(separatedBy: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename=") {
                var value = String(trimmed.dropFirst("filename=".count))
                value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !value.isEmpty { return sanitize(value) }
            }
        }
        return nil
    }

    private static func sanitize(_ name: String) -> String {
        // 去掉路徑分隔符，避免被寫到奇怪的地方
        (name as NSString).lastPathComponent.replacingOccurrences(of: "/", with: "_")
    }

    private static func readText(_ url: URL, limit: Int) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit) else { return "" }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
    }

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&#39;", with: "'")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// 從 Google Drive 確認頁的 <form> 組出真正的下載網址（action + 所有 hidden input）
    private static func downloadFormURL(in html: String, base: URL?) -> URL? {
        guard let formTag = firstMatch("(<form[^>]*>)", in: html),
              let action = firstMatch("action=[\"']([^\"']+)[\"']", in: formTag) else { return nil }
        guard let actionURL = URL(string: decodeEntities(action), relativeTo: base)?.absoluteURL,
              var comps = URLComponents(url: actionURL, resolvingAgainstBaseURL: true) else { return nil }
        guard let re = try? NSRegularExpression(pattern: "<input[^>]*>", options: .caseInsensitive) else { return nil }
        var items: [URLQueryItem] = comps.queryItems ?? []
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range, in: html) else { continue }
            let tag = String(html[r])
            guard let name = firstMatch("name=[\"']([^\"']*)[\"']", in: tag), !name.isEmpty else { continue }
            let value = decodeEntities(firstMatch("value=[\"']([^\"']*)[\"']", in: tag) ?? "")
            items.removeAll { $0.name == name }
            items.append(URLQueryItem(name: name, value: value))
        }
        guard items.contains(where: { $0.name == "id" }) else { return nil }
        comps.queryItems = items
        return comps.url
    }

    /// 網頁的可見文字（拿掉 script/style/標籤，壓縮空白）
    private static func visibleText(of html: String) -> String {
        var t = html
        for pattern in ["<script.*?</script>", "<style.*?</style>", "<[^>]+>"] {
            if let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
                t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ")
            }
        }
        t = decodeEntities(t)
        return t.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// 檔案開頭是不是 HTML（略過空白與 BOM）
    private static func looksLikeHTML(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 512),
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return false }
        let head = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}"))).lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html")
    }

    /// 讀檔頭前 16 bytes 判斷常見檔案類型
    private static func sniffExtension(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 16), data.count >= 4 else { return nil }
        let b = [UInt8](data)

        func starts(_ sig: [UInt8]) -> Bool {
            b.count >= sig.count && Array(b[0..<sig.count]) == sig
        }

        if starts([0x50, 0x4B, 0x03, 0x04]) || starts([0x50, 0x4B, 0x05, 0x06]) { return "zip" }
        if starts([0x25, 0x50, 0x44, 0x46]) { return "pdf" }
        if starts([0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if starts([0xFF, 0xD8, 0xFF]) { return "jpg" }
        if starts([0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if starts([0x1F, 0x8B]) { return "gz" }
        if starts([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return "7z" }
        if starts([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return "rar" }
        if starts([0x42, 0x5A, 0x68]) { return "bz2" }
        if starts([0xFD, 0x37, 0x7A, 0x58, 0x5A, 0x00]) { return "xz" }
        if starts([0x4D, 0x5A]) { return "exe" }
        if starts([0x7F, 0x45, 0x4C, 0x46]) { return "elf" }
        if starts([0x49, 0x44, 0x33]) { return "mp3" }
        if starts([0xFF, 0xFB]) || starts([0xFF, 0xF3]) || starts([0xFF, 0xF2]) { return "mp3" }
        if starts([0x4F, 0x67, 0x67, 0x53]) { return "ogg" }
        if starts([0x66, 0x4C, 0x61, 0x43]) { return "flac" }
        if starts([0x1A, 0x45, 0xDF, 0xA3]) { return "mkv" }
        if b.count >= 12, Array(b[4..<8]) == [0x66, 0x74, 0x79, 0x70] { // ....ftyp
            let brand = String(bytes: b[8..<12], encoding: .ascii) ?? ""
            if brand.hasPrefix("M4A") { return "m4a" }
            if brand.hasPrefix("qt") { return "mov" }
            if brand.hasPrefix("heic") || brand.hasPrefix("heix") || brand.hasPrefix("mif1") { return "heic" }
            return "mp4"
        }
        if b.count >= 12, starts([0x52, 0x49, 0x46, 0x46]) {
            let form = Array(b[8..<12])
            if form == [0x57, 0x45, 0x42, 0x50] { return "webp" }
            if form == [0x57, 0x41, 0x56, 0x45] { return "wav" }
            if form == [0x41, 0x56, 0x49, 0x20] { return "avi" }
        }
        if starts([0x53, 0x51, 0x4C, 0x69, 0x74, 0x65]) { return "sqlite" }
        return nil
    }

    /// 重新命名已完成的檔案
    func rename(id: UUID, to newName: String) {
        let cleaned = Self.sanitize(newName.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty else { return }
        stateQueue.async {
            guard let index = self.stateItems.firstIndex(where: { $0.id == id }) else { return }
            let item = self.stateItems[index]
            if item.status == .completed {
                let from = self.fileURL(for: item)
                let to = self.uniqueDestination(for: cleaned)
                guard (try? self.fileManager.moveItem(at: from, to: to)) != nil else { return }
                self.stateItems[index].fileName = to.lastPathComponent
            } else {
                self.stateItems[index].fileName = cleaned
            }
            self.publish()
        }
    }

    private func uniqueDestination(for fileName: String) -> URL {
        var candidate = documentsDirectory.appendingPathComponent(fileName)
        var counter = 1
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        while fileManager.fileExists(atPath: candidate.path) {
            let name = ext.isEmpty ? "\(base) (\(counter))" : "\(base) (\(counter)).\(ext)"
            candidate = documentsDirectory.appendingPathComponent(name)
            counter += 1
        }
        return candidate
    }

    // MARK: - ZIP integrity (no extraction, bounded memory)
    private func verifyPending(id: UUID) {
        guard verifyingIDs.insert(id).inserted else { return }
        let url = pendingURL(for: id)
        verificationQueue.async {
            var result: Result<Void, Error>
            do {
                try DownloadIntegrity.verifyZIP(url: url) { fraction in
                    self.stateQueue.async {
                        guard let i = self.stateItems.firstIndex(where: { $0.id == id && $0.status == .verifying }) else { return }
                        self.stateItems[i].verificationProgress = fraction
                        self.publishProgressThrottled()
                    }
                }
                result = .success(())
            } catch { result = .failure(error) }
            self.stateQueue.async {
                self.verifyingIDs.remove(id)
                guard let i = self.stateItems.firstIndex(where: { $0.id == id && $0.status == .verifying }) else { return }
                do {
                    try result.get()
                    let destination = self.uniqueDestination(for: self.stateItems[i].fileName)
                    try self.fileManager.moveItem(at: url, to: destination)
                    self.stateItems[i].fileName = destination.lastPathComponent
                    self.stateItems[i].status = .completed
                    self.stateItems[i].verificationProgress = 1
                    self.stateItems[i].errorMessage = nil
                } catch {
                    // Keep damaged/incomplete archive in staging for diagnosis.
                    // It must never be marked completed or offered as a valid ZIP.
                    self.stateItems[i].status = .failed
                    self.stateItems[i].errorMessage = "ZIP 驗證失敗：\(error.localizedDescription)"
                }
                self.publish()
            }
        }
    }

    // MARK: - 持久化

    private func loadState() {
        guard let data = try? Data(contentsOf: stateFileURL),
              let saved = try? JSONDecoder().decode([DownloadItem].self, from: data) else { return }
        stateItems = saved
        items = saved
    }

    /// 寫入磁碟並通知 UI（必須在 stateQueue 上呼叫）
    private func publish() {
        let snapshot = stateItems
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: stateFileURL, options: .atomic)
        }
        DispatchQueue.main.async { self.items = snapshot }
    }
}

// MARK: - URLSessionDownloadDelegate

extension DownloadManager: URLSessionDownloadDelegate {

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        stateQueue.async {
            guard let index = self.itemIndex(for: downloadTask), self.stateItems[index].status != .paused else { return }
            let id = self.stateItems[index].id
            let now = Date()
            if let last = self.speedSamples[id] {
                let dt = now.timeIntervalSince(last.time)
                if dt >= 1 {
                    let instant = Double(totalBytesWritten - last.bytes) / dt
                    let prev = self.stateItems[index].speed ?? instant
                    self.stateItems[index].speed = max(0, prev * 0.6 + instant * 0.4)
                    self.speedSamples[id] = (now, totalBytesWritten)
                }
            } else {
                self.speedSamples[id] = (now, totalBytesWritten)
            }
            if self.stateItems[index].status == .paused { return }
            self.stateItems[index].bytesWritten = max(0, totalBytesWritten)
            self.stateItems[index].errorMessage = nil
            if DownloadIntegrity.advancedBeyondRetryWatermark(bytes: totalBytesWritten, watermark: self.stateItems[index].retryHighWaterBytes) {
                self.stateItems[index].retryCount = 0
                self.stateItems[index].retryHighWaterBytes = totalBytesWritten
                self.publish()
            }
            if totalBytesExpectedToWrite > 0 { self.stateItems[index].totalBytes = totalBytesExpectedToWrite }
            self.stateItems[index].status = .downloading
            self.stateItems[index].taskIdentifier = downloadTask.taskIdentifier
            if now.timeIntervalSince(self.lastProgressSave) >= 5 {
                self.lastProgressSave = now
                self.publish()
            } else { self.publishProgressThrottled() }
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        stateQueue.async {
            guard let index = self.itemIndex(for: downloadTask) else { return }
            self.speedSamples[self.stateItems[index].id] = nil
            self.stateItems[index].bytesWritten = max(0, fileOffset)
            if expectedTotalBytes > 0 { self.stateItems[index].totalBytes = expectedTotalBytes }
            self.publish()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // 注意：location 的暫存檔在這個方法 return 後就會被刪除，必須同步搬走
        var destination: URL?
        var moveError: Error?
        var itemID: UUID?
        var restarted = false

        stateQueue.sync {
            guard let index = self.itemIndex(for: downloadTask) else { return }
            itemID = self.stateItems[index].id

            // HTTP 4xx/5xx 代表伺服器拒絕了，存下來的只是錯誤頁，不算成功
            if let http = downloadTask.response as? HTTPURLResponse, http.statusCode >= 400 {
                var message = "HTTP \(http.statusCode)"
                switch http.statusCode {
                case 401: message += "：需要登入（GitHub artifact 請到設定填 token）"
                case 403: message += "：沒有權限（token 需要 repo / actions:read 權限）"
                case 404: message += "：找不到檔案（私有 repo 需要 token，或 artifact 已過期）"
                default: break
                }
                moveError = NSError(domain: "HTTP", code: http.statusCode,
                                    userInfo: [NSLocalizedDescriptionKey: message])
                return
            }

            // 伺服器回傳的是網頁（例如 Google Drive 警告頁、登入頁），不是檔案 → 當成失敗
            let http = downloadTask.response as? HTTPURLResponse
            let mime = (http?.mimeType ?? "").lowercased()
            let requested = downloadTask.originalRequest?.url ?? self.stateItems[index].url
            let wantsHTML = ["html", "htm"].contains(self.stateItems[index].url.pathExtension.lowercased())
            if !wantsHTML && (mime == "text/html" || Self.looksLikeHTML(location)) {
                let html = Self.readText(location, limit: 512 * 1024)
                let isDrive = Self.isGoogleDrive(requested) || Self.isGoogleDrive(downloadTask.currentRequest?.url)
                let tries = self.stateItems[index].htmlRetries ?? 0

                // Google Drive 的「仍要下載」確認頁：照網頁表單（含 uuid 等隱藏欄位）自動重送
                if isDrive, tries < 2, let formURL = Self.downloadFormURL(in: html, base: downloadTask.currentRequest?.url) {
                    var formRequest = URLRequest(url: formURL)
                    GoogleAuth.authorize(&formRequest)
                    let task = self.session.downloadTask(with: formRequest)
                    task.taskDescription = self.stateItems[index].id.uuidString
                    self.stateItems[index].htmlRetries = tries + 1
                    self.stateItems[index].taskIdentifier = task.taskIdentifier
                    self.stateItems[index].status = .downloading
                    self.stateItems[index].bytesWritten = 0
                    self.stateItems[index].totalBytes = 0
                    self.publish()
                    task.resume()
                    restarted = true
                    return
                }

                // 把網頁上的文字顯示出來，才知道 Google 到底說了什麼
                let pageText = Self.visibleText(of: html)
                var snippet = pageText.isEmpty ? "" : "\n網頁內容：\(String(pageText.prefix(200)))"
                if isDrive && !GoogleAuth.isLoggedIn {
                    snippet += "\n提示：到右上角設定登入 Google 帳號後再試"
                }
                let message: String
                if isDrive {
                    message = "Google Drive 回傳的是網頁不是檔案\(snippet)"
                } else {
                    message = "伺服器回傳的是網頁不是檔案（可能需要登入或連結已失效）\(snippet)"
                }
                moveError = NSError(domain: "HTML", code: 0, userInfo: [NSLocalizedDescriptionKey: message])
                return
            }

            let fileName = self.resolveFileName(
                urlFileName: self.stateItems[index].fileName,
                response: downloadTask.response as? HTTPURLResponse,
                fileAt: location
            )
            do {
                let attributes = try self.fileManager.attributesOfItem(atPath: location.path)
                guard let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0 else {
                    throw NSError(domain: "Download", code: 1, userInfo: [NSLocalizedDescriptionKey: "無法取得下載檔案大小"])
                }
                try DownloadIntegrity.checkLength(http, actual: size)
                let isZip = (fileName as NSString).pathExtension.lowercased() == "zip" ||
                            Self.sniffExtension(of: location) == "zip"
                if isZip {
                    let pending = self.pendingURL(for: self.stateItems[index].id)
                    try self.fileManager.moveItem(at: location, to: pending)
                    self.stateItems[index].fileName = Self.sanitize(fileName)
                    self.stateItems[index].status = .verifying
                    self.stateItems[index].verificationProgress = 0
                    self.stateItems[index].totalBytes = size
                    self.stateItems[index].bytesWritten = size
                    self.stateItems[index].taskIdentifier = nil
                    self.stateItems[index].speed = nil
                    try? self.fileManager.removeItem(at: self.resumeDataURL(for: self.stateItems[index].id))
                    self.publish()
                    self.verifyPending(id: self.stateItems[index].id)
                    restarted = true // verification owns completion now
                    return
                }
                let dest = self.uniqueDestination(for: Self.sanitize(fileName))
                try self.fileManager.moveItem(at: location, to: dest)
                destination = dest
            } catch {
                moveError = error
            }
        }

        guard let itemID, !restarted else { return }
        stateQueue.async {
            self.speedSamples[itemID] = nil
            guard let index = self.stateItems.firstIndex(where: { $0.id == itemID && $0.taskIdentifier == downloadTask.taskIdentifier }) else { return }
            if let destination {
                self.stateItems[index].fileName = destination.lastPathComponent
                self.stateItems[index].status = .completed
                let size = (try? self.fileManager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
                if let size { self.stateItems[index].totalBytes = size }
                self.stateItems[index].bytesWritten = self.stateItems[index].totalBytes
                self.stateItems[index].speed = nil
                self.stateItems[index].taskIdentifier = nil
                try? self.fileManager.removeItem(at: self.resumeDataURL(for: itemID))
            } else {
                self.stateItems[index].status = .failed
                self.stateItems[index].taskIdentifier = nil
                self.stateItems[index].speed = nil
                self.stateItems[index].errorMessage = moveError?.localizedDescription ?? "搬移檔案失敗"
            }
            self.publish()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        stateQueue.async {
            guard let index = self.itemIndex(for: task) else { return }
            let id = self.stateItems[index].id
            let nsError = error as NSError
            try? self.fileManager.removeItem(at: self.resumeDataURL(for: id))
            if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data, !data.isEmpty {
                try? data.write(to: self.resumeDataURL(for: id), options: .atomic)
            }
            self.stateItems[index].taskIdentifier = nil
            self.stateItems[index].speed = nil
            self.speedSamples[id] = nil
            if self.pauseRequested.remove(id) != nil || self.stateItems[index].status == .paused {
                self.stateItems[index].status = .paused
            } else if DownloadIntegrity.shouldAutoRetry(nsError, hasResumeData: self.hasResumeData(id),
                      bytesWritten: self.stateItems[index].bytesWritten,
                      attempts: self.stateItems[index].retryCount ?? 0, maxAttempts: self.maxAutomaticRetries) {
                let retry = (self.stateItems[index].retryCount ?? 0) + 1
                self.stateItems[index].retryCount = retry
                self.stateItems[index].retryHighWaterBytes = max(self.stateItems[index].retryHighWaterBytes ?? 0, self.stateItems[index].bytesWritten)
                self.startAttempt(index: index, allowRestart: false, delay: min(60, pow(2.0, Double(retry))))
                return
            } else {
                self.stateItems[index].status = .failed
                let advice = self.hasResumeData(id) ? "可續傳；重試次數 \(self.stateItems[index].retryCount ?? 0)/\(self.maxAutomaticRetries)" : "無可用續傳資料，重試將從頭下載"
                self.stateItems[index].errorMessage = "\(nsError.localizedDescription)（\(nsError.domain) \(nsError.code)）；\(advice)"
            }
            self.publish()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // 所有背景事件都處理完了，通知系統可以把 App 再掛起 / 截圖
        stateQueue.async {
            DispatchQueue.main.async {
                self.backgroundCompletionHandler?()
                self.backgroundCompletionHandler = nil
            }
        }
    }
}
