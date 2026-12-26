// The genmai model as the IME's `ConversionAugmenter` (not part of Mozc).
//
// Loads `GenmaiConverter` in the background when AI conversion is enabled, keeps one
// `GenmaiIncrementalConverter` per left context (a few recent ones), reuses finished chunks
// and speculatively converts the whole composition after every keystroke (`prepare`; latest wins),
// so that the conversion key (`convert`) finds its result ready or in flight.

import Foundation
import GenmaiAI
import GenmaiClient
import Synchronization

public final class GenmaiAugmenter: ConversionAugmenter {
  /// Number of recent left contexts whose incremental state is kept.
  static let maxIncrementalStates = 6
  /// Number of recent speculative results kept (backspace, retyping).
  static let maxCachedResults = 8
  /// Number of corrections of typing errors kept.
  static let maxCorrections = 8

  struct State {
    var status: AIConversionStatus = .disabled
    var directory: URL?
    /// `AIModelStatus.identity` of the loaded weights: a model replaced by the installer is loaded again.
    var modelIdentity: String?
    var options = GenmaiOptions()
    var typoDelay = AIConversionSettings().typoDelay
    var dictionaryUpdate: Task<Void, Never>?
    var generation = 0
    var loadTask: Task<Void, Never>?
    /// Pre-conversion of the finished chunks of the composition.
    var prepare: Preparation?
    /// The latest speculative conversion of the whole composition.
    var speculation: Speculation?
    /// Finished speculative conversions, most recent last.
    var cache: [Cached] = []
    var lastSource: ConvertSource?
    /// The readings the user may have meant when a key was mistyped (`AITypoAdvice`); nil: no correction.
    var typo: AITypoAdvice?
    /// The corrections taken, most recent last.
    var corrections: [Taken] = []

    /// The composition `reading` as it is converted with the corrections taken: the corrected reading and how many
    /// of its kana are final (the corrected beginning; errors are searched after it).
    func corrected(_ reading: String, _ context: String) -> (reading: String, fixed: Int)? {
      guard
        let taken = corrections.filter({ $0.context == context && reading.hasPrefix($0.typed) })
          .max(by: { $0.typed.count < $1.typed.count })
      else { return nil }
      return (taken.corrected + reading.dropFirst(taken.typed.count), taken.corrected.count)
    }

    mutating func cancelAll() {
      prepare?.task.cancel()
      prepare = nil
      speculation?.cancel()
      speculation = nil
      cache = []
    }

    func cached(_ reading: String, _ context: String) -> [String]? {
      entry(reading, context)?.texts
    }

    /// The conversion of `reading` that replaced `task` after the dictionary changed (`updateDictionary`), if any.
    func successor(of task: Task<[String]?, Never>, _ reading: String, _ context: String) -> Task<[String]?, Never>? {
      guard let sp = speculation, sp.reading == reading, sp.context == context, sp.task != task else { return nil }
      return sp.task
    }

    func entry(_ reading: String, _ context: String) -> Cached? {
      cache.last { $0.reading == reading && $0.context == context }
    }
  }

  /// A correction of a typing error: a composition after `context` that begins with `typed` is converted as
  /// `corrected` followed by the rest. It holds while the composition grows (the text shown does not go back to
  /// the conversion of the error at each keystroke, and a second error is found after the first) and ends when
  /// the user deletes into `typed`.
  struct Taken {
    var context: String
    var typed: String
    var corrected: String
  }

  struct Preparation {
    var context: String
    /// The groups that are final for the reading it was started for.
    var groups: [String]
    var task: Task<Void, Never>
  }

  struct Speculation {
    var reading: String
    var context: String
    var task: Task<[String]?, Never>
    /// The search for a typing error that follows it when the user pauses; nil: turned off.
    var search: Task<Void, Never>?
    func cancel() {
      task.cancel()
      search?.cancel()
    }
  }

  struct Cached {
    var reading: String
    var context: String
    var texts: [String]
    /// Model time of the conversion.
    var latency: Duration
    /// The search for a typing error is over: nothing more will come for the reading.
    var searched: Bool
    /// The reading meant and its conversions, if the reading has a typing error.
    var correction: AICorrection?

    /// What is shown first for the reading.
    var top: String? { correction?.texts.first ?? texts.first }
  }

