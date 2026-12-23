import Darwin
import Foundation

/// Metadata only. A chat file has to match its producer's format, not just a suffix.
/// Never follow transcript links, load model binaries or resolve paths from a message.
struct LocalChatReader {
    struct Chat {
        let id: String
        let title: String?
        let project: String
        let updated: Date
        let url: URL
        var parentID: String?
        var projectHash: String?
    }
    enum ReadError: Error { case noTurns }
    typealias Object = [String: Any]
    private static let limit = 32 * 1024 * 1024

    static func provider(at root: URL) -> AgentStorageProvider? {
        guard root.path != "/", root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else { return nil }
        if root.lastPathComponent == "Ollama", regular(root.appending(path: "db.sqlite")) { return .ollama }
        // Only inspect explicit chat locations. Do not walk unrelated custom folders.
        let provider: AgentStorageProvider
        switch root.lastPathComponent {
        case "chat_history": provider = .huggingFace
        case "conversations": provider = .lmStudio
        case "sessions": provider = .pi
        case "chats": provider = .gemini
        case "tmp" where root.deletingLastPathComponent().lastPathComponent == ".gemini": provider = .gemini
        default: return nil
        }
        var detected = false
        do {
            try visit(root, provider: provider, maxFiles: 32) { url in
                detected = (try? parse(url, root: root, provider: provider)) != nil
                return !detected
            }
        } catch { return nil }
        return detected ? provider : nil
    }

    private static func regular(_ url: URL) -> Bool {
        var entry = stat()
        return lstat(url.path, &entry) == 0 && (entry.st_mode & S_IFMT) == S_IFREG
    }

    static func visit(_ root: URL, provider: AgentStorageProvider, maxFiles: Int = .max,
                      _ accept: (URL) throws -> Bool) throws {
        var base = stat()
        guard lstat(root.path, &base) == 0, base.st_mode & S_IFMT == S_IFDIR else { throw CocoaError(.fileReadNoSuchFile) }
        var stack = [(root, 0)]
        var remaining = maxFiles
        while let (parent, depth) = stack.popLast() {
            try Task.checkCancellation()

            guard parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.standardizedFileURL.path else { continue }
            for name in try FileManager.default.contentsOfDirectory(atPath: parent.path).sorted() where !name.hasPrefix(".") {
                try Task.checkCancellation()
                let url = parent.appending(path: name)
                var value = stat()
                guard lstat(url.path, &value) == 0, value.st_dev == base.st_dev else { continue }

                if value.st_mode & S_IFMT == S_IFDIR {
                    if provider == .pi {
                        if depth == 0 { stack.append((url, 1)) }
                    } else if provider == .gemini {
                        if (depth == 0 && root.lastPathComponent != "chats") || (depth == 1 && name == "chats")
                            || (depth <= 2 && parent.lastPathComponent == "chats") {
                            stack.append((url, depth + 1))
                        }
                    } else if depth < 3 { stack.append((url, depth + 1)) }
                } else if value.st_mode & S_IFMT == S_IFREG,
                          (provider != .pi && url.pathExtension == "json") || (provider.usesTranscriptTrash && url.pathExtension == "jsonl") {
                    guard provider != .gemini || parent.lastPathComponent == "chats"
                        || parent.deletingLastPathComponent().lastPathComponent == "chats" else { continue }
                    guard remaining > 0, try accept(url) else { return }
                    remaining -= 1
                }
            }
        }
    }

