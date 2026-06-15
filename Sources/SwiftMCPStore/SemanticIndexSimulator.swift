import Foundation

public struct IndexableTool: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var description: String
    public var serverName: String

    // We store the raw JSON schema string for display and future forwarding.
    public var schemaJSON: String

    // Extracted for UI display
    public var estimatedTokens: Int

    public init(name: String, description: String, serverName: String, schemaJSON: String, estimatedTokens: Int) {
        self.name = name
        self.description = description
        self.serverName = serverName
        self.schemaJSON = schemaJSON
        self.estimatedTokens = estimatedTokens
    }
}

/// The signals that contributed to a ranked result, mirroring `RankSignals`
/// in `semantic-mcp-router/src/core/ranking.ts`.
public struct RankSignals: Hashable, Sendable {
    public var clusterMatch: Double
    public var jaccard: Double
    public var nameSubstring: Double
    public var descSubstring: Double
    public var usage: Double
    public var raw: Double
}

public struct SemanticSearchResult: Identifiable, Hashable, Sendable {
    public var id: UUID { tool.id }
    public let tool: IndexableTool
    /// Normalized relevance score in 0..1 (== confidence).
    public let score: Double
    /// Confidence in 0..1 (squashed raw score).
    public let confidence: Double
    /// Human-readable explanation of which signals fired.
    public let reason: String
    public let signals: RankSignals

    public init(tool: IndexableTool, score: Double, confidence: Double, reason: String, signals: RankSignals) {
        self.tool = tool
        self.score = score
        self.confidence = confidence
        self.reason = reason
        self.signals = signals
    }
}

/// Faithful Swift port of `semantic-mcp-router/src/core/ranking.ts`.
///
/// Mirrors the TS engine's:
///   1. Tokenization/normalization (lowercase, strip punctuation, drop
///      stopwords, light singularize-trailing-s)
///   2. Verb/entity synonym-cluster expansion (expands BOTH query and tool
///      tokens, e.g. "show my repos" -> `list_repositories`)
///   3. Inverted-index candidate pre-filter (token + cluster -> tools)
///   4. Hybrid weighted scoring with the SAME named weights
///   5. Confidence squashing (1 - exp(-k*raw))
///   6. A human-readable `reason` string per result
///
/// Intentional Swift deviations (documented):
///   - The FIFO query cache and usage.json reweighting are omitted: the UI
///     re-runs on every keystroke over a small in-memory catalog, and there is
///     no usage store in the app sandbox. `useUsage` is effectively false, so
///     the usage weight contributes 0 — identical to the engine with empty
///     usage. All relevance-affecting math is preserved.
public class SemanticIndexSimulator {
    // MARK: - Stop words (verbatim from ranking.ts STOP_WORDS)
    private static let stopWords: Set<String> = [
        "a", "about", "above", "after", "again", "against", "all", "am", "an", "and", "any", "are", "arent", "as", "at",
        "be", "because", "been", "before", "being", "below", "between", "both", "but", "by", "cant", "cannot", "could",
        "couldnt", "did", "didnt", "do", "does", "doesnt", "doing", "dont", "down", "during", "each", "few", "for", "from",
        "further", "had", "hadnt", "has", "hasnt", "have", "havent", "having", "he", "hed", "hell", "hes", "her", "here",
        "heres", "hers", "herself", "him", "himself", "his", "how", "hows", "i", "id", "ill", "im", "ive", "if", "in",
        "into", "is", "isnt", "it", "its", "itself", "lets", "me", "more", "most", "mustnt", "my", "myself", "no", "nor",
        "not", "of", "off", "on", "once", "only", "or", "other", "ought", "our", "ours", "ourselves", "out", "over", "own",
        "same", "shant", "she", "shed", "shell", "shes", "should", "shouldnt", "so", "some", "such", "than", "that", "thats",
        "the", "their", "theirs", "them", "themselves", "then", "there", "theres", "these", "they", "theyd", "theyll",
        "theyre", "theyve", "this", "those", "through", "to", "too", "under", "until", "up", "very", "was", "wasnt", "we",
        "wed", "well", "were", "weve", "werent", "what", "whats", "when", "whens", "where", "wheres", "which", "while",
        "who", "whos", "whom", "why", "whys", "with", "wont", "would", "wouldnt", "you", "youd", "youll", "youre", "youve",
        "your", "yours", "yourself", "yourselves"
    ]