  /// Where the result of the last `convert` came from (diagnostics, evaluation).
  public enum ConvertSource: String, Sendable {
    /// The speculative conversion had already finished: no model work at the conversion key.
    case ready
    /// The speculative conversion of this reading was running and was awaited.
    case awaited
    /// Converted at the conversion key.
    case converted
    /// Not awaited (the key was evaluated without waiting) and not ready: Mozc's result was used (evaluation).
    case notReady = "not-ready"
  }

  public var lastConvertSource: ConvertSource? { state.withLock { $0.lastSource } }

  /// Typing pause after which the composition is searched for a typing error: `typo_delay_ms` (`State.typoDelay`).
  /// Candidates kept by a speculative conversion.
  static let speculationResults = 10

  private let state = Mutex(State())
  private let core = Core()

  public init() {}

  public var status: AIConversionStatus { state.withLock { $0.status } }

  /// Seconds the last model load took (load + warm-up), for diagnostics.
  public var lastLoadSeconds: Double { loadSecondsValue.withLock { $0 } }
  private let loadSecondsValue = Mutex(0.0)

  public func configure(_ settings: AIConversionSettings) {
    let directory = settings.resolvedModelDirectory
    let identity = AIModelStatus.identity(directory)
    // The model supplies the exact beam width. Candidate count limits display only.
    let options = GenmaiOptions()
    let typoDelay = settings.typoDelay
    let core = self.core
    state.withLock { s in
      s.typoDelay = typoDelay
      if !settings.enabled {
        guard s.status != .disabled else { return }
        s.generation += 1
        s.loadTask?.cancel()
        s.loadTask = nil
        s.cancelAll()
        s.status = .disabled
        s.directory = nil
        s.modelIdentity = nil
        Task.detached { await core.unload() }
        return
      }
      if s.directory == directory, s.modelIdentity == identity, s.options == options,
        s.status == .ready || s.status == .loading
      {
        return
      }
      s.generation += 1
      let generation = s.generation
      s.loadTask?.cancel()
      s.cancelAll()
      s.directory = directory
      s.modelIdentity = identity
      s.options = options
      s.status = .loading
      s.loadTask = Task.detached { [weak self] in
        let start = Date()
        let result: AIConversionStatus
        do {
          try await core.load(directory: directory, options: options)
          result = .ready
        } catch {
          result = .failed("\(error)")
        }
        guard let self else { return }
        self.loadSecondsValue.withLock { $0 = Date().timeIntervalSince(start) }
        self.state.withLock { s in
          if s.generation == generation {
            s.status = result
          }
        }
      }
    }
  }

  /// Waits until a load started by `configure` has finished (tests, the self test, evaluation).
  public func waitUntilLoaded() async {
    let task = state.withLock { $0.loadTask }
    await task?.value
  }

  /// Called after every composition change. Two kinds of background work:
  /// - without sentence verification, the finished chunks are pre-converted (see `GenmaiIncrementalConverter`); this
  ///   work stays valid while the user keeps typing, so it is only cancelled when an edit changes those groups;
  /// - the whole composition is converted speculatively right away (latest wins: the previous speculation is
  ///   cancelled, which stops it at its next decode step, and the new one starts once it has unwound, so at
  ///   most one runs and one waits). Finished results are cached, so the conversion key usually finds its
  ///   result ready or in flight. After a pause the reading is searched for a typing error (`setTypoAdvice`).
  public func prepare(reading: String, context: String) {
    state.withLock { s in
      guard s.status == .ready else { return }
      startSpeculation(&s, reading: reading, context: context)
    }
  }

