import Foundation

/// How an agent's endpoint treats a replayed Anthropic thinking block whose prefix changed.
///
/// Anthropic's preserved-thinking check binds each replayed `thinking` block to everything before it.
/// Carried memories (`CarriedMemories`) edit earlier messages of the REQUEST copy when a memory moves,
/// expires or is evicted, so every assistant turn after that point replays a block the API considers
/// invalid. What happens next depends on the endpoint, and only the request builder can act on it.
///
/// SwiftLLMKit's `AnthropicProvider` sends `thinking.block_binding: drop_block` only to Anthropic's
/// own API (`AnthropicProvider.sendsThinkingBlockBinding(to:)`, internal to the kit). Every other
/// endpoint speaking the Anthropic wire format gets the plain request and answers an invalidated block
/// with a 400, which is permanent and stops the agent. `init(endpoint:)` mirrors that host check,
/// because the kit does not expose it; keep the two in step.
public enum PreservedThinkingReplay: Sendable, Equatable {
    /// The endpoint drops an invalidated block itself (`block_binding: drop_block`), so the request
    /// replays the blocks unchanged and the API decides which ones still hold.
    case endpointDropsInvalidatedBlocks
    /// The endpoint has no `block_binding`, so the request must omit an invalidated block or the call
    /// fails. Removing a thinking block is always valid (the model loses that reasoning), so this is
    /// also the safe choice when the endpoint is not known.
    case requestMustOmitInvalidatedBlocks

    /// The handling for a provider whose base URL is `endpoint`.
    public init(endpoint: URL) {
        self = endpoint.host?.lowercased() == "api.anthropic.com"
            ? .endpointDropsInvalidatedBlocks
            : .requestMustOmitInvalidatedBlocks
    }
}