    // MARK: - Synonym clusters (verbatim from ranking.ts SYNONYM_CLUSTERS)
    private static let synonymClusters: [String: [String]] = [
        // --- action verbs ---
        "read": ["list", "get", "fetch", "find", "search", "show", "read", "query", "lookup", "view", "describe", "inspect"],
        "create": ["create", "add", "new", "insert", "make", "register", "provision", "init"],
        "update": ["update", "edit", "modify", "set", "change", "patch", "rename", "configure", "config"],
        "delete": ["delete", "remove", "destroy", "drop", "wipe", "purge", "clear", "rm"],
        "deploy": ["deploy", "publish", "ship", "release", "rollout"],
        "run": ["run", "execute", "invoke", "call", "exec", "trigger"],
        "scaledown": ["scaledown", "downscale", "shrink", "spindown", "stop", "pause", "suspend"],
        "scaleup": ["scaleup", "upscale", "grow", "spinup", "start", "boot", "resume"],
        // --- entities ---
        "repository": ["repo", "repository", "repositories", "project"],
        "database": ["db", "database", "datastore", "sql"],
        "directory": ["dir", "directory", "folder"],
        "kubernetes": ["k8s", "kubernetes", "kube", "cluster"],
        "file": ["file", "document", "doc"],
        "bucket": ["bucket", "buckets", "storage", "blob"],
        "secret": ["secret", "secrets", "credential", "credentials", "key", "token"],
        "worker": ["worker", "workers", "function", "lambda", "serverless"],
        "issue": ["issue", "issues", "ticket", "bug"],
        "user": ["user", "users", "account", "member"]
    ]

    /// Reverse lookup: member token -> canonical cluster key. Built once.
    private static let tokenToCluster: [String: String] = {
        var m: [String: String] = [:]
        for (canonical, members) in synonymClusters {
            // The canonical key is itself a valid member.
            m[canonical] = canonical
            for member in members {
                m[member] = canonical
                m[singularizeLite(member)] = canonical
            }
        }
        return m
    }()

    // MARK: - Named weights (verbatim from ranking.ts RANK_WEIGHTS)
    private enum Weights {
        static let cluster = 0.40
        static let jaccard = 0.25
        static let nameSubstring = 0.25
        static let descSubstring = 0.10
        static let usage = 0.06
    }

    // MARK: - Precomputed per-tool entry (mirrors ToolEntry in ranking.ts)
    private struct ToolEntry {
        let tool: IndexableTool
        let nameLower: String
        let descLower: String
        let tokens: Set<String>
        let clusters: Set<String>
    }

    private var entries: [ToolEntry] = []
    /// Inverted indexes for candidate pre-filtering.
    private var tokenIndex: [String: Set<Int>] = [:]
    private var clusterIndex: [String: Set<Int>] = [:]

    public init() {}

    // MARK: - Public interface (preserved for RouterIntelligenceView)

    public func addTool(_ tool: IndexableTool) {
        var current = entries.map { $0.tool }
        current.append(tool)
        loadTools(current)
    }

    public func loadTools(_ tools: [IndexableTool]) {
        entries = tools.map { Self.buildEntry($0) }
        rebuildIndexes()
    }

    public func clear() {
        entries.removeAll()
        tokenIndex.removeAll()
        clusterIndex.removeAll()
    }

    public func totalIndexedTools() -> Int {
        return entries.count
    }

    // MARK: - Tokenization (mirrors tokenize() in ranking.ts)

    /// Light "stemming-lite": singularize a trailing 's' ONLY when safe.
    static func singularizeLite(_ word: String) -> String {
        if word.count <= 3 { return word }
        if word.hasSuffix("ss") || word.hasSuffix("us") || word.hasSuffix("is") { return word }
        if word.hasSuffix("s") { return String(word.dropLast()) }
        return word
    }