  /// Starts (or keeps) the chunk pre-conversion and the speculation for `reading`; returns the speculation task,
  /// nil if the result is cached.
  @discardableResult
  private func startSpeculation(_ s: inout State, reading: String, context: String) -> Task<[String]?, Never>? {
    let core = self.core
    let update = s.dictionaryUpdate
    // chunk pre-conversion
    let groups = Array(GenmaiSearch.split(reading, chunk: s.options.chunk).dropLast())
    if let p = s.prepare, p.context == context, groups.starts(with: p.groups) {
      if p.groups != groups {
        let previous = p.task
        s.prepare = Preparation(
          context: context, groups: groups,
          task: Task.detached {
            await update?.value
            await previous.value
            guard !Task.isCancelled else { return }
            _ = try? await core.prepare(reading: reading, context: context)
          })
      }
    } else {
      let previous = s.prepare?.task
      previous?.cancel()
      s.prepare = Preparation(
        context: context, groups: groups,
        task: Task.detached {
          await update?.value
          await previous?.value
          guard !Task.isCancelled else { return }
          _ = try? await core.prepare(reading: reading, context: context)
        })
    }
    // speculation of the whole composition
    if s.cached(reading, context) != nil {
      if let sp = s.speculation, sp.reading != reading || sp.context != context {
        sp.cancel()
      }
      return nil
    }
    if let sp = s.speculation, !sp.task.isCancelled, sp.reading == reading, sp.context == context {
      return sp.task
    }
    let typoDelay = s.typoDelay
    let previous = s.speculation
    previous?.cancel()
    let chunks = s.prepare?.task
    let generation = s.generation
    // false: cancelled, or the dictionary changed since the conversion started
    let store: @Sendable ([String], Duration, Bool, AICorrection?) -> Bool = {
      [weak self] texts, latency, searched, correction in
      self?.state.withLock { s in
        guard !Task.isCancelled, s.generation == generation else { return false }
        s.cache.removeAll { $0.reading == reading && $0.context == context }
        s.cache.append(
          Cached(
            reading: reading, context: context, texts: texts, latency: latency, searched: searched,
            correction: correction))
        if s.cache.count > GenmaiAugmenter.maxCachedResults {
          s.cache.removeFirst(s.cache.count - GenmaiAugmenter.maxCachedResults)
        }
        return true
      } ?? false
    }
    // typing errors: the corrections taken for the beginning of this composition, and the search for another
    let typo = s.typo
    let known = typo == nil ? nil : s.corrected(reading, context)
    let take: @Sendable (String, String) -> Void = { [weak self] typed, corrected in
      self?.state.withLock { s in
        s.corrections.removeAll { $0.context == context && $0.typed == typed }
        s.corrections.append(Taken(context: context, typed: typed, corrected: corrected))
        if s.corrections.count > GenmaiAugmenter.maxCorrections {
          s.corrections.removeFirst(s.corrections.count - GenmaiAugmenter.maxCorrections)
        }
      }
    }
    let task = Task.detached { () -> [String]? in
      // a cancelled job unwinds within one decode step
      _ = await previous?.task.value
      await previous?.search?.value
      guard !Task.isCancelled else { return nil }
      await chunks?.value  // the finished chunks are shared, convert them once
      guard !Task.isCancelled else { return nil }
      let start = ContinuousClock.now
      guard
        let texts = try? await core.convert(
          reading: reading, context: context, maxResults: GenmaiAugmenter.speculationResults)
      else { return nil }
      var correction: AICorrection?
      if let known {
        // the composition goes on after a corrected error: the corrected reading is what is shown
        guard !Task.isCancelled,
          let fixed = try? await core.convert(
            reading: known.reading, context: context, maxResults: GenmaiAugmenter.speculationResults, aside: true)
        else { return nil }
        correction = AICorrection(reading: known.reading, texts: fixed)
      }
      // whoever waits for a result that is not kept must not take it for ready (`successor`)
      guard store(texts, ContinuousClock.now - start, typo == nil, correction) else { return nil }
      return texts
    }
    // The second step: the search for a typing error, only once typing pauses (a keystroke cancels it).
    let search = typo.map { typo in
      Task.detached { [weak self] in
        guard await task.value != nil, !Task.isCancelled else { return }
        do { try await Task.sleep(for: typoDelay) } catch { return }
        guard let entry = self?.state.withLock({ $0.entry(reading, context) }), let top = entry.top else { return }
        let base = known?.reading ?? reading
        let candidates = await GenmaiAugmenter.typingErrors(typo, base, from: known?.fixed ?? 0)
        var correction = entry.correction
        if !candidates.isEmpty, !Task.isCancelled,
          let baseScore = try? await core.rating(top, reading: base, context: context)
        {
          // the model's say: its conversion of the reading meant against its conversion of the reading typed
          var best: (total: Double, candidate: AITypoCorrector.Correction, texts: [String])?
          for candidate in candidates {
            guard
              let fixed = try? await core.convert(
                reading: candidate.reading, context: context, maxResults: GenmaiAugmenter.speculationResults,
                aside: true),
              let first = fixed.first,
              let score = try? await core.rating(first, reading: candidate.reading, context: context)
            else { continue }
            let total = Double(candidate.gain) / AIDictionaryScorer.costPerNat + score - baseScore
            if total >= typo.threshold, total > best?.total ?? -.infinity {
              best = (total, candidate, fixed)
            }
          }
          if let best, !Task.isCancelled {
            correction = AICorrection(reading: best.candidate.reading, texts: best.texts)
            // what was typed after the error is the same in both readings
            let tail = best.candidate.tail
            take(String(reading.dropLast(tail)), String(best.candidate.reading.dropLast(tail)))
          }
        }
        guard !Task.isCancelled else { return }
        _ = store(entry.texts, entry.latency, true, correction)
      }
    }
    s.speculation = Speculation(reading: reading, context: context, task: task, search: search)
    return task
  }

