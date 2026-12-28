import Foundation

public enum ModelGroupKind: String, Equatable, Sendable {
    case llm
    case embeddings
}

public struct ModelGroupConfig: Equatable, Sendable, Identifiable {
    public let id: String
    public let swap: Bool
    public let exclusive: Bool
    public let members: [String]

    public init(id: String, swap: Bool = true, exclusive: Bool = true, members: [String] = []) {
        self.id = id
        self.swap = swap
        self.exclusive = exclusive
        self.members = members
    }

    public var kind: ModelGroupKind {
        let lower = id.lowercased()
        if lower == "embeddings" || lower.contains("embed") {
            return .embeddings
        }
        return .llm
    }
}

public struct PeerConfig: Equatable, Sendable, Identifiable {
    public let id: String
    public let proxyURL: URL
    public let apiKey: String?
    public let models: [String]

    public init(id: String, proxyURL: URL, apiKey: String? = nil, models: [String] = []) {
        self.id = id
        self.proxyURL = proxyURL
        let trimmedKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.apiKey = (trimmedKey?.isEmpty == false) ? trimmedKey : nil
        self.models = models
    }
}

public struct LlamaSwapConfig: Equatable, Sendable {
    public let groups: [String: ModelGroupConfig]
    public let groupOrder: [String]
    public let peers: [String: PeerConfig]
    public let peerOrder: [String]

    public static let empty = LlamaSwapConfig()

    private let memberToGroupID: [String: String]

    public init(
        groups: [String: ModelGroupConfig] = [:],
        groupOrder: [String] = [],
        peers: [String: PeerConfig] = [:],
        peerOrder: [String] = []
    ) {
        self.groups = groups
        self.groupOrder = groupOrder.isEmpty ? groups.keys.sorted() : groupOrder
        self.peers = peers
        self.peerOrder = peerOrder.isEmpty ? peers.keys.sorted() : peerOrder

        var lookup: [String: String] = [:]
        for gid in self.groupOrder {
            guard let group = groups[gid] else { continue }
            for member in group.members where lookup[member] == nil {
                lookup[member] = gid
            }
        }
        self.memberToGroupID = lookup
    }

    public func group(forModelID id: String) -> ModelGroupConfig? {
        guard let gid = memberToGroupID[id] else { return nil }
        return groups[gid]
    }

    public func classifyLocalModel(id: String, capabilities: ModelCapabilities?) -> ModelGroupKind {
        if let group = group(forModelID: id) {
            if group.kind == .embeddings || (!group.swap && capabilities?.embeddings == true) {
                return .embeddings
            }
            return .llm
        }
        if capabilities?.embeddings == true || id.lowercased().contains("embed") {
            return .embeddings
        }
        return .llm
    }

