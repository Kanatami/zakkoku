// The AI conversion hook (not part of Mozc).
//
// GenmaiCore and GenmaiSession stay pure Mozc. The hook is attached from the outside, at two points:
// 1. `AugmentedEngine` wraps the Mozc `Engine` (`EngineInterface`) that `SessionHandler` is created with, and
//    gives every session an `EngineConverter` over an `AugmentingConverter`, a forwarding decorator of Mozc's
//    `ConverterInterface`. `startConversion` (the conversion key) is augmented: after Mozc converted, the AI result
//    (if ready) is merged into Mozc's segments (`AIConversionMerger`). Suggestion / prediction
//    (`startPrediction`, `startPredictionWithPreviousSuggestion`) gets the ready AI conversion of the whole
//    composition as its first candidate (`augmentSuggestion`). Everything else (resize, focus, commit, learning)
//    goes to Mozc unchanged.
// 2. `SessionHandlerBackend.evalCommand` reports every command to the hook (`willEvaluate` / `didEvaluate`): the
//    hook tracks the active session, its left context (IMK surrounding text + the text committed in the
//    session), and starts background pre-conversion of the composition after each keystroke.
// With AI conversion disabled, both points only forward: the IME behaves exactly like Mozc.
//
// Threading: Mozc's evalCommand is synchronous on the main actor and never waits for the model: the model work
// runs on the cooperative pool (the augmenter's actors, speculatively after every keystroke), and the
// conversion key only uses a result that is already there (`ConversionAugmenter.readyResult`). Waiting for a
// result that is still being computed happens *before* the key is evaluated, asynchronously:
// `conversionWait(for:)` returns a task (bounded by the timeout) that the caller awaits before sending the
// conversion key (the input controller queues the key and the keys after it meanwhile; `sendKey(_:via:)` does it
// for in-process clients such as the evaluation and tests). No thread is ever blocked.
//
// The speculative AI conversion of a keystroke usually finishes after Mozc answered that keystroke. To show it in
// the suggestion window anyway, `suggestionUpdate()` returns a task that finishes when the result for the active
// composition arrives; the input controller then re-requests the suggestion for the unchanged composition
// (MOVE_CURSOR to the current cursor position) and updates only the candidate window.

import Foundation
import GenmaiBase
import GenmaiCore
import GenmaiProtocol
import Synchronization

/// Not in Mozc: what the input controller asks about a composition typed with `mixed_input` (Japanese and English
/// without switching the input source). `AIConversionHook` answers for the active session.
public protocol MixedInputHandling: AnyObject {
  /// Whether the composition is shown as Japanese and English (no suggestions of its kana).
  var isMixedShown: Bool { get }
  /// Whether a typing pause would change how the composition is read.
  var mixedSettles: Bool { get }
  /// The user paused, or (`final`) commits; true if the reading changed.
  @discardableResult func settleMixed(final: Bool) -> Bool
  /// The key that changes the reading; false if there is no other reading.
  func cycleMixedReading() -> Bool
  /// What the space key does; nil: it is the converter's key.
  func mixedSpace() -> MixedSpace?
  /// The keys the backspace key leaves, if it deletes a letter of an English word; nil: it is the converter's key.
  func mixedBackspaceKeys() -> String?
  /// The controller types keys of a composition again: between `true` and `false` the compositions are not read.
  func setMixedReplay(_ replaying: Bool)
}

/// What the space key does on a composition read as Japanese and English.
public enum MixedSpace: Equatable, Sendable {
  /// The composition ends with an English word: `text` (what is shown) and a space are committed.
  case space(text: String)
  /// It ends with kana: `prefix` (the text up to the last English word) is committed, and `keys` (the keys
  /// typed after it) become a composition of their own, which the space key then converts as usual.
  case convert(prefix: String, keys: String)
}

public final class AIConversionHook: Sendable, MixedInputHandling {
  /// Limit only committed left context. The active composition is passed separately in full.
  public static let maxContextLength = 64

  public let augmenter: any ConversionAugmenter
  /// Safety limit for a stalled model, independent of the user profile.
  public static let stallLimitMilliseconds = 5000
  private let stallLimit: Duration

  /// What happened at the last conversion key (diagnostics, self test, evaluation).
  public struct ConversionRecord: Sendable, Equatable {
    public var reading: String
    public var context: String
    public var texts: [String]
    /// Time spent waiting for the AI result before the conversion key was evaluated (`conversionWait`).
    public var waited: Duration
    /// The AI result was not ready at the conversion key (not awaited, or not finished within the timeout).
    public var timedOut: Bool
    public var error: String?
    public var outcome: AIConversionMerger.Outcome
    /// AI candidates dropped by the reading check.
    public var unreadable: [String] = []
  }

  struct SessionState {
    /// Text before the cursor reported by the application (IMK surrounding text), when available.
    var surrounding = ""
    /// Text committed in this session since `surrounding` was taken (or since the field / context was reset).
    var committed = ""
    /// The last composition handed to `prepare`.
    var lastReading = ""
    /// A suggestion was built before its result arrived. The cache can fill
    /// between prediction and the controller asking for the update task.
    var pendingSuggestion: (reading: String, context: String)?
    /// Live conversion: what the conversion key would show for `reading` (the last ready AI result merged into
    /// Mozc's conversion), whether or not it differs from Mozc's own suggestion.
    var live: Suggestion?
    /// The conversion made last (after the conversion key, or as the first suggestion): what a commit of the same
    /// reading is compared with to learn the user's corrections (`AIChoiceMemory`), if the user saw it in the
    /// composition (`ShownConversion.displayed`).
    var shown: ShownConversion?
    /// The suggestions shown last for the composition (`suggestions_in_conversion`).
    var suggestions: ShownSuggestions?
    /// The keys of the composition and how they are read as Japanese and English (`mixed_input`).
    var mixed: MixedSession?
    /// That of a composition that ended without a result: the controller may have committed its text itself
    /// (`noteLiveCommit`, right after the composition was reverted).
    var endedMixed: MixedSession?
  }

  /// A composition under `mixed_input`.
  struct MixedSession {
    var keys = ""
    var preedit = ""
    /// The left context of the composition, and whether it ends with an English word and a space.
    var context = ""
    var afterEnglish = false
    /// What the user changed with the key that changes the reading.
    var choice = MixedInput.Choice()
    /// The choice and the keys when that key was pressed first for these keys: it goes through the readings with
    /// one more change (what was changed in the words typed before stays).
    var cycle: (keys: String, base: MixedInput.Choice)?
    /// The user paused or commits: the last word may be English although its keys can be kana.
    var settled = false
    /// The user commits: letters at the end are not the beginning of a kana.
    var final = false
    /// A pause would change the reading.
    var settles = false
    /// nil: the composition is Japanese only and shown as usual.
    var reading: MixedInput.Reading?
    /// The converted Japanese parts that an English word follows, by context and reading.
    var texts: [String: String] = [:]
    /// The last conversion of the part being typed: shown, with the kana typed since, until the next one is there.
    var last: (context: String, reading: String, text: String)?
    /// The Japanese part whose conversion is not there yet.
    var waiting: (reading: String, context: String)?
    /// The texts of `reading.runs` as shown.
    var shown: [String] = []
  }

  /// What a composition read as Japanese and English shows.
  private enum MixedLive {
    case text(String)
    /// The composition as it is.
    case preedit
  }

  /// A conversion as it was shown: Mozc's segments with their top candidates (the AI result merged).
  public struct ShownConversion: Equatable, Sendable {
    /// The conversion key (the segments' keys joined).
    public var key: String
    /// The reading the model got (the key in the preedit character form) and its left context.
    public var reading: String
    public var context: String
    public var pieces: [AIConversionMerger.Piece]
    /// Whether the composition showed it: after the conversion key, or as the live conversion. A text that was
    /// only the first row of the suggestion window is not what the user corrects by committing something else
    /// (the kana as typed, mostly).
    public var displayed = true

    public var text: String { pieces.map(\.value).joined() }
  }

  struct Suggestion {
    var reading: String
    var text: String
  }

  /// The suggestion window of a composition: the conversion key of the composition (`key`) and its rows.
  struct ShownSuggestions {
    /// What is needed of a `Candidate` to put it into a conversion's segment.
    struct Row {
      var key: String
      var value: String
      var contentKey: String
      var contentValue: String
      var description: String
      var cost: Int32
      var wcost: Int32
      var structureCost: Int32
      var attributes: UInt32
      var lid: UInt16
      var rid: UInt16

      init(_ candidate: Candidate) {
        key = candidate.key
        value = candidate.value
        contentKey = candidate.contentKey
        contentValue = candidate.contentValue
        description = candidate.description
        cost = candidate.cost
        wcost = candidate.wcost
        structureCost = candidate.structureCost
        attributes = candidate.attributes
        lid = candidate.lid
        rid = candidate.rid
      }

      var candidate: Candidate {
        let candidate = Candidate()
        candidate.key = key
        candidate.value = value
        candidate.contentKey = contentKey
        candidate.contentValue = contentValue
        candidate.description = description
        candidate.cost = cost
        candidate.wcost = wcost
        candidate.structureCost = structureCost
        candidate.attributes = attributes
        candidate.lid = lid
        candidate.rid = rid
        return candidate
      }
    }

    var key: String
    var rows: [Row]
  }

  /// At most this many suggestions are kept for the conversion key.
  static let maxSuggestionsInConversion = 8