  /// Waits for the background work started by the last `prepare` (evaluation): the pre-conversion of the
  /// finished chunks, and with `speculation` also the speculative conversion of the whole composition.
  public func waitForPreparation(speculation: Bool = false) async {
    let (prepare, spec) = state.withLock { ($0.prepare?.task, $0.speculation) }
    await prepare?.value
    if speculation {
      _ = await spec?.task.value
      await spec?.search?.value
    }
  }

  public func readyResult(reading: String, context: String, maxResults: Int) -> [String]? {
    state.withLock { s in
      guard s.status == .ready else { return nil }
      return s.cached(reading, context).map { Array($0.prefix(maxResults)) }
    }
  }

  public func resultUpdate(reading: String, context: String) -> Task<Bool, Never>? {
    state.withLock { s -> Task<Bool, Never>? in
      guard s.status == .ready, let sp = s.speculation, sp.reading == reading, sp.context == context else {
        return nil
      }
      let before = s.entry(reading, context)
      let work: Task<Void, Never>
      if before == nil {
        var task = sp.task
        work = Task.detached { [weak self] in
          while await task.value == nil,
            let next = self?.state.withLock({ $0.successor(of: task, reading, context) })
          {
            task = next
          }
        }
      } else if before?.searched == false, let search = sp.search {
        work = search
      } else {
        return nil  // nothing more will come
      }
      let previousTop = before?.top
      return Task.detached { [weak self] in
        await work.value
        guard let self else { return false }
        let top = self.state.withLock { $0.entry(reading, context)?.top }
        return top != nil && top != previousTop
      }
    }
  }

  public func resultInfo(reading: String, context: String) -> AIResultInfo? {
    state.withLock { s in s.entry(reading, context).map { AIResultInfo(latency: $0.latency, final: $0.searched) } }
  }

  public func setDictionaryAdvice(_ advice: AIDictionaryAdvice?) {
    updateDictionary { core in await core.setDictionaryAdvice(advice) }
  }

  public func invalidateDictionaryResults() {
    updateDictionary { core in await core.invalidateDictionaryResults() }
  }

  public func setChoiceAdvice(_ advice: AIChoiceAdvice?) {
    updateDictionary { core in await core.setChoiceAdvice(advice) }
  }

  public func setTypoAdvice(_ advice: AITypoAdvice?) {
    state.withLock { s in
      s.typo = advice
      s.corrections = []
    }
  }

  public func correction(reading: String, context: String, maxResults: Int) -> AICorrection? {
    state.withLock { s in
      guard s.status == .ready, s.typo != nil, var correction = s.entry(reading, context)?.correction else {
        return nil
      }
      correction.texts = Array(correction.texts.prefix(maxResults))
      return correction
    }
  }

  /// The search of `AITypoAdvice` as a child task (cancelled with the conversion it belongs to).
  private static func typingErrors(_ advice: AITypoAdvice?, _ reading: String, from: Int) async
    -> [AITypoCorrector.Correction]
  {
    advice?.corrections(reading, from) ?? []
  }

  public func scores(_ texts: [String], reading: String, context: String) async -> [Double?] {
    await state.withLock { $0.dictionaryUpdate }?.value
    return (try? await core.score(texts, reading: reading, context: context)) ?? texts.map { _ in nil }
  }

