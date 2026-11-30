import Foundation
import Observation
#if canImport(OSLog)
import OSLog
#endif

/// One pending or completed AI review keyed by PR node ID. Drives the
/// per-row "review status" UI in the inbox and the AI section in the
/// detail pane.
struct ReviewState: Sendable, Hashable, Codable {
    /// Why auto-triage deliberately did not review a PR. Recorded as a
    /// terminal status so the UI can explain *why* a review-requested PR
    /// wasn't triaged instead of leaving it on a perpetual "not started".
    enum SkipReason: Sendable, Hashable, Codable, CaseIterable {
        /// `aiReviewEnabled == false` for the repo.
        case aiReviewDisabled
        /// PR is a draft and `reviewDrafts == false` for the repo.
        case draftNotReviewed
        /// Another human already reviewed and `skipAIIfReviewedByOthers` is on.
        case reviewedByOthers
        /// A PRBar instance — another reviewer's, or this one before its
        /// review state was lost — already posted an AI verdict for this
        /// exact head SHA. Not configurable: it is the same diff and the
        /// findings are already on the PR, so a second run buys nothing but
        /// cost. Manual Re-run still forces one.
        case reviewedByPRBarElsewhere
        /// The PR's title matches the repo's `excludeTitlePatterns`.
        /// Enforced here as well as in `PRPoller` because the poller is not
        /// the only entry point — the headless CLI is handed a PR directly.
        case titleExcluded
        /// A select rule in the rules directory said skip.
        case rule(String, reason: String?)

        static var allCases: [SkipReason] {
            [.aiReviewDisabled, .draftNotReviewed, .reviewedByOthers, .reviewedByPRBarElsewhere, .titleExcluded,
             .rule("example", reason: "an example")]
        }

        private static let simple: [String: SkipReason] = [
            "aiReviewDisabled": .aiReviewDisabled, "draftNotReviewed": .draftNotReviewed,
            "reviewedByOthers": .reviewedByOthers, "reviewedByPRBarElsewhere": .reviewedByPRBarElsewhere,
            "titleExcluded": .titleExcluded,
        ]

        /// The other cases encode as the plain string they always were, so
        /// state files and older peers keep reading them.
        var name: String {
            switch self {
            case .aiReviewDisabled: return "aiReviewDisabled"
            case .draftNotReviewed: return "draftNotReviewed"
            case .reviewedByOthers: return "reviewedByOthers"
            case .reviewedByPRBarElsewhere: return "reviewedByPRBarElsewhere"
            case .titleExcluded: return "titleExcluded"
            case .rule: return "rule"
            }
        }

        private enum RuleKeys: String, CodingKey { case rule, reason }

        init(from decoder: Decoder) throws {
            if let single = try? decoder.singleValueContainer(), let name = try? single.decode(String.self) {
                guard let reason = Self.simple[name] else {
                    throw DecodingError.dataCorruptedError(in: single, debugDescription: "unknown skip reason \(name)")
                }
                self = reason
                return
            }
            let c = try decoder.container(keyedBy: RuleKeys.self)
            self = .rule(try c.decode(String.self, forKey: .rule), reason: try c.decodeIfPresent(String.self, forKey: .reason))
        }

        func encode(to encoder: Encoder) throws {
            if case let .rule(id, reason) = self {
                var c = encoder.container(keyedBy: RuleKeys.self)
                try c.encode(id, forKey: .rule)
                try c.encodeIfPresent(reason, forKey: .reason)
            } else {
                var c = encoder.singleValueContainer()
                try c.encode(name)
            }
        }

        /// Full-sentence explanation for the detail pane.
        var detail: String {
            switch self {
            case let .rule(id, reason):
                return "The rule `\(id)` skips it\(reason.map { ": \($0)" } ?? "")."
            case .aiReviewDisabled:
                return "AI review is turned off for this repository."
            case .draftNotReviewed:
                return "This PR is a draft, and draft review is off for this repository."
            case .reviewedByOthers:
                return "Another reviewer already weighed in, and \"skip when reviewed by others\" is on for this repository."
            case .reviewedByPRBarElsewhere:
                return "PRBar already posted an AI review of this commit — from another reviewer's instance, or an earlier run of this one. Re-run to review it again."
            case .titleExcluded:
                return "This PR's title matches an exclude pattern for this repository."
            }
        }

        /// Terse phrase for the row badge tooltip.
        var short: String {
            switch self {
            case .aiReviewDisabled: return "AI review off for this repo"
            case .draftNotReviewed: return "draft review off for this repo"
            case .reviewedByOthers: return "already reviewed by others"
            case .reviewedByPRBarElsewhere: return "already AI-reviewed at this commit"
            case .titleExcluded: return "title matches an exclude pattern"
            case let .rule(id, reason): return reason ?? "rule \(id)"
            }
        }
    }

    enum Status: Sendable, Hashable, Codable {
        case queued
        case running
        case completed(AggregatedReview)
        case failed(String)
        /// Auto-triage chose not to run for a repo-config reason. Terminal;
        /// a manual Re-run (`force`) bypasses it, and a new head SHA re-arms.
        case skipped(SkipReason)

        var isTerminal: Bool {
            switch self {
            case .queued, .running: return false
            case .completed, .failed, .skipped: return true
            }
        }

        var isInFlight: Bool {
            switch self {
            case .queued, .running: return true
            case .completed, .failed, .skipped: return false
            }
        }
    }

    let prNodeId: String
    /// Which AI backend produced (or is producing) this review. Surfaced
    /// in the UI so the user can tell whether they're looking at a
    /// claude verdict vs a codex verdict.
    var providerId: ProviderID = .claude
    /// Commit SHA the review ran against. Used to detect staleness on
    /// subsequent polls — if the PR's headSha changes, the cached
    /// review is for an older commit and we should re-triage.
    let headSha: String
    let triggeredAt: Date
    var status: Status
    /// Cost spent on this review (sum across subreviews after completion;
    /// 0 while running).
    var costUsd: Double

    /// Chain of completed-but-unposted reviews from earlier commits,
    /// oldest first. Grows when the PR's head moves before the user
    /// posts the verdict; cleared when a new review completes
    /// successfully. The model needs the *whole* chain so it can issue
    /// one consolidated final review for the PR's current state instead
    /// of a delta against a draft the PR author never saw.
    var priorReviews: [PriorReview] = []

    /// Convenience for UI consumers that only need the most recent
    /// snapshot (verdict pill, stale banner).
    var latestPrior: PriorReview? { priorReviews.last }

    enum CodingKeys: String, CodingKey {
        case prNodeId, providerId, headSha, triggeredAt, status, costUsd
        case priorReviews
        case priorReview // legacy singular
    }

    init(
        prNodeId: String,
        providerId: ProviderID = .claude,
        headSha: String,
        triggeredAt: Date,
        status: Status,
        costUsd: Double,
        priorReviews: [PriorReview] = []
    ) {
        self.prNodeId = prNodeId
        self.providerId = providerId
        self.headSha = headSha
        self.triggeredAt = triggeredAt
        self.status = status
        self.costUsd = costUsd
        self.priorReviews = priorReviews
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(prNodeId, forKey: .prNodeId)
        try c.encode(providerId, forKey: .providerId)
        try c.encode(headSha, forKey: .headSha)
        try c.encode(triggeredAt, forKey: .triggeredAt)
        try c.encode(status, forKey: .status)
        try c.encode(costUsd, forKey: .costUsd)
        try c.encode(priorReviews, forKey: .priorReviews)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.prNodeId = try c.decode(String.self, forKey: .prNodeId)
        self.providerId = try c.decodeIfPresent(ProviderID.self, forKey: .providerId) ?? .claude
        self.headSha = try c.decode(String.self, forKey: .headSha)
        self.triggeredAt = try c.decode(Date.self, forKey: .triggeredAt)
        self.status = try c.decode(Status.self, forKey: .status)
        self.costUsd = try c.decodeIfPresent(Double.self, forKey: .costUsd) ?? 0
        if let chain = try c.decodeIfPresent([PriorReview].self, forKey: .priorReviews) {
            self.priorReviews = chain
        } else if let legacy = try c.decodeIfPresent(PriorReview.self, forKey: .priorReview) {
            self.priorReviews = [legacy]
        } else {
            self.priorReviews = []
        }
    }
}

/// Snapshot of a completed AI review for an earlier commit, captured
/// when the worker re-queues a PR after its head moves.
struct PriorReview: Sendable, Hashable, Codable {
    let headSha: String
    let aggregated: AggregatedReview
}

/// Actor (well, @MainActor @Observable class) that drains a queue of
/// pending PR reviews. Auto-enqueues incoming review requests; can be
/// triggered manually for re-runs. Concurrency-bounded.
@MainActor
@Observable
final class ReviewQueueWorker {
    private(set) var reviews: [String: ReviewState] = [:]

    /// Live snapshot from the running provider, keyed by PR node ID.
    /// Cleared when a review reaches a terminal state. Tools used /
    /// cost-so-far / last assistant text — drives the in-progress UI in
    /// `PRDetailView` so the user sees something happening instead of
    /// a bare spinner.
    private(set) var liveProgress: [String: ReviewProgress] = [:]

    /// Hard cap on parallel reviews. Each review is one or more provider
    /// calls (one per Subdiff); 2 concurrent calls = ~$0.40 burst at the
    /// minimal-tools rates.
    var maxConcurrent: Int = 2

    /// Daily spend ceiling. Computed from the total of all completed
    /// reviews today (not a real running daily-window — for now we cap
    /// the cumulative since process start, which is good enough for a
    /// menu-bar app that gets restarted often).
    /// Daily spend ceiling. Honored only when `dailyCostCapEnabled` is
    /// true — subscription-auth users (Claude MAX, codex via OpenAI
    /// subscription) typically want it off since the per-token cost
    /// `claude` reports is informational, not actually billed.
    var dailyCostCap: Double = 5.0
    var dailyCostCapEnabled: Bool = true