  struct State {
    var settings = AIConversionSettings()
    var sessions: [UInt64: SessionState] = [:]
    var activeSession: UInt64 = 0
    var pendingSurrounding: String?
    var lastConversion: ConversionRecord?
    /// The AI texts put on top at the last conversion of each session.
    var aiSegments: [UInt64: [AIConversionMerger.Piece]] = [:]
    /// AI texts the user replaced by another candidate (most recent last); not proposed as the top again.
    var rejected: [AIConversionMerger.Piece] = []
    /// The last wait started by `conversionWait`.
    var lastWait: WaitRecord?
    /// The scoring of the last corrections (`AIChoiceMemory.refine`).
    var learning: Task<Void, Never>?
    /// The corrections learned from the last commit (`revertLearning`).
    var lastLearned: [AIChoiceMemory.Correction] = []
  }

  struct WaitRecord {
    var reading: String
    var context: String
    var waited: Duration = .zero
    var error: String?
  }

  /// Number of remembered rejected AI texts.
  static let maxRejected = 1000

  private let state = Mutex(State())

  /// The opt-in debug log (`debug_log` in the settings).
  public let debugLog: AIConversionDebugLog

  struct ReadingCheckState {
    /// The engine's data set (set by `AugmentedEngine`).
    var dataManager: DataManager?
    /// The engine's user dictionary and prediction history (their words are proposed to the AI conversion).
    var userDictionary: (any DictionaryInterface)?
    var history: UserHistoryStorage?
    var learnedWords: AILearnedWords?
    var checker: AIReadingChecker?
    var scorer: AIDictionaryScorer?
    var posMatcher: PosMatcher?
    var task: Task<Void, Never>?
  }

  /// The reading check of AI candidates and the dictionary scorer that reorders them, built in the background from
  /// the engine's data set once AI conversion is enabled. Until they are ready, candidates are not checked / kept in
  /// the model's order.
  private let readingCheck = Mutex(ReadingCheckState())

  /// The user's corrections, remembered as biases on the model's scores (setting `learn_choices`).
  public let choices: AIChoiceMemory

  /// Japanese and English typed in one composition (setting `mixed_input`).
  public let mixed: MixedInput

  public init(
    augmenter: any ConversionAugmenter, settings: AIConversionSettings = AIConversionSettings(),
    debugLog: AIConversionDebugLog = AIConversionDebugLog(), choices: AIChoiceMemory = AIChoiceMemory(),
    mixed: MixedInput = MixedInput(),
    stallLimit: Duration = .milliseconds(AIConversionHook.stallLimitMilliseconds)
  ) {
    self.augmenter = augmenter
    self.debugLog = debugLog
    self.choices = choices
    self.mixed = mixed
    self.stallLimit = stallLimit
    apply(settings)
  }

  // MARK: - Settings

  public var settings: AIConversionSettings { state.withLock { $0.settings } }

  public var isEnabled: Bool { settings.enabled }

  public func apply(_ settings: AIConversionSettings) {
    let s = settings.sanitized
    let previous = state.withLock { state in
      let previous = state.settings
      state.settings = s
      return previous
    }
    if previous.dictionaryWeight != s.dictionaryWeight
      || previous.dictionaryProposalWeight != s.dictionaryProposalWeight
    {
      augmenter.invalidateDictionaryResults()
    }
    debugLog.configure(enabled: s.enabled && s.debugLog)
    augmenter.configure(s)
    let scores = s.enabled && s.learnChoices && s.choiceScores
    if (previous.enabled && previous.learnChoices && previous.choiceScores) != scores
      || !choiceAdviceSet.withLock({ $0 })
    {
      choiceAdviceSet.withLock { $0 = true }
      augmenter.setChoiceAdvice(scores ? AIChoiceAdvice(choices) : nil)
    } else if previous.choiceHints != s.choiceHints {
      augmenter.invalidateDictionaryResults()
    }
    startReadingCheckIfNeeded()
    attachMixedIfNeeded()
  }

  private let choiceAdviceSet = Mutex(false)
  private let mixedReplay = Mutex(false)
  private let mixedAttach = Mutex<Task<Void, Never>?>(nil)

  /// Builds the lattice of `mixed_input` once the setting is on and the dictionary scorer is there.
  private func attachMixedIfNeeded() {
    let s = settings
    guard s.enabled, s.liveConversion, s.mixedInput, !mixed.isReady,
      let scorer = readingCheck.withLock({ $0.scorer })
    else { return }
    let mixed = self.mixed
    mixedAttach.withLock { task in
      guard task == nil else { return }
      task = Task.detached { [weak self] in
        mixed.attach(scorer: scorer)
        self?.mixedAttach.withLock { $0 = nil }
      }
    }
  }

  // MARK: - Reading check

  /// The data set whose system dictionary the reading check uses, and the user dictionary whose words the
  /// dictionary proposes (called by `AugmentedEngine`).
  func attachReadingCheckData(
    _ dataManager: DataManager, userDictionary: (any DictionaryInterface)? = nil, history: UserHistoryStorage? = nil
  ) {
    readingCheck.withLock {
      $0.dataManager = dataManager
      $0.userDictionary = userDictionary
      $0.history = history
    }
    startReadingCheckIfNeeded()
  }

  /// A commit was learned (Mozc's predictor adds it to the history in `finishConversion`): the learned words are
  /// copied again, so that a word converted now is proposed from the next conversion on.
  func didFinishConversion() {
    if let learned = readingCheck.withLock({ $0.learnedWords }) {
      learned.invalidate()
      augmenter.invalidateDictionaryResults()
    }
  }

  /// The user dictionary or the history may have changed (engine reload, history cleared): the learned words are
  /// copied again and costs computed again.
  func dictionaryChanged() {
    let (scorer, learned) = readingCheck.withLock { ($0.scorer, $0.learnedWords) }
    learned?.invalidate()
    scorer?.clearCache()
    augmenter.invalidateDictionaryResults()
  }

  private func startReadingCheckIfNeeded() {
    let s = settings
    guard s.enabled else { return }
    readingCheck.withLock { r in
      guard r.checker == nil, r.scorer == nil, r.task == nil, let dataManager = r.dataManager else { return }
      let userDictionary = r.userDictionary
      let learnedWords = r.history.map {
        AILearnedWords(storage: $0, posID: PosMatcher(dataManager.getPosMatcherData()).getGeneralNounId())
      }
      r.learnedWords = learnedWords
      r.task = Task.detached { [weak self] in
        var checker: AIReadingChecker?
        var scorer: AIDictionaryScorer?
        do {
          checker = try AIReadingChecker(dataManager: dataManager)
          scorer = try AIDictionaryScorer(
            dataManager: dataManager, userDictionary: userDictionary, learnedWords: learnedWords)
        } catch {
          GenmaiLog.error("AI reading check unavailable: \(error)")
        }
        guard let self else { return }
        self.readingCheck.withLock {
          $0.checker = checker
          $0.scorer = scorer
          $0.posMatcher = PosMatcher(dataManager.getPosMatcherData())
        }
        self.attachMixedIfNeeded()
        if let scorer, let corrector = AITypoCorrector(scorer: scorer) {
          // the setting is read at each search, so that a settings reload applies at once
          self.augmenter.setTypoAdvice(
            AITypoAdvice(corrections: { [weak self] reading, from in
              guard let settings = self?.settings, settings.enabled, settings.typoCorrection else { return [] }
              let found = corrector.corrections(
                for: reading, minGain: AITypoCorrector.defaultMinGain, limit: AITypoCorrector.defaultCandidates,
                from: from, minTail: AITypoCorrector.defaultMinTail)
              // a second reading is worth the model's time only if the dictionary rates it about as well
              return found.filter { $0.gain >= (found.first?.gain ?? 0) - AITypoCorrector.defaultGainSpread }
            }))
        }
        if let scorer {
          // the weight is read at each conversion, so that a settings reload applies at once
          self.augmenter.setDictionaryAdvice(
            AIDictionaryAdvice(
              lattice: { [weak self] reading in
                guard let weight = self?.settings.dictionaryWeight, weight > 0 else { return nil }
                return scorer.lattice(reading)
              },
              properNouns: { [weak self] reading in
                guard let self else { return [] }
                let settings = self.settings
                var nouns: [(start: Int, surface: String)] = []
                if settings.dictionaryWeight > 0 {
                  nouns = scorer.bestPath(reading)?.properNouns.map { ($0.start, $0.surface) } ?? []
                }
                // The words the user chose in corrections, wherever their reading is in the composition.
                if settings.learnChoices, settings.choiceHints {
                  for hint in self.choices.hints(reading: reading)
                  where !nouns.contains(where: { $0.surface == hint.surface }) {
                    nouns.append(hint)
                  }
                  nouns = nouns.enumerated().sorted {
                    ($0.element.start, $0.offset) < ($1.element.start, $1.offset)
                  }.map(\.element)
                }
                return nouns.map(\.surface)
              },
              draft: { [weak self] reading in
                guard let weight = self?.settings.dictionaryWeight, weight > 0 else { return nil }
                return scorer.bestPath(reading)?.text
              },
              preferredSpelling: { [weak self] reading, top, context in
                guard let weight = self?.settings.dictionaryWeight, weight > 0 else { return nil }
                return scorer.preferredSpelling(reading: reading, over: top, context: context)
              },
              propose: { [weak self] reading, texts in
                guard let weight = self?.settings.dictionaryWeight, weight > 0 else { return [] }
                return scorer.propose(reading: reading, texts: texts)
              },
              rerank: { [weak self] texts, scores, reading, proposals in
                guard let settings = self?.settings.sanitized, settings.dictionaryWeight > 0 else { return texts }
                return scorer.rerank(
                  texts, scores: scores, reading: reading, weight: settings.dictionaryWeight, proposals: proposals,
                  proposalWeight: settings.dictionaryProposalWeight)
              }))
        }
      }
    }
  }

