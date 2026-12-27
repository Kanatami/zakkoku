// Not in Mozc: Japanese and English typed without switching the input source (setting `mixed_input`, default off).
//
// The keys of a composition (dockerdeugokasu) are read by `MixedInputLattice` as English words and Japanese
// readings; `AIConversionHook` shows the English words as typed and the Japanese parts converted (dockerで動かす).
// This file is what the IME adds to the lattice:
//
// - the data: the English words (`Data/mixed/english_words.tsv`, in the app bundle `english_words.tsv`), the romaji
//   table of the engine and the dictionary scorer of the AI conversion;
// - what is shown: a reading counts only if `MixedInputLattice.isConfident`, and while the user types on, the last
//   word is no English word if its keys can be kana (`settled`);
// - the other readings the user can change to with one key (`alternatives`), and what is learned when they commit
//   one: the cost of the words as English (`learn`) and how the user spells each kana (`noteTyped`).
//
// Of the typed text only the words the user changed and the counts of the spellings are stored
// (`<profile>/mixed_input.json`). Measured values: Tools/mixed-eval/README.md.

import Foundation
import GenmaiBase
import GenmaiCore
import Synchronization

public final class MixedInput: Sendable {
  public enum Storage: Sendable {
    /// `<user profile>/mixed_input.json` (of the user profile directory in effect where this is made).
    case profile
    case file(URL)
    /// Not saved (tests, evaluation).
    case memory
  }

  public static let fileName = "mixed_input.json"
  /// The file name of the English words in an app bundle's resources.
  public static let bundleResourceName = "english_words.tsv"
  /// The environment variable that overrides `defaultWordsPath`.
  public static let wordsFileEnvironmentVariable = "GENMAI_ENGLISH_WORDS"

