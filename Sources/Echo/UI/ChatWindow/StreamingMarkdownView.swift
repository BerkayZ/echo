/// UI/ChatWindow/StreamingMarkdownView.swift
/// Streaming-safe MarkdownUI wrapper with idle-gap re-parse throttling.
///
/// MarkdownUI re-parses the full document on every SwiftUI body re-eval. With a
/// 60 Hz token coalescer, that can be 60 parses/second on a growing document.
///
/// Throttling strategy (during streaming):
///   1. Cache the last MarkdownContent. Between re-parses, render the cached content
///      plus the unparsed tail as plain Text.
///   2. Trigger a re-parse when either:
///      - Growth exceeds 256 characters since last parse.
///      - 50ms have elapsed since the last token (idle-gap timer at 50ms).
///   3. When text.count > 8000 while streaming, drop to plain Text with a note that
///      formatting applies when the message completes.
///   4. Non-streaming: always render the full parsed Markdown, no caching.
///
/// Accessibility: VoiceOver reads Markdown children naturally. The unparsed tail
/// is labeled "Streaming: <text>". The long-message note is hidden from the tree.

import SwiftUI
import MarkdownUI

// MARK: - StreamingMarkdownView

struct StreamingMarkdownView: View {

    // MARK: - Inputs

    /// Full accumulated text to render.
    let text: String
    /// Whether tokens are still arriving from the brain.
    let isStreaming: Bool

    // MARK: - Parse cache state

    /// The MarkdownContent produced from the last full parse.
    @State private var parsedContent: MarkdownContent = MarkdownContent("")
    /// The source text that produced `parsedContent`.
    @State private var lastParsedText: String = ""
    /// Timestamp of the last time `text` changed (used for idle-gap detection).
    @State private var lastTextChangeAt: Date = .distantPast

    // Idle-gap timer: fires every 50ms, checks for pending re-parse.
    private let idleGapTimer = Timer.publish(every: 0.05, on: .main, in: .common).autoconnect()

    // MARK: - Constants

    /// Minimum character growth since last parse before forcing a re-parse
    /// during streaming.
    private let growthThreshold = 256

    /// Plain-text fallback threshold during streaming (~4k tokens).
    private let longMessageThreshold = 8000

    // MARK: - Body

    var body: some View {
        Group {
            if !isStreaming {
                // Non-streaming: always parse the full text.
                Markdown(text)
                    .markdownTheme(.echo)
                    .environment(\.openURL, EchoMarkdownLinkHandler.openURLAction)
                    .textSelection(.enabled)
                    .markdownTextStyle {
                        ForegroundColor(.init(EchoTokens.Colors.onSurface))
                    }
            } else if text.count > longMessageThreshold {
                // Long-message fallback: plain text while streaming; markdown renders
                // when isStreaming becomes false.
                VStack(alignment: .leading, spacing: 4) {
                    Text(text)
                        .textStyle(.bodyLg)
                        .foregroundStyle(EchoTokens.Colors.onSurface)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Text("(formatting will apply when the message completes)")
                        .font(.system(size: 11, weight: .regular))
                        .foregroundStyle(EchoTokens.Colors.onSurfaceVariant)
                        .accessibilityHidden(true)
                }
            } else if text.isEmpty {
                EmptyView()
            } else {
                // Streaming path: render cached portion + unparsed tail.
                VStack(alignment: .leading, spacing: 0) {
                    // Parsed portion
                    if !lastParsedText.isEmpty {
                        Markdown(parsedContent)
                            .markdownTheme(.echo)
                            .environment(\.openURL, EchoMarkdownLinkHandler.openURLAction)
                            .textSelection(.enabled)
                            .markdownTextStyle {
                                ForegroundColor(.init(EchoTokens.Colors.onSurface))
                            }
                    }

                    // Unparsed tail (characters that arrived since the last parse)
                    let tail = unparsedTail
                    if !tail.isEmpty {
                        Text(tail)
                            .textStyle(.bodyLg)
                            .foregroundStyle(EchoTokens.Colors.onSurface)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityLabel("Streaming: \(tail)")
                    }
                }
            }
        }
        .onChange(of: text) { _, newText in
            lastTextChangeAt = Date()
            guard isStreaming else { return }
            guard newText.count <= longMessageThreshold else { return }
            if newText.count - lastParsedText.count > growthThreshold {
                performParse(text: newText)
            }
        }
        .onChange(of: isStreaming) { wasStreaming, nowStreaming in
            if !wasStreaming && nowStreaming {
                // New streaming message: reset cache.
                parsedContent = MarkdownContent("")
                lastParsedText = ""
                lastTextChangeAt = .distantPast
            }
        }
        .onReceive(idleGapTimer) { now in
            guard isStreaming else { return }
            guard text != lastParsedText else { return }
            guard text.count <= longMessageThreshold else { return }
            let elapsed = now.timeIntervalSince(lastTextChangeAt)
            if elapsed >= 0.05 {
                performParse(text: text)
            }
        }
        .onAppear {
            if !text.isEmpty && lastParsedText.isEmpty && !isStreaming {
                performParse(text: text)
            }
        }
    }