    public static func parse(
        yaml: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> LlamaSwapConfig {
        enum TopSection {
            case none
            case groups
            case peers
        }

        struct GroupBuilder {
            let id: String
            var swap = true
            var exclusive = true
            var members: [String] = []
            var propIndent: Int?
            var inMembersList = false
        }

        struct PeerBuilder {
            let id: String
            var proxy: String?
            var apiKey: String?
            var models: [String] = []
            var propIndent: Int?
            var inModelsList = false
        }

        var topSection: TopSection = .none
        var itemIndent: Int?

        var groups: [String: ModelGroupConfig] = [:]
        var groupOrder: [String] = []
        var currentGroup: GroupBuilder?

        var peers: [String: PeerConfig] = [:]
        var peerOrder: [String] = []
        var currentPeer: PeerBuilder?

        func flushGroup() {
            guard let g = currentGroup else { return }
            groups[g.id] = ModelGroupConfig(id: g.id, swap: g.swap, exclusive: g.exclusive, members: g.members)
            if !groupOrder.contains(g.id) {
                groupOrder.append(g.id)
            }
            currentGroup = nil
        }

        func flushPeer() {
            guard let p = currentPeer else { return }
            defer { currentPeer = nil }
            guard let rawProxy = p.proxy?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawProxy.isEmpty else {
                return
            }
            let cleanedProxy = rawProxy.hasSuffix("/") ? String(rawProxy.dropLast()) : rawProxy
            guard let url = URL(string: cleanedProxy),
                  let scheme = url.scheme, !scheme.isEmpty,
                  url.host != nil else {
                return
            }
            peers[p.id] = PeerConfig(id: p.id, proxyURL: url, apiKey: p.apiKey, models: p.models)
            if !peerOrder.contains(p.id) {
                peerOrder.append(p.id)
            }
        }

        let lines = yaml.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for rawLine in lines {
            let uncommented = stripYAMLComment(String(rawLine))
            let trimmedRight = uncommented.replacingOccurrences(
                of: #"\s+$"#,
                with: "",
                options: .regularExpression
            )
            let trimmed = trimmedRight.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" || trimmed == "..." {
                continue
            }

            let indent = leadingIndentation(of: trimmedRight)

            if indent == 0 {
                flushGroup()
                flushPeer()
                itemIndent = nil
                if let (key, _) = splitKeyValue(trimmed) {
                    switch unquote(key) {
                    case "groups": topSection = .groups
                    case "peers": topSection = .peers
                    default: topSection = .none
                    }
                } else {
                    topSection = .none
                }
                continue
            }

            switch topSection {
            case .none:
                continue

            case .groups:
                let baseIndent = itemIndent ?? indent
                if itemIndent == nil {
                    itemIndent = indent
                }
                if indent <= baseIndent {
                    if indent < baseIndent {
                        itemIndent = indent
                    }
                    flushGroup()
                    if let (key, rest) = splitKeyValue(trimmed), rest.isEmpty || rest == "{}" {
                        let gid = unquote(key)
                        if !gid.isEmpty {
                            currentGroup = GroupBuilder(id: gid)
                        }
                    }
                    continue
                }

                guard var group = currentGroup else { continue }
                if isListElement(trimmed), group.inMembersList, let propIndent = group.propIndent, indent >= propIndent {
                    let item = expandEnv(unquote(extractListElement(trimmed)), environment: environment)
                    if !item.isEmpty {
                        group.members.append(item)
                    }
                    currentGroup = group
                    continue
                }

                if let propIndent = group.propIndent, indent > propIndent {
                    continue
                }

                group.propIndent = indent
                group.inMembersList = false
                if let (rawKey, rawVal) = splitKeyValue(trimmed) {
                    let key = unquote(rawKey)
                    switch key {
                    case "swap":
                        group.swap = parseBool(rawVal, defaultValue: true)
                    case "exclusive":
                        group.exclusive = parseBool(rawVal, defaultValue: true)
                    case "members":
                        if rawVal.isEmpty {
                            group.inMembersList = true
                        } else if let flow = parseFlowList(rawVal, environment: environment) {
                            group.members.append(contentsOf: flow)
                        }
                    default:
                        break
                    }
                }
                currentGroup = group

            case .peers:
                let baseIndent = itemIndent ?? indent
                if itemIndent == nil {
                    itemIndent = indent
                }
                if indent <= baseIndent {
                    if indent < baseIndent {
                        itemIndent = indent
                    }
                    flushPeer()
                    if let (key, rest) = splitKeyValue(trimmed), rest.isEmpty || rest == "{}" {
                        let pid = unquote(key)
                        if !pid.isEmpty {
                            currentPeer = PeerBuilder(id: pid)
                        }
                    }
                    continue
                }

                guard var peer = currentPeer else { continue }
                if isListElement(trimmed), peer.inModelsList, let propIndent = peer.propIndent, indent >= propIndent {
                    let item = expandEnv(unquote(extractListElement(trimmed)), environment: environment)
                    if !item.isEmpty {
                        peer.models.append(item)
                    }
                    currentPeer = peer
                    continue
                }

                if let propIndent = peer.propIndent, indent > propIndent {
                    continue
                }

                peer.propIndent = indent
                peer.inModelsList = false
                if let (rawKey, rawVal) = splitKeyValue(trimmed) {
                    let key = unquote(rawKey)
                    switch key {
                    case "proxy":
                        peer.proxy = expandEnv(unquote(rawVal), environment: environment)
                    case "apiKey":
                        peer.apiKey = expandEnv(unquote(rawVal), environment: environment)
                    case "models":
                        if rawVal.isEmpty {
                            peer.inModelsList = true
                        } else if let flow = parseFlowList(rawVal, environment: environment) {
                            peer.models.append(contentsOf: flow)
                        }
                    default:
                        break
                    }
                }
                currentPeer = peer
            }
        }

        flushGroup()
        flushPeer()
        return LlamaSwapConfig(groups: groups, groupOrder: groupOrder, peers: peers, peerOrder: peerOrder)
    }