  /// `Data/mixed/english_words.tsv` at the repository root (located from this source file).
  public static let repositoryWordsPath: String = {
    var url = URL(fileURLWithPath: #filePath)
    // Sources/GenmaiClient/AIConversion/MixedInput.swift -> repository root
    for _ in 0..<4 { url.deleteLastPathComponent() }
    return url.appendingPathComponent("Data/mixed/english_words.tsv").path
  }()

  /// The English words: `$GENMAI_ENGLISH_WORDS` if set, otherwise the file in the app bundle (as
  /// `OssDataManager.bundleDataPath` finds the data set), otherwise `repositoryWordsPath`.
  public static var defaultWordsPath: String {
    if let path = ProcessInfo.processInfo.environment[wordsFileEnvironmentVariable], !path.isEmpty { return path }
    let bundle = Bundle.main
    var candidates: [URL] = []
    if let resources = bundle.resourceURL { candidates.append(resources.appendingPathComponent(bundleResourceName)) }
    if bundle.bundleURL.pathExtension == "app" {
      candidates.append(bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(bundleResourceName))
    }
    return candidates.first { FileManager.default.fileExists(atPath: $0.path) }?.path ?? repositoryWordsPath
  }

  /// An English word at a place of the keys.
  public struct Word: Sendable, Hashable {
    public var range: Range<Int>
    public var keys: String
  }

  /// What the user changed with the key that changes the reading: the keys they want read as Japanese (no English
  /// word in them) and the English words they want.
  public struct Choice: Sendable, Equatable {
    public var japanese: [Word] = []
    public var english: [Word] = []

    public init(japanese: [Word] = [], english: [Word] = []) {
      self.japanese = japanese
      self.english = english
    }

    public var isEmpty: Bool { japanese.isEmpty && english.isEmpty }

    /// The choice for `keys`: without the words that are no longer at their place (deleted, typed over).
    func valid(for keys: String) -> Choice {
      let k = Array(keys)
      func holds(_ word: Word) -> Bool {
        word.range.upperBound <= k.count && String(k[word.range]) == word.keys
      }
      return Choice(japanese: japanese.filter(holds), english: english.filter(holds))
    }

    /// Every place of an English word that has a key of `japanese`.
    func banned(count: Int) -> Set<Range<Int>> {
      var result: Set<Range<Int>> = []
      for word in japanese {
        for start in 0..<min(word.range.upperBound, count) {
          for end in max(start, word.range.lowerBound) + 1...count { result.insert(start..<end) }
        }
      }
      return result
    }
  }

  /// A part of a reading that is converted or shown as one piece.
  public struct Run: Sendable, Equatable {
    public var english: Bool
    /// English: the keys as typed, with the symbols and digits that belong to the words (main.swift). Japanese:
    /// the reading; its symbols in the form of the preedit, letters that are no kana as typed.
    public var text: String
    /// The keys of the part (with those of a kana still being typed at its end).
    public var keys: String
  }

  /// The keys of a composition read as English words and Japanese parts.
  public struct Reading: Sendable, Equatable {
    public var keys: String
    public var spans: [MixedInputLattice.Span]
    public var runs: [Run]
    /// Keys at the end that are the beginning of a kana; shown as they are.
    public var pending: String

    /// One letter per key: E, J or P (a symbol).
    public var labels: String { MixedInput.labels(spans) }

    public var endsInEnglish: Bool { pending.isEmpty && runs.last?.english == true }

    /// The keys without the last one, if the reading ends with an English word: what the backspace key leaves
    /// (the composer deletes a kana, which may be two keys of the word).
    public var keysWithoutLast: String? { endsInEnglish && keys.count > 1 ? String(keys.dropLast()) : nil }
  }

  struct Memory: Codable, Equatable {
    /// Added to the cost of a word as English (lowercase): what the user's changes taught.
    var bias: [String: Int] = [:]
    /// How often the user typed each spelling of the romaji table.
    var style: [String: Int] = [:]
  }

  private struct State {
    var lattice: MixedInputLattice?
    var memory = Memory()
    var saveTask: Task<Void, Never>?
  }

  private let state = Mutex(State())
  /// The file; nil: not saved.
  private let url: URL?

  /// One change of a word's cost per round of `learn`, at most `learnRounds` rounds, and the largest bias.
  static let learnStep = 250
  static let learnRounds = 40
  static let maxBias = 20000
  /// The counts of the spellings are halved when one of them reaches this.
  static let maxStyleCount = 5000
  static let saveDelay: Duration = .seconds(2)
  /// At most this many other readings are offered.
  static let maxAlternatives = 3

  public init(storage: Storage = .profile) {
    switch storage {
    case .memory: url = nil
    case .file(let url): self.url = url
    case .profile:
      url = URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory).appending(
        path: Self.fileName)
    }
    if let url, let data = try? Data(contentsOf: url) {
      do {
        let memory = try JSONDecoder().decode(Memory.self, from: data)
        state.withLock { $0.memory = memory }
      } catch {
        GenmaiLog.warning("Ignoring unreadable \(url.path): \(error)")
      }
    }
  }

  // MARK: - Data

  public var isReady: Bool { state.withLock { $0.lattice != nil } }

  /// Builds the lattice on `scorer` (the dictionary of the AI conversion) with the English words at `wordsPath`
  /// and the engine's romaji table. Called again when the dictionary was loaded again. False without the data.
  @discardableResult
  public func attach(scorer: AIDictionaryScorer, wordsPath: String = MixedInput.defaultWordsPath) -> Bool {
    guard let words = try? String(contentsOfFile: wordsPath, encoding: .utf8) else {
      GenmaiLog.warning("Mixed input unavailable: cannot read \(wordsPath)")
      return false
    }
    guard let stream = ConfigFileStream.legacyOpen("system://romanji-hiragana.tsv") else {
      GenmaiLog.warning("Mixed input unavailable: no romaji table")
      return false
    }
    var lines: [String] = []
    while let line = stream.getline() { lines.append(line) }
    attach(scorer: scorer, words: words, romaji: lines.joined(separator: "\n"))
    return true
  }