    static func parse(_ url: URL, root: URL, provider: AgentStorageProvider) throws -> Chat? {
        guard url.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path,
              url.path.hasPrefix(root.path + "/") else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        var before = stat(), after = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
              before.st_size > 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        func unchanged() -> Bool {
            lstat(url.path, &after) == 0 && before.st_dev == after.st_dev && before.st_ino == after.st_ino
                && before.st_size == after.st_size && before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec
                && before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        }
        let streaming = url.pathExtension == "jsonl"
        guard streaming || before.st_size <= limit else { return nil }
        let modified = Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec))
        let relative = String(url.path.dropFirst(root.path.count + 1))
        let parent = url.deletingLastPathComponent()
        var data: Object = [:]
        var firstPrompt: String?
        var lastTimestamp: String?
        var hasMessage = false
        var unknownTurn = false
        func message(_ object: Object) {
            guard let type = object["type"] as? String else { return }
            guard !["error", "info", "warning"].contains(type) else { return }
            guard ["user", "gemini", "assistant"].contains(type), object["content"] != nil else {
                unknownTurn = true
                return
            }
            hasMessage = true
            if type == "user", firstPrompt == nil { firstPrompt = text(object["content"]) }
            if let time = object["timestamp"] as? String { lastTimestamp = time }
        }
        if streaming {
            var bytes = Data()
            var remaining = Int(before.st_size)
            var piName: String?
            while remaining > 0 || !bytes.isEmpty {
                try Task.checkCancellation()
                if remaining > 0, !bytes.contains(10) {
                    guard let chunk = try file.read(upToCount: min(remaining, 256 * 1024)), !chunk.isEmpty else { return nil }
                    remaining -= chunk.count
                    bytes.append(chunk)
                    guard bytes.count <= limit else { return nil }
                    continue
                }
                let end = bytes.firstIndex(of: 10) ?? bytes.endIndex
                let line = bytes[..<end]
                bytes.removeFirst(line.count + (end == bytes.endIndex ? 0 : 1))
                if line.isEmpty { continue }
                guard let object = (try? JSONSerialization.jsonObject(with: line)) as? Object else { return nil }
                if provider == .pi {
                    guard let type = object["type"] as? String else { return nil }
                    if data.isEmpty {
                        guard type == "session", let id = object["id"] as? String, !id.isEmpty, id.count <= 256,
                              let cwd = object["cwd"] as? String, cwd.hasPrefix("/"),
                              date(object["timestamp"] as? String) != nil,
                              (1...3).contains(object["version"] as? Int ?? 1) else { return nil }
                        data = object
                    } else if type == "session" { return nil }
                    if type == "session_info" { piName = text(object["name"]) }
                    if type == "message" {
                        guard let turn = object["message"] as? Object, let role = turn["role"] as? String else { return nil }
                        if ["user", "assistant"].contains(role), turn["content"] != nil { hasMessage = true }
                        if role == "user", firstPrompt == nil { firstPrompt = text(turn["content"]) }
                    }
                    if let timestamp = object["timestamp"] as? String { lastTimestamp = timestamp }
                    continue
                }
                if let id = object["sessionId"] as? String, let original = data["sessionId"] as? String, original != id { return nil }
                let metadata = object["$set"] as? Object ?? object
                for key in ["sessionId", "summary", "projectHash", "lastUpdated", "directories", "kind"] where metadata[key] != nil {
                    if let id = metadata[key] as? String, let old = data[key] as? String,
                       ["sessionId", "projectHash", "kind"].contains(key), old != id { return nil }
                    data[key] = metadata[key]
                }
                for embedded in object["messages"] as? [Object] ?? [] { message(embedded) }
                message(object)
            }
            if provider == .pi, let id = data["id"] as? String, let cwd = data["cwd"] as? String {
                guard unchanged() else { return nil }
                guard hasMessage else { throw ReadError.noTurns }
                // A fork has its own transcript. Never follow parentSession or file paths in the content.
                return Chat(id: id, title: piName ?? firstPrompt, project: URL(fileURLWithPath: cwd).lastPathComponent,
                            updated: date(lastTimestamp) ?? modified, url: url, projectHash: cwd)
            }
        } else {
            guard let bytes = try file.read(upToCount: Int(before.st_size)), bytes.count == before.st_size,
                  let object = (try? JSONSerialization.jsonObject(with: bytes)) as? Object else { return nil }
            data = object
        }
        guard unchanged() else { return nil }
        let messages = data["messages"] as? [Object] ?? []
        switch provider {
        case .gemini:
            guard let id = data["sessionId"] as? String, !id.isEmpty, id.count <= 256,
                  let hash = data["projectHash"] as? String, !hash.isEmpty else { return nil }
            for entry in messages { message(entry) }
            if !hasMessage {
                if unknownTurn || (url.pathExtension == "json" && data["messages"] == nil) { return nil }
                throw ReadError.noTurns
            }
            let child = data["kind"] as? String == "subagent"
            let isNested = parent.lastPathComponent != "chats"
            guard child == isNested, !child || (parent.deletingLastPathComponent().lastPathComponent == "chats"
                && url.deletingPathExtension().lastPathComponent == id && id != parent.lastPathComponent) else { return nil }
            let project = (data["directories"] as? [String])?.first.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? parent.deletingLastPathComponent().lastPathComponent
            return Chat(id: id, title: text(data["summary"]) ?? firstPrompt, project: project,
                        updated: date(lastTimestamp ?? data["lastUpdated"] as? String) ?? modified, url: url,
                        parentID: child ? parent.lastPathComponent : nil, projectHash: hash)
        case .lmStudio:
            // LM Studio writes name: null for untitled sessions, including new drafts.
            guard data["createdAt"] != nil,
                  data["preset"] != nil || data["perChatPredictionConfig"] != nil || data["tokenCount"] != nil else { return nil }
            guard data["messages"] is [Object] else { return nil }
            if messages.isEmpty { throw ReadError.noTurns }
            guard messages.contains(where: { $0["versions"] is [Object] || $0["role"] as? String == "user" }) else { return nil }
            let firstUser = messages.first { $0["role"] as? String == "user" }
            let title = text(data["name"]) ?? text(firstUser?["content"])
            return Chat(id: relative, title: title, project: parent.path == root.path ? provider.productName : parent.lastPathComponent,
                        updated: modified, url: url)
        case .huggingFace:
            guard data["settings"] is Object, let history = data["chat_history"] as? [Object],
                  let prompt = history.first(where: { $0["role"] as? String == "user" }), let title = text(prompt["content"]) else { return nil }
            let settings = data["settings"] as? Object
            return Chat(id: relative, title: title, project: settings?["model_id"] as? String ?? parent.lastPathComponent,
                        updated: modified, url: url)
        default: return nil
        }
    }

    private static func text(_ input: Any?) -> String? {
        let value = input as? String ?? (input as? [Object])?.compactMap { $0["text"] as? String }.first
        let trimmed = value?.prefix(180).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }
    private static func date(_ value: String?) -> Date? {
        guard let value else { return nil }
        return (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true))) ?? (try? Date(value, strategy: .iso8601))
    }
}

