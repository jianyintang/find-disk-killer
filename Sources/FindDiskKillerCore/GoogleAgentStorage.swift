import Darwin
import Foundation

/// These are localization keys. A cache label alone never grants cleanup permission.
public enum AgentSupportPurpose: String, Sendable {
    case history = "文件历史"
    case configuration = "配置与索引"
    case cache = "Agent 缓存"
    case editor = "用户设置与扩展状态"
    case extensions = "已安装扩展"
    case logs = "编辑器日志"
    case profile = "浏览器档案数据"

    var category: AgentStorageGlobalCategory {
        switch self {
        case .history: .sharedAgentData
        case .configuration, .editor: .configuration
        case .cache: .cache
        case .extensions: .tools
        case .logs: .runtime
        case .profile: .browser
        }
    }
}

/// Resolve only explicitly configured roots. A link or mount *inside* a store
/// must not supply a discovery marker or a transcript.
struct AgentStoreDirectory {
    let url: URL
    private let device: dev_t

    init?(_ url: URL) {
        var info = stat()
        guard url.path != "/", lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        self.url = url
        device = info.st_dev
    }

    func entry(_ path: String, type: mode_t = S_IFDIR) -> stat? {
        var current = url
        let parts = path.split(separator: "/")
        guard !parts.isEmpty else { return nil }
        var info = stat()
        for (index, part) in parts.enumerated() {
            guard part != ".", part != ".." else { return nil }
            current.appendPathComponent(String(part))
            guard lstat(current.path, &info) == 0, info.st_dev == device,
                  info.st_mode & S_IFMT == (index == parts.count - 1 ? type : S_IFDIR) else { return nil }
        }
        return info
    }

    static func hasNoSidecars(_ path: String) -> Bool {
        var info = stat()
        return ["-wal", "-shm", "-journal"].allSatisfy { lstat(path + $0, &info) != 0 && errno == ENOENT }
    }

    func has(_ path: String) -> Bool { entry(path) != nil }
    func hasFile(_ path: String) -> Bool { entry(path, type: S_IFREG) != nil }
}

enum AntigravityStore {
    static func recognizesDefault(_ root: URL) -> Bool {
        if recognizes(root) { return true }
        guard let directory = AgentStoreDirectory(root), directory.has("conversations"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "conversations").path),
              !names.contains(where: { $0.hasSuffix(".db") || $0.hasSuffix(".pb") }) else { return false }
        // An empty transcript folder can still own task outputs after a move to Trash.
        for (folder, suffix) in [("brain", ""), ("annotations", ".pbtxt"), ("browser_recordings", "")] {
            guard directory.has(folder),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: folder).path) else { continue }
            for name in names where name.hasSuffix(suffix) && UUID(uuidString: String(name.dropLast(suffix.count))) != nil {
                if directory.entry(folder + "/" + name, type: suffix.isEmpty ? S_IFDIR : S_IFREG) != nil { return true }
            }
        }
        return false
    }

    static func hasLocalEvidence(_ id: String, in directory: AgentStoreDirectory) -> Bool {
        ["conversations/" + id + ".db", "conversations/" + id + ".pb", "brain/" + id,
         "browser_recordings/" + id, "annotations/" + id + ".pbtxt"].contains { relative in
            var value = stat()
            return lstat(directory.url.appending(path: relative).path, &value) == 0 || errno != ENOENT
        }
    }

    static func recognizes(_ root: URL) -> Bool {
        guard let directory = AgentStoreDirectory(root), directory.has("conversations") else { return false }
        if hasProducerMarkers(directory) { return true }
        // A relocated root needs independent corroboration, not a particular folder name.
        guard directory.has("brain") || directory.has("annotations") else { return false }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: root.appending(path: "conversations").path)) ?? []
        for file in files {
            if Task.isCancelled { return false }
            if record(file, in: directory) != nil { return true }
        }
        return false
    }

    private static func hasProducerMarkers(_ directory: AgentStoreDirectory) -> Bool {
        directory.has("brain") && ((directory.has("code_tracker") && directory.has("context_state"))
            || (directory.has("media_cas") && directory.has("daemon")))
    }

    /// Validate the filename, the store layout and (for CLI) only the SQLite header.
    /// Do not decode opaque payloads, open SQLite or read conversation text.
    static func record(_ name: String, in directory: AgentStoreDirectory) -> LocalChatReader.Chat? {
        let file = directory.url.appending(path: "conversations").appendingPathComponent(name)
        let id = file.deletingPathExtension().lastPathComponent
        guard UUID(uuidString: id) != nil, ["db", "pb"].contains(file.pathExtension),
              let info = directory.entry("conversations/" + name, type: S_IFREG), info.st_size > 0,
              directory.has("brain/" + id) || directory.hasFile("annotations/" + id + ".pbtxt")
                || hasProducerMarkers(directory) else { return nil }
        let cli = file.pathExtension == "db"
        if cli {
            let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var opened = stat()
            var header = [UInt8](repeating: 0, count: 16)
            guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                  read(fd, &header, 16) == 16, header.elementsEqual("SQLite format 3\0".utf8) else { return nil }
        }
        let product = cli ? "Antigravity CLI" : "Antigravity"
        return LocalChatReader.Chat(id: id, title: "\(product) · \(id.prefix(8))", project: "",
            updated: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)), url: file)
    }
}

extension AntigravityStore {
    /// A task summary is a last-resort label, never the contents of the task itself.
    static func taskSummary(_ id: String, directory: AgentStoreDirectory) -> String? {
        let path = "brain/\(id)/task.md.metadata.json"
        guard UUID(uuidString: id) != nil, let info = directory.entry(path, type: S_IFREG),
              info.st_size > 0, info.st_size <= 64 * 1024 else { return nil }
        let fd = open(directory.url.appending(path: path).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        guard read(fd, &bytes, Int(info.st_size)) == info.st_size,
              let json = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any] else { return nil }
        return json["summary"] as? String
    }

    static func workspace(_ json: String) -> String? {
        guard let uris = try? JSONDecoder().decode([String].self, from: Data(json.utf8)), uris.count == 1,
              let url = URL(string: uris[0]), url.isFileURL, url.host?.isEmpty != false,
              url.path.hasPrefix("/"), url.path != "/", !url.lastPathComponent.isEmpty else { return nil }
        return url.lastPathComponent
    }
}