    /// Default AI provider. Used when `providerLookup` is nil (mostly in
    /// tests that pass a single stub via `worker.provider = …`).
    /// Production wiring uses `providerLookup` so per-repo / per-run
    /// `ProviderID`s map to the right backend.
    @ObservationIgnored
    var provider: ReviewProvider = ClaudeProvider()

    /// Resolves `ProviderID` → concrete `ReviewProvider`. When set, the
    /// worker uses this instead of `provider` for every run. Production
    /// wires `{ .claude → ClaudeProvider, .codex → CodexProvider }`.
    @ObservationIgnored
    var providerLookup: (@Sendable (ProviderID) -> ReviewProvider)? = { id in
        switch id {
        case .claude: return ClaudeProvider()
        case .codex:  return CodexProvider()
        }
    }

    /// App-level default provider. Per-repo `RepoConfig.providerOverride`
    /// wins over this; per-run override (set on enqueue) wins over both.
    var defaultProviderId: ProviderID = .claude

    /// App-level default `--model` for the claude provider. Defaults to
    /// the "sonnet" alias so a user's own `claude` CLI default (e.g. a
    /// non-default model picked in an interactive session) never leaks
    /// into unattended PRBar reviews and silently burns their quota.
    /// Empty string = no override (claude's own default applies).
    /// `RepoConfig.claudeModelOverride` wins over this.
    var defaultClaudeModel: String = ReviewQueueWorker.compiledDefaultClaudeModel
    nonisolated static let compiledDefaultClaudeModel = "sonnet"

    /// App-level default `--effort` for the claude provider. Empty =
    /// no flag passed (claude's own default effort applies — there is
    /// no native "auto" value, this is the closest equivalent).
    /// `RepoConfig.claudeEffortOverride` wins over this.
    var defaultClaudeEffort: String = ""

    /// App-level default `--model` for the codex provider. Empty = no
    /// override (codex's own configured default applies). Unlike
    /// claude, codex has no stable short aliases, so there's no safe
    /// non-empty default to hardcode here.
    /// `RepoConfig.codexModelOverride` wins over this.
    var defaultCodexModel: String = ""

    /// App-level default `model_reasoning_effort` for the codex
    /// provider. Empty = no override (codex's own configured default
    /// applies). `RepoConfig.codexEffortOverride` wins over this.
    var defaultCodexEffort: String = ""

    /// Resolve the `--model` to pass for a run: repo override wins over
    /// the app-level default; empty strings (unset fields) mean "no
    /// override" and resolve to nil (no `--model` flag).
    func resolveModel(providerId: ProviderID, config: ResolvedRepoConfig) -> String? {
        switch providerId {
        case .claude: return Self.nonEmpty(config.claudeModelOverride) ?? Self.nonEmpty(defaultClaudeModel)
        case .codex:  return Self.nonEmpty(config.codexModelOverride) ?? Self.nonEmpty(defaultCodexModel)
        }
    }

    /// The effort a large change is raised to; empty = no raise. On a
    /// 672-file PR claude's default effort read 7 commands' worth and
    /// stopped at an eighth of its budget, while `high` read the change
    /// in 30 for about a third of it.
    var defaultClaudeLargeChangeEffort: String = ReviewQueueWorker.compiledDefaultClaudeLargeChangeEffort
    nonisolated static let compiledDefaultClaudeLargeChangeEffort = "high"
    /// Codex's large-change effort, off until it's been measured there.
    var defaultCodexLargeChangeEffort: String = ""

    /// Each CLI's effort levels, lowest first.
    nonisolated static let claudeEffortLevels = ["low", "medium", "high", "xhigh", "max"]
    nonisolated static let codexEffortLevels = ["none", "minimal", "low", "medium", "high", "xhigh"]

    /// Resolve the reasoning-effort override to pass for a run. Same
    /// repo-override-wins-over-app-default precedence as `resolveModel`;
    /// a large change is then raised to the large-change effort, never
    /// lowered, and a value outside the CLI's known levels is left alone.
    func resolveEffort(providerId: ProviderID, config: ResolvedRepoConfig, largeChange: Bool = false) -> String? {
        let base: String?, raise: String?, levels: [String]
        switch providerId {
        case .claude:
            base = Self.nonEmpty(config.claudeEffortOverride) ?? Self.nonEmpty(defaultClaudeEffort)
            raise = Self.nonEmpty(defaultClaudeLargeChangeEffort)
            levels = Self.claudeEffortLevels
        case .codex:
            base = Self.nonEmpty(config.codexEffortOverride) ?? Self.nonEmpty(defaultCodexEffort)
            raise = Self.nonEmpty(defaultCodexLargeChangeEffort)
            levels = Self.codexEffortLevels
        }
        guard largeChange, let raise else { return base }
        guard let base else { return raise }
        guard let b = levels.firstIndex(of: base), let r = levels.firstIndex(of: raise) else { return base }
        return b >= r ? base : raise
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }

    /// The state `enqueue` started from for a run that never ran: the last
    /// prior review as completed at its own SHA, the rest still behind it.
    /// Nil when there was none.
    static func restoringLatestPrior(_ state: ReviewState) -> ReviewState? {
        guard let latest = state.priorReviews.last else { return nil }
        return ReviewState(
            prNodeId: state.prNodeId,
            providerId: state.providerId,
            headSha: latest.headSha,
            triggeredAt: state.triggeredAt,
            status: .completed(latest.aggregated),
            costUsd: 0,
            priorReviews: Array(state.priorReviews.dropLast())
        )
    }

    /// Closure that fetches the unified diff for a PR. Injected so tests
    /// don't need a real `gh` install.
    @ObservationIgnored
    var diffFetcher: @Sendable (_ owner: String, _ repo: String, _ number: Int) async throws -> String

    /// Optional shared `FailureLogStore` — when present the worker
    /// fetches the tail of every failed Actions job and feeds it into
    /// the prompt's `## CI failures` section, plus warms the store
    /// cache so PRDetailView's expandable failure log doesn't refetch.
    /// Tests that don't care about CI logs leave this nil.
    @ObservationIgnored
    var failureLogStore: (any CIFailureTailing)?

    /// Resolves the effective config used when reviewing a PR — the
    /// matching repo rule with `ReviewDefaults` folded in. Pluggable so
    /// tests can stub it and runtime can swap the live `RepoConfigStore`.
    /// Default uses the built-in registry and the shipped defaults.
    @ObservationIgnored
    var configResolver: @Sendable (_ owner: String, _ repo: String) -> ResolvedRepoConfig = { owner, repo in
        RepoConfig.match(owner: owner, repo: repo).resolved()
    }

    /// On-disk checkout manager. Used in `.minimal` tool mode to give the
    /// AI a real workdir for `Read`/`Grep`. Nil → fall back to empty temp
    /// dirs (which only makes sense in `.none` mode anyway).
    @ObservationIgnored
    var checkoutManager: RepoCheckoutManager?

    /// Fetches a PR's review threads. Injected so tests don't shell out;
    /// nil disables the resolve-on-triage path entirely.
    /// Fetches the facts rules read only when they need them (changed
    /// files, commit authors). Nil leaves them null, so `has()` is false.
    @ObservationIgnored
    var lazyFactFetcher: LazyFactFetcher?

    @ObservationIgnored
    var reviewThreadFetcher: (@Sendable (_ owner: String, _ repo: String, _ number: Int) async throws -> ReviewThreadPage)?

    /// Hands a batch of resolvable thread ids to `ActionQueue`. Wired in
    /// `AppDelegate`; nil in tests that only assert the decision.
    @ObservationIgnored
    var enqueueResolveThreads: (@MainActor (_ pr: InboxPR, _ threadIds: [String]) -> Void)?

    /// Reads commit history for `RiskBrief`'s churn term. Injected so tests
    /// exercise the brief without a real checkout; returning nil is the
    /// normal degraded path, not an error.
    @ObservationIgnored
    var churnFetcher: @Sendable (_ worktree: URL, _ windowDays: Int) async -> ChurnWindow? = { worktree, days in
        await GitChurn.fetch(worktree: worktree, windowDays: days)
    }

    /// Finds changed files carrying a generated-code marker, for
    /// `RiskBrief`. Injected so tests don't need files on disk.
    @ObservationIgnored
    var generatedScanner: @Sendable (_ paths: [String], _ worktree: URL) async -> Set<String> = { paths, worktree in
        await GeneratedCodeScanner.scan(paths: paths, in: worktree)
    }

    @ObservationIgnored
    private var inFlight: Int = 0

    @ObservationIgnored
    private var pending: [PendingItem] = []

    /// One queued review. Carries an optional per-run provider override
    /// captured at enqueue time so PRDetailView's "Re-run with codex"
    /// can dispatch to a non-default backend just for that run.
    private struct PendingItem {
        let pr: InboxPR
        let providerOverride: ProviderID?
    }

    /// Disk persistence. Loads on init, saves after every state mutation.
    /// Nil disables persistence (used by tests).
    @ObservationIgnored
    var cache: (any ReviewStateCaching)?

    // MARK: - Auto-review batch state
    //
    // Approvals and denials stage here when `AutoReviewPolicy` says yes.
    // The undo banner only appears once *all* enqueued reviews have settled
    // (no .queued / .running). Design goal: one context switch per cycle,
    // not one per PR.

    /// PRs with a staged post (approve / comment / request-changes), keyed
    /// by node ID. Population happens at completion time; presentation is
    /// gated by `batchUndoActive`.
    private(set) var pendingAutoActions: [String: StagedAutoReview] = [:]

    /// PRs whose negative verdict cleared the deny gates under
    /// `AutoDenyAction.flagOnly`. Nothing is ever posted for these — they
    /// exist so the banner can surface "the AI wants changes here" without
    /// PRBar speaking on the user's behalf. In-memory only: the verdict
    /// itself persists in `reviews`, so a relaunch loses the nudge, not the
    /// finding.
    private(set) var flaggedDenials: [String: StagedAutoReview] = [:]

    /// True when a batch undo banner is currently counting down (visible
    /// in `PopoverView`). Set by `scheduleBatch()`, cleared on
    /// undo / fire.
    private(set) var batchUndoActive: Bool = false