  /// Waits until the reading check is built (evaluation, tests); returns at once if it is not being built.
  public func waitForReadingCheck() async {
    await readingCheck.withLock { $0.task }?.value
    await mixedAttach.withLock { $0 }?.value
  }

  /// The AI texts in the conversion character form, without empty and duplicate ones, and without those that do
  /// not read as `key` (the conversion key, hiragana) when the reading check is on. `dropped`: the texts the check
  /// removed.
  func candidateTexts(_ raw: [String], key: String, settings: AIConversionSettings) -> (
    texts: [String], dropped: [String]
  ) {
    let forms = CharacterFormManager.getCharacterFormManager()
    var seen = Set<String>()
    let texts = raw.map { forms.convertConversionString($0) }.filter { !$0.isEmpty && seen.insert($0).inserted }
    guard settings.readingCheck, let checker = readingCheck.withLock({ $0.checker }) else {
      return (texts, [])
    }
    let kept = checker.filter(texts, reading: key)
    return (kept, texts.filter { !kept.contains($0) })
  }

  /// Mozc's text for a group of segments stays instead of the AI's when one of the segments' top is a proper noun
  /// (`PosMatcher.isUniqueNoun`) and the AI either wrote the segments' reading in kana where Mozc has kanji
  /// (莇平 → アザミヒラ) or differs only in kanji and the dictionary rates the AI's spelling at least
  /// `dictionaryWordMargin` worse (or cannot produce it): the model writes names it does not know in kana or invents
  /// spellings (日下部町 → 草壁町), Mozc's dictionary knows them. Off without the scorer or with `dictionary_weight` 0.
  func dictionaryWordRule(_ settings: AIConversionSettings) -> (AIConversionMerger.Piece, String, [Candidate]) -> Bool {
    let (scorer, posMatcher) = readingCheck.withLock { ($0.scorer, $0.posMatcher) }
    guard settings.dictionaryWeight > 0, let scorer, let posMatcher else { return { _, _, _ in false } }
    return { engine, ai, tops in
      guard tops.contains(where: { posMatcher.isUniqueNoun($0.lid) }) else { return false }
      if engine.value.contains(where: AIReadingChecker.isKanji), Japanese.katakanaToHiragana(ai) == engine.key {
        return true
      }
      guard AIDictionaryScorer.kanaSkeleton(engine.value) == AIDictionaryScorer.kanaSkeleton(ai),
        let engineCost = scorer.cost(engine.value, reading: engine.key)
      else { return false }
      guard let aiCost = scorer.cost(ai, reading: engine.key) else { return true }
      return aiCost - engineCost >= Self.dictionaryWordMargin
    }
  }

  /// See `dictionaryWordRule` (Mozc cost units: 500 = one nat).
  static let dictionaryWordMargin = 2000

  /// Re-reads `ai_conversion.json` (on the reload notification from GenmaiApp).
  public func reloadSettings() {
    apply(AIConversionSettings.load())
  }

  public var lastConversion: ConversionRecord? { state.withLock { $0.lastConversion } }

  // MARK: - Session tracking (called by SessionHandlerBackend around evalCommand, main actor)

  /// The text before the insertion point of the focused field (up to `maxContextLength` characters), read by
  /// the input controller at the start of a composition. Applies to the session of the next command.
  public func noteSurroundingText(_ text: String) {
    state.withLock { $0.pendingSurrounding = text }
  }

  public func willEvaluate(_ input: Input) {
    switch input.type {
    case .sendKey, .testSendKey, .sendCommand:
      break
    default:
      // CREATE_SESSION (sent lazily right before the first key), server commands, ...
      return
    }
    state.withLock { s in
      s.activeSession = input.id
      var session = s.sessions[input.id] ?? SessionState()
      session.pendingSuggestion = nil
      session.endedMixed = nil
      if input.type == .sendCommand && input.command.type == .resetContext {
        session = SessionState()
      }
      if let pending = s.pendingSurrounding {
        s.pendingSurrounding = nil
        session.surrounding = Self.suffix(pending)
        session.committed = ""
      } else if input.hasContext && input.context.hasPrecedingText {
        // Clients without the extended surrounding text (Mozc's own 20-character preceding_text).
        let preceding = input.context.precedingText
        let current = session.surrounding + session.committed
        if preceding.isEmpty {
          session = SessionState(lastReading: session.lastReading)
        } else if !current.hasSuffix(preceding) {
          session.surrounding = Self.suffix(preceding)
          session.committed = ""
        }
      }
      s.sessions[input.id] = session
    }
  }

  /// `keys`: the keys of the session's composition after the command (the composer's raw string), if the caller
  /// knows them (`wantsKeys`).
  public func didEvaluate(_ input: Input, _ output: Output?, keys: String? = nil) {
    let sessionID = input.type == .createSession ? (output?.id ?? input.id) : input.id
    if input.type == .deleteSession {
      _ = state.withLock { $0.sessions.removeValue(forKey: sessionID) }
      return
    }
    guard let output else { return }
    // keys typed again by the controller: only the composition after the last one counts
    if mixedReplay.withLock({ $0 }), !output.hasResult { return }
    let prepareRequest: (String, String)? = state.withLock { s in
      var prepareRequest: (String, String)?
      var session = s.sessions[sessionID] ?? SessionState()
      if output.hasResult && !output.result.value.isEmpty {
        session.committed = Self.suffix(session.committed + output.result.value)
      }
      let reading = Self.compositionReading(output)
      if reading.isEmpty {
        session.lastReading = ""
        session.live = nil
        session.suggestions = nil
      } else if reading != session.lastReading {
        session.lastReading = reading
        if s.settings.enabled {
          prepareRequest = (reading, Self.suffix(session.surrounding + session.committed))
        }
      }
      s.sessions[sessionID] = session
      return prepareRequest
    }
    // a composition read as Japanese and English converts its Japanese parts, not its kana as a whole
    let isMixed = trackMixed(sessionID: sessionID, output: output, keys: keys)
    if let (reading, context) = prepareRequest, augmenter.isReady, !isMixed {
      augmenter.prepare(reading: reading, context: context)
    }
  }

  /// The left context of `sessionID` (the active session by default).
  public func context(for sessionID: UInt64? = nil) -> String {
    state.withLock { s in
      let session = s.sessions[sessionID ?? s.activeSession] ?? SessionState()
      return Self.suffix(session.surrounding + session.committed)
    }
  }

  static func suffix(_ text: String) -> String {
    String(text.suffix(maxContextLength))
  }

  /// The hiragana of a composition (no conversion in progress), without the pending romaji at its end; "" while
  /// converting / predicting or when there is no preedit.
  static func isRomajiLetter(_ s: Unicode.Scalar) -> Bool {
    switch s.value {
    case 0x41...0x5A, 0x61...0x7A, 0xFF21...0xFF3A, 0xFF41...0xFF5A: true
    default: false
    }
  }

  static func compositionReading(_ output: Output) -> String {
    guard output.hasPreedit, !output.preedit.segment.isEmpty,
      !output.preedit.segment.contains(where: { $0.annotation == .highlight })
    else {
      return ""
    }
    var text = output.preedit.segment.map(\.value).joined()
    // Romaji still being typed: pending Latin letters (full-width in the default preedit form: かいｓ).
    var pending = ""
    while let last = text.unicodeScalars.last, isRomajiLetter(last) {
      pending.unicodeScalars.insert(text.unicodeScalars.removeLast(), at: pending.unicodeScalars.startIndex)
    }
    // A pending "n" is converted as ん by the conversion key (Mozc's conversion query): speculate on that.
    if (pending == "n" || pending == "ｎ") && !text.isEmpty {
      text += "ん"
    }
    return text
  }

  // MARK: - Conversion (called by AugmentingConverter inside evalCommand)