    /// Tokenize text into a deduped, normalized token array (order preserved
    /// for first-seen, matching JS `Array.from(new Set(...))` semantics).
    static func tokenize(_ text: String) -> [String] {
        let lowered = text.lowercased()
        // Replace anything that isn't a-z, 0-9, _, - or whitespace with a space.
        var scalars = String.UnicodeScalarView()
        for s in lowered.unicodeScalars {
            let isLetter = (s >= "a" && s <= "z")
            let isDigit = (s >= "0" && s <= "9")
            let isKeep = s == "_" || s == "-"
            let isSpace = s == " " || s == "\t" || s == "\n" || s == "\r"
            if isLetter || isDigit || isKeep || isSpace {
                scalars.append(s)
            } else {
                scalars.append(" ")
            }
        }
        let cleaned = String(scalars)

        // Split on whitespace, underscores, dashes.
        let parts = cleaned.split(whereSeparator: { c in
            c == " " || c == "\t" || c == "\n" || c == "\r" || c == "_" || c == "-"
        }).map(String.init)

        var seen = Set<String>()
        var out: [String] = []
        for part in parts {
            // First filter: length > 1 and not a stop word.
            guard part.count > 1, !stopWords.contains(part) else { continue }
            let stem = singularizeLite(part)
            // Second filter (post-stem), mirroring the TS double-filter.
            guard stem.count > 1, !stopWords.contains(stem) else { continue }
            if !seen.contains(stem) {
                seen.insert(stem)
                out.append(stem)
            }
        }
        return out
    }

    /// Expand a token list into the set of canonical cluster keys it implies.
    static func expandToClusters(_ tokens: [String]) -> Set<String> {
        var out = Set<String>()
        for t in tokens {
            if let c = tokenToCluster[t] { out.insert(c) }
        }
        return out
    }

    // MARK: - Index building (mirrors buildEntry + setTools in ranking.ts)

    private static func buildEntry(_ tool: IndexableTool) -> ToolEntry {
        let text = "\(tool.name) \(tool.description) \(tool.serverName)"
        let toks = tokenize(text)
        return ToolEntry(
            tool: tool,
            nameLower: tool.name.lowercased(),
            descLower: tool.description.lowercased(),
            tokens: Set(toks),
            clusters: expandToClusters(toks)
        )
    }

    private func rebuildIndexes() {
        tokenIndex.removeAll()
        clusterIndex.removeAll()
        for (i, entry) in entries.enumerated() {
            for tok in entry.tokens {
                tokenIndex[tok, default: []].insert(i)
            }
            for c in entry.clusters {
                clusterIndex[c, default: []].insert(i)
            }
        }
    }

    // MARK: - Confidence squashing (mirrors squash() in ranking.ts)

    private static func squash(_ raw: Double) -> Double {
        let k = 1.8
        let c = 1 - exp(-k * max(0, raw))
        return min(1, max(0, c))
    }

    // MARK: - Candidate pre-filter (mirrors candidates() in ranking.ts)

    private func candidates(queryTokens: [String], queryClusters: Set<String>) -> [Int] {
        var set = Set<Int>()
        for tok in queryTokens {
            if let hits = tokenIndex[tok] { set.formUnion(hits) }
        }
        for c in queryClusters {
            if let hits = clusterIndex[c] { set.formUnion(hits) }
        }
        if set.isEmpty {
            // Fallback: score everything so we never return nothing.
            return Array(entries.indices)
        }
        return Array(set)
    }

    // MARK: - Scoring one candidate (mirrors scoreEntry() in ranking.ts)