    /// Wall-clock deadline at which the batch fires. Nil unless the
    /// banner is showing.
    private(set) var batchUndoDeadline: Date? = nil

    /// How long the user has to undo the staged batch. 30 s per PLAN.
    var undoWindow: TimeInterval = 30

    /// Quiet period after the last staged post before the batch fires, so
    /// reviews finishing close together still go out as one batch.
    var batchDebounce: TimeInterval = ReviewQueueWorker.defaultBatchDebounce
    static let defaultBatchDebounce: TimeInterval = 60

    /// Longest a staged post waits for the batch to go quiet, counted from
    /// the first post staged into it, so a steady stream of reviews can't
    /// hold the batch forever.
    var batchMaxWait: TimeInterval = 300

    /// When the first post of the current batch was staged.
    private var batchStartedAt: Date?

    /// Closure that posts a staged auto-review. Injected so tests don't
    /// shell out. Only used by the fallback path when `enqueueAutoReview`
    /// is nil (i.e. in tests); production routes through `ActionQueue`.
    @ObservationIgnored
    var autoReviewPoster: @Sendable (
        _ pr: InboxPR, _ kind: ReviewActionKind, _ body: String,
        _ comments: [GHClient.InlineComment]
    ) async throws -> Void = { pr, kind, body, comments in
        let c = try GHClient()
        if comments.isEmpty {
            try await c.postReview(
                owner: pr.owner, repo: pr.repo, number: pr.number,
                kind: kind, body: body
            )
        } else {
            try await c.postReviewWithComments(
                owner: pr.owner, repo: pr.repo, number: pr.number,
                event: kind.apiEvent, body: body, comments: comments,
                commitId: pr.headSha
            )
        }
    }

    /// When set, `fireBatch` hands each staged post to the shared
    /// `ActionQueue` instead of posting it inline — so auto-review shares
    /// the same serialization, dedup, retry, and action-log path as manual
    /// writes. Nil keeps the legacy `autoReviewPoster` path (tests). Wired
    /// by `AppDelegate`.
    @ObservationIgnored
    var enqueueAutoReview: (@MainActor (
        _ pr: InboxPR, _ kind: ReviewActionKind, _ body: String,
        _ comments: [GHClient.InlineComment], _ costUsd: Double,
        _ source: ActionSource, _ stamp: VerdictStamp?
    ) -> Void)?

    @ObservationIgnored
    private var batchTimer: Task<Void, Never>?

    /// Fired every time a review reaches a terminal state (`.completed`
    /// / `.failed`). The `ReadinessCoordinator` listens here to flip its
    /// "AI-pending" → "ready for human" bit per PR. `isWorkerSettled` is
    /// true when no review is still queued or running after this one.
    @ObservationIgnored
    var onReviewSettled: (@MainActor (_ prNodeId: String, _ isWorkerSettled: Bool) -> Void)?

    /// Action history sink. When set, `fireBatch()` records one entry
    /// per auto-approved PR so the History tab can show what shipped
    /// (or what failed) without the user having to scroll review traces.
    @ObservationIgnored
    weak var actionLog: (any ActionLogging)?

    /// AI-triage history sink. Appends one row per terminal triage
    /// (completed or failed). Owns the spend ledger queried by the
    /// daily-cost-cap check. Weak: the store outlives this worker.
    @ObservationIgnored
    weak var reviewLog: (any ReviewLogging)?

    /// Hook fired after a successful auto-review post so the inbox row
    /// reflects the new reviewDecision without waiting for the next 60s
    /// poll. Wired to `PRPoller.refreshPR` from `AppDelegate`.
    @ObservationIgnored
    var onAutoReviewPosted: (@MainActor (_ pr: InboxPR) -> Void)?

    /// One decided-but-not-yet-posted auto review. Body and inline
    /// comments are resolved at staging time, while the run's diff is
    /// still in hand — `fireBatch` runs minutes later and has no diff.
    struct StagedAutoReview: Sendable, Hashable, Identifiable, Codable {
        var id: String { pr.nodeId }
        let pr: InboxPR
        let review: AggregatedReview
        /// The GitHub review action to post. Nil for `.flagOnly` denials,
        /// which never reach `fireBatch`.
        let action: ReviewActionKind?
        let body: String
        let comments: [GHClient.InlineComment]
        let stagedAt: Date
        /// Distinguishes a share from an auto-approve/deny post. Both post
        /// the same COMMENT event with the same body shape, so the source
        /// is the only thing that tells them apart downstream.
        var source: ActionSource = .automated
        /// Why it is being posted, for the verdict marker.
        var stamp: VerdictStamp? = nil
    }

    init(
        diffFetcher: @escaping @Sendable (_ owner: String, _ repo: String, _ number: Int) async throws -> String,
        checkoutManager: RepoCheckoutManager? = nil,
        cache: (any ReviewStateCaching)? = nil,
        failureLogStore: (any CIFailureTailing)? = nil
    ) {
        self.diffFetcher = diffFetcher
        self.checkoutManager = checkoutManager
        self.cache = cache
        self.failureLogStore = failureLogStore
        if let cache {
            // Restore prior reviews so a relaunch doesn't wipe them.
            // In-flight states from a crashed previous run are downgraded
            // to .failed("interrupted") — the user can hit Re-run.
            self.reviews = cache.load().mapValues { state in
                if state.status.isInFlight {
                    var s = state
                    s.status = .failed("Interrupted by previous app exit. Press Re-run.")
                    return s
                }
                return state
            }
        }
    }

    /// Test/preview only: pre-populate the reviews map without going
    /// through the queue. Used by ScreenshotTests.
    func _setReviewsForScreenshot(_ reviews: [String: ReviewState]) {
        self.reviews = reviews
    }

    /// Test/preview only: pre-seed live progress so screenshots can
    /// capture the in-flight UI deterministically.
    func _setLiveProgressForScreenshot(_ progress: [String: ReviewProgress]) {
        self.liveProgress = progress
    }

    @ObservationIgnored
    private var persistTask: Task<Void, Never>?

    /// Tail of the serialized save chain — see `enqueueSave`.
    @ObservationIgnored
    private var persistChain: Task<Void, Never>?

    /// Consecutive polls a PR has been absent from before its review state
    /// is dropped. The inbox query is capped at 50 with no pagination and no
    /// stable sort, so one poll's absence is not evidence a PR is gone.
    @ObservationIgnored
    var pruneAfterConsecutiveAbsences: Int = 3

    /// How many polls in a row each known PR has been missing from.
    @ObservationIgnored
    private var absenceStreak: [String: Int] = [:]

    /// Save the current `reviews` map to disk if a cache is wired.
    ///
    /// Debounced and off the main actor. One poll calls this once per
    /// enqueued PR, and the encode is a whole-map re-encode — inline on the
    /// main actor that freezes the popover mid-interaction. Only the pending
    /// coalescing window is cancellable; a write already handed to the
    /// detached task always completes.
    private func persist() {
        guard let cache else { return }
        persistTask?.cancel()
        persistTask = Task { [cache] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self.enqueueSave(cache)
        }
    }

    /// Chain each save behind the previous one.
    ///
    /// A save replaces the whole review-state file from a detached task.
    /// Two of them in flight together are unordered, so an older snapshot
    /// can land *after* a newer one and regress a
    /// completed review back to queued — which the next launch then reports
    /// as "Interrupted by previous app exit", losing a verdict that was
    /// already paid for. Debounce cancellation alone doesn't prevent it: it
    /// only stops a task still inside the sleep, never one already writing.
    private func enqueueSave(_ cache: any ReviewStateCaching) {
        let snapshot = reviews
        let previous = persistChain
        persistChain = Task {
            await previous?.value
            await Task.detached(operation: { cache.save(snapshot) }).value
        }
    }

    /// Write the current map and wait for every queued save to land.
    ///
    /// Called from `applicationShouldTerminate`. Without it, quitting inside
    /// the 300 ms debounce drops the update outright — a review that just
    /// completed is re-run, and re-billed, on the next launch.
    func flushPendingSaves() async {
        guard let cache else { return }
        persistTask?.cancel()
        persistTask = nil
        enqueueSave(cache)
        await persistChain?.value
    }

    /// Drop review state for PRs that have left the inbox. Without this the
    /// map grows without bound across every PR ever polled, and each
    /// `persist()` then re-encodes all of it. The permanent per-review record
    /// lives in `ReviewLogStore` (the History tab), not here.
    /// A PR must be missing from `pruneAfterConsecutiveAbsences` polls in a
    /// row before its state goes. `search(... first: 50)` has no pagination
    /// and no explicit sort, so a PR can drop out of one response and return
    /// in the next while nothing about it changed. Pruning on a single
    /// absence then throws away a completed verdict for a PR that is still
    /// open and still assigned — and since a review PRBar never posted
    /// leaves no `PRBarVerdictMarker` on GitHub, its return is a cache miss
    /// that re-runs the same head SHA and bills for it again.
    private func pruneReviews(keeping prs: [InboxPR]) {
        // An empty list means a poll that returned nothing, not an empty
        // inbox we can trust to prune against.
        guard !prs.isEmpty else { return }
        let live = Set(prs.map(\.nodeId))
        for key in live { absenceStreak[key] = nil }

        var stale: [String] = []
        for (key, state) in reviews where !live.contains(key) {
            // In-flight states are kept regardless: the PR may be mid-review.
            guard state.status.isTerminal else { continue }
            let streak = (absenceStreak[key] ?? 0) + 1
            absenceStreak[key] = streak
            if streak >= pruneAfterConsecutiveAbsences { stale.append(key) }
        }
        guard !stale.isEmpty else { return }
        for key in stale {
            reviews.removeValue(forKey: key)
            absenceStreak[key] = nil
        }
        PRBarLog.triage.debug("pruned review states count=\(stale.count, privacy: .public)")
        persist()
    }