  /// Waits for the AI conversion of the segments Mozc just made and merges it into them.
  func augmentConversion(_ request: ConversionRequest, _ segments: Segments, _ converter: any ConverterInterface) {
    let settings = self.settings
    // after the AI result is merged (it may change the segments), also where there is none
    defer { addShownSuggestions(request, segments, settings) }
    guard settings.enabled, request.requestType() == .conversion, segments.conversionSegmentsSize > 0,
      augmenter.isReady
    else {
      return
    }
    let key = (0..<segments.conversionSegmentsSize).map { segments.conversionSegment($0).key }.joined()
    // The model reads the composition as displayed (preedit character form: "？", "（", as in its training
    // data; also what `prepare` saw) and its output gets Mozc's conversion character form, like Mozc's own
    // candidates (VariantsRewriter).
    let reading = CharacterFormManager.getCharacterFormManager().convertPreeditString(key)
    let context = conversionContext(segments)
    // Never wait here (main thread): a result still in flight was awaited before this key (`conversionWait`).
    let ready = augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount)
    // The wait (if any) that `conversionWait` did for this key; used once.
    let wait = state.withLock { s in
      defer { s.lastWait = nil }
      return s.lastWait.flatMap { $0.reading == reading && $0.context == context ? $0 : nil }
    }
    var record = ConversionRecord(
      reading: reading, context: context, texts: [], waited: wait?.waited ?? .zero, timedOut: false,
      error: nil, outcome: AIConversionMerger.Outcome())
    switch ready {
    case nil:
      if let error = wait?.error {
        record.error = error
      } else {
        record.timedOut = true
      }
    case let raw?:
      let (texts, dropped) = candidateTexts(raw, key: key, settings: settings)
      record.texts = texts
      record.unreadable = dropped
      record.outcome = AIConversionMerger.apply(
        texts, to: segments, request: request, converter: converter, maxCandidates: settings.candidateCount,
        rejected: rejectedRule(reading: reading, settings), keepsDictionaryWord: dictionaryWordRule(settings))
    }
    let finished = record
    let shown = ShownConversion(key: key, reading: reading, context: context, pieces: Self.topPieces(segments))
    state.withLock {
      $0.lastConversion = finished
      $0.aiSegments[$0.activeSession] = finished.outcome.aiSegments
      $0.sessions[$0.activeSession]?.shown = shown
    }
    if debugLog.isEnabled {
      let source: AIConversionDebugLog.Source =
        record.error != nil ? .error : record.timedOut ? .timeout : wait != nil ? .awaited : .ready
      let info = augmenter.resultInfo(reading: reading, context: context)
      var note = "waited=\(Int(AIConversionDebugLog.milliseconds(record.waited)))ms"
      if record.outcome.keptLearned > 0 { note += " keptLearned=\(record.outcome.keptLearned)" }
      if record.outcome.keptUserWords > 0 { note += " keptUserWords=\(record.outcome.keptUserWords)" }
      if record.outcome.keptDictionaryWords > 0 {
        note += " keptDictionaryWords=\(record.outcome.keptDictionaryWords)"
      }
      if !record.unreadable.isEmpty { note += " unreadable=\(record.unreadable)" }
      if let error = record.error { note += " error=\(error)" }
      note +=
        " segments="
        + (0..<segments.conversionSegmentsSize).map { segments.conversionSegment($0).key }
        .joined(separator: "|")
      debugLog.write(
        AIConversionDebugLog.Event(
          source: source, reading: reading, context: context, latency: info?.latency ?? record.waited,
          texts: record.texts, shown: Self.topValue(segments), note: note))
    }
  }

  /// `suggestions_in_conversion`: the suggestions that were on screen for this composition follow the first
  /// candidate of its conversion, in the order shown (candidates the conversion has anyway move there; the first
  /// candidate stays what the conversion key gives). Only for a conversion of one segment: a suggestion stands for
  /// the whole composition. A suggestion that completes the composition keeps its own reading (うめばやし for うめ),
  /// which is what Mozc learns when it is committed.
  private func addShownSuggestions(_ request: ConversionRequest, _ segments: Segments, _ settings: AIConversionSettings)
  {
    guard settings.enabled, settings.suggestionsInConversion, request.requestType() == .conversion,
      segments.conversionSegmentsSize == 1
    else { return }
    let segment = segments.mutableConversionSegment(0)
    guard segment.candidatesSize > 0,
      let shown = state.withLock({ s in s.sessions[s.activeSession]?.suggestions }), shown.key == segment.key
    else { return }
    let top = segment.candidate(0).value
    var position = 1
    var placed: Set<String> = [top]
    for row in shown.rows where placed.insert(row.value).inserted {
      if let index = (1..<segment.candidatesSize).first(where: { segment.candidate($0).value == row.value }) {
        if index != position { segment.moveCandidate(index, position) }
      } else {
        let candidate = row.candidate
        AIConversionMerger.unmarkAI(candidate)
        segment.insertCandidate(position, candidate)
      }
      position += 1
    }
  }

  /// Remembers the suggestion window of the composition for the conversion key (`addShownSuggestions`).
  private func noteShownSuggestions(_ request: ConversionRequest, _ segments: Segments) {
    let type = request.requestType()
    guard type == .suggestion || type == .prediction else { return }
    var shown: ShownSuggestions?
    if segments.conversionSegmentsSize == 1 {
      let segment = segments.conversionSegment(0)
      // not a candidate for a part of the composition (the rest would stay as a new composition)
      let rows = (0..<min(segment.candidatesSize, Self.maxSuggestionsInConversion)).map { segment.candidate($0) }
        .filter { $0.attributes & Attribute.partiallyKeyConsumed == 0 }.map(ShownSuggestions.Row.init)
      shown = ShownSuggestions(key: request.composer().getQueryForConversion(), rows: rows)
    }
    let value = shown
    state.withLock { $0.sessions[$0.activeSession]?.suggestions = value }
  }

  /// The left context of a conversion: the session's (surrounding text + committed text), else Mozc's history.
  func conversionContext(_ segments: Segments) -> String {
    let context = self.context()
    return context.isEmpty ? Self.suffix(segments.historyValue()) : context
  }

  /// The conversion segments with their top candidates (what the preedit shows, per segment).
  static func topPieces(_ segments: Segments) -> [AIConversionMerger.Piece] {
    (0..<segments.conversionSegmentsSize).map {
      let segment = segments.conversionSegment($0)
      return AIConversionMerger.Piece(
        key: segment.key, value: segment.candidatesSize > 0 ? segment.candidate(0).value : segment.key)
    }
  }

  /// The AI texts the user replaced by another candidate do not go on top again (`rejected`), unless the remembered
  /// choices kept the word on purpose for this composition: the model scored the user's word against it and is
  /// surer of its own than it was when the user replaced it (`AIChoiceMemory.keptSurfaces`).
  private func rejectedRule(reading: String, _ settings: AIConversionSettings) -> (AIConversionMerger.Piece) -> Bool {
    let rejected = Set(state.withLock { $0.rejected })
    guard !rejected.isEmpty else { return { _ in false } }
    let kept = settings.learnChoices ? choices.keptSurfaces(reading: reading) : []
    return { piece in rejected.contains(piece) && !kept.contains(where: { piece.value.contains($0) }) }
  }

  /// The joined top candidates of the conversion segments (what the preedit shows).
  static func topValue(_ segments: Segments) -> String {
    (0..<segments.conversionSegmentsSize).map {
      let segment = segments.conversionSegment($0)
      return segment.candidatesSize > 0 ? segment.candidate(0).value : segment.key
    }.joined()
  }

  // MARK: - Suggestion (called by AugmentingConverter inside evalCommand)

  /// Puts what the conversion key would show now (Mozc's conversion of the composition with the ready AI result
  /// merged, exactly as `augmentConversion` does it) first in Mozc's suggestion / prediction (marked "AI" unless it
  /// already was Mozc's first suggestion), so that
  /// the suggestion window shows the AI result while typing and SPACE gives the same text. Nothing changes when
  /// the AI result for the composition is not ready, for partial suggestion / prediction (cursor inside the
  /// composition) and for multi-segment results. Costs one Mozc conversion (a few ms) when a result is ready.
  func augmentSuggestion(_ request: ConversionRequest, _ segments: Segments, _ converter: any ConverterInterface) {
    let type = request.requestType()
    // Suggestions from the user history: AI candidates committed by earlier versions were learned with the mark.
    AIConversionMerger.unmarkAI(segments)
    // what is shown in the end, wherever this function returns
    defer { noteShownSuggestions(request, segments) }
    guard type == .suggestion || type == .prediction, segments.conversionSegmentsSize == 1, augmenter.isReady
    else {
      return
    }
    let settings = self.settings
    guard settings.enabled else { return }
    // The conversion key converts the composition's conversion query (not the prediction query, which drops a
    // pending romaji consonant); without a ready result for it there is nothing the conversion key would show.
    let key = request.composer().getQueryForConversion()
    let forms = CharacterFormManager.getCharacterFormManager()
    let reading = forms.convertPreeditString(key)
    guard !reading.isEmpty else { return }
    let context = conversionContext(segments)
    guard let raw = augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount)
    else {
      state.withLock { s in
        s.sessions[s.activeSession]?.pendingSuggestion = (reading, context)
      }
      return
    }
    if settings.typoCorrection,
      let correction = augmenter.correction(reading: reading, context: context, maxResults: settings.candidateCount),
      suggestCorrection(
        correction, reading: reading, context: context, request: request, segments: segments, converter: converter,
        settings: settings)
    {
      return
    }
    let (texts, dropped) = candidateTexts(raw, key: key, settings: settings)
    guard !texts.isEmpty else { return }
    var options = ConversionRequest.Options()
    options.enableUserHistoryForConversion = request.options().enableUserHistoryForConversion
    options.requestType = .conversion
    let conversionRequest = ConversionRequestBuilder().setConversionRequestView(request).setOptions(options)
      .setKey(key).build()
    let conversion = segments.copy()
    conversion.clearConversionSegments()
    guard converter.startConversion(conversionRequest, conversion), conversion.conversionSegmentsSize > 0 else {
      return
    }
    let outcome = AIConversionMerger.apply(
      texts, to: conversion, request: conversionRequest, converter: converter,
      maxCandidates: settings.candidateCount, rejected: rejectedRule(reading: reading, settings),
      keepsDictionaryWord: dictionaryWordRule(settings))
    let shown = Self.topValue(conversion)
    let shownConversion = ShownConversion(
      key: key, reading: reading, context: context, pieces: Self.topPieces(conversion), displayed: false)
    let segment = segments.mutableConversionSegment(0)
    let engineTop = segment.candidatesSize > 0 ? segment.candidate(0).value : ""
    state.withLock { s in
      s.sessions[s.activeSession]?.live = Suggestion(reading: reading, text: shown)
      s.sessions[s.activeSession]?.shown = shownConversion
    }
    if shown != engineTop {
      // Marked like the conversion's AI candidates (not when Mozc's suggestion already agrees); committing it
      // teaches Mozc like a user choice.
      AIConversionMerger.promote(shown, in: segment, to: 0)
      segment.mutableCandidate(0).attributes |= Attribute.reranked
    }
    if debugLog.isEnabled {
      let info = augmenter.resultInfo(reading: reading, context: context)
      var note = type == .suggestion ? "suggestion" : "prediction"
      if shown == engineTop { note += " same-as-engine-suggestion" }
      if outcome.keptLearned > 0 { note += " keptLearned=\(outcome.keptLearned)" }
      if outcome.keptUserWords > 0 { note += " keptUserWords=\(outcome.keptUserWords)" }
      if outcome.keptDictionaryWords > 0 { note += " keptDictionaryWords=\(outcome.keptDictionaryWords)" }
      if !dropped.isEmpty { note += " unreadable=\(dropped)" }
      debugLog.write(
        AIConversionDebugLog.Event(
          source: .suggestion, reading: reading, context: context,
          latency: info?.latency, texts: texts, shown: shown, note: note))
    }
  }

  /// The composition `reading` has a typing error and the augmenter took it for `correction.reading`
  /// (`AITypoCorrector`): the conversion of that reading (Mozc's with the AI result merged, like any other) is the
  /// first suggestion and the live conversion. Committing it is no correction of an AI conversion (nothing is
  /// learned about the reading typed). False if there is nothing to show.
  private func suggestCorrection(
    _ correction: AICorrection, reading: String, context: String, request: ConversionRequest, segments: Segments,
    converter: any ConverterInterface, settings: AIConversionSettings
  ) -> Bool {
    let (texts, _) = candidateTexts(correction.texts, key: correction.reading, settings: settings)
    guard !texts.isEmpty else { return false }
    var options = ConversionRequest.Options()
    options.enableUserHistoryForConversion = request.options().enableUserHistoryForConversion
    options.requestType = .conversion
    let conversionRequest = ConversionRequestBuilder().setConversionRequestView(request).setOptions(options)
      .setKey(correction.reading).build()
    let conversion = segments.copy()
    conversion.clearConversionSegments()
    guard converter.startConversion(conversionRequest, conversion), conversion.conversionSegmentsSize > 0 else {
      return false
    }
    _ = AIConversionMerger.apply(
      texts, to: conversion, request: conversionRequest, converter: converter,
      maxCandidates: settings.candidateCount, rejected: rejectedRule(reading: correction.reading, settings),
      keepsDictionaryWord: dictionaryWordRule(settings))
    let shown = Self.topValue(conversion)
    guard !shown.isEmpty, shown != reading else { return false }
    state.withLock { s in
      s.sessions[s.activeSession]?.live = Suggestion(reading: reading, text: shown)
      s.sessions[s.activeSession]?.shown = nil
    }
    let segment = segments.mutableConversionSegment(0)
    AIConversionMerger.promote(shown, in: segment, to: 0)
    // Mozc would learn the text with the reading typed (the error)
    segment.mutableCandidate(0).attributes |= Attribute.reranked | Attribute.noLearning
    if debugLog.isEnabled {
      let info = augmenter.resultInfo(reading: reading, context: context)
      debugLog.write(
        AIConversionDebugLog.Event(
          source: .suggestion, reading: reading, context: context,
          latency: info?.latency, texts: texts, shown: shown, note: "typing error, converted as \(correction.reading)"))
    }
    return true
  }

  /// If the AI result for the active session's composition is still being computed (or its search for a typing
  /// error runs), a task that
  /// finishes when it is there: true if the suggestion should be re-requested (a new top-1). nil when AI
  /// conversion is off or nothing is in flight. The caller checks that the composition did not change meanwhile.
  public func suggestionUpdate() -> Task<Bool, Never>? {
    guard augmenter.isReady else { return nil }
    if let mixed = state.withLock({ $0.sessions[$0.activeSession]?.mixed }), mixed.reading != nil {
      // the part in flight, or the search for a typing error in the part typed last
      guard let part = mixed.waiting ?? mixed.last.map({ ($0.reading, $0.context) }) else { return nil }
      return augmenter.resultUpdate(reading: part.0, context: part.1)
    }
    let request: (String, String, Bool)? = state.withLock { s in
      guard s.settings.enabled, let session = s.sessions[s.activeSession], !session.lastReading.isEmpty else {
        return nil
      }
      let context = Self.suffix(session.surrounding + session.committed)
      let pending = session.pendingSuggestion
      s.sessions[s.activeSession]?.pendingSuggestion = nil
      return (session.lastReading, context, pending?.reading == session.lastReading && pending?.context == context)
    }
    guard let (reading, context, missed) = request else { return nil }
    if let update = augmenter.resultUpdate(reading: reading, context: context) { return update }
    if missed, augmenter.readyResult(reading: reading, context: context, maxResults: 1)?.first != nil {
      return Task { true }
    }
    return nil
  }

  // MARK: - Live conversion (asked by the input controller after every output)

  /// A plain composition with the cursor at its end, in hiragana mode: its reading (as `compositionReading`) and the
  /// romaji still being typed after it (shown as it is). nil for anything else (conversion, prediction, cursor
  /// inside the composition, temporary or non-hiragana input mode).
  static func liveParts(_ output: Output) -> (reading: String, pending: String)? {
    let reading = compositionReading(output)
    guard !reading.isEmpty, output.consumed, !output.hasResult else { return nil }
    if output.hasStatus {
      guard output.status.mode == .hiragana, output.status.comebackMode == .hiragana else { return nil }
    }
    let preedit = output.preedit.segment.map(\.value).joined()
    guard Int(output.preedit.cursor) == preedit.unicodeScalars.count else { return nil }
    var pending = ""
    var rest = preedit
    while let last = rest.unicodeScalars.last, isRomajiLetter(last) {
      pending.unicodeScalars.insert(rest.unicodeScalars.removeLast(), at: pending.unicodeScalars.startIndex)
    }
    // A pending "n" is part of the reading (ん).
    if rest + "ん" == reading { pending = "" }
    return (reading, pending)
  }

  /// Live conversion: the text to show instead of the kana of the composition in `output`, or nil to show the
  /// composition as it is (live conversion off, no AI result for this composition yet, the result is the kana
  /// itself). Until the AI result of the last keystrokes arrives, the last result stays, extended by the kana typed
  /// since (今日は + い), so that the text does not fall back to kana on every keystroke.
  public func liveConversionText(for output: Output) -> String? {
    switch mixedLiveText(for: output) {
    case .text(let text): return text
    case .preedit: return nil
    case nil: break
    }
    guard augmenter.isReady, let (reading, pending) = Self.liveParts(output) else { return nil }
    let request: (Suggestion?, String, AIConversionSettings)? = state.withLock { s in
      guard s.settings.enabled, s.settings.liveConversion, let session = s.sessions[s.activeSession] else {
        return nil
      }
      return (session.live, Self.suffix(session.surrounding + session.committed), s.settings)
    }
    guard let (shown, context, settings) = request else { return nil }
    var live = shown
    // Where Mozc made no suggestion for this composition (suggestions turned off or suppressed for the window,
    // nothing predicted), `augmentSuggestion` did not run: the AI's own top is shown, not merged into Mozc's
    // conversion.
    if live?.reading != reading,
      let raw = augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount),
      let top = correctedTop(reading: reading, context: context, settings: settings)
        ?? candidateTexts(raw, key: reading, settings: settings).texts.first
    {
      let own = Suggestion(reading: reading, text: top)
      state.withLock { $0.sessions[$0.activeSession]?.live = own }
      live = own
    }
    guard let live, reading.hasPrefix(live.reading) else { return nil }
    let text = live.text + reading.dropFirst(live.reading.count) + pending
    guard text != output.preedit.segment.map(\.value).joined() else { return nil }
    // The composition shows the conversion from now on: committing another text for its reading corrects it.
    state.withLock { s in
      if s.sessions[s.activeSession]?.shown?.reading == live.reading {
        s.sessions[s.activeSession]?.shown?.displayed = true
      }
    }
    return text
  }

  /// The AI's top for the reading the augmenter takes the user to have meant, if `reading` has a typing error.
  private func correctedTop(reading: String, context: String, settings: AIConversionSettings) -> String? {
    guard settings.typoCorrection,
      let correction = augmenter.correction(reading: reading, context: context, maxResults: settings.candidateCount)
    else { return nil }
    return candidateTexts(correction.texts, key: correction.reading, settings: settings).texts.first
  }

  /// Whether the live conversion of the composition in `output` is the AI result of its whole reading (not the
  /// last result extended by the kana typed since). Diagnostics and evaluation; call it after
  /// `liveConversionText(for:)`.
  public func isLiveConversionCurrent(for output: Output) -> Bool {
    guard let (reading, _) = Self.liveParts(output) else { return false }
    return state.withLock { $0.sessions[$0.activeSession]?.live?.reading == reading }
  }

  /// Whether live conversion is on (AI conversion enabled and `live_conversion` set).
  public var isLiveConversionEnabled: Bool {
    state.withLock { $0.settings.enabled && $0.settings.liveConversion }
  }

  /// Live conversion on and the AI result of the active session's composition still being computed: a task that
  /// finishes when the result is there or after `timeout` (nil: `live_commit_wait_ms`), whichever comes first.
  /// The search for a typing error that follows the conversion after `typo_delay_ms` is awaited as well.
  /// The caller awaits it before Enter commits, so that the text typed last is committed converted (committing
  /// the last result with the kana typed since costs the user far more than the wait; the measurement behind the
  /// default is at `AIConversionSettings.defaultLiveCommitWaitMilliseconds`). nil: nothing to wait for.
  public func liveCommitWait(timeout: Duration? = nil) -> Task<Void, Never>? {
    // what is committed is the reading of the keys as they are, not of a word still being typed
    settleMixed(final: true)
    guard augmenter.isReady else { return nil }
    let request: (String, String, Int, Duration)? = state.withLock { s in
      guard s.settings.enabled, s.settings.liveConversion, let session = s.sessions[s.activeSession] else {
        return nil
      }
      if let mixed = session.mixed, mixed.reading != nil {
        return mixed.waiting.map {
          ($0.reading, $0.context, s.settings.candidateCount, timeout ?? s.settings.liveCommitWait)
        }
      }
      guard !session.lastReading.isEmpty else { return nil }
      return (
        session.lastReading, Self.suffix(session.surrounding + session.committed), s.settings.candidateCount,
        timeout ?? s.settings.liveCommitWait
      )
    }
    guard let (reading, context, count, limit) = request else { return nil }
    let augmenter = self.augmenter
    let converted = augmenter.readyResult(reading: reading, context: context, maxResults: count) != nil
    if converted, augmenter.resultInfo(reading: reading, context: context)?.final != false { return nil }
    // the conversion in flight, or (it is there) the search
    guard let update = augmenter.resultUpdate(reading: reading, context: context) else { return nil }
    let deadline = ContinuousClock.now + limit
    return Task.detached {
      let (events, sink) = AsyncStream<Void>.makeStream()
      let work = Task.detached {
        _ = await update.value
        if !converted, augmenter.resultInfo(reading: reading, context: context)?.final == false,
          let search = augmenter.resultUpdate(reading: reading, context: context)
        {
          _ = await search.value
        }
        sink.yield()
      }
      let timer = Task.detached {
        try? await Task.sleep(until: deadline, clock: .continuous)
        sink.yield()
      }
      for await _ in events { break }
      work.cancel()
      timer.cancel()
      sink.finish()
    }
  }

  /// The input controller committed a live conversion by inserting `text` itself (Mozc's composition was
  /// reverted, so no result was reported): `text` is part of the left context from now on.
  public func noteLiveCommit(_ text: String) {
    let mixed: MixedSession? = state.withLock { s in
      guard var session = s.sessions[s.activeSession] else { return nil }
      session.committed = Self.suffix(session.committed + text)
      session.lastReading = ""
      session.live = nil
      // committed as shown: nothing a later commit of the same reading could correct
      session.shown = nil
      let mixed = session.endedMixed ?? session.mixed
      session.endedMixed = nil
      session.mixed = nil
      s.sessions[s.activeSession] = session
      return mixed
    }
    if let mixed { learnMixed(mixed) }
  }

  // MARK: - Japanese and English in one composition (setting `mixed_input`, `MixedInput`)

  /// Whether the caller of `didEvaluate` should pass the keys of the composition.
  public var wantsKeys: Bool {
    state.withLock { $0.settings.enabled && $0.settings.liveConversion && $0.settings.mixedInput }
  }

  /// The preedit of a plain composition in hiragana mode with the cursor at its end (as `liveParts`, but also
  /// one without kana: sfp); nil for anything else.
  static func plainPreedit(_ output: Output) -> String? {
    guard output.consumed, !output.hasResult, output.hasPreedit, !output.preedit.segment.isEmpty,
      !output.preedit.segment.contains(where: { $0.annotation == .highlight })
    else { return nil }
    if output.hasStatus {
      guard output.status.mode == .hiragana, output.status.comebackMode == .hiragana else { return nil }
    }
    let preedit = output.preedit.segment.map(\.value).joined()
    guard Int(output.preedit.cursor) == preedit.unicodeScalars.count else { return nil }
    return preedit
  }

  /// Whether `context` ends with an English word and a space: the next word is rather English too.
  static func endsWithEnglishAndSpace(_ context: String) -> Bool {
    guard context.last == " ", let before = context.dropLast().last else { return false }
    return before.isASCII && (before.isLetter || before.isNumber)
  }

  /// Follows the composition of `sessionID` after a command: reads its keys, or learns from it when it ended with
  /// a result. True if the composition is shown as Japanese and English.
  private func trackMixed(sessionID: UInt64, output: Output, keys: String?) -> Bool {
    let (settings, previous, context): (AIConversionSettings, MixedSession?, String) = state.withLock { s in
      let session = s.sessions[sessionID] ?? SessionState()
      return (s.settings, session.mixed, Self.suffix(session.surrounding + session.committed))
    }
    guard settings.enabled, settings.liveConversion, settings.mixedInput, mixed.isReady else {
      if previous != nil { state.withLock { $0.sessions[sessionID]?.mixed = nil } }
      return false
    }
    guard output.hasPreedit, !output.preedit.segment.isEmpty else {
      guard let previous else { return false }
      let committed = output.hasResult && !output.result.value.isEmpty
      state.withLock { s in
        s.sessions[sessionID]?.mixed = nil
        s.sessions[sessionID]?.endedMixed = committed ? nil : previous
      }
      // committed by Mozc (the kana, a conversion, a suggestion)
      if committed { learnMixed(previous) }
      return false
    }
    if output.hasStatus, output.status.mode != .hiragana || output.status.comebackMode != .hiragana {
      // a capital letter switched to the alphanumeric mode: the rest of the composition is typed as it is
      if previous != nil { state.withLock { $0.sessions[sessionID]?.mixed = nil } }
      return false
    }
    // a conversion or a prediction of the composition: what was read stays for its commit
    guard let keys, !keys.isEmpty, let preedit = Self.plainPreedit(output) else { return false }
    var session = previous ?? MixedSession()
    if session.keys != keys {
      session.keys = keys
      session.settled = false
      session.final = false
      session.choice = session.choice.valid(for: keys)
    }
    if previous == nil {
      session.context = context
      session.afterEnglish = Self.endsWithEnglishAndSpace(context)
    }
    session.preedit = preedit
    readMixed(&session, settings)
    storeMixed(session, sessionID: sessionID, before: previous?.waiting)
    return session.reading != nil
  }

  /// Reads the keys of `session` and converts what is ready.
  private func readMixed(_ session: inout MixedSession, _ settings: AIConversionSettings) {
    session.reading = mixed.read(
      session.keys, preedit: session.preedit, settled: session.settled, typing: !session.final,
      afterEnglish: session.afterEnglish, choice: session.choice)
    session.settles =
      !session.settled
      && mixed.read(
        session.keys, preedit: session.preedit, settled: true, afterEnglish: session.afterEnglish,
        choice: session.choice) != session.reading
    resolveMixed(&session, settings)
  }

  /// The texts of the parts of `session`'s reading: the English words as typed, the Japanese parts converted (the
  /// AI's own top, each with the text before it as its left context). `waiting` is the first part whose conversion
  /// is not there; it and the parts after it are shown as kana (the part typed last: its last conversion and the
  /// kana typed since).
  private func resolveMixed(_ session: inout MixedSession, _ settings: AIConversionSettings) {
    session.waiting = nil
    session.shown = []
    guard let reading = session.reading else { return }
    let forms = CharacterFormManager.getCharacterFormManager()
    var context = session.context
    var converted = true
    for (index, run) in reading.runs.enumerated() {
      var text = run.text
      if !run.english {
        // as the composition shows it (letters that are no kana: ｓ)
        let kana = forms.convertPreeditString(run.text)
        text = kana
        if !kana.unicodeScalars.contains(where: { (0x3041...0x3096).contains($0.value) }) {
          // symbols and digits only: no conversion
        } else if !converted {
          // after a part that is not converted yet: its context is not known
        } else if let known = session.texts[context + "\u{0}" + kana] {
          text = known
        } else if augmenter.isReady,
          let raw = augmenter.readyResult(reading: kana, context: context, maxResults: settings.candidateCount),
          let top = correctedTop(reading: kana, context: context, settings: settings)
            ?? candidateTexts(raw, key: kana, settings: settings).texts.first
        {
          text = top
          if index + 1 < reading.runs.count {
            session.texts[context + "\u{0}" + kana] = top
          } else {
            session.last = (context, kana, top)
          }
        } else {
          session.waiting = (kana, context)
          converted = false
          if let last = session.last, last.context == context, kana.hasPrefix(last.reading) {
            text = last.text + kana.dropFirst(last.reading.count)
          }
        }
      }
      session.shown.append(text)
      context = Self.suffix(context + text)
    }
  }

  /// Keeps `session` and starts the conversion of the part it waits for, unless that was started before.
  private func storeMixed(
    _ session: MixedSession, sessionID: UInt64? = nil, before: (reading: String, context: String)?
  ) {
    state.withLock { s in s.sessions[sessionID ?? s.activeSession]?.mixed = session }
    if let waiting = session.waiting, augmenter.isReady,
      waiting.reading != before?.reading || waiting.context != before?.context
    {
      augmenter.prepare(reading: waiting.reading, context: waiting.context)
    }
  }

  private func activeMixed() -> (session: MixedSession, settings: AIConversionSettings)? {
    state.withLock { s in
      guard s.settings.enabled, s.settings.liveConversion, s.settings.mixedInput,
        let session = s.sessions[s.activeSession]?.mixed
      else { return nil }
      return (session, s.settings)
    }
  }

  /// The live conversion of a composition read as Japanese and English; nil if the composition in `output` is
  /// not one (it is shown as usual).
  private func mixedLiveText(for output: Output) -> MixedLive? {
    guard let preedit = Self.plainPreedit(output), let active = activeMixed(), active.session.preedit == preedit,
      let reading = active.session.reading
    else { return nil }
    var session = active.session
    resolveMixed(&session, active.settings)
    storeMixed(session, before: active.session.waiting)
    let text = session.shown.joined() + reading.pending
    return text == preedit ? .preedit : .text(text)
  }

  /// Whether the active session's composition is shown as Japanese and English (no suggestions of its kana).
  public var isMixedShown: Bool {
    state.withLock { $0.sessions[$0.activeSession]?.mixed?.reading != nil }
  }

  /// Whether a typing pause would change how the active session's composition is read (`settleMixed`).
  public var mixedSettles: Bool {
    state.withLock { $0.sessions[$0.activeSession]?.mixed?.settles == true }
  }

  /// The user paused or (`final`) commits: the last word of the active session's composition is read as it is
  /// typed, not as kana still being typed. True if the reading changed.
  @discardableResult
  public func settleMixed(final: Bool) -> Bool {
    guard let active = activeMixed(), !active.session.settled || (final && !active.session.final) else {
      return false
    }
    var session = active.session
    session.settled = true
    session.final = session.final || final
    readMixed(&session, active.settings)
    storeMixed(session, before: active.session.waiting)
    return session.reading != active.session.reading
  }

  /// The key that changes the reading: the next of the other readings of the active session's composition
  /// (`MixedInput.alternatives`), after the last one the first again. False if there is no other reading.
  public func cycleMixedReading() -> Bool {
    guard let active = activeMixed(), !active.session.keys.isEmpty else { return false }
    var session = active.session
    if session.cycle?.keys != session.keys { session.cycle = (session.keys, session.choice.valid(for: session.keys)) }
    let alternatives = mixed.alternatives(
      session.keys, base: session.cycle?.base ?? MixedInput.Choice(), afterEnglish: session.afterEnglish)
    guard alternatives.count > 1 else { return false }
    let index = alternatives.firstIndex(of: session.choice.valid(for: session.keys)) ?? 0
    session.choice = alternatives[(index + 1) % alternatives.count]
    session.settled = true
    readMixed(&session, active.settings)
    storeMixed(session, before: active.session.waiting)
    return true
  }

  /// What the space key does on the active session's composition; nil: it is Mozc's key (the composition is
  /// Japanese only).
  public func mixedSpace() -> MixedSpace? {
    settleMixed(final: true)
    guard let active = activeMixed(), let reading = active.session.reading else { return nil }
    var session = active.session
    resolveMixed(&session, active.settings)
    storeMixed(session, before: active.session.waiting)
    if reading.endsInEnglish { return .space(text: session.shown.joined()) }
    guard let lastEnglish = reading.runs.lastIndex(where: \.english) else { return nil }
    return .convert(
      prefix: session.shown[...lastEnglish].joined(),
      keys: reading.runs[(lastEnglish + 1)...].map(\.keys).joined())
  }

  /// The keys of the active session's composition without the last one, if it is shown as ending with an English
  /// word: the backspace key deletes one letter of the word (the controller types these keys again).
  public func mixedBackspaceKeys() -> String? {
    activeMixed()?.session.reading?.keysWithoutLast
  }

  /// The controller types keys of a composition again (`mixedBackspaceKeys`, `MixedSpace.convert`): between
  /// `true` and `false` only a result is noted, the composition is read after the next key.
  public func setMixedReplay(_ replaying: Bool) {
    mixedReplay.withLock { $0 = replaying }
  }

  /// A composition was committed: how its kana were spelled is counted, and a reading the user changed is
  /// learned. Nothing where Mozc learns nothing.
  private func learnMixed(_ session: MixedSession) {
    let config = ConfigHandler.getCopiedConfig()
    guard !config.incognitoMode, config.historyLearningLevel == .defaultHistory else { return }
    if let reading = session.reading {
      for run in reading.runs where !run.english { mixed.noteTyped(run.keys) }
    } else {
      mixed.noteTyped(session.keys)
    }
    if !session.choice.isEmpty {
      mixed.learn(keys: session.keys, choice: session.choice, afterEnglish: session.afterEnglish)
    }
  }

  // MARK: - Learning from corrections (`AIChoiceMemory`)

  /// Where Mozc learns nothing (incognito mode, history learning off, requests without the user history), nothing
  /// is remembered either. (In a password field the session commits the composition without converting it.)
  static func mayLearn(_ request: ConversionRequest) -> Bool {
    !request.incognitoMode() && request.options().enableUserHistoryForConversion
      && request.config().historyLearningLevel == .defaultHistory
  }

  /// A commit: compared with the conversion shown for the same reading. Segments the user changed are corrections;
  /// they count at once and are weighed with the model's scores as soon as those are there. (Not learned: several
  /// words committed as kana at once.)
  private func learnChoices(_ request: ConversionRequest, committed: [AIConversionMerger.Piece]) {
    let (settings, shown): (AIConversionSettings, ShownConversion?) = state.withLock { s in
      let shown = s.sessions[s.activeSession]?.shown
      s.sessions[s.activeSession]?.shown = nil
      s.lastLearned = []
      return (s.settings, shown)
    }
    guard settings.enabled, settings.learnChoices, Self.mayLearn(request), let shown,
      committed.map(\.key).joined() == shown.key
    else { return }
    let differences = AIChoiceMemory.differences(shown: shown.pieces, committed: committed)
    guard !differences.isEmpty else {
      choices.noteCommitted(reading: shown.key, text: shown.text)
      return
    }
    guard shown.displayed else { return }
    // The whole composition committed as its kana (ESC back to the kana and Enter, the hiragana or katakana
    // key): what the user typed, not words chosen one by one. A single word is taken as a choice (りんご for
    // 林檎); several at once would make all of them kana from then on.
    if differences.count > 1,
      Japanese.katakanaToHiragana(committed.map(\.value).joined()) == Japanese.katakanaToHiragana(shown.key)
    {
      return
    }
    learn(differences, shown: shown)
  }

  /// `margin`: evaluation only (how much the model is taken to prefer the shown text, instead of its scores).
  private func learn(
    _ differences: [AIChoiceMemory.Difference], shown: ShownConversion, margin: Double? = nil
  ) {
    for difference in differences {
      choices.learn(difference.correction, margin: margin)
    }
    state.withLock { $0.lastLearned = differences.map(\.correction) }
    augmenter.invalidateDictionaryResults()
    if debugLog.isEnabled {
      let words = differences.map { "\($0.correction.reading):\($0.correction.shown)→\($0.correction.chosen)" }
      debugLog.write(
        AIConversionDebugLog.Event(
          source: .learned, reading: shown.reading, context: shown.context, latency: nil,
          texts: differences.map(\.text), shown: shown.text, note: words.joined(separator: " ")))
    }
    guard margin == nil else { return }
    let augmenter = self.augmenter
    let choices = self.choices
    let previous = state.withLock { $0.learning }
    let task = Task.detached {
      await previous?.value
      let scores = await augmenter.scores(
        [shown.text] + differences.map(\.text), reading: shown.reading, context: shown.context)
      guard scores.count == differences.count + 1, let base = scores[0] else { return }
      for (difference, score) in zip(differences, scores.dropFirst()) {
        if let score {
          choices.refine(difference.correction, margin: base - score)
        }
      }
      // results computed meanwhile used the provisional biases
      augmenter.invalidateDictionaryResults()
    }
    state.withLock { $0.learning = task }
  }

  /// Waits until the corrections learned so far have their scores (tests, evaluation).
  public func waitForLearning() async {
    await state.withLock { $0.learning }?.value
  }

  /// The conversion shown last in the active session (tests, evaluation).
  public var shownConversion: ShownConversion? {
    state.withLock { $0.sessions[$0.activeSession]?.shown }
  }

  /// Evaluation: learns as if the conversion shown last in the active session had been corrected to `text` and
  /// committed, with the model's scores. Returns the corrections (none if `text` is what was shown or does not
  /// read as the conversion's key).
  @discardableResult
  public func teach(committedText text: String, margin: Double? = nil) async -> [AIChoiceMemory.Correction] {
    guard let shown = shownConversion else { return [] }
    let differences = AIChoiceMemory.differences(shown: shown.pieces, committedText: text)
    guard !differences.isEmpty else { return [] }
    learn(differences, shown: shown, margin: margin)
    await waitForLearning()
    augmenter.invalidateDictionaryResults()
    return differences.map(\.correction)
  }

  /// The user undid the last commit (Mozc reverts what it learned from it): the corrections learned from it are
  /// taken back too.
  func revertLearning() {
    let corrections = state.withLock { s in
      defer { s.lastLearned = [] }
      return s.lastLearned
    }
    guard !corrections.isEmpty else { return }
    for correction in corrections {
      choices.revert(correction)
    }
    augmenter.invalidateDictionaryResults()
  }

  /// The user deleted a candidate from the history (Mozc forgets it): the words remembered in it go too.
  func candidateDeletedFromHistory(reading: String, text: String) {
    if choices.forget(wordsIn: text, reading: reading) > 0 {
      augmenter.invalidateDictionaryResults()
    }
  }

  /// The user cleared the conversion history: the remembered corrections go with it.
  func userHistoryCleared() {
    choices.clear()
    mixed.clear()
    state.withLock { $0.rejected.removeAll() }
    augmenter.invalidateDictionaryResults()
  }

  /// Called before Mozc finishes (commits) a conversion: an AI text the user replaced is remembered, so that
  /// the AI does not override the user's choice (which Mozc learns) next time.
  func willFinishConversion(_ request: ConversionRequest, _ segments: Segments) {
    var committed: [String: String] = [:]
    var pieces: [AIConversionMerger.Piece] = []
    for i in 0..<segments.conversionSegmentsSize {
      let segment = segments.conversionSegment(i)
      if segment.candidatesSize > 0 {
        let candidate = segment.candidate(0)
        // A suggestion that completes the composition (`suggestions_in_conversion`) replaces no AI text: the
        // reading is another one.
        if !(candidate.key != segment.key && candidate.key.hasPrefix(segment.key)) {
          committed[segment.key] = candidate.value
        }
        // a prediction's key is its whole reading (longer than the segment's when it completes the composition)
        pieces.append(
          AIConversionMerger.Piece(key: candidate.key.isEmpty ? segment.key : candidate.key, value: candidate.value))
      } else {
        pieces.append(AIConversionMerger.Piece(key: segment.key, value: segment.key))
      }
    }
    learnChoices(request, committed: pieces)
    let values = committed
    state.withLock { s in
      guard let pieces = s.aiSegments.removeValue(forKey: s.activeSession), !pieces.isEmpty else { return }
      for piece in pieces {
        guard let value = values[piece.key] else { continue }
        s.rejected.removeAll { $0 == piece }
        if value != piece.value {
          s.rejected.append(piece)
          if s.rejected.count > Self.maxRejected {
            s.rejected.removeFirst(s.rejected.count - Self.maxRejected)
          }
        }
      }
    }
    // Not learned with the mark (see `AIConversionMerger.unmarkAI`).
    AIConversionMerger.unmarkAI(segments)
  }

  // MARK: - Waiting for an AI result in flight (before the conversion key is evaluated)

  /// Keys that start a conversion during composition (Mozc's default keymaps): SPACE and HENKAN without
  /// modifiers.
  static func isConversionKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && (key.specialKey == .space || key.specialKey == .henkan) && key.modifierKeys.isEmpty
      && !key.hasKeyCode
  }

  /// If `key` will convert the active session's composition and the AI result for it is not ready yet, a task
  /// that finishes when the result is ready or the model stalls. The caller awaits it
  /// and then evaluates the key, which picks the result up without waiting. nil: evaluate the key right away.
  public func conversionWait(for key: KeyEvent) -> Task<Void, Never>? {
    guard Self.isConversionKey(key), augmenter.isReady else { return nil }
    let request: (String, String, AIConversionSettings)? = state.withLock { s in
      // Zero in the evaluation CLI means cache-only. Do not queue SPACE or later keys behind a racing timer.
      guard s.settings.enabled, stallLimit > .zero,
        let session = s.sessions[s.activeSession], !session.lastReading.isEmpty
      else { return nil }
      return (session.lastReading, Self.suffix(session.surrounding + session.committed), s.settings)
    }
    guard let (reading, context, settings) = request,
      augmenter.readyResult(reading: reading, context: context, maxResults: settings.candidateCount) == nil
    else { return nil }
    let augmenter = self.augmenter
    let start = ContinuousClock.now
    let deadline = start + stallLimit
    return Task.detached { [weak self] in
      // The first of: the result (or its error), the timeout. On timeout the conversion is cancelled but not
      // awaited (it stops at its next decode step; a long prefill cannot be interrupted).
      enum Event {
        case done(String?)
        case timeout
      }
      let (events, sink) = AsyncStream<Event>.makeStream()
      let work = Task.detached {
        do {
          // Again if the dictionary changed right after the result was there: it was dropped.
          for _ in 0..<3 {
            _ = try await augmenter.convert(reading: reading, context: context, maxResults: settings.candidateCount)
            if augmenter.readyResult(reading: reading, context: context, maxResults: 1) != nil { break }
          }
          sink.yield(.done(nil))
        } catch {
          sink.yield(.done("\(error)"))
        }
      }
      let timer = Task.detached {
        try? await Task.sleep(until: deadline, clock: .continuous)
        sink.yield(.timeout)
      }
      var error: String?
      for await event in events {
        if case .done(let e) = event {
          error = e
        } else {
          work.cancel()
        }
        break
      }
      timer.cancel()
      sink.finish()
      let record = WaitRecord(reading: reading, context: context, waited: ContinuousClock.now - start, error: error)
      self?.state.withLock { $0.lastWait = record }
    }
  }

  /// Sends `key` through `client`, awaiting the AI result first if `key` is a conversion key whose result is
  /// still in flight (in-process clients: evaluation, self test, tests; the input controller queues keys itself).
  @MainActor
  public func sendKey(_ key: KeyEvent, context: Context? = nil, via client: any GenmaiClientProtocol) async -> Output? {
    if let wait = conversionWait(for: key) {
      await wait.value
    }
    return client.sendKey(key, context: context)
  }
}

