import Foundation

/// Full configuration for a single agent instance.
struct AgentConfiguration: Sendable {
    /// The agent's role in the system (smith, brown, securityAgent, or summarizer).
    private(set) var role: AgentRole
    /// LLM provider and model parameters for this agent's API calls.
    private(set) var llmConfig: ModelConfiguration
    /// The API type of the provider (for turn record observability).
    private(set) var providerAPIType: ProviderAPIType
    /// The full system prompt injected at the start of every LLM conversation.
    private(set) var systemPrompt: String
    /// Names of tools this agent is allowed to call.
    private(set) var toolNames: [String]
    /// When `true`, all tool calls except messaging and task-lifecycle tools are held for the Security Agent's approval before execution.
    private(set) var requiresToolApproval: Bool
    /// When `true`, raw LLM text responses are not posted to the channel.
    /// The text is still stored in the agent's conversation history and visible in the inspector.
    private(set) var suppressesRawTextToChannel: Bool
    /// How long the agent's idle loop waits before draining pending messages and querying the LLM.
    /// A longer interval causes the agent to batch accumulated messages into a single context update.
    private(set) var pollInterval: TimeInterval
    /// Seconds of channel silence required after a new message before the agent acts.
    private(set) var messageDebounceInterval: TimeInterval
    /// Optional additional filter applied after all routing rules. Return `false` to drop a message
    /// entirely — it will not be added to the agent's pending queue and will not trigger a wake.
    private(set) var messageAcceptFilter: (@Sendable (ChannelMessage) -> Bool)?
    /// Maximum number of tool calls executed per LLM response. Extra calls are dropped with a
    /// channel notice. Exists to prevent runaway tool loops.
    private(set) var maxToolCallsPerIteration: Int
    /// Whether this agent's model can process images. When `false`, image attachments are NOT
    /// injected as content — they degrade to a `file://` reference line (a text-only model that
    /// receives image bytes may error or silently ignore them). Sourced from the model catalog's
    /// `ModelCapabilities.vision` and threaded in at spawn. Defaults **true** (fail-open): only a
    /// model the catalog EXPLICITLY marks non-vision should suppress images; an unknown/omitted
    /// capability keeps the historical always-inject behavior.
    private(set) var supportsVision: Bool
    /// Whether this agent's model can process documents (e.g. PDFs) natively. From the model
    /// catalog's `ModelCapabilities.pdfInput`. Defaults FALSE (fail-CLOSED) — unlike `supportsVision`.
    /// Native PDF support is rare and a wrong document block is a hard API 400 that kills the turn,
    /// whereas a NON-injected PDF degrades gracefully (the agent `file_read`s its extracted text).
    /// So inject a PDF as a document block only when the model is KNOWN to support it.
    private(set) var supportsDocuments: Bool
    /// Whether this agent's endpoint drops a replayed Anthropic thinking block that a carried-memory
    /// edit invalidated, or the request must omit it (`PreservedThinkingReplay`). Derived from the
    /// provider's endpoint where the provider is built. Defaults to omitting, which every endpoint
    /// accepts (the model only loses that turn's reasoning).
    private(set) var preservedThinkingReplay: PreservedThinkingReplay

    public init(
        role: AgentRole,
        llmConfig: ModelConfiguration,
        providerAPIType: ProviderAPIType = .openAICompatible,
        systemPrompt: String? = nil,
        toolNames: [String] = [],
        requiresToolApproval: Bool = false,
        suppressesRawTextToChannel: Bool = false,
        pollInterval: TimeInterval = 5,
        messageDebounceInterval: TimeInterval = 1,
        messageAcceptFilter: (@Sendable (ChannelMessage) -> Bool)? = nil,
        maxToolCallsPerIteration: Int = 100,
        supportsVision: Bool = true,
        supportsDocuments: Bool = false,
        preservedThinkingReplay: PreservedThinkingReplay = .requestMustOmitInvalidatedBlocks
    ) {
        self.role = role
        self.llmConfig = llmConfig
        self.providerAPIType = providerAPIType
        self.systemPrompt = systemPrompt ?? role.baseSystemPrompt
        self.toolNames = toolNames
        self.requiresToolApproval = requiresToolApproval
        self.suppressesRawTextToChannel = suppressesRawTextToChannel
        self.pollInterval = pollInterval
        self.messageDebounceInterval = messageDebounceInterval
        self.messageAcceptFilter = messageAcceptFilter
        self.maxToolCallsPerIteration = maxToolCallsPerIteration
        self.supportsVision = supportsVision
        self.supportsDocuments = supportsDocuments
        self.preservedThinkingReplay = preservedThinkingReplay
    }

    /// Re-points this configuration at a new build for its role — a retune of the same model or a
    /// different model — leaving every field the model does not own exactly as it was.
    ///
    /// Mutating in place rather than rebuilding through `init` for the reason the model-override
    /// sheets learned the hard way: enumerating fields silently drops whatever the call site did
    /// not know about, so preserving by default fails safe and enumerating fails lossy. A field
    /// added here later is preserved automatically instead of being wiped by the next model change.
    ///
    /// `supportsVision` / `supportsDocuments` are optional and preserve the current value when nil,
    /// because a caller that did not resolve a capability has said nothing about it — which is not
    /// the same as saying "false", and the two defaults are deliberately asymmetric (see above).
    ///
    /// `preservedThinkingReplay` belongs to the provider build like the API type, so it is replaced
    /// with the change; its default is the handling every endpoint accepts.
    mutating func applyModelChange(
        llmConfig: ModelConfiguration,
        providerAPIType: ProviderAPIType,
        supportsVision: Bool?,
        supportsDocuments: Bool?,
        preservedThinkingReplay: PreservedThinkingReplay = .requestMustOmitInvalidatedBlocks
    ) {
        self.llmConfig = llmConfig
        self.providerAPIType = providerAPIType
        self.preservedThinkingReplay = preservedThinkingReplay
        if let supportsVision { self.supportsVision = supportsVision }
        if let supportsDocuments { self.supportsDocuments = supportsDocuments }
    }
}