    /// Enqueue a PR for review. Idempotent — already-known PR is a no-op
    /// unless `force = true` (re-run). `providerOverride` lets a single
    /// run target a non-default backend (e.g. PRDetailView "Re-run with
    /// codex"); nil falls back to the repo + app defaults.
    func enqueue(_ pr: InboxPR, force: Bool = false, providerOverride: ProviderID? = nil) {
        let cfg = configResolver(pr.owner, pr.repo)
        // Repo-level exclusion — silent skip, no review state recorded.
        if cfg.excluded {
            PRBarLog.triage.notice("enqueue skip reason=excluded pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
            return
        }
        if !force, let existing = reviews[pr.nodeId], !existing.status.isTerminal {
            PRBarLog.triage.debug("enqueue skip reason=in-flight pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
            return
        }
        // Cache hit + same SHA → reuse the verdict. Cache hit + different
        // SHA → auto re-triage (the PR moved). Cache miss → fresh run.
        if !force, let existing = reviews[pr.nodeId], existing.status.isTerminal {
            if existing.headSha == pr.headSha, case .completed = existing.status {
                // Already have a fresh verdict for this exact commit, but
                // the readiness coordinator still needs the "settled" pulse
                // so it knows this PR is human-ready (otherwise restarts
                // with persisted reviews never trigger a notification).
                let settled = inFlight == 0 && pending.isEmpty
                PRBarLog.triage.notice("enqueue cache-hit pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public) settled=\(settled, privacy: .public)")
                onReviewSettled?(pr.nodeId, settled)
                return
            }
            // SHA mismatch or previously failed → fall through to re-queue.
        }
        // A post still waiting in the batch is a verdict from the run this
        // one replaces. The batch no longer waits for running reviews, so
        // left in place it would post while this run reviews newer code.
        dropStagedAutoReview(for: pr.nodeId)
        // If we already had a completed review for an earlier SHA, fold
        // it into the new entry's `priorReviews` chain. The chain
        // accumulates across multiple head-moves the user never posted,
        // so the model gets the full history of internal drafts and can
        // produce one consolidated final review for the current state.
        // `forceFullReview` opts out — model re-evaluates from scratch.
        let priorChain: [PriorReview] = {
            guard let existing = reviews[pr.nodeId],
                  case .completed(let agg) = existing.status,
                  existing.headSha != pr.headSha
            else { return reviews[pr.nodeId]?.priorReviews ?? [] }
            // Cap to the most recent 5 to keep prompt size bounded on
            // long-lived PRs with many force-pushes.
            let appended = (reviews[pr.nodeId]?.priorReviews ?? []) +
                [PriorReview(headSha: existing.headSha, aggregated: agg)]
            return Array(appended.suffix(5))
        }()
        let priorDroppedByFullReview = !priorChain.isEmpty && cfg.forceFullReview
        let priorReviews = cfg.forceFullReview ? [] : priorChain

        // Resolve provider at enqueue time so UI can show "Reviewing
        // with codex…" while the run is queued. Per-run override > repo
        // override > app default.
        let resolvedProviderId = providerOverride
            ?? cfg.providerOverride
            ?? defaultProviderId

        if dailyCostCapEnabled && cumulativeSpend() >= dailyCostCap {
            PRBarLog.triage.notice("enqueue blocked reason=daily-cap pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) cap=\(self.fmt(self.dailyCostCap), privacy: .public)")
            let now = Date()
            let capMessage = "Daily $\(String(format: "%.2f", dailyCostCap)) cap reached. "
                + "Raise it in Settings → General."
            reviews[pr.nodeId] = ReviewState(
                prNodeId: pr.nodeId,
                providerId: resolvedProviderId,
                headSha: pr.headSha,
                triggeredAt: now,
                status: .failed(capMessage),
                costUsd: 0,
                priorReviews: priorReviews
            )
            persist()
            reviewLog?.recordFailed(
                pr: pr,
                headSha: pr.headSha,
                providerId: resolvedProviderId,
                triggeredAt: now,
                completedAt: now,
                errorMessage: capMessage,
                costUsd: 0
            )
            return
        }
        reviews[pr.nodeId] = ReviewState(
            prNodeId: pr.nodeId,
            providerId: resolvedProviderId,
            headSha: pr.headSha,
            triggeredAt: Date(),
            status: .queued,
            costUsd: 0,
            priorReviews: priorReviews
        )
        let priorTag: String = {
            if priorReviews.isEmpty {
                return priorDroppedByFullReview ? "prior=dropped(forceFullReview)" : "prior=none"
            }
            let shas = priorReviews.map { self.short($0.headSha) }.joined(separator: ",")
            return "prior=[\(shas)]"
        }()
        PRBarLog.triage.notice("enqueue queued pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public) provider=\(resolvedProviderId.rawValue, privacy: .public) force=\(force, privacy: .public) \(priorTag, privacy: .public)")
        persist()
        pending.append(PendingItem(pr: pr, providerOverride: providerOverride))
        drainIfPossible()
    }

    /// Auto-enqueue any review-requested PR we haven't seen before. Wired
    /// from `PRPoller` after each successful poll. Intentionally idempotent
    /// — repeat polls are no-ops.
    /// `providerOverride` is forwarded to `enqueue` so a caller that has
    /// one — the CLI's `--provider` — is not silently ignored on the gated
    /// path. The app passes nil and resolves per repo as before.
    func enqueueNewReviewRequests(
        from prs: [InboxPR], providerOverride: ProviderID? = nil, trigger: RuleTrigger = .reviewRequested
    ) {
        pruneReviews(keeping: prs)
        for pr in prs {
            admit(pr, providerOverride: providerOverride, trigger: trigger)
        }
    }

    /// One PR through admission. A select rule waiting on lazy facts gets
    /// them fetched, then the PR comes through here again; nothing is
    /// recorded meanwhile, and a second poll while the fetch runs doesn't
    /// start another.
    private func admit(_ pr: InboxPR, providerOverride: ProviderID?, trigger: RuleTrigger) {
        // The repository's rules, when trusted and not fetched yet for its
        // current tree, come first; the PR comes back here once they have.
        guard let cfg = cachedLayeredConfig(configResolver(pr.owner, pr.repo), for: pr) else {
            let key = "repo:\(pr.nameWithOwner)"
            guard !lazyFetching.contains(key) else { return }
            lazyFetching.insert(key)
            Task { @MainActor [weak self] in
                guard let self else { return }
                let loaded = await self.loadRepoRules(for: pr, waitingOnFailure: false)
                self.lazyFetching.remove(key)
                if loaded { self.admit(pr, providerOverride: providerOverride, trigger: trigger) }
            }
            return
        }
        let lazy = lazyFacts(for: pr)
        let onRule: (RuleLayer, SelectFacts, RuleSelection?) -> Void = { [weak self] layer, facts, selection in
            guard let self, let rules = cfg.rules(layer) else { return }
            self.recordRuleEvaluation(
                .select, layer: layer, pr: pr, rules: rules, fetched: lazy.fetched, rule: selection?.rule,
                outcome: Rules.describe(selection), select: facts)
        }
        switch ReviewAdmission.evaluate(
            pr: pr, config: cfg, existing: reviews[pr.nodeId], trigger: trigger, lazy: lazy, onRule: onRule
        ) {
        case .needs(let facts):
            let key = "\(pr.nodeId)@\(pr.headSha)"
            guard !lazyFetching.contains(key) else { return }
            lazyFetching.insert(key)
            PRBarLog.triage.debug("auto-enqueue fetching facts=\(facts.map(\.rawValue).sorted().joined(separator: ","), privacy: .public) pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
            Task { @MainActor [weak self] in
                guard let self else { return }
                let values = await self.fetchLazyFacts(pr, facts, waitingOnFailure: false)
                self.lazyFetching.remove(key)
                self.storeLazyFacts(values, for: pr)
                // A fact that failed waits out its backoff; the poll after
                // that tries again, so a rate limit holds the PR back
                // rather than deciding it on a missing fact.
                guard values.fetched.isSuperset(of: facts) else { return }
                self.admit(pr, providerOverride: providerOverride, trigger: trigger)
            }
        case .review:
                enqueue(pr, providerOverride: providerOverride)
            case .skip(let reason):
                let tag = Self.logTag(reason)
                if reason == .reviewedByPRBarElsewhere {
                    PRBarLog.triage.notice("auto-enqueue skip reason=\(tag, privacy: .public) pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public)")
                } else {
                    PRBarLog.triage.debug("auto-enqueue skip reason=\(tag, privacy: .public) pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
                }
                recordSkip(pr, reason: reason)
            case .ignore(.failedAtCurrentSha):
                PRBarLog.triage.debug("auto-enqueue skip reason=failed-at-current-sha pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public)")
            case .ignore(.notRequested):
                return
        }
    }

    // MARK: - lazy rule facts

    /// What rules asked for and got, per PR, for its current head only: a
    /// push makes them stale.
    private var lazyFactCache: [String: (headSha: String, values: LazyFactValues)] = [:]
    private var lazyFetching: Set<String> = []

    func lazyFacts(for pr: InboxPR) -> LazyFactValues {
        guard let cached = lazyFactCache[pr.nodeId], cached.headSha == pr.headSha else { return LazyFactValues() }
        return cached.values
    }

    /// Where rule evaluations are kept for `rules replay`; nil keeps none.
    @ObservationIgnored var ruleLog: RuleEvaluationLog?
    /// The last record per PR and stage, so a poll that decides what the
    /// previous one did writes nothing.
    private var lastRuleRecord: [String: String] = [:]

    private func recordRuleEvaluation(
        _ stage: RuleEvaluation.Stage, layer: RuleLayer, pr: InboxPR, rules: Rules, fetched: Set<LazyFact>, rule: String?,
        outcome: String, select: SelectFacts? = nil, decide: DecideFacts? = nil
    ) {
        guard let ruleLog else { return }
        let key = "\(pr.nodeId)#\(stage.rawValue)#\(layer.rawValue)"
        let signature = "\(pr.headSha)|\(rules.digest)|\(outcome)|\(fetched.map(\.rawValue).sorted())"
        guard lastRuleRecord[key] != signature else { return }
        lastRuleRecord[key] = signature
        let record = RuleEvaluation(
            id: UUID(), at: Date(), stage: stage, repo: pr.nameWithOwner, number: pr.number, title: pr.title,
            headSha: pr.headSha, select: select, decide: decide, rule: rule, outcome: outcome,
            rulesDigest: rules.digest, ruleFiles: rules.sources.map(\.path),
            fetched: fetched.sorted { $0.rawValue < $1.rawValue }, layer: layer)
        do {
            try ruleLog.append(record)
        } catch {
            PRBarLog.triage.error("rule evaluation not recorded: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Fetches what the select rules need for `pr` until they can decide,
    /// for callers that must answer now rather than on a later pass.
    func prefetchSelectFacts(
        _ pr: InboxPR, config: ResolvedRepoConfig, requireRequested: Bool = true, trigger: RuleTrigger = .reviewRequested
    ) async -> LazyFactValues {
        let config = await layeredConfig(config, for: pr)
        var lazy = lazyFacts(for: pr)
        while case .needs(let facts) = ReviewAdmission.evaluate(
            pr: pr, config: config, existing: reviews[pr.nodeId], requireRequested: requireRequested,
            trigger: trigger, lazy: lazy
        ), !facts.subtracting(lazy.fetched).isEmpty {
            lazy.merge(await fetchLazyFacts(pr, facts.subtracting(lazy.fetched)))
            storeLazyFacts(lazy, for: pr)
        }
        return lazy
    }

    // MARK: - repository rules

    /// Fetches a repository's `.prbar/rules/`; nil leaves repositories
    /// without their own rules.
    @ObservationIgnored var repoRulesFetcher: (@Sendable (_ owner: String, _ repo: String) async throws -> RepoRuleFiles?)?

    /// Per repository, for the rules tree it was fetched at: the compiled
    /// rules (nil when the tree holds no policies), or `Rules.unloaded`
    /// when they don't compile or couldn't be fetched.
    private var repoRulesCache: [String: (tree: String, rules: Rules?)] = [:]

    /// Why a repository's rules aren't in effect, by repository.
    private(set) var repoRulesIssues: [String: String] = [:]

    /// `config` with the repository's rules when the user trusts them, or
    /// nil while they have yet to be fetched for the repository's current
    /// rules tree.
    func cachedLayeredConfig(_ config: ResolvedRepoConfig, for pr: InboxPR) -> ResolvedRepoConfig? {
        guard config.trustRepoRules, pr.local == nil, let tree = pr.repoRulesTree else { return config }
        guard let cached = repoRulesCache[pr.nameWithOwner], cached.tree == tree else { return nil }
        return config.with(repoRules: cached.rules)
    }

    /// `layeredConfig`, fetching the rules first when needed.
    func layeredConfig(_ config: ResolvedRepoConfig, for pr: InboxPR) async -> ResolvedRepoConfig {
        if let layered = cachedLayeredConfig(config, for: pr) { return layered }
        _ = await loadRepoRules(for: pr, waitingOnFailure: true)
        return cachedLayeredConfig(config, for: pr) ?? config.with(repoRules: .unloaded("not fetched"))
    }

    /// Fetches and compiles the repository's rules for its current tree.
    /// A failed fetch is retried like a lazy fact; once it gives up, or when
    /// the rules don't compile, the repository's layer is `Rules.unloaded`,
    /// which posts nothing: those rules may have been what kept a post back.
    /// Returns whether the cache now answers for this tree.
    @discardableResult
    func loadRepoRules(for pr: InboxPR, waitingOnFailure: Bool) async -> Bool {
        guard let tree = pr.repoRulesTree else { return true }
        let repo = pr.nameWithOwner
        let key = "repo:\(repo)@\(tree)"
        if let backoff = lazyBackoff[key], backoff.notBefore > Date() { return false }
        while true {
            do {
                guard let fetcher = repoRulesFetcher else { throw LazyFactError.noFetcher }
                let files = try await fetcher(pr.owner, pr.repo)
                lazyBackoff[key] = nil
                do {
                    let rules = try files?.compile(repo: repo)
                    repoRulesCache[repo] = (tree, rules)
                    repoRulesIssues[repo] = nil
                } catch {
                    let issue = "\(repo)'s .prbar/rules don't compile, so nothing is posted on its own for it:\n\(error.localizedDescription)"
                    PRBarLog.triage.error("repo rules: \(issue, privacy: .public)")
                    repoRulesCache[repo] = (tree, .unloaded(issue))
                    repoRulesIssues[repo] = issue
                }
                return true
            } catch {
                let attempts = (lazyBackoff[key]?.attempts ?? 0) + 1
                PRBarLog.triage.error("repo rules fetch failed repo=\(repo, privacy: .public) attempt=\(attempts, privacy: .public): \(error.localizedDescription, privacy: .public)")
                if attempts >= lazyFetchAttempts || error is LazyFactError {
                    let issue = "\(repo)'s .prbar/rules couldn't be fetched, so nothing is posted on its own for it: \(error.localizedDescription)"
                    repoRulesCache[repo] = (tree, .unloaded(issue))
                    repoRulesIssues[repo] = issue
                    lazyBackoff[key] = nil
                    return true
                }
                if waitingOnFailure {
                    lazyBackoff[key] = (attempts, Date())
                    try? await Task.sleep(for: .seconds(2 * attempts))
                    continue
                }
                lazyBackoff[key] = (attempts, Date().addingTimeInterval(lazyRetryDelay))
                return false
            }
        }
    }

    func rememberLazyFacts(_ values: LazyFactValues, for pr: InboxPR) {
        storeLazyFacts(values, for: pr)
    }

    private func storeLazyFacts(_ values: LazyFactValues, for pr: InboxPR) {
        var merged = lazyFacts(for: pr)
        merged.merge(values)
        lazyFactCache[pr.nodeId] = (pr.headSha, merged)
    }

    /// Fetches what a rule needs. The files come from the PR's diff, kept
    /// for the review run so it isn't downloaded twice; the committers from
    /// GitHub's commit list.
    ///
    /// A failed fetch is tried again `lazyFetchAttempts` times before the
    /// fact is given up on and recorded as fetched with no value (null to
    /// the rules). `waitingOnFailure`: wait between attempts here, for a
    /// caller that must answer now; otherwise the fact stays unfetched and
    /// is only tried again once `lazyRetryDelay` has passed, by a later poll.
    func fetchLazyFacts(_ pr: InboxPR, _ facts: Set<LazyFact>, waitingOnFailure: Bool = true) async -> LazyFactValues {
        var values = LazyFactValues()
        for fact in facts {
            let key = "\(pr.nodeId)@\(pr.headSha)#\(fact.rawValue)"
            if let backoff = lazyBackoff[key], backoff.notBefore > Date() { continue }
            while true {
                do {
                    switch fact {
                    case .files:
                        values.files = FileFacts.list(diff: try await diffText(for: pr))
                    case .committers:
                        guard let fetcher = lazyFactFetcher else { throw LazyFactError.noFetcher }
                        values.committers = try await fetcher.committers(pr.owner, pr.repo, pr.number)
                    case .codeowners:
                        guard let fetcher = lazyFactFetcher, pr.local == nil else { throw LazyFactError.noFetcher }
                        values.codeowners = try await codeOwners(of: pr, fetcher)
                    }
                    values.fetched.insert(fact)
                    lazyBackoff[key] = nil
                    break
                } catch {
                    let attempts = (lazyBackoff[key]?.attempts ?? 0) + 1
                    PRBarLog.triage.error("rule fact fetch failed fact=\(fact.rawValue, privacy: .public) attempt=\(attempts, privacy: .public) pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    if attempts >= lazyFetchAttempts || error is LazyFactError {
                        values.fetched.insert(fact)
                        lazyBackoff[key] = nil
                        break
                    }
                    if waitingOnFailure {
                        lazyBackoff[key] = (attempts, Date())
                        try? await Task.sleep(for: .seconds(2 * attempts))
                        continue
                    }
                    lazyBackoff[key] = (attempts, Date().addingTimeInterval(lazyRetryDelay))
                    break
                }
            }
        }
        return values
    }

    /// Every changed file with its owners, from CODEOWNERS on the base
    /// branch. Team members are kept for an hour: they change far less
    /// often than PRs arrive.
    private func codeOwners(of pr: InboxPR, _ fetcher: LazyFactFetcher) async throws -> [FileOwnersFacts] {
        let paths = FileFacts.list(diff: try await diffText(for: pr)).map(\.path)
        let owners = CodeOwners(try await fetcher.codeowners(pr.owner, pr.repo, pr.baseRef) ?? "")
        var members: [String: [String]] = [:]
        for team in owners.teams(for: paths) {
            if let kept = teamMembers[team], kept.at > Date().addingTimeInterval(-3600) {
                members[team] = kept.logins
                continue
            }
            let parts = team.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let logins = try await fetcher.teamMembers(parts[0], parts[1])
            teamMembers[team] = (logins, Date())
            members[team] = logins
        }
        return owners.owners(of: paths, members: members)
    }

    private var teamMembers: [String: (logins: [String], at: Date)] = [:]

    /// Tries per lazy fact and head commit, and how long a poll waits before
    /// the next one. Long, because the usual failure worth waiting out is a
    /// GitHub rate limit.
    @ObservationIgnored var lazyFetchAttempts = 3
    @ObservationIgnored var lazyRetryDelay: TimeInterval = 300
    private var lazyBackoff: [String: (attempts: Int, notBefore: Date)] = [:]

    private enum LazyFactError: Error {
        case noFetcher
    }

    /// Diffs fetched for a select rule, kept until the review run takes
    /// them so the same diff isn't downloaded twice.
    private var fetchedDiffs: [String: (headSha: String, text: String)] = [:]

    /// The PR's diff for a review: the one a select rule already fetched
    /// for this head, else `diff(for:)`.
    private func diffText(for pr: InboxPR) async throws -> String {
        if pr.local == nil, let kept = fetchedDiffs[pr.nodeId], kept.headSha == pr.headSha { return kept.text }
        let text = try await diff(for: pr)
        if pr.local == nil { fetchedDiffs[pr.nodeId] = (pr.headSha, text) }
        return text
    }

    /// The one place a PR's diff comes from, for reviews and the diff view
    /// alike: a local checkout's, GitHub's, or, when GitHub refuses it as
    /// too large (over 300 files), the one computed in the bare clone.
    func diff(for pr: InboxPR) async throws -> String {
        if let local = pr.local { return try await LocalChanges.diff(local) }
        do {
            return try await diffFetcher(pr.owner, pr.repo, pr.number)
        } catch let error as GHClient.GHError where error.isDiffTooLarge {
            guard let mgr = checkoutManager else { throw error }
            return try await cloneDiff(for: pr, in: mgr)
        }
    }

    /// At the depth the review's own checkout uses, since a shallower fetch
    /// would undo a deeper one.
    private func cloneDiff(for pr: InboxPR, in mgr: RepoCheckoutManager) async throws -> String {
        PRBarLog.triage.notice("diff too large for GitHub, computing it from the clone pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
        let config = configResolver(pr.owner, pr.repo)
        return try await mgr.localDiff(
            owner: pr.owner, repo: pr.repo, headSha: pr.headSha, baseRef: pr.baseRef,
            historyDepth: config.riskBriefEnabled && config.churnWindowDays > 0
                ? config.churnHistoryDepth
                : RepoCheckoutManager.defaultHistoryDepth
        )
    }

    private static func logTag(_ reason: ReviewState.SkipReason) -> String {
        switch reason {
        case .titleExcluded: return "title-excluded"
        case .aiReviewDisabled: return "ai-disabled"
        case .draftNotReviewed: return "draft"
        case .reviewedByOthers: return "already-reviewed-by-others"
        case .reviewedByPRBarElsewhere: return "verdict-exists-at-sha"
        case let .rule(id, _): return "rule:\(id)"
        }
    }

    /// Record a deliberate auto-triage skip so the row/detail UI can show
    /// *why* a review-requested PR wasn't reviewed, instead of a perpetual
    /// "not started". Keyed at the PR's current head — a new commit re-arms
    /// (the stale-SHA entry is replaced on the next poll). Never masks a
    /// real review already recorded for this head (in-flight, completed, or
    /// failed — e.g. a manual Re-run), and is a no-op when the same skip is
    /// already recorded so repeat polls don't churn `reviews` / persistence.
    private func recordSkip(_ pr: InboxPR, reason: ReviewState.SkipReason) {
        if let existing = reviews[pr.nodeId], existing.headSha == pr.headSha {
            switch existing.status {
            case .queued, .running, .completed, .failed:
                return
            case .skipped(let current) where current == reason:
                return
            case .skipped:
                break
            }
        }
        let cfg = configResolver(pr.owner, pr.repo)
        reviews[pr.nodeId] = ReviewState(
            prNodeId: pr.nodeId,
            providerId: cfg.providerOverride ?? defaultProviderId,
            headSha: pr.headSha,
            triggeredAt: Date(),
            status: .skipped(reason),
            costUsd: 0
        )
        persist()
    }

    /// Spend used by the daily cap. Queries the `ReviewLog` ledger for
    /// rows with `triggeredAt >= startOfLocalDay`. Local-calendar reset
    /// (not UTC) — a user's "today" matches their work day. Falls back
    /// to the in-memory `reviews` total if the log isn't wired (tests
    /// that don't construct a store).
    func cumulativeSpend() -> Double {
        if let log = reviewLog {
            return log.todaysSpend(calendar: .current)
        }
        return reviews.values.reduce(0) { $0 + $1.costUsd }
    }

    // MARK: - private

    private func drainIfPossible() {
        // Pop newest-first (highest PR number) rather than FIFO so a stale
        // older PR I'm not planning to approve doesn't block fresh review
        // requests behind it. PR number is a per-repo monotonic stand-in
        // for createdAt; cross-repo it's an arbitrary-but-stable tiebreaker,
        // which matches the user-stated "all other things equal" intent.
        while inFlight < maxConcurrent, !pending.isEmpty {
            let idx = pending.indices.max { pending[$0].pr.number < pending[$1].pr.number }!
            let next = pending.remove(at: idx)
            inFlight += 1
            Task { await self.run(item: next) }
        }
    }

    private func run(item: PendingItem) async {
        let pr = item.pr
        let runStart = Date()
        // Triage start time is what gets logged as `triggeredAt` on the
        // history row — the moment the run was committed, not when it
        // finished. Pulled from the in-memory state (set by enqueue) so
        // a worker restart doesn't lose the original timestamp.
        let triggeredAt = reviews[pr.nodeId]?.triggeredAt ?? runStart
        let provId = reviews[pr.nodeId]?.providerId ?? defaultProviderId
        // Hoisted out of the do-block so the catch branch can sum cost
        // from subreviews that completed before the throw — otherwise a
        // mid-run failure under-reports against the daily cap.
        var completedOutcomes: [SubreviewOutcome] = []
        defer {
            inFlight -= 1
            drainIfPossible()
            // Fire after the in-flight counter is decremented so listeners
            // see the post-decrement settled state. "Settled" means the
            // queue is fully idle — no in-flight, no pending.
            let settled = inFlight == 0 && pending.isEmpty
            onReviewSettled?(pr.nodeId, settled)
        }

        reviews[pr.nodeId]?.status = .running
        persist()

        do {
            let config = configResolver(pr.owner, pr.repo)
            if config.excluded {
                PRBarLog.triage.notice("run abort reason=excluded pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
                let msg = "Repo \(pr.owner)/\(pr.repo) is excluded by config."
                reviews[pr.nodeId]?.status = .failed(msg)
                reviewLog?.recordFailed(
                    pr: pr, headSha: pr.headSha, providerId: provId,
                    triggeredAt: triggeredAt, completedAt: Date(), errorMessage: msg, costUsd: 0
                )
                return
            }
            let diffText = try await diffText(for: pr)
            fetchedDiffs[pr.nodeId] = nil
            // Provider resolution: per-run override > repo override > app default.
            let chosenProviderId = item.providerOverride
                ?? config.providerOverride
                ?? defaultProviderId
            let resolvedModel = resolveModel(providerId: chosenProviderId, config: config)
            // Per subreview below; this is what the verdict stamp reports.
            var resolvedEffort = resolveEffort(providerId: chosenProviderId, config: config)
            var effectiveToolMode = config.toolMode
            // `.sandboxed` works for both providers: claude via its
            // `--settings` Seatbelt sandbox, codex via `exec --sandbox
            // read-only`. Both explore the worktree with git instead of an
            // inlined diff. Falls back to `.none` only when no checkout can
            // be provisioned (handled below).
            let subdiffs = MonorepoSplitter.split(diffText: diffText, config: config, toolMode: effectiveToolMode)
            guard !subdiffs.isEmpty else {
                PRBarLog.triage.notice("run abort reason=empty-diff pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
                let msg = "Empty diff — nothing to review."
                reviews[pr.nodeId]?.status = .failed(msg)
                reviewLog?.recordFailed(
                    pr: pr, headSha: pr.headSha, providerId: provId,
                    triggeredAt: triggeredAt, completedAt: Date(), errorMessage: msg, costUsd: 0
                )
                return
            }
            let priorAtStart = reviews[pr.nodeId]?.priorReviews ?? []
            let subpathSummary = subdiffs.map { $0.subpath.isEmpty ? "<root>" : $0.subpath }.joined(separator: ",")
            PRBarLog.triage.notice("run start pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public) toolMode=\(effectiveToolMode.rawValue, privacy: .public) split=\(config.splitMode.rawValue, privacy: .public) subdiffs=\(subdiffs.count, privacy: .public) subpaths=[\(subpathSummary, privacy: .public)] priorChain=\(priorAtStart.count, privacy: .public) diffBytes=\(diffText.utf8.count, privacy: .public)")

            // Provision one worktree at the PR's head and reuse it across
            // all subreviews (same SHA, different subpaths). `.sandboxed`
            // additionally fetches the base so the agent can diff offline.
            // The worktree is a full checkout (no sparse cone) so the agent
            // can read any referenced file with plain Read/Grep.
            var sharedHandle: RepoCheckoutManager.Handle? = nil
            if let local = pr.local, effectiveToolMode == .minimal || effectiveToolMode == .sandboxed {
                do {
                    sharedHandle = try await LocalChanges.checkout(
                        local, under: checkoutManager?.worktreesDir ?? FileManager.default.temporaryDirectory)
                } catch {
                    PRBarLog.triage.error("local checkout failed root=\(local.root, privacy: .public) — falling back to inline diff: \(String(describing: error), privacy: .public)")
                    effectiveToolMode = .none
                }
            } else if effectiveToolMode == .minimal || effectiveToolMode == .sandboxed,
               let mgr = checkoutManager {
                do {
                    sharedHandle = try await mgr.provision(
                        owner: pr.owner, repo: pr.repo,
                        headSha: pr.headSha, subpath: "",
                        baseRef: effectiveToolMode == .sandboxed ? pr.baseRef : "",
                        historyDepth: config.riskBriefEnabled && config.churnWindowDays > 0
                            ? config.churnHistoryDepth
                            : RepoCheckoutManager.defaultHistoryDepth
                    )
                } catch {
                    // Checkout unavailable (no git/gh, network, etc.) — degrade
                    // to the inlined-diff path so the review still runs.
                    PRBarLog.triage.error("provision failed pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) — falling back to inline diff: \(String(describing: error), privacy: .public)")
                    effectiveToolMode = .none
                }
            }
            if effectiveToolMode == .sandboxed && sharedHandle == nil {
                effectiveToolMode = .none
            }
            defer {
                if let h = sharedHandle {
                    if pr.local != nil {
                        Task { await LocalChanges.release(h) }
                    } else if let mgr = checkoutManager {
                        Task { await mgr.release(h) }
                    }
                }
            }

            let priorChainForPrompt = reviews[pr.nodeId]?.priorReviews ?? []
            let prNodeId = pr.nodeId

            // Pull the tail of every failed Actions job so the AI sees
            // *why* CI failed, not just that it did. Best-effort: any
            // log we can't fetch (legacy StatusContext, missing job id,
            // permissions) is silently skipped — the AI still gets the
            // CI status rollup. The store also caches the tails so
            // PRDetailView's expandable failure log doesn't refetch.
            let ciFailures: [CIFailureLog]
            if let store = failureLogStore,
               pr.allCheckSummaries.contains(where: { $0.bucket == .failed }) {
                ciFailures = await store.fetchAllFailures(for: pr)
            } else {
                ciFailures = []
            }

            // Reviews and inline threads already on the PR. Read once per
            // run and filtered per subdiff below. A failure here degrades
            // the prompt, so it must never fail the review — the same
            // reason `resolveAddressedThreads` swallows its own.
            // Nil when the read failed, so the thread facts read as unknown
            // rather than as a PR with no threads.
            var priorThreads: [ReviewThread]?
            if let fetcher = reviewThreadFetcher, pr.local == nil {
                do {
                    priorThreads = try await fetcher(pr.owner, pr.repo, pr.number).threads
                } catch {
                    PRBarLog.triage.error("prior-thread fetch failed pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
                }
            }

            let chosenProvider: ReviewProvider
            if let lookup = providerLookup {
                chosenProvider = lookup(chosenProviderId)
            } else {
                chosenProvider = provider
            }
            // Commit history for the risk brief's churn term. Read once per
            // run (not per subdiff) — it's a single `git log` over the whole
            // worktree and every subdiff indexes into the same map. Needs a
            // checkout; without one the brief still ships, minus churn.
            var churn: ChurnWindow? = nil
            var markedGenerated: Set<String> = []
            if config.riskBriefEnabled, let handle = sharedHandle {
                if config.churnWindowDays > 0 {
                    churn = await churnFetcher(handle.worktreePath, config.churnWindowDays)
                }
                // One scan across every subdiff's files — the same file can't
                // appear in two subdiffs, and one pass keeps the ceiling in
                // `GeneratedCodeScanner.maxFilesScanned` PR-wide.
                let allPaths = subdiffs.flatMap(\.filePaths)
                markedGenerated = await generatedScanner(allPaths, handle.worktreePath)
            }

            // Local alias for the loop; the outer `completedOutcomes`
            // is what survives a throw. We append to both in lockstep.
            var outcomes: [SubreviewOutcome] = []
            for subdiff in subdiffs {
                let workdir = resolveWorkdir(handle: sharedHandle, subpath: subdiff.subpath)
                let bundle = try ContextAssembler.assemble(
                    pr: pr,
                    subdiff: subdiff,
                    diffText: diffText,
                    priorThreads: threads(priorThreads ?? [], for: subdiff),
                    ciFailures: ciFailures,
                    toolMode: effectiveToolMode,
                    workdir: workdir,
                    baseSha: sharedHandle?.baseSha ?? "",
                    customSystemPrompt: config.customSystemPrompt,
                    replaceBaseSystemPrompt: config.replaceBaseSystemPrompt,
                    priorReviews: priorChainForPrompt,
                    riskBrief: config.riskBriefEnabled
                        ? RiskBrief.compute(
                            subdiff: subdiff,
                            churn: churn,
                            markedGenerated: markedGenerated
                        )
                        : nil,
                    budgetUsd: config.maxCostUsdPerSubreview
                )
                let subEffort = resolveEffort(
                    providerId: chosenProviderId, config: config, largeChange: bundle.isLargeChange)
                if bundle.isLargeChange { resolvedEffort = subEffort }
                let options = ProviderOptions(
                    model: resolvedModel,
                    effort: subEffort,
                    toolMode: effectiveToolMode,
                    additionalAddDirs: [],
                    repoBarePath: sharedHandle?.barePath,
                    maxToolCalls: config.maxToolCallsPerSubreview,
                    maxCostUsd: config.maxCostUsdPerSubreview,
                    timeout: .seconds(config.reviewTimeoutSeconds),
                    environment: config.agentEnvironment,
                    schema: try PromptLibrary.outputSchema()
                )
                let subStart = Date()
                let result = try await chosenProvider.review(
                    bundle: bundle,
                    options: options,
                    onProgress: { progress in
                        // Hop to the main actor since liveProgress is
                        // observed by SwiftUI views.
                        Task { @MainActor [weak self] in
                            self?.liveProgress[prNodeId] = progress
                        }
                    }
                )
                let subElapsedMs = Int(Date().timeIntervalSince(subStart) * 1000)
                let subpathTag = subdiff.subpath.isEmpty ? "<root>" : subdiff.subpath
                PRBarLog.provider.notice("subreview done pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) subpath=\(subpathTag, privacy: .public) verdict=\(result.verdict.rawValue, privacy: .public) confidence=\(self.fmt(result.confidence), privacy: .public) cost=\(self.fmt(result.costUsd ?? 0), privacy: .public) tools=\(result.toolCallCount, privacy: .public) elapsedMs=\(subElapsedMs, privacy: .public)")
                let outcome = SubreviewOutcome(subpath: subdiff.subpath, result: result)
                outcomes.append(outcome)
                completedOutcomes.append(outcome)
            }
            // Clear live progress once outcomes are aggregated below.
            liveProgress[prNodeId] = nil

            // Sum of costUsd across subreviews completed so far. Used as
            // best-effort cost reporting if the run fails after one or
            // more subreviews succeeded — the user pays for those even
            // when a later subreview blows up. Computed live so it's
            // available in both the no-aggregate and catch branches.
            let partialSpend = completedOutcomes.compactMap { $0.result.costUsd }.reduce(0, +)

            guard let aggregated = ResultAggregator.aggregate(outcomes) else {
                PRBarLog.triage.error("run abort reason=no-aggregate pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
                let msg = "No subreviews aggregated."
                reviews[pr.nodeId]?.status = .failed(msg)
                reviewLog?.recordFailed(
                    pr: pr, headSha: pr.headSha, providerId: provId,
                    triggeredAt: triggeredAt, completedAt: Date(), errorMessage: msg,
                    costUsd: partialSpend > 0 ? partialSpend : nil
                )
                return
            }
            // Decided before the review reads as complete, so a client
            // waiting for "complete and nothing staged" can't mistake a
            // rule still fetching its facts for "nothing to post".
            let autoPlan = pr.local == nil
                ? await planAutoReview(
                    pr: pr, review: aggregated, config: config, providerId: chosenProviderId, diffText: diffText,
                    threads: reviewThreadFetcher == nil ? nil : priorThreads
                ).withAgent(model: resolvedModel, effort: resolvedEffort)
                : nil
            let runElapsedMs = Int(Date().timeIntervalSince(runStart) * 1000)
            PRBarLog.triage.notice("run done pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) sha=\(self.short(pr.headSha), privacy: .public) verdict=\(aggregated.verdict.rawValue, privacy: .public) confidence=\(self.fmt(aggregated.confidence), privacy: .public) cost=\(self.fmt(aggregated.costUsd), privacy: .public) annotations=\(aggregated.annotations.count, privacy: .public) elapsedMs=\(runElapsedMs, privacy: .public)")
            reviews[pr.nodeId]?.status = .completed(aggregated)
            reviews[pr.nodeId]?.costUsd = aggregated.costUsd
            // Don't clear the chain on success — the previous draft is
            // still "unposted from the user's perspective" until they
            // actually push a review to GitHub. The chain naturally caps
            // at 5 in `enqueue` so it can't grow unbounded.
            persist()
            reviewLog?.recordCompleted(
                pr: pr, headSha: pr.headSha, providerId: provId,
                triggeredAt: triggeredAt, completedAt: Date(), review: aggregated
            )
            // A working directory has nowhere to post to.
            if let autoPlan {
                stageAutoReview(pr: pr, plan: autoPlan)
                await resolveAddressedThreads(pr: pr, review: aggregated, config: config)
            }
        } catch {
            PRBarLog.triage.error("run failed pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) error=\(String(describing: error), privacy: .public)")
            if case GHClient.GHError.rateLimited = error {
                // Not a failure of this commit: a failed state would keep
                // auto-enqueue off it (`failedAtCurrentSha`) until the next
                // push, so put back the last completed review instead. It is
                // at an older SHA, so the first poll after the hold
                // re-enqueues and `enqueue` rebuilds the same prior chain.
                reviews[pr.nodeId] = reviews[pr.nodeId].flatMap(Self.restoringLatestPrior)
            } else {
                reviews[pr.nodeId]?.status = .failed(error.localizedDescription)
            }
            liveProgress[pr.nodeId] = nil
            persist()
            // Cost from any subreviews that completed before the throw
            // counts toward the daily cap. Without this, a 5-subreview
            // PR that errors on subreview 4 reports $0 even though we
            // already paid for the first three.
            let partialSpend = completedOutcomes.compactMap { $0.result.costUsd }.reduce(0, +)
            reviewLog?.recordFailed(
                pr: pr, headSha: pr.headSha, providerId: provId,
                triggeredAt: triggeredAt, completedAt: Date(),
                errorMessage: error.localizedDescription,
                costUsd: partialSpend > 0 ? partialSpend : nil
            )
        }
    }

    /// First 7 chars of a SHA, or `<empty>` when blank. Lifted out so
    /// every log call doesn't repeat the slice + guard inline.
    private nonisolated func short(_ sha: String) -> String {
        if sha.isEmpty { return "<empty>" }
        return String(sha.prefix(7))
    }

    /// Format a Double for log output. `OSLogInterpolation` doesn't have
    /// a `(_ value: Double, privacy:)` overload — only String / Int /
    /// Bool / NSObject — so we stringify here and pass the result as a
    /// String interpolation. Three-decimal precision is enough for cost
    /// (cents) and confidence (per-mille).
    private nonisolated func fmt(_ d: Double) -> String {
        String(format: "%.3f", d)
    }

    /// Compute the cwd for a subreview. In `.minimal` mode with a shared
    /// worktree, that's `<worktree>/<subpath>` (or worktree root for the
    /// trivial single-subdiff case). In `.none` mode, just an empty temp
    /// dir per subreview — there's nothing to read either way.

    private func resolveWorkdir(handle: RepoCheckoutManager.Handle?, subpath: String) -> URL {
        if let handle {
            return subpath.isEmpty
                ? handle.worktreePath
                : handle.worktreePath.appendingPathComponent(subpath, isDirectory: true)
        }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("prbar-review-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        return tmp
    }

    /// Close the review threads this triage considers dealt with.
    ///
    /// Threads anchored in this subreview's files. A monorepo split routes
    /// each subfolder to its own run, so a thread on another folder is noise
    /// for that prompt. Path-less threads are dropped rather than shown to
    /// every subreview.
    private func threads(_ all: [ReviewThread], for subdiff: Subdiff) -> [ReviewThread] {
        guard !all.isEmpty else { return [] }
        let paths = Set(subdiff.filePaths)
        return all.filter { !$0.path.isEmpty && paths.contains($0.path) }
    }

    /// Runs after every completed triage, not just after a share: threads
    /// PRBar opened via auto-deny inline comments deserve the same
    /// treatment, and the gate in `ReviewThreadResolver` is what decides
    /// eligibility, not the caller.
    ///
    /// Three things have to line up before anything is queued, and each
    /// guards a different way this can be wrong:
    ///
    /// - **Opt-in.** Resolving collapses a thread for every human on the
    ///   PR, so it is never inherited silently. `ResolveThreadsConfig`
    ///   ships off.
    /// - **Confidence.** The signal that closes a thread is a finding's
    ///   *absence*, which is also what a degraded run produces. A run
    ///   under the floor closes nothing.
    /// - **Head SHA.** Threads are read live but the annotations come from
    ///   the commit this triage ran on. If the author pushed while the
    ///   review was running, GitHub's `isOutdated` reflects *their* push
    ///   while our findings describe the previous head — stale findings
    ///   would close threads on code nobody has reviewed yet.
    ///
    /// The resolve itself goes through `ActionQueue` like every other
    /// GitHub write, so it is serialized against this PR's other writes,
    /// retryable, and visible in History.
    private func resolveAddressedThreads(
        pr: InboxPR,
        review: AggregatedReview,
        config: ResolvedRepoConfig
    ) async {
        let policy = config.resolveThreads
        guard policy.enabled else { return }
        guard let fetcher = reviewThreadFetcher else { return }
        guard review.confidence >= policy.minConfidence else {
            PRBarLog.triage.notice("thread resolve skipped pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) reason=low-confidence conf=\(self.fmt(review.confidence), privacy: .public)")
            return
        }
        do {
            let page = try await fetcher(pr.owner, pr.repo, pr.number)
            guard page.headRefOid == pr.headSha else {
                PRBarLog.triage.notice("thread resolve skipped pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) reason=head-moved reviewed=\(self.short(pr.headSha), privacy: .public) now=\(self.short(page.headRefOid), privacy: .public)")
                return
            }
            let targets = ReviewThreadResolver.resolvable(
                threads: page.threads,
                annotations: review.annotations,
                viewerLogin: page.viewerLogin,
                prAuthor: pr.author
            )
            guard !targets.isEmpty else { return }
            PRBarLog.triage.notice("thread resolve queued pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) count=\(targets.count, privacy: .public)")
            enqueueResolveThreads?(pr, targets.map(\.id))
        } catch {
            PRBarLog.triage.error("thread fetch failed pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - auto-review batching

    /// Evaluate both auto-review sides and stage whatever clears. Called
    /// with the run's `diffText` still in scope so inline comments can be
    /// correlated against the diff now — `fireBatch` runs after the undo
    /// window and no longer has one.
    private func planAutoReview(
        pr: InboxPR, review: AggregatedReview, config: ResolvedRepoConfig, providerId: ProviderID, diffText: String,
        threads: [ReviewThread]?
    ) async -> AutoReviewPlan.Outcome {
        let config = await layeredConfig(config, for: pr)
        let prior = reviews[pr.nodeId]?.priorReviews ?? []
        var lazy = lazyFacts(for: pr)
        while true {
            let fetched = lazy.fetched.union([.files])
            let outcome = AutoReviewPlan.plan(
                pr: pr, review: review, config: config, providerId: providerId, diffText: diffText,
                prior: prior, threads: threads, lazy: lazy
            ) { [weak self] layer, facts, decision in
                guard let self, let rules = config.rules(layer) else { return }
                self.recordRuleEvaluation(
                    .decide, layer: layer, pr: pr, rules: rules, fetched: fetched, rule: decision?.rule,
                    outcome: Rules.describe(decision), decide: facts)
            }
            guard case .needs(let facts) = outcome, !facts.subtracting(lazy.fetched).isEmpty else { return outcome }
            lazy.merge(await fetchLazyFacts(pr, facts.subtracting(lazy.fetched)))
            storeLazyFacts(lazy, for: pr)
        }
    }

    private func stageAutoReview(pr: InboxPR, plan: AutoReviewPlan.Outcome) {
        // A fresh verdict supersedes whatever the previous run decided for
        // this PR — including a still-counting-down staged post from an
        // older SHA, which would otherwise fire against a review nobody
        // holds anymore.
        dropStagedAutoReview(for: pr.nodeId)
        flaggedDenials[pr.nodeId] = nil

        switch plan {
        case .needs(let facts):
            PRBarLog.triage.error("auto-review undecided pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) still needs=\(facts.map(\.rawValue).sorted().joined(separator: ","), privacy: .public)")
        case .none(let reason):
            PRBarLog.triage.debug("auto-review skip pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) reason=\(reason, privacy: .public)")
        case .flag(let staged):
            flaggedDenials[pr.nodeId] = staged
            PRBarLog.triage.notice("auto-review flagged pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public)")
        case .post(let staged):
            pendingAutoActions[pr.nodeId] = staged
            let action = staged.source == .sharedFindings ? "share" : staged.action.map { "\($0)" } ?? "none"
            PRBarLog.triage.notice("auto-review staged pr=\(pr.nameWithOwner, privacy: .public)#\(pr.number, privacy: .public) action=\(action, privacy: .public) comments=\(staged.comments.count, privacy: .public)")
            scheduleBatch()
        }
    }

    private func dropStagedAutoReview(for nodeId: String) {
        pendingAutoActions[nodeId] = nil
        // Removing the last entry mid-countdown would otherwise leave the
        // banner ticking down to a batch with nothing in it.
        if batchUndoActive && pendingAutoActions.isEmpty {
            cancelAutoReviewBatch()
        }
    }

    /// (Re)arm the batch timer after a post is staged: the batch fires once
    /// no new post has been staged for `batchDebounce`, or `batchMaxWait`
    /// after its first post, whichever comes first. Each post still gets
    /// the full `undoWindow`. Reviews still running don't hold the batch:
    /// one whose verdict posts nothing would never re-arm the timer.
    private func scheduleBatch() {
        guard !pendingAutoActions.isEmpty else { return }
        let now = Date()
        let startedAt = batchStartedAt ?? now
        batchStartedAt = startedAt
        let quiet = now.addingTimeInterval(max(batchDebounce, undoWindow))
        let cap = startedAt.addingTimeInterval(batchMaxWait)
        let deadline = max(min(quiet, cap), now.addingTimeInterval(undoWindow))

        batchUndoActive = true
        batchUndoDeadline = deadline
        batchTimer?.cancel()
        batchTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.fireBatch() }
        }
    }

    /// User-pressed "Undo" — discard the staged batch.
    func cancelAutoReviewBatch() {
        batchTimer?.cancel()
        batchTimer = nil
        pendingAutoActions.removeAll()
        batchUndoActive = false
        batchUndoDeadline = nil
        batchStartedAt = nil
    }

    /// User-pressed "Post now" — fire immediately instead of waiting.
    func fireAutoReviewBatchNow() {
        batchTimer?.cancel()
        batchTimer = nil
        fireBatch()
    }

    /// Dismiss a flag-only denial the user has looked at.
    func dismissFlaggedDenial(_ nodeId: String) {
        flaggedDenials[nodeId] = nil
    }

    func dismissAllFlaggedDenials() {
        flaggedDenials.removeAll()
    }

    private func fireBatch() {
        let toPost = Array(pendingAutoActions.values)
        pendingAutoActions.removeAll()
        batchUndoActive = false
        batchUndoDeadline = nil
        batchStartedAt = nil
        for entry in toPost {
            guard let action = entry.action else { continue }
            // Production: route through the shared ActionQueue so the post
            // is serialized + dedup'd + retryable + logged on the one path.
            // The queue records its own ActionLog entry and triggers the
            // PR refresh via onActionCompleted, so we don't duplicate that
            // here.
            if let enqueueAutoReview {
                enqueueAutoReview(
                    entry.pr, action, entry.body, entry.comments,
                    entry.review.costUsd, entry.source, entry.stamp
                )
                continue
            }
            // Fallback (tests / no queue wired): post inline.
            Task { [poster = autoReviewPoster, weak self] in
                do {
                    try await poster(entry.pr, action, entry.body, entry.comments)
                    await MainActor.run {
                        self?.actionLog?.record(
                            kind: Self.autoLogKind(action, entry.source), outcome: .success, pr: entry.pr,
                            errorMessage: nil, detail: entry.body, headSha: entry.pr.headSha,
                            costUsd: entry.review.costUsd, timestamp: Date()
                        )
                        self?.onAutoReviewPosted?(entry.pr)
                    }
                } catch {
                    await MainActor.run {
                        self?.actionLog?.record(
                            kind: Self.autoLogKind(action, entry.source), outcome: .failure, pr: entry.pr,
                            errorMessage: error.localizedDescription,
                            detail: entry.body, headSha: entry.pr.headSha,
                            costUsd: entry.review.costUsd, timestamp: Date()
                        )
                    }
                }
            }
        }
    }

    /// Log kind for the fallback (no `ActionQueue` wired) post path.
    /// `ActionQueue.logKindAndDetail` is the production equivalent; both
    /// have to agree or a share reads as a plain auto-comment in History.
    private nonisolated static func autoLogKind(
        _ action: ReviewActionKind,
        _ source: ActionSource
    ) -> ActionLogKind {
        source == .sharedFindings ? .autoShare : action.autoActionLogKind
    }
}