// MARK: - Engine / converter decorators

/// Forwards every `EngineInterface` call to the Mozc engine; session converters get the AI hook.
public final class AugmentedEngine: EngineInterface {
  public let base: any EngineInterface
  private let converterProvider: () -> any ConverterInterface
  public let hook: AIConversionHook

  /// `engine`: the Mozc engine. Its converter is wrapped in `AugmentingConverter` for every new session.
  public init(_ engine: Engine, hook: AIConversionHook) {
    base = engine
    converterProvider = { engine.getConverter() }
    self.hook = hook
    if let dataManager = engine.getDataManager() {
      hook.attachReadingCheckData(
        dataManager, userDictionary: engine.getUserDictionary(), history: engine.getUserHistoryStorage())
    }
  }

  public func createEngineConverter() -> any EngineConverterInterface {
    EngineConverter(AugmentingConverter(converterProvider(), hook: hook))
  }

  public func getDataVersion() -> String { base.getDataVersion() }
  public func reload() -> Bool {
    hook.dictionaryChanged()
    return base.reload()
  }
  public func sync() -> Bool { base.sync() }
  public func wait() async -> Bool { await base.wait() }
  public func reloadAndWait() async -> Bool {
    let reloaded = await base.reloadAndWait()
    hook.dictionaryChanged()
    return reloaded
  }
  public func clearUserHistory() -> Bool {
    defer {
      hook.userHistoryCleared()
      hook.dictionaryChanged()
    }
    return base.clearUserHistory()
  }
  public func clearUserPrediction() -> Bool {
    defer { hook.dictionaryChanged() }
    return base.clearUserPrediction()
  }
  public func addUserHistory(_ key: String, _ value: String) -> Bool { base.addUserHistory(key, value) }
  public func getPosList() -> [String] { base.getPosList() }
  public func maybeReloadEngine(_ response: inout Genmai_EngineReloadResponse) -> Bool {
    base.maybeReloadEngine(&response)
  }
  public func clearOldSupplementalModels() { base.clearOldSupplementalModels() }
  public func sendEngineReloadRequest(_ request: Genmai_EngineReloadRequest) -> Bool {
    base.sendEngineReloadRequest(request)
  }
  public func sendSupplementalModelReloadRequest(_ request: Genmai_EngineReloadRequest) -> Bool {
    base.sendSupplementalModelReloadRequest(request)
  }
}