  /// The same with the data given (tests).
  public func attach(scorer: AIDictionaryScorer, words: String, romaji: String) {
    // the spellings of the words themselves teach what an English word looks like
    let spellings = words.split(whereSeparator: \.isNewline).compactMap { line -> Substring? in
      line.hasPrefix("#") ? nil : line.split(separator: "\t").first
    }.joined(separator: "\n")
    var lattice = MixedInputLattice(
      scorer: scorer, table: RomajiTable(tsv: romaji),
      english: EnglishWordModel(frequencies: words, spellings: spellings))
    lattice.tuning.afterSpaceBonus = 1500
    state.withLock { s in
      lattice.tuning.bias = s.memory.bias
      lattice.table.learnStyle(s.memory.style)
      s.lattice = lattice
    }
  }

  /// The lattice as it reads now (evaluation, tests).
  public var lattice: MixedInputLattice? { state.withLock { $0.lattice } }

  // MARK: - Reading

  static func labels(_ spans: [MixedInputLattice.Span]) -> String {
    spans.map { String(repeating: $0.symbol ? "P" : $0.english ? "E" : "J", count: $0.keys.count) }.joined()
  }

  private static func segment(
    _ lattice: MixedInputLattice, _ keys: String, _ choice: Choice, settled: Bool, typing: Bool = true,
    afterEnglish: Bool
  ) -> (spans: [MixedInputLattice.Span], cost: Int?) {
    lattice.segment(
      keys, banned: choice.banned(count: keys.count), required: choice.english.map(\.range), typing: typing,
      settled: settled, afterEnglish: afterEnglish)
  }

  /// The characters of `preedit` for the keys that are no letters (、 for , and ３ for 3), by key offset; nil if
  /// `preedit` is not what the romaji table makes of `keys` (another table, kana input, a cursor moved back).
  static func symbols(keys: [Character], preedit: [Character], table: RomajiTable) -> [Int: Character]? {
    func halfWidth(_ c: Character) -> Character {
      guard let v = c.unicodeScalars.first?.value, (0xFF01...0xFF5E).contains(v), let s = Unicode.Scalar(v - 0xFEE0)
      else { return c }
      return Character(s)
    }
    var result: [Int: Character] = [:]
    var p = 0
    var q = 0
    while p < keys.count {
      let key = keys[p]
      guard key.isASCII else { return nil }
      if key.isLetter || key == "-" {
        guard !key.isUppercase else { return nil }
        if let mora = table.mora(at: p, in: keys) {
          let kana = Array(mora.kana)
          guard q + kana.count <= preedit.count else { return nil }
          let shown = Array(preedit[q..<q + kana.count])
          // a single n at the end is still n in the preedit (ん when the next key or the conversion comes)
          let lastN = kana == ["ん"] && mora.length == 1 && p + 1 == keys.count && halfWidth(shown[0]) == "n"
          guard shown == kana || lastN else { return nil }
          p += mora.length
          q += kana.count
          continue
        }
        guard q < preedit.count, halfWidth(preedit[q]) == key else { return nil }
      } else {
        guard q < preedit.count else { return nil }
        result[p] = preedit[q]
      }
      p += 1
      q += 1
    }
    return q == preedit.count ? result : nil
  }