  private func updateDictionary(_ change: @escaping @Sendable (Core) async -> Void) {
    let core = self.core
    state.withLock { s in
      let previous = s.dictionaryUpdate
      s.dictionaryUpdate = Task.detached {
        await previous?.value
        await change(core)
      }
      if s.status == .ready {
        // The composition being converted right now is converted again with the new dictionary: its result would be
        // lost, and nothing asks for it again before the next key.
        let pending = s.speculation.flatMap { sp in
          sp.task.isCancelled || s.entry(sp.reading, sp.context) != nil ? nil : sp
        }
        s.generation += 1
        s.cancelAll()
        if let pending {
          startSpeculation(&s, reading: pending.reading, context: pending.context)
        }
      }
    }
  }

  public func convert(reading: String, context: String, maxResults: Int) async throws -> [String] {
    enum Plan {
      case cached([String])
      case await(Task<[String]?, Never>)
      case notReady
    }
    let plan: Plan = state.withLock { s in
      guard s.status == .ready else { return .notReady }
      if let texts = s.cached(reading, context) {
        s.lastSource = .ready
        return .cached(texts)
      }
      if let sp = s.speculation, !sp.task.isCancelled, sp.reading == reading, sp.context == context {
        s.lastSource = .awaited
        return .await(sp.task)
      }
      // Not prepared (e.g. the last keystroke's reading differs): convert now, through the same latest-wins
      // chain so that stale work is cancelled first.
      s.lastSource = .converted
      guard let task = startSpeculation(&s, reading: reading, context: context) else {
        return .cached(s.cached(reading, context) ?? [])
      }
      return .await(task)
    }
    switch plan {
    case .cached(let texts):
      return Array(texts.prefix(maxResults))
    case .await(var task):
      while true {
        let current = task
        let texts = await withTaskCancellationHandler {
          await current.value
        } onCancel: {
          current.cancel()
        }
        if let texts {
          return Array(texts.prefix(maxResults))
        }
        guard !Task.isCancelled, let next = state.withLock({ $0.successor(of: current, reading, context) }) else {
          break
        }
        task = next
      }
    case .notReady:
      break
    }
    // The speculation was cancelled (a newer composition) or failed: convert directly.
    try Task.checkCancellation()
    return try await core.convert(reading: reading, context: context, maxResults: maxResults)
  }

  /// The model owner.
  actor Core {
    private var converter: GenmaiConverter?
    private var options = GenmaiOptions()
    private var incrementals: [(context: String, converter: GenmaiIncrementalConverter)] = []

    func load(directory: URL, options: GenmaiOptions) async throws {
      converter = nil
      incrementals = []
      let c = try await GenmaiConverter(directory: directory)
      try Task.checkCancellation()
      await c.warmup()
      try Task.checkCancellation()
      let width = await c.beamWidth
      try Task.checkCancellation()
      converter = c
      self.options = options
      self.options.beams = width
      await c.setDictionary(properNouns: advice?.properNouns, lattice: advice?.lattice, draft: advice?.draft)
    }

    func unload() {
      converter = nil
      incrementals = []
    }

    /// `aside`: for readings other than the composition's (the correction of typing errors), so that the chunks
    /// converted for the composition stay.
    private func incremental(_ context: String, aside: Bool = false) throws -> GenmaiIncrementalConverter {
      guard let converter else {
        throw CancellationError()
      }
      let key = aside ? context + "\u{0}" : context
      if let i = incrementals.firstIndex(where: { $0.context == key }) {
        let entry = incrementals.remove(at: i)
        incrementals.append(entry)
        return entry.converter
      }
      let created = GenmaiIncrementalConverter(converter: converter, context: context, options: options)
      incrementals.append((key, created))
      if incrementals.count > GenmaiAugmenter.maxIncrementalStates {
        incrementals.removeFirst()
      }
      return created
    }

    func prepare(reading: String, context: String) async throws {
      // Whole-sentence verification runs before chunk decoding. Avoid eagerly
      // decoding chunks that will be discarded when verification succeeds.
      if advice != nil, await converter?.supportsSentenceVerification == true { return }
      try await incremental(context).update(reading)
    }

    func convert(reading: String, context: String, maxResults: Int, aside: Bool = false) async throws -> [String] {
      let candidates = try await incremental(context, aside: aside).convert(reading)
      try Task.checkCancellation()
      var seen = Set<String>()
      let unique = candidates.filter { !$0.text.isEmpty && seen.insert($0.text).inserted }
      var texts = unique.map(\.text)
      if let advice, let converter {
        texts = try await GenmaiAugmenter.advise(
          unique, reading: reading, context: context, chunk: options.chunk, advice: advice, converter: converter)
      } else if let converter {
        texts = try await converter.rerank(unique, context: context).map(\.text)
      }
      // The user's remembered choices: the top with a remembered word put in is scored against it.
      if let choices, let converter {
        texts = try await choices.apply(texts, reading: reading) { pool in
          try await converter.score(pool, reading: reading, context: context)
        }
      }
      return Array(texts.prefix(maxResults))
    }

    func score(_ texts: [String], reading: String, context: String) async throws -> [Double?] {
      guard let converter else { return texts.map { _ in nil } }
      return try await converter.score(texts, reading: reading, context: context)
    }

    func rating(_ text: String, reading: String, context: String) async throws -> Double? {
      try await converter?.rating(text, reading: reading, context: context)
    }

    private var choices: AIChoiceAdvice?

    func setChoiceAdvice(_ advice: AIChoiceAdvice?) {
      choices = advice
      incrementals = []
    }

    private var advice: AIDictionaryAdvice?

    func setDictionaryAdvice(_ advice: AIDictionaryAdvice?) async {
      self.advice = advice
      await invalidateDictionaryResults()
    }

    func invalidateDictionaryResults() async {
      incrementals = []
      await converter?.setDictionary(properNouns: advice?.properNouns, lattice: advice?.lattice, draft: advice?.draft)
    }
  }
}