/// Mozc's converter plus the AI hook on `startConversion` (conversion key) and `startPrediction` (suggestion).
public final class AugmentingConverter: ConverterInterface {
  public let base: any ConverterInterface
  let hook: AIConversionHook

  public init(_ base: any ConverterInterface, hook: AIConversionHook) {
    self.base = base
    self.hook = hook
  }

  public func startConversion(_ request: ConversionRequest, _ segments: Segments) -> Bool {
    guard base.startConversion(request, segments) else {
      return false
    }
    hook.augmentConversion(request, segments, base)
    return true
  }

  public func startReverseConversion(_ segments: Segments, _ key: String) -> Bool {
    base.startReverseConversion(segments, key)
  }
  public func startPrediction(_ request: ConversionRequest, _ segments: Segments) -> Bool {
    let result = base.startPrediction(request, segments)
    if result {
      hook.augmentSuggestion(request, segments, base)
    }
    return result
  }
  public func startPredictionWithPreviousSuggestion(
    _ request: ConversionRequest, _ previousSegment: Segment, _ segments: Segments
  ) -> Bool {
    let result = base.startPredictionWithPreviousSuggestion(request, previousSegment, segments)
    if result {
      hook.augmentSuggestion(request, segments, base)
    }
    return result
  }
  public func prependCandidates(_ request: ConversionRequest, _ segment: Segment, _ segments: Segments) {
    base.prependCandidates(request, segment, segments)
  }
  public func finishConversion(_ request: ConversionRequest, _ segments: Segments) {
    hook.willFinishConversion(request, segments)
    base.finishConversion(request, segments)
    hook.didFinishConversion()
  }
  public func cancelConversion(_ segments: Segments) { base.cancelConversion(segments) }
  public func resetConversion(_ segments: Segments) { base.resetConversion(segments) }
  public func revertConversion(_ segments: Segments) {
    // as Mozc: only the commit made last, and only once
    let undone = segments.revertId != 0
    base.revertConversion(segments)
    if undone {
      hook.revertLearning()
    }
  }
  public func deleteCandidateFromHistory(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int)
    -> Bool
  {
    let candidate = segments.segment(segmentIndex).candidate(candidateIndex)
    hook.candidateDeletedFromHistory(reading: candidate.key, text: candidate.value)
    return base.deleteCandidateFromHistory(segments, segmentIndex, candidateIndex)
  }
  public func reconstructHistory(_ segments: Segments, _ precedingText: String) -> Bool {
    base.reconstructHistory(segments, precedingText)
  }
  public func commitSegmentValue(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int) -> Bool {
    base.commitSegmentValue(segments, segmentIndex, candidateIndex)
  }
  public func commitPartialSuggestionSegmentValue(
    _ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int, _ currentSegmentKey: String,
    _ newSegmentKey: String
  ) -> Bool {
    base.commitPartialSuggestionSegmentValue(
      segments, segmentIndex, candidateIndex, currentSegmentKey, newSegmentKey)
  }
  public func focusSegmentValue(_ segments: Segments, _ segmentIndex: Int, _ candidateIndex: Int) -> Bool {
    base.focusSegmentValue(segments, segmentIndex, candidateIndex)
  }
  public func commitSegments(_ segments: Segments, _ candidateIndex: [Int]) -> Bool {
    base.commitSegments(segments, candidateIndex)
  }
  public func resizeSegment(
    _ segments: Segments, _ request: ConversionRequest, _ segmentIndex: Int, _ offsetLength: Int
  ) -> Bool {
    base.resizeSegment(segments, request, segmentIndex, offsetLength)
  }
  public func resizeSegments(
    _ segments: Segments, _ request: ConversionRequest, _ startSegmentIndex: Int, _ newSizeArray: [UInt8]
  ) -> Bool {
    base.resizeSegments(segments, request, startSegmentIndex, newSizeArray)
  }
  public func commitContext(_ request: ConversionRequest) { base.commitContext(request) }
}