  /// `keys` (the keys of a composition whose preedit is `preedit`) as English words and Japanese parts; nil if
  /// there is no English word worth showing, or the keys are not what gave the preedit.
  ///
  /// `settled`: the user paused or commits (see `MixedInputLattice.segment`). `typing`: letters at the end may be
  /// the beginning of a kana (false when the composition is committed). `afterEnglish`: the text before the
  /// composition ends with an English word and a space.
  public func read(
    _ keys: String, preedit: String, settled: Bool, typing: Bool = true, afterEnglish: Bool = false,
    choice: Choice = Choice()
  ) -> Reading? {
    guard !keys.isEmpty, let lattice = self.lattice else { return nil }
    let k = Array(keys)
    guard k.contains(where: { $0.isLetter }),
      let symbols = Self.symbols(keys: k, preedit: Array(preedit), table: lattice.table)
    else { return nil }
    let choice = choice.valid(for: keys)
    let (spans, cost) = Self.segment(
      lattice, keys, choice, settled: settled, typing: typing, afterEnglish: afterEnglish)
    guard cost != nil, spans.contains(where: { $0.english && !$0.symbol }) else { return nil }
    guard !choice.english.isEmpty || lattice.isConfident(spans) else { return nil }
    let typed = Self.typedSymbols(keys: k, spans: spans)
    var runs: [Run] = []
    func append(english: Bool, text: String, keys: String) {
      if let last = runs.indices.last, runs[last].english == english {
        runs[last].text += text
        runs[last].keys += keys
      } else {
        runs.append(Run(english: english, text: text, keys: keys))
      }
    }
    var offset = 0
    for span in spans {
      if span.symbol {
        for (i, key) in span.keys.enumerated() {
          let position = offset + i
          let english = typed[position]
          append(english: english, text: String(english ? key : symbols[position] ?? key), keys: String(key))
        }
      } else if span.english {
        append(english: true, text: span.keys, keys: span.keys)
      } else {
        append(english: false, text: span.kana, keys: span.keys)
      }
      offset += span.keys.count
    }
    var pending = spans.last?.pending ?? ""
    // a single n at the end is ん when the composition is converted or committed
    if pending == "n", let last = runs.indices.last, !runs[last].english, runs[last].text.count > 0 {
      runs[last].text += "ん"
      pending = ""
    }
    return Reading(keys: keys, spans: spans, runs: runs, pending: pending)
  }

  /// Punctuation and brackets: next to Japanese they have the form of the preedit (、。「」), other symbols and
  /// digits next to an English word are shown as typed (main.swift, /usr/local, python3).
  private static let punctuation: Set<Character> = [",", ".", "!", "?", "(", ")", "[", "]", "{", "}"]
  private static let brackets: [Character: Character] = ["(": ")", "[": "]", "{": "}"]

  /// For every key, whether it is a symbol shown as typed: one of a run of symbols that touches an English word,
  /// without the punctuation at the side of the run that does not touch one. A closing bracket has the form of its
  /// opening one.
  static func typedSymbols(keys: [Character], spans: [MixedInputLattice.Span]) -> [Bool] {
    var english = [Bool](repeating: false, count: keys.count)
    var symbol = english
    var offset = 0
    for span in spans {
      for i in offset..<min(offset + span.keys.count, keys.count) {
        if span.symbol { symbol[i] = true } else if span.english { english[i] = true }
      }
      offset += span.keys.count
    }
    var typed = [Bool](repeating: false, count: keys.count)
    var start = 0
    while start < keys.count {
      guard symbol[start] else {
        start += 1
        continue
      }
      var end = start
      while end < keys.count, symbol[end] { end += 1 }
      let left = start > 0 && english[start - 1]
      let right = end < keys.count && english[end]
      if left || right {
        var a = start
        var b = end
        if !left { while a < b, punctuation.contains(keys[a]) { a += 1 } }
        if !right { while b > a, punctuation.contains(keys[b - 1]) { b -= 1 } }
        for i in a..<b { typed[i] = true }
      }
      start = end
    }
    var open: [(close: Character, typed: Bool)] = []
    for i in keys.indices where symbol[i] {
      if let close = brackets[keys[i]] {
        open.append((close, typed[i]))
      } else if let last = open.last, last.close == keys[i] {
        typed[i] = last.typed
        open.removeLast()
      }
    }
    return typed
  }

  private static func englishRanges(_ spans: [MixedInputLattice.Span]) -> [Range<Int>] {
    var position = 0
    var result: [Range<Int>] = []
    for span in spans {
      if span.english && !span.symbol { result.append(position..<position + span.keys.count) }
      position += span.keys.count
    }
    return result
  }