    private func scoreEntry(
        _ entry: ToolEntry,
        queryTokens: [String],
        queryTokenSet: Set<String>,
        queryClusters: Set<String>
    ) -> SemanticSearchResult {
        // --- cluster (synonym/verb) match: Jaccard over canonical cluster sets ---
        var clusterInter = 0
        for c in queryClusters where entry.clusters.contains(c) { clusterInter += 1 }
        let clusterUnion = queryClusters.union(entry.clusters).count
        let clusterMatch = clusterUnion > 0 ? Double(clusterInter) / Double(clusterUnion) : 0

        // --- token Jaccard over name+description+server ---
        var tokInter = 0
        for t in queryTokenSet where entry.tokens.contains(t) { tokInter += 1 }
        let tokUnion = queryTokenSet.union(entry.tokens).count
        let jaccard = tokUnion > 0 ? Double(tokInter) / Double(tokUnion) : 0

        // --- substring matches in name / description ---
        var nameHits = 0
        var descHits = 0
        for qt in queryTokens {
            if entry.nameLower.contains(qt) { nameHits += 1 }
            if entry.descLower.contains(qt) { descHits += 1 }
        }
        let denom = Double(queryTokens.isEmpty ? 1 : queryTokens.count)
        let nameSubstring = Double(nameHits) / denom
        let descSubstring = Double(descHits) / denom

        // --- usage bonus: omitted in the app (no usage store) -> 0 ---
        let usageBonus = 0.0

        let raw =
            Weights.cluster * clusterMatch +
            Weights.jaccard * jaccard +
            Weights.nameSubstring * nameSubstring +
            Weights.descSubstring * descSubstring +
            Weights.usage * usageBonus

        let confidence = Self.squash(raw)

        let signals = RankSignals(
            clusterMatch: clusterMatch,
            jaccard: jaccard,
            nameSubstring: nameSubstring,
            descSubstring: descSubstring,
            usage: usageBonus,
            raw: raw
        )

        return SemanticSearchResult(
            tool: entry.tool,
            score: confidence,
            confidence: confidence,
            reason: Self.buildReason(entry, queryTokens: queryTokens, queryClusters: queryClusters, signals: signals),
            signals: signals
        )
    }

    /// Build a short human-readable reason (mirrors buildReason() in ranking.ts).
    private static func buildReason(
        _ entry: ToolEntry,
        queryTokens: [String],
        queryClusters: Set<String>,
        signals: RankSignals
    ) -> String {
        var parts: [String] = []

        let sharedClusters = queryClusters.filter { entry.clusters.contains($0) }.sorted()
        if !sharedClusters.isEmpty {
            parts.append("intent match: \(sharedClusters.joined(separator: ", "))")
        }

        let nameHits = queryTokens.filter { entry.nameLower.contains($0) }
        if !nameHits.isEmpty {
            parts.append("name contains '\(nameHits.prefix(3).joined(separator: "', '"))'")
        }

        let descHits = queryTokens.filter { entry.descLower.contains($0) && !entry.nameLower.contains($0) }
        if !descHits.isEmpty {
            parts.append("description mentions '\(descHits.prefix(3).joined(separator: "', '"))'")
        }

        if signals.usage > 0 {
            parts.append("frequently used")
        }

        if parts.isEmpty {
            return signals.raw > 0 ? "weak lexical overlap" : "no strong signal (fallback)"
        }
        return parts.joined(separator: "; ")
    }

    // MARK: - Rank (mirrors Ranker.rank() in ranking.ts)

    public func search(query: String, topK: Int = 5) -> [SemanticSearchResult] {
        let queryTokens = Self.tokenize(query)

        // Empty query -> first K tools with low confidence (mirrors engine).
        if queryTokens.isEmpty {
            let head = entries.prefix(topK)
            return head.map { entry in
                SemanticSearchResult(
                    tool: entry.tool,
                    score: 0.05,
                    confidence: 0.05,
                    reason: "empty query — returning catalog head",
                    signals: RankSignals(clusterMatch: 0, jaccard: 0, nameSubstring: 0, descSubstring: 0, usage: 0, raw: 0)
                )
            }
        }

        let queryTokenSet = Set(queryTokens)
        let queryClusters = Self.expandToClusters(queryTokens)

        let candidateIdx = candidates(queryTokens: queryTokens, queryClusters: queryClusters)
        var scored = candidateIdx.map { i in
            scoreEntry(entries[i], queryTokens: queryTokens, queryTokenSet: queryTokenSet, queryClusters: queryClusters)
        }

        // Sort by score desc, tie-break by name asc (matches engine).
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            return a.tool.name.localizedCompare(b.tool.name) == .orderedAscending
        }

        return Array(scored.prefix(topK))
    }

    // MARK: - DEBUG self-check

    #if DEBUG
    /// Sanity check that the cluster/squash math behaves like the engine.
    /// "show my repos" should fire the read + repository clusters.
    public static func _selfCheck() -> Bool {
        let toks = tokenize("show my repos")
        let clusters = expandToClusters(toks)
        let okClusters = clusters.contains("read") && clusters.contains("repository")
        // squash(0.5) ~= 0.5934, squash(0) == 0, monotonic.
        let okSquash = squash(0) == 0 && squash(0.5) > 0.5 && squash(0.5) < squash(1.0)
        return okClusters && okSquash
    }
    #endif
}