/// Re-read identities from the provider's session store. No paths from a message or fork are actionable.
public enum LocalTranscriptScope {
    private static func resolved(_ path: String) -> String? {
        guard let pointer = realpath(path, nil) else { return nil }
        defer { free(pointer) }
        return String(validatingCString: pointer)
    }

    public static func isCanonical(_ path: String) -> Bool { resolved(path) == path }

    public static func matches(_ family: AgentStorageThreadFamily, home: URL = StorageReadScope.home) -> Bool {
        guard family.provider.usesTranscriptTrash, family.sourceKind == .localChats,
              let path = family.sourcePath, let main = family.path,
              UUID(uuidString: family.nativeThreadID) != nil,
              family.cleanupArtifacts.count == family.artifactCount, !family.cleanupArtifacts.isEmpty else { return false }
        guard let physicalHome = resolved(home.path) else { return false }
        let root = URL(fileURLWithPath: path)
        let provider = family.provider
        var allowed = [URL(fileURLWithPath: physicalHome).appending(path: provider == .pi ? ".pi/agent/sessions" : ".gemini/tmp")]
        if provider == .pi, let custom = ProcessInfo.processInfo.environment["PI_CODING_AGENT_DIR"],
           custom.hasPrefix("/"), custom != "/" {
            allowed.append(URL(fileURLWithPath: custom).appending(path: "sessions"))
        }
        guard root.path == path, isCanonical(path), allowed.contains(where: { $0.path == path }) else { return false }
        let mainURL = URL(fileURLWithPath: main)
        let parent = mainURL.deletingLastPathComponent()
        let paths = Set(family.cleanupArtifacts.map(\.path))
        guard paths.contains(main), paths.count == family.cleanupArtifacts.count else { return false }
        if provider == .pi {
            guard paths.count == 1, family.subagents.isEmpty, mainURL.pathExtension == "jsonl",
                  mainURL.deletingPathExtension().lastPathComponent.hasSuffix("_" + family.nativeThreadID),
                  parent.path == path || parent.deletingLastPathComponent().path == path else { return false }
        } else {
            guard parent.lastPathComponent == "chats", parent.deletingLastPathComponent().deletingLastPathComponent().path == path,
                  mainURL.lastPathComponent.hasPrefix("session-"),
                  mainURL.deletingPathExtension().lastPathComponent.contains(family.nativeThreadID.prefix(8)) else { return false }
            // Resume and migration can create several timestamped copies. Refuse new siblings
            // even when a short ID collides. Each included file must also pass the full ID check below.
            guard let siblings = try? FileManager.default.contentsOfDirectory(atPath: parent.path) else { return false }
            for name in siblings where name.hasPrefix("session-") && name.contains(family.nativeThreadID.prefix(8)) {
                let peer = parent.appending(path: name)
                if ["json", "jsonl"].contains(peer.pathExtension), !paths.contains(peer.path) { return false }
            }
            let children = parent.appending(path: family.nativeThreadID)
            var value = stat()
            if lstat(children.path, &value) == 0 {
                guard value.st_mode & S_IFMT == S_IFDIR,
                      let names = try? FileManager.default.contentsOfDirectory(atPath: children.path),
                      names.allSatisfy({ paths.contains(children.appending(path: $0).path) }) else { return false }
            } else if errno != ENOENT { return false }
        }
        guard let rootChat = try? LocalChatReader.parse(mainURL, root: root, provider: provider),
              rootChat.id == family.nativeThreadID, rootChat.parentID == nil else { return false }
        var found = Set<String>()
        for artifact in family.cleanupArtifacts {
            let url = URL(fileURLWithPath: artifact.path)
            var value = stat()
            guard artifact.category == .conversation, isCanonical(artifact.path),
                  lstat(artifact.path, &value) == 0, value.st_uid == geteuid(), value.st_nlink == 1,
                  value.st_mode & S_IFMT == S_IFREG else { return false }
            if artifact.path == main { continue }
            guard provider == .gemini, ["json", "jsonl"].contains(url.pathExtension),
                  let chat = try? LocalChatReader.parse(url, root: root, provider: provider),
                  chat.projectHash == rootChat.projectHash else { return false }
            if chat.parentID == nil {
                guard chat.id == rootChat.id, url.deletingLastPathComponent().path == parent.path,
                      url.lastPathComponent.hasPrefix("session-"),
                      url.deletingPathExtension().lastPathComponent.contains(rootChat.id.prefix(8)) else { return false }
            } else {
                guard chat.parentID == rootChat.id, url.deletingLastPathComponent().deletingLastPathComponent().path == parent.path else { return false }
                found.insert(chat.id)
            }
        }
        return found == Set(family.subagents.map(\.nativeID))
    }
}