  /// The known English words in `keys` (at least three letters) and its runs of letters as a whole, the longest
  /// first: what the user may have meant as English although the keys read as kana (token: とけん).
  private static func possibleWords(_ keys: [Character], _ lattice: MixedInputLattice) -> [Range<Int>] {
    var result: [Range<Int>] = []
    var start = 0
    while start < keys.count {
      guard keys[start].isLetter else {
        start += 1
        continue
      }
      var end = start
      while end < keys.count, keys[end].isLetter || keys[end] == "-" { end += 1 }
      if end - start >= 2 { result.append(start..<end) }
      for i in start..<end {
        for j in stride(from: min(end, i + maxWordLength), to: i + 2, by: -1) where i > start || j < end {
          if lattice.isKnown(String(keys[i..<j]).lowercased()) { result.append(i..<j) }
        }
      }
      start = end
    }
    return Array(result.sorted { $0.count > $1.count }.prefix(maxPossibleWords))
  }

  static let maxWordLength = 24
  static let maxPossibleWords = 48

  /// The readings the key that changes the reading goes through: first the one with `base` (what the user chose
  /// before in this composition), then those with one more change: one of its English words as Japanese, or as
  /// English a word that a reading with cheaper English has or that is a known word. The last English word as
  /// Japanese comes first (the key is pressed right after the word that was read wrong), the others the cheapest
  /// first.
  public func alternatives(_ keys: String, base: Choice = Choice(), afterEnglish: Bool = false) -> [Choice] {
    let base = base.valid(for: keys)
    guard let lattice = self.lattice else { return [base] }
    let k = Array(keys)
    func word(_ range: Range<Int>) -> Word { Word(range: range, keys: String(k[range])) }
    let best = Self.segment(lattice, keys, base, settled: true, afterEnglish: afterEnglish)
    guard best.cost != nil else { return [base] }
    // what is shown with `base`: unknown letters among kana are no English
    let shown = !base.english.isEmpty || lattice.isConfident(best.spans)
    let mine = Self.englishRanges(best.spans)
    var liberal = lattice
    liberal.tuning.offset -= 2500
    liberal.tuning.japaneseFirstLength = 1
    liberal.tuning.minZipf = -100
    let others = Self.englishRanges(
      Self.segment(liberal, keys, base, settled: true, afterEnglish: afterEnglish).spans
    ).filter { !mine.contains($0) }
    var seen: Set<String> = [
      shown ? Self.labels(best.spans) : String(Self.labels(best.spans).map { $0 == "E" ? "J" : $0 })
    ]
    var found: [(choice: Choice, cost: Int)] = []
    func add(_ choice: Choice, first: Bool = false) {
      let result = Self.segment(lattice, keys, choice, settled: true, afterEnglish: afterEnglish)
      guard let cost = result.cost, seen.insert(Self.labels(result.spans)).inserted else { return }
      found.append((choice, first ? Int.min : cost))
    }
    func with(english range: Range<Int>) -> Choice {
      var choice = base
      choice.english.append(word(range))
      return choice
    }
    for range in mine {
      if shown {
        // a word the user asked for stays
        guard !base.english.contains(where: { $0.range == range }) else { continue }
        var choice = base
        choice.japanese.append(word(range))
        add(choice, first: range == mine.last)
      } else {
        add(with(english: range))
      }
    }
    for range in others { add(with(english: range)) }
    for range in Self.possibleWords(k, lattice) where !mine.contains(range) { add(with(english: range)) }
    return [base] + found.sorted { $0.cost < $1.cost }.prefix(Self.maxAlternatives).map(\.choice)
  }

  // MARK: - Learning