    // MARK: - Helpers

    /// Characters in `text` that have not yet been included in `parsedContent`.
    private var unparsedTail: String {
        guard text.count > lastParsedText.count else { return "" }
        let startIndex = text.index(text.startIndex, offsetBy: lastParsedText.count)
        return String(text[startIndex...])
    }

    /// Parse `text` into `MarkdownContent` and update the cache.
    /// This is the only site where `MarkdownContent(text)` is constructed.
    private func performParse(text: String) {
        parsedContent = MarkdownContent(text)
        lastParsedText = text
    }
}

// MARK: - ParseBenchmark (debug-only)

/// Called once at app startup to measure MarkdownUI parse performance.
/// Logs a warning if the median exceeds 8ms.
enum MarkdownParseBenchmark {

    /// 2k-token representative sample document (headings + paragraphs + code fence + table).
    static let sampleDocument = """
    # Echo Context Engine Overview

    The context engine combines **episodic memory**, semantic retrieval, and \
    procedural skills into a unified context window assembly pipeline.

    ## Architecture

    The retrieval system uses a hybrid approach:

    - **Vector search** (Titan Embed v2, 1536 dimensions) for semantic similarity
    - **FTS5/BM25** full-text search for keyword precision
    - **RRF fusion** (Reciprocal Rank Fusion, k=60) to merge the two result sets
    - **Recency bias** applied as a ≤1.1× tie-breaker for items referenced ≤7 days ago

    ### Retrieval pipeline

    Each user turn triggers a retrieval pass before the Bedrock Converse call:

    1. Embed the user query (Titan v2)
    2. Query `semantic.db` vector index — top-10 by cosine similarity
    3. Query `semantic.db` FTS5 — top-10 by BM25
    4. RRF merge → top-8 ranked facts
    5. Query procedural store for matching skills (cosine ≥ 0.75)
    6. Assemble context block within token budget (D3F trim policy)

    ## Code example

    ```python
    async def retrieve_context(query: str, budget: int = 2000) -> str:
        vec_hits  = await vector_search(query, top_k=10)
        fts_hits  = await fts_search(query,    top_k=10)
        merged    = rrf_merge(vec_hits, fts_hits, k=60)[:8]
        skills    = await skill_search(query, min_cosine=0.75)
        return assemble(merged, skills, budget=budget)
    ```

    ## Performance targets

    | Component       | P50 latency | P99 latency | Notes                      |
    |-----------------|-------------|-------------|----------------------------|
    | Vector search   | 2 ms        | 8 ms        | sqlite-vec on M-series     |
    | FTS5/BM25       | 1 ms        | 4 ms        | unicode61 tokeniser        |
    | RRF merge       | <1 ms       | 1 ms        | Pure Swift, in-memory      |
    | Embed (Titan)   | 120 ms      | 400 ms      | Network-bound              |
    | Total retrieval | 125 ms      | 415 ms      | Embed dominates            |

    ## Memory management

    The context budget manager trims least-relevant facts when the assembled
    context would exceed the token ceiling. Trimming is deterministic: facts
    are sorted by RRF score descending, then by recency, and the tail is
    dropped until the budget is satisfied.

    Soul content (`soul.md`) is **never** trimmed — it is always prepended in
    full before other context. The soul ceiling ensures it stays within
    12,000 characters.

    > **Note:** The embedding daily cap is 500 calls per day. At typical
    > usage (3–5 turns/hour over 8 working hours), this cap accommodates
    > ~25 active sessions before throttling. The 75% warning fires at 375
    > calls.

    ### Skill confidence threshold

    Skills are stored in `procedural.db` with their source tool, code body,
    and an embedding vector. The retrieval threshold (cosine ≥ 0.75) was
    calibrated empirically against 50 test prompts; lower values introduced
    too many irrelevant skills into the context window.
    """

    /// Runs the benchmark in the background. No-op in release builds.
    static func runOnce() {
        #if DEBUG
        Task.detached(priority: .background) {
            let iterations = 20
            var times = [Double]()
            times.reserveCapacity(iterations)

            for _ in 0..<iterations {
                let start = CFAbsoluteTimeGetCurrent()
                _ = MarkdownContent(sampleDocument)
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000 // ms
                times.append(elapsed)
            }

            times.sort()
            let median = times[iterations / 2]
            let p90    = times[Int(Double(iterations) * 0.90)]

            if median > 8.0 {
                print("⚠ [MarkdownParseBenchmark] parse EXCEEDS 8ms target: " +
                      "median=\(String(format: "%.2f", median))ms " +
                      "p90=\(String(format: "%.2f", p90))ms " +
                      "(sample=\(sampleDocument.count) chars, n=\(iterations))")
            } else {
                print("[MarkdownParseBenchmark] median=\(String(format: "%.2f", median))ms " +
                      "p90=\(String(format: "%.2f", p90))ms " +
                      "(sample=\(sampleDocument.count) chars, n=\(iterations))")
            }
        }
        #endif
    }
}
