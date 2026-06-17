/// Tools/ToolParamHelpers.swift
/// Shared helpers for extracting common RPC parameter fields from AnyCodable.
///
/// These helpers centralise the presentation + heartbeat-turn-id extraction that
/// every tool handler must perform before building a GateContext.
/// Without them each handler would build `GateContext()` with default `.foreground`,
/// silently dropping the `_presentation` field stamped by the Python executor.
///
/// extractPresentation(_:) and extractHeartbeatTurnId(_:) are intentionally
/// free functions (not static members) so they can be called from any tool,
/// whether a class, struct, or actor, without qualifying a type name.
///
/// Robustness contract:
///   - Missing `_presentation` field          → .foreground
///   - `_presentation` == "background"         → .background
///   - Any other string (e.g. "BACKGROUND")   → .foreground  (case-sensitive)
///   - Field present but not a String          → .foreground
///   - Nil params                              → .foreground / nil

import Foundation

/// Extract `GateContext.Presentation` from the raw RPC params dict.
///
/// Returns `.background` iff `_presentation` is the exact string `"background"`.
/// Everything else (missing, non-string, wrong case) returns `.foreground`.
func extractPresentation(_ params: AnyCodable?) -> GateContext.Presentation {
    guard let dict = params?.jsonCompatible as? [String: Any],
          let value = dict["_presentation"] as? String,
          value == "background" else {
        return .foreground
    }
    return .background
}

/// Extract the heartbeat turn-id from the raw RPC params dict.
///
/// Returns the `_heartbeat_turn_id` string if present and a non-empty String,
/// or nil otherwise.
func extractHeartbeatTurnId(_ params: AnyCodable?) -> String? {
    guard let dict = params?.jsonCompatible as? [String: Any],
          let value = dict["_heartbeat_turn_id"] as? String,
          !value.isEmpty else {
        return nil
    }
    return value
}