  /// The user committed `keys` read with `choice`: the words they wanted as English get cheaper and those they did
  /// not want more expensive, until the keys are read that way without the choice. Nothing is learned if no cost
  /// of these words gives that reading.
  public func learn(keys: String, choice: Choice, afterEnglish: Bool = false) {
    let choice = choice.valid(for: keys)
    guard !choice.isEmpty, var lattice = self.lattice else { return }
    let gold = Array(Self.labels(Self.segment(lattice, keys, choice, settled: true, afterEnglish: afterEnglish).spans))
    let k = Array(keys.lowercased())
    func move(_ word: String, by step: Int) {
      let value = (lattice.tuning.bias[word] ?? 0) + step
      lattice.tuning.bias[word] = min(max(value, -Self.maxBias), Self.maxBias)
    }
    // a word the user asked for is known from now on (`isConfident`)
    for word in choice.english where (lattice.tuning.bias[word.keys.lowercased()] ?? 0) >= 0 {
      move(word.keys.lowercased(), by: -Self.learnStep)
    }
    var spans = Self.segment(lattice, keys, Choice(), settled: true, afterEnglish: afterEnglish).spans
    for _ in 0..<Self.learnRounds where Array(Self.labels(spans)) != gold {
      let predicted = Array(Self.labels(spans))
      var position = 0
      for span in spans {
        defer { position += span.keys.count }
        if span.english, !span.symbol, gold[position..<position + span.keys.count].contains("J") {
          move(span.keys.lowercased(), by: Self.learnStep)
        }
      }
      var start = 0
      while start < gold.count {
        guard gold[start] == "E" else {
          start += 1
          continue
        }
        var end = start
        while end < gold.count, gold[end] == "E" { end += 1 }
        if predicted[start..<end].contains("J") || (start > 0 && predicted[start - 1] == "E")
          || (end < gold.count && predicted[end] == "E")
        {
          move(String(k[start..<end]), by: -Self.learnStep)
        }
        start = end
      }
      spans = Self.segment(lattice, keys, Choice(), settled: true, afterEnglish: afterEnglish).spans
    }
    guard Array(Self.labels(spans)) == gold else { return }
    let bias = lattice.tuning.bias.filter { $0.value != 0 }
    state.withLock { s in
      s.memory.bias = bias
      s.lattice?.tuning.bias = bias
    }
    scheduleSave()
  }

  /// The user committed kana typed with `keys` (a Japanese part of a composition): its spellings are counted
  /// (`RomajiTable.learnStyle`).
  public func noteTyped(_ keys: String) {
    state.withLock { s in
      guard let lattice = s.lattice else { return }
      let spellings = lattice.table.spellings(Array(keys.lowercased()))
      guard !spellings.isEmpty else { return }
      for spelling in spellings { s.memory.style[spelling, default: 0] += 1 }
      if s.memory.style.values.contains(where: { $0 >= Self.maxStyleCount }) {
        s.memory.style = s.memory.style.mapValues { $0 / 2 }.filter { $0.value > 0 }
      }
      s.lattice?.table.learnStyle(s.memory.style)
    }
    scheduleSave()
  }

  /// Forgets what was learned (the conversion history's "clear").
  public func clear() {
    state.withLock { s in
      s.memory = Memory()
      s.lattice?.tuning.bias = [:]
      s.lattice?.table.learnStyle([:])
    }
    scheduleSave()
  }

  /// The learned cost of `word` as English (tests, diagnostics).
  public func bias(of word: String) -> Int { state.withLock { $0.memory.bias[word] ?? 0 } }

  /// How often `spelling` was counted (tests, diagnostics).
  public func count(of spelling: String) -> Int { state.withLock { $0.memory.style[spelling] ?? 0 } }

  // MARK: - Persistence

  /// Saves `saveDelay` after the last change.
  private func scheduleSave() {
    guard url != nil else { return }
    state.withLock { s in
      s.saveTask?.cancel()
      s.saveTask = Task.detached { [weak self] in
        do { try await Task.sleep(for: Self.saveDelay) } catch { return }
        self?.save()
      }
    }
  }

  /// Writes the file now (also called by tests).
  public func save() {
    guard let url else { return }
    let memory = state.withLock { $0.memory }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    do {
      try encoder.encode(memory).write(to: url, options: .atomic)
    } catch {
      GenmaiLog.warning("Cannot write \(url.path): \(error)")
    }
  }
}