    private static func leadingIndentation(of line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " {
                count += 1
            } else if ch == "\t" {
                count += 2
            } else {
                break
            }
        }
        return count
    }

    private static func stripYAMLComment(_ line: String) -> String {
        var inSingle = false
        var inDouble = false
        var escaped = false
        var prevChar: Character?

        for idx in line.indices {
            let ch = line[idx]
            if escaped {
                escaped = false
                prevChar = ch
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                prevChar = ch
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "#" && !inSingle && !inDouble {
                if prevChar == nil || prevChar?.isWhitespace == true {
                    return String(line[..<idx])
                }
            }
            prevChar = ch
        }
        return line
    }

    private static func splitKeyValue(_ trimmed: String) -> (String, String)? {
        var inSingle = false
        var inDouble = false
        for idx in trimmed.indices {
            let ch = trimmed[idx]
            if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == ":" && !inSingle && !inDouble {
                let nextIdx = trimmed.index(after: idx)
                if nextIdx == trimmed.endIndex || trimmed[nextIdx].isWhitespace {
                    let key = String(trimmed[..<idx]).trimmingCharacters(in: .whitespaces)
                    let val = String(trimmed[nextIdx...]).trimmingCharacters(in: .whitespaces)
                    return key.isEmpty ? nil : (key, val)
                }
            }
        }
        return nil
    }

    private static func isListElement(_ trimmed: String) -> Bool {
        trimmed == "-" || trimmed.hasPrefix("- ") || trimmed.hasPrefix("-\t")
    }

    private static func extractListElement(_ trimmed: String) -> String {
        guard trimmed.count > 1 else { return "" }
        return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
    }

    private static func parseFlowList(_ raw: String, environment: [String: String]) -> [String]? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), trimmed.hasSuffix("]") else { return nil }
        let inner = String(trimmed.dropFirst().dropLast())
        if inner.trimmingCharacters(in: .whitespaces).isEmpty { return [] }
        return inner
            .split(separator: ",")
            .map { expandEnv(unquote(String($0).trimmingCharacters(in: .whitespaces)), environment: environment) }
            .filter { !$0.isEmpty }
    }

    private static func parseBool(_ raw: String, defaultValue: Bool) -> Bool {
        switch unquote(raw).lowercased() {
        case "true", "yes", "on": return true
        case "false", "no", "off": return false
        default: return defaultValue
        }
    }

    private static func unquote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return trimmed }
        if (trimmed.hasPrefix("\"") && trimmed.hasSuffix("\""))
            || (trimmed.hasPrefix("'") && trimmed.hasSuffix("'")) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }

    private static func expandEnv(_ value: String, environment: [String: String]) -> String {
        guard value.contains("${") else { return value }
        let pattern = #"\$\{([A-Za-z_][A-Za-z0-9_]*)\}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return value }
        let nsRange = NSRange(value.startIndex..., in: value)
        let matches = regex.matches(in: value, range: nsRange).reversed()
        var result = value
        for match in matches {
            guard match.numberOfRanges > 1,
                  let fullRange = Range(match.range(at: 0), in: result),
                  let nameRange = Range(match.range(at: 1), in: result) else {
                continue
            }
            let varName = String(result[nameRange])
            if let replacement = environment[varName] {
                result.replaceSubrange(fullRange, with: replacement)
            }
        }
        return result
    }
}

public protocol ConfigLoading: Sendable {
    func loadConfig() -> LlamaSwapConfig
}

public struct StaticConfigLoader: ConfigLoading, Sendable {
    public let config: LlamaSwapConfig

    public init(_ config: LlamaSwapConfig = .empty) {
        self.config = config
    }

    public func loadConfig() -> LlamaSwapConfig {
        config
    }
}

public final class FileLlamaSwapConfigLoader: ConfigLoading, @unchecked Sendable {
    public let configURL: URL
    private let lock = NSLock()
    private var cachedModificationDate: Date?
    private var cachedConfig: LlamaSwapConfig = .empty
    private var hasLoadedOnce = false

    public init(
        configURL: URL = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".config/llama-swap/config.yaml")
    ) {
        self.configURL = configURL
    }

    public func loadConfig() -> LlamaSwapConfig {
        lock.lock()
        defer { lock.unlock() }

        let attrs = try? FileManager.default.attributesOfItem(atPath: configURL.path)
        let mtime = attrs?[.modificationDate] as? Date

        if hasLoadedOnce, mtime == cachedModificationDate {
            return cachedConfig
        }

        guard let contents = try? String(contentsOf: configURL, encoding: .utf8) else {
            cachedModificationDate = nil
            cachedConfig = .empty
            hasLoadedOnce = true
            return .empty
        }

        let parsed = LlamaSwapConfig.parse(yaml: contents)
        cachedModificationDate = mtime
        cachedConfig = parsed
        hasLoadedOnce = true
        return parsed
    }
}