extension GenmaiAugmenter {
  /// The model's candidates (best first) with the dictionary's say (`AIDictionaryAdvice`): the dictionary's
  /// proposals are scored with the model and `rerank` chooses the top. For a reading of one chunk the proposals'
  /// scores compare with the candidates' directly. For a longer one the candidates' scores are sums over chunks, so
  /// the first round of `rerank` (among the candidates) runs alone and its winner is scored again as one sequence
  /// with the proposals for the second round (skipped if they do not fit into the prompt).
  public static func advise(
    _ candidates: [GenmaiCandidate], reading: String, context: String, chunk: Int, advice: AIDictionaryAdvice,
    converter: GenmaiConverter
  ) async throws -> [String] {
    var texts = candidates.map(\.text)
    var scores = candidates.map(\.score)
    let proposals = advice.propose(reading, texts)
    if GenmaiSearch.split(reading, chunk: chunk).count == 1 {
      let unscored = proposals.filter { !texts.contains($0) }
      for (text, score) in zip(unscored, try await converter.score(unscored, reading: reading, context: context)) {
        if let score {
          texts.append(text)
          scores.append(score)
        }
      }
      let pool = zip(texts, scores).map { GenmaiCandidate(text: $0, score: $1) }
      let ranked = try await converter.rerank(pool, context: context, includeProposals: true)
      let ordered = advice.rerank(ranked.map(\.text), ranked.map(\.score), reading, proposals)
      let contextual = try await converter.rankInContext(ordered, reading: reading, context: context)
      if let top = contextual.first, let preferred = advice.preferredSpelling(reading, top, context) {
        return [preferred] + contextual.filter { $0 != preferred }
      }
      return contextual
    }
    let ranked = try await converter.rerank(candidates, context: context)
    texts = ranked.map(\.text)
    scores = ranked.map(\.score)
    if let top = texts.first, let preferred = advice.preferredSpelling(reading, top, context) {
      return [preferred] + texts.filter { $0 != preferred }
    }
    let first = advice.rerank(texts, scores, reading, [])
    guard let winner = first.first, !proposals.isEmpty else { return first }
    let pool = [winner] + proposals.filter { $0 != winner }
    let poolScores = try await converter.score(pool, reading: reading, context: context).compactMap { $0 }
    guard poolScores.count == pool.count, let top = advice.rerank(pool, poolScores, reading, proposals).first,
      top != winner
    else { return first }
    return [top] + first.filter { $0 != top }
  }
}

extension AIConversionHook {
  /// The IME's hook: the genmai augmenter with the settings from `ai_conversion.json`.
  public static func makeGenmai(settings: AIConversionSettings = AIConversionSettings.load()) -> AIConversionHook {
    AIConversionHook(augmenter: GenmaiAugmenter(), settings: settings)
  }

  /// The genmai augmenter of a hook made by `makeGenmai`.
  public var genmai: GenmaiAugmenter? { augmenter as? GenmaiAugmenter }
}
