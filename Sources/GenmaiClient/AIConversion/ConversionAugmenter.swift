// The source of AI conversion results (not part of Mozc). GenmaiAIClient's `GenmaiAugmenter` implements it with
// the genmai model; tests use fakes. Everything Mozc-specific (when to ask, how long to wait, how the result is
// merged into Mozc's segments) lives in `AIConversionHook` / `AIConversionAligner`, so an augmenter only maps a
// reading and a left context to whole-sentence conversions.

import Foundation

public enum AIConversionStatus: Equatable, Sendable {
  /// Disabled in the settings (nothing is loaded).
  case disabled
  /// The model is being loaded / warmed up.
  case loading
  case ready
  /// Loading failed (e.g. the model files are missing).
  case failed(String)
}

/// All methods but `convert` are called from the main actor (inside `SessionHandler.evalCommand`) and must
/// return quickly; the model work runs elsewhere (`convert` is awaited from a detached task, before the
/// conversion key is evaluated).
public protocol ConversionAugmenter: AnyObject, Sendable {
  /// Applies the settings: starts loading the model when enabled, releases it when disabled.
  func configure(_ settings: AIConversionSettings)

  var status: AIConversionStatus { get }

  /// The composition changed to `reading` (hiragana, possibly incomplete): pre-convert what is final in the
  /// background. Fire and forget; a newer call supersedes an older one.
  func prepare(reading: String, context: String)

  /// Whole-sentence conversions of `reading` after `context` (left context), best first, at most `maxResults`.
  /// Must honor task cancellation. A result it computes (or awaits) must afterwards be returned by
  /// `readyResult` for the same reading and context.
  func convert(reading: String, context: String, maxResults: Int) async throws -> [String]

  /// The finished conversion of exactly `reading` after `context`, if there is one (from `prepare`'s
  /// speculation or an earlier `convert`), without waiting: called on the conversion key.
  func readyResult(reading: String, context: String, maxResults: Int) -> [String]?

  /// If background work for exactly `reading` after `context` is in flight (the speculative conversion started by
  /// `prepare`, or the exact conversion that refines its result after a typing pause), a task that finishes when
  /// that work is over: true if it stored a result whose top-1 differs from what `readyResult` returned before
  /// (or there was none), false otherwise (cancelled, failed, unchanged). nil: nothing in flight. Starts no work.
  /// Used to refresh the suggestion window when the AI result arrives after the keystroke was answered.
  func resultUpdate(reading: String, context: String) -> Task<Bool, Never>?

  /// Diagnostics of the ready result for `reading` / `context` (debug log), if any.
  func resultInfo(reading: String, context: String) -> AIResultInfo?

  /// The dictionary's say in each result before it is stored or returned; nil: the model's candidates in its order
  /// (`AIConversionHook` sets one built on `AIDictionaryScorer`).
  func setDictionaryAdvice(_ advice: AIDictionaryAdvice?)
  func invalidateDictionaryResults()

  /// The user's remembered choices (`AIChoiceMemory`), applied to each result after the dictionary's say and
  /// before it is stored or returned; nil: none.
  func setChoiceAdvice(_ advice: AIChoiceAdvice?)

  /// The model's scores (log-probabilities) of `texts` as conversions of the whole `reading` after `context`, to
  /// compare the texts with each other; nil for a text that cannot be scored (the model is not loaded, the reading
  /// and the text are too long for one sequence).
  func scores(_ texts: [String], reading: String, context: String) async -> [Double?]

  /// The readings the user may have meant when a key was mistyped; nil: no correction (`AIConversionHook` sets one
  /// built on `AITypoCorrector`).
  func setTypoAdvice(_ advice: AITypoAdvice?)

  /// With the ready result for `reading` after `context`: the reading the augmenter takes the user to have meant and
  /// its conversions, if it is not `reading`. `readyResult` stays the conversion of the reading typed.
  func correction(reading: String, context: String, maxResults: Int) -> AICorrection?
}

/// A composition with a mistyped key as the user meant it.
public struct AICorrection: Equatable, Sendable {
  /// The reading meant.
  public var reading: String
  /// Its conversions, best first.
  public var texts: [String]

  public init(reading: String, texts: [String]) {
    self.reading = reading
    self.texts = texts
  }
}

/// What the augmenter needs to correct typing errors.
public struct AITypoAdvice: Sendable {
  /// The readings one key away from a reading that the dictionary rates much better, the best first, among those
  /// that differ from it at the kana `from` or later. Called off the main actor; honors task cancellation.
  public var corrections: @Sendable (_ reading: String, _ from: Int) -> [AITypoCorrector.Correction]
  /// A correction is taken if the dictionary and the model together rate it this much better than the reading
  /// typed: gain / 500 + (the model's score of its conversion − the model's score of the conversion of the
  /// reading typed), in nats.
  public var threshold: Double

  public init(
    corrections: @escaping @Sendable (_ reading: String, _ from: Int) -> [AITypoCorrector.Correction],
    threshold: Double = AITypoCorrector.defaultThreshold
  ) {
    self.corrections = corrections
    self.threshold = threshold
  }
}

/// What the dictionary adds to an AI result.
public struct AIDictionaryAdvice: Sendable {
  public var lattice: @Sendable (String) -> [[(end: Int, text: String)]]?
  /// Surface forms on the best dictionary path, in reading order.
  public var properNouns: @Sendable (String) -> [String]
  /// Best dictionary conversion for speculative verification.
  public var draft: @Sendable (String) -> String?
  /// Whole-reading lexical evidence after contextual ranking.
  public var preferredSpelling: @Sendable (String, String, String) -> String?
  /// Texts the model is to score and add to its candidates.
  public var propose: @Sendable (_ reading: String, _ texts: [String]) -> [String]
  /// Reorders the candidates: (texts, the model's log-probs, reading, the proposed texts) → texts.
  public var rerank:
    @Sendable (_ texts: [String], _ scores: [Double], _ reading: String, _ proposals: [String]) -> [String]

  public init(
    lattice: @escaping @Sendable (String) -> [[(end: Int, text: String)]]? = { _ in nil },
    properNouns: @escaping @Sendable (String) -> [String] = { _ in [] },
    draft: @escaping @Sendable (String) -> String? = { _ in nil },
    preferredSpelling: @escaping @Sendable (String, String, String) -> String? = { _, _, _ in nil },
    propose: @escaping @Sendable (_ reading: String, _ texts: [String]) -> [String],
    rerank:
      @escaping @Sendable (_ texts: [String], _ scores: [Double], _ reading: String, _ proposals: [String]) -> [String]
  ) {
    self.lattice = lattice
    self.properNouns = properNouns
    self.draft = draft
    self.preferredSpelling = preferredSpelling
    self.propose = propose
    self.rerank = rerank
  }
}

/// Diagnostics of a finished AI result.
public struct AIResultInfo: Equatable, Sendable {
  /// Model time of the conversion that produced the result.
  public var latency: Duration?
  /// The exact conversion (refined after a typing pause), not the fast draft-and-verify speculation.
  public var exact: Bool

  public init(latency: Duration?, exact: Bool) {
    self.latency = latency
    self.exact = exact
  }
}

extension ConversionAugmenter {
  public func invalidateDictionaryResults() {}
  public func setChoiceAdvice(_ advice: AIChoiceAdvice?) {}
  public func setTypoAdvice(_ advice: AITypoAdvice?) {}
  public func correction(reading: String, context: String, maxResults: Int) -> AICorrection? { nil }
  public func scores(_ texts: [String], reading: String, context: String) async -> [Double?] {
    texts.map { _ in nil }
  }
  public var isReady: Bool { status == .ready }
}
