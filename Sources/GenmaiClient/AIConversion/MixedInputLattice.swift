// Experimental, not in Mozc and not used by the IME: romaji keys typed without switching the input source, read as
// Japanese words and English words in one lattice (`genmai-cli mixed-eval`).
//
// The idea is tugime's (https://github.com/miyaoka/tugime, MIT): every part of the keys is scored as Japanese (the
// dictionary's cost of its kana) and as English (how often the word is written in Latin letters in Japanese text,
// for other spellings a letter trigram), and the cheapest reading of the whole input wins. Here both kinds of words
// are arcs of one Viterbi search with Mozc's connection costs between them (an English word connects as a noun), so
// that the particle after an English word is scored like one after a noun.

import Foundation
import GenmaiCore

/// Mozc's romaji table (`romanji-hiragana.tsv`: input, output, pending input).
public struct RomajiTable: Sendable {
  private var entries: [String: (output: String, pending: Int, cost: Int)] = [:]
  private var maxLength = 1
  /// the beginnings of the entries (k, ky): keys of a kana still being typed
  private var prefixes: Set<String> = []

  public init(tsv: String) {
    for line in tsv.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard fields.count >= 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
      // kana only: the symbols of the table (z/ → ・) are not part of a reading
      guard fields[1].unicodeScalars.allSatisfy({ (0x3041...0x3096).contains($0.value) || $0.value == 0x30FC }) else {
        continue
      }
      entries[String(fields[0])] = (String(fields[1]), fields.count > 2 ? fields[2].count : 0, 0)
      maxLength = max(maxLength, fields[0].count)
      for length in 1..<fields[0].count { prefixes.insert(String(fields[0].prefix(length))) }
    }
  }

  /// How the user spells each kana (the keys of an entry and how often they typed them): a spelling they do not
  /// use for a kana they spell otherwise costs 500 × ln(times of the usual spelling / times of this one), at most
  /// `cap`. Whoever types し as "si" does not mean し by "shi".
  public mutating func learnStyle(_ counts: [String: Int], cap: Int = 3000) {
    var most: [String: Int] = [:]
    for (keys, entry) in entries where entry.pending == 0 {
      most[entry.output] = max(most[entry.output] ?? 0, counts[keys] ?? 0)
    }
    for (keys, entry) in entries where entry.pending == 0 {
      let ratio = Double((most[entry.output] ?? 0) + 1) / Double((counts[keys] ?? 0) + 1)
      entries[keys]?.cost = min(cap, Int(AIDictionaryScorer.costPerNat * log(ratio)))
    }
  }

  /// The kana the keys at `i` give, the number of keys they take (the longest entry, as the composer does) and the
  /// cost of the spelling.
  func mora(at i: Int, in keys: [Character]) -> (length: Int, kana: String, cost: Int)? {
    var length = min(maxLength, keys.count - i)
    while length > 0 {
      if let entry = entries[String(keys[i..<i + length])], length > entry.pending {
        return (length - entry.pending, entry.output, entry.cost)
      }
      length -= 1
    }
    return nil
  }

  /// The entries `keys` are typed with, read as kana from the first key on (letters that give no kana are left
  /// out): what `learnStyle` counts.
  func spellings(_ keys: [Character]) -> [String] {
    var result: [String] = []
    var position = 0
    while position < keys.count {
      var length = min(maxLength, keys.count - position)
      var found = false
      while length > 0 {
        let input = String(keys[position..<position + length])
        if let entry = entries[input], length > entry.pending {
          if entry.pending == 0 { result.append(input) }
          position += length - entry.pending
          found = true
          break
        }
        length -= 1
      }
      if !found { position += 1 }
    }
    return result
  }

  /// Whether `keys` at the end of the input can still become a kana (k, ky, n).
  func isPending(_ keys: some Collection<Character>) -> Bool {
    prefixes.contains(String(keys))
  }

  /// Whether `keys` at the end of the input may be kana being typed: kana in spellings that cost less than `gate`,
  /// then at most the beginning of another one (dear: であ and r).
  func isTypingReadable(_ keys: [Character], gate: Int) -> Bool {
    var position = 0
    var cost = 0
    while position < keys.count {
      if keys.count - position <= 3, isPending(keys[position...]) { break }
      guard let mora = mora(at: position, in: keys) else { return false }
      position += mora.length
      cost += mora.cost
    }
    return cost < gate
  }

  /// The cost of the spellings of `keys` read as kana from the first to the last key, nil if they are not kana.
  func readingCost(_ keys: [Character]) -> Int? {
    var position = 0
    var cost = 0
    while position < keys.count {
      guard let mora = mora(at: position, in: keys) else { return nil }
      position += mora.length
      cost += mora.cost
    }
    return cost
  }
}

/// How likely a spelling is an English word in a Japanese text.
public struct EnglishWordModel: Sendable {
  /// log10 of the occurrences per 10^9 words in Japanese text (wordfreq's "ja" list)
  private var zipf: [String: Double] = [:]
  private static let symbols = 29  // a-z, another character, begin, end
  private var trigram = [Int32](repeating: 0, count: symbols * symbols * symbols)
  private var bigram = [Int32](repeating: 0, count: symbols * symbols)
  private var unigram = [Int32](repeating: 0, count: symbols)
  private var bigramContext = [Int32](repeating: 0, count: symbols * symbols)
  private var unigramContext = [Int32](repeating: 0, count: symbols)
  private var total: Int32 = 0

  /// `frequencies`: lines of word<TAB>zipf; `spellings`: English words, one per line (the letter trigram).
  public init(frequencies: String, spellings: String) {
    for line in frequencies.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t")
      if fields.count == 2, let value = Double(fields[1]) { zipf[fields[0].lowercased()] = value }
    }
    let n = Self.symbols
    for word in spellings.split(whereSeparator: \.isNewline) {
      let s = Self.encode(word.lowercased())
      for i in 2..<s.count {
        let (a, b, c) = (s[i - 2], s[i - 1], s[i])
        trigram[(a * n + b) * n + c] += 1
        bigramContext[a * n + b] += 1
        bigram[b * n + c] += 1
        unigramContext[b] += 1
        unigram[c] += 1
        total += 1
      }
    }
  }

  private static func encode(_ text: String) -> [Int] {
    var result = [27, 27]
    for scalar in text.unicodeScalars {
      result.append((97...122).contains(scalar.value) ? Int(scalar.value) - 97 : 26)
    }
    result.append(28)
    return result
  }

  public func zipf(_ word: String) -> Double? { zipf[word] }

  /// Words the frequency list does not have (names of tools), as frequent as `value`.
  public mutating func add(_ words: some Sequence<String>, zipf value: Double) {
    for word in words where zipf[word] == nil { zipf[word] = value }
  }

  private func probability(_ a: Int, _ b: Int, _ c: Int) -> Double {
    let n = Self.symbols
    func ratio(_ count: Int32, _ context: Int32) -> Double { context == 0 ? 0 : Double(count) / Double(context) }
    return 0.6 * ratio(trigram[(a * n + b) * n + c], bigramContext[a * n + b])
      + 0.3 * ratio(bigram[b * n + c], unigramContext[b]) + 0.09 * ratio(unigram[c], total) + 0.01 / Double(n)
  }

  /// ln of the probability of the letters of `word` as an English spelling.
  func spelling(_ word: String) -> Double {
    let s = Self.encode(word)
    return (2..<s.count).reduce(0.0) { $0 + log(probability(s[$1 - 2], s[$1 - 1], s[$1])) }
  }

  /// ln of the probability of `word` (lowercase): its frequency in Japanese text, or `unknownWeight` (ln) plus its
  /// spelling.
  func logProbability(_ word: String, unknownWeight: Double, unknownScale: Double = 1) -> Double {
    let unknown = unknownWeight + unknownScale * spelling(word)
    guard let value = zipf[word] else { return unknown }
    let known = (value - 9) * log(10)
    let top = max(known, unknown)
    return top + log(exp(known - top) + exp(unknown - top))
  }
}

public struct MixedInputLattice: Sendable {
  public struct Tuning: Sendable {
    /// English costs are -500 × ln(probability) × weight + offset (Mozc's unit).
    public var weight = 1.0
    public var offset = 0
    /// A spelling that is readable as romaji is English only as a word at least this frequent.
    public var minZipf = 2.0
    /// Readable spellings up to this length are never English.
    public var japaneseFirstLength = 2
    public var unknownWeight = -1.0
    public var singleLetterCost = 1500
    /// The cost of a kana no dictionary word covers (a reading the dictionary does not know is still Japanese).
    public var gapCost = 6000
    /// Words the user wants as typed (lowercase): English at this cost wherever they fit.
    public var registered: Set<String> = []
    public var registeredCost = 3000
    /// The spelling of a word that is not in the frequency list costs this much more per letter: a long unknown
    /// word must not be cheaper than a known word, a particle and a shorter unknown word.
    public var unknownScale = 1.3
    /// Learned from the user's corrections: added to the cost of the word as English (lowercase). A word with a
    /// bias is English wherever it is cheaper, also if it can be read as romaji.
    public var bias: [String: Int] = [:]
    /// One or two letters right after a digit (3m, 10gb) cost this as English.
    public var unitCost = 1000
    /// No word is cheaper than this as English, whatever was learned.
    public var minimumCost = 2000
    /// The same for a word that can be read as kana: what was learned for "go" must not take 語 away.
    public var readableMinimumCost = 2000
    /// A reading whose spellings cost this much or more (see `RomajiTable.learnStyle`) does not keep a word from
    /// being English.
    public var styleGate = 1000
    /// The cost of keys at the end of the input that are the beginning of a kana (きょうはt).
    public var pendingCost = 0
    /// A word right after a space that follows an English word is rather English too: it costs this much less.
    public var afterSpaceBonus = 0
    /// English words nobody knows (not in the frequency list, not learned) of fewer letters than this are rather
    /// typing errors (`isConfident`).
    public var minUnknownLength = 4
    public init() {}
  }

  public struct Span: Sendable, Equatable {
    public var english: Bool
    /// keys that are neither (a digit, a punctuation mark, a space): they end the words before them
    public var symbol = false
    public var keys: String
    /// the reading of a Japanese span
    public var kana: String
    /// keys at the end of a Japanese span that are the beginning of a kana (not part of `kana`)
    public var pending = ""

    public init(english: Bool, symbol: Bool = false, keys: String, kana: String, pending: String = "") {
      self.english = english
      self.symbol = symbol
      self.keys = keys
      self.kana = kana
      self.pending = pending
    }
  }

  let scorer: AIDictionaryScorer
  public var table: RomajiTable
  public var english: EnglishWordModel
  public var tuning: Tuning
  static let maxWordKeys = 24
  static let maxKana = 40

  public init(scorer: AIDictionaryScorer, table: RomajiTable, english: EnglishWordModel, tuning: Tuning = Tuning()) {
    self.scorer = scorer
    self.table = table
    self.english = english
    self.tuning = tuning
  }

  private struct State: Hashable {
    var rid: UInt16
    var english: Bool
    /// reached by keys still being typed
    var pending = false
  }
  private struct Back {
    var from: Int
    var state: State
    var kana: String
  }

  /// The cheapest reading of `keys` as Japanese and English spans. Keys other than letters and "-" split the input.
  public func segment(_ keys: String) -> [Span] {
    segment(keys, banned: [], required: []).spans
  }

  /// Whether `word` (lowercase) is an English word somebody knows: in the frequency list, registered or learned.
  public func isKnown(_ word: String) -> Bool {
    english.zipf(word) != nil || tuning.registered.contains(word) || (tuning.bias[word] ?? 0) < 0
  }

  /// Whether the English spans of a reading are worth showing: one of them is a known word, has a capital letter
  /// or at least `minUnknownLength` letters. A few unknown letters among kana are a typing error (ながsくして).
  public func isConfident(_ spans: [Span]) -> Bool {
    spans.contains { span in
      span.english && !span.symbol
        && (span.keys.count >= tuning.minUnknownLength || span.keys.contains(where: \.isUppercase)
          || isKnown(span.keys.lowercased()))
    }
  }

  /// The same with its cost, without the English words at `banned` (key offsets) and with one at each of `required`
  /// (whatever the word is). The cost is nil if nothing reads the keys that way.
  ///
  /// `typing`: the input is still being typed, so letters at its end may be the beginning of a kana (`Span.pending`).
  /// `settled`: the user paused or commits; while they type on, the last word is not English if its keys can be
  /// kana (dear before であ and る: without this, the text of every seventieth key showed English for a moment).
  /// `afterEnglish`: the text before the input ends with an English word and a space.
  public func segment(
    _ keys: String, banned: Set<Range<Int>>, required: [Range<Int>], typing: Bool = false, settled: Bool = true,
    afterEnglish: Bool = false
  ) -> (spans: [Span], cost: Int?) {
    var spans: [Span] = []
    var total: Int? = 0
    var run = ""
    var afterDigit = false
    var afterSpace = afterEnglish
    var offset = 0
    func flush(last: Bool) {
      let result = segmentRun(
        run, afterDigit: afterDigit, afterSpace: afterSpace, typing: typing && last,
        settled: settled || !typing || !last, offset: offset, banned: banned, required: required)
      spans += result.spans
      total = total.flatMap { sum in result.cost.map { sum + $0 } }
      offset += run.count
      run = ""
    }
    for c in keys {
      if c.isLetter && c.isASCII || c == "-" && !run.isEmpty {
        run.append(c)
      } else {
        flush(last: false)
        afterDigit = c.isNumber
        afterSpace = c == " " && (spans.last.map { $0.english && !$0.symbol } ?? afterSpace)
        spans.append(Span(english: false, symbol: true, keys: String(c), kana: ""))
        offset += 1
      }
    }
    flush(last: true)
    return (spans, total)
  }

  private func segmentRun(
    _ typed: String, afterDigit: Bool, afterSpace: Bool, typing: Bool, settled: Bool, offset: Int,
    banned: Set<Range<Int>>, required: [Range<Int>]
  ) -> (spans: [Span], cost: Int?) {
    // a capital letter is typed on purpose: it is not part of a reading
    let capital = typed.map(\.isUppercase)
    let k = Array(typed.lowercased())
    let n = k.count
    guard n > 0 else { return ([], 0) }
    let must = required.filter { $0.lowerBound >= offset && $0.upperBound <= offset + n }
    /// Whether an arc over the keys from `a` to `b` leaves the required English words alone or is one of them.
    func allowed(_ a: Int, _ b: Int, english: Bool) -> Bool {
      must.allSatisfy {
        b + offset <= $0.lowerBound || a + offset >= $0.upperBound
          || (english && a + offset == $0.lowerBound && b + offset == $0.upperBound)
      }
    }
    let noun = scorer.generalNounID
    var best = [[State: (cost: Int, back: Back?)]](repeating: [:], count: n + 1)
    best[0] = [State(rid: 0, english: false): (0, nil)]
    for i in 0..<n {
      let states = best[i]
      guard !states.isEmpty else { continue }
      // the kana from here on and the key position after each of them (0: inside the kana of one input)
      var kana: [Character] = []
      var ends: [Int] = []
      var style: [Int] = []  // the cost of the spellings up to each kana
      var position = i
      var spent = 0
      while position < n, kana.count < Self.maxKana, let mora = table.mora(at: position, in: k),
        !capital[position..<position + mora.length].contains(true)
      {
        // ー prolongs a kana: no reading starts with it
        if kana.isEmpty, mora.kana.first == "ー" { break }
        position += mora.length
        spent += mora.cost
        for (index, c) in mora.kana.enumerated() {
          kana.append(c)
          ends.append(index == mora.kana.count - 1 ? position : 0)
          style.append(spent)
        }
      }
      var incoming: [UInt16: (cost: Int, state: State)] = [:]
      func cheapest(to lid: UInt16, from allowed: (State) -> Bool) -> (cost: Int, state: State)? {
        var winner: (cost: Int, state: State)?
        for (state, c) in states where allowed(state) {
          let cost = c.cost + scorer.transitionCost(state.rid, lid)
          if cost < (winner?.cost ?? Int.max) { winner = (cost, state) }
        }
        return winner
      }
      if !kana.isEmpty {
        for w in scorer.latticeWords(String(kana))
        where ends[w.keyLength - 1] > 0 && (must.isEmpty || allowed(i, ends[w.keyLength - 1], english: false)) {
          if incoming[w.lid] == nil { incoming[w.lid] = cheapest(to: w.lid) { _ in true } }
          guard let previous = incoming[w.lid] else { continue }
          let to = ends[w.keyLength - 1]
          let state = State(rid: w.rid, english: false)
          let cost = previous.cost + w.cost + style[w.keyLength - 1]
          if let old = best[to][state], old.cost <= cost { continue }
          best[to][state] = (cost, Back(from: i, state: previous.state, kana: String(kana[..<w.keyLength])))
        }
      }
      // a kana no word covers, as itself (keeps the right id: a gap, not a word)
      if let first = ends.first(where: { $0 > 0 }), let length = ends.firstIndex(of: first),
        allowed(i, first, english: false)
      {
        for (state, c) in states where !state.english {
          let cost = c.cost + tuning.gapCost * (length + 1) + style[length]
          if let old = best[first][state], old.cost <= cost { continue }
          best[first][state] = (cost, Back(from: i, state: state, kana: String(kana[...length])))
        }
      }
      // keys of a kana still being typed, at the end of the input
      if typing, n - i <= 3, table.isPending(Array(k[i...])), allowed(i, n, english: false) {
        for (state, c) in states {
          let cost = c.cost + tuning.pendingCost
          let to = State(rid: state.rid, english: false, pending: true)
          if let old = best[n][to], old.cost <= cost { continue }
          best[n][to] = (cost, Back(from: i, state: state, kana: ""))
        }
      }
      // a hyphen that ends an English word ("-" before a digit or the end) belongs to it
      if k[i] == "-", i + 1 == n || k[i + 1] == "-" {
        for (state, c) in states where state.english {
          if let old = best[i + 1][state], old.cost <= c.cost { continue }
          best[i + 1][state] = (c.cost, Back(from: i, state: state, kana: ""))
        }
      }
      // an English word does not follow another one without a space
      guard k[i] != "-", let previous = cheapest(to: noun, from: { !$0.english }) else { continue }
      let readable = Set(zip(ends, style).filter { $0.1 < tuning.styleGate }.map(\.0))
      /// Whether `word` is rather the reading of a Japanese word: short or rare as an English word.
      func japaneseFirst(_ word: String) -> Bool {
        word.count <= tuning.japaneseFirstLength || (english.zipf(word) ?? -1) < tuning.minZipf
      }
      func englishCost(_ word: String) -> Int {
        let ln = english.logProbability(
          word, unknownWeight: tuning.unknownWeight, unknownScale: tuning.unknownScale)
        return Int(-AIDictionaryScorer.costPerNat * ln * tuning.weight) + tuning.offset
      }
      var end = i + 1
      while end <= min(n, i + Self.maxWordKeys) {
        defer { end += 1 }
        if k[end - 1] == "-" {
          // inside a word (wi-fi) only between letters
          if end < n, k[end] != "-" { continue }
          break
        }
        let word = String(k[i..<end])
        let here = i + offset..<end + offset
        if banned.contains(here) || !allowed(i, end, english: true) { continue }
        // the last word while the user types on: kana, if its keys can be
        if !settled, n - end <= 3, !must.contains(here), !capital[i..<end].contains(true),
          table.isTypingReadable(Array(k[i...]), gate: tuning.styleGate)
        {
          continue
        }
        let learned = tuning.bias[word]
        let unit = afterDigit && i == 0 && word.count <= 2
        let first = afterSpace && i == 0
        let isRegistered = tuning.registered.contains(word) || (learned ?? 0) < 0 || must.contains(here) || first
        let typedOnPurpose = capital[i..<end].contains(true)
        let parts = word.split(separator: "-").map(String.init)
        var cost: Int
        if parts.count > 1 {
          // ko-do is こーど: a word with a hyphen is English if each of its parts is
          if !isRegistered, !typedOnPurpose,
            parts.contains(where: { (table.readingCost(Array($0)) ?? Int.max) < tuning.styleGate && japaneseFirst($0) })
          {
            continue
          }
          cost = parts.reduce(0) { $0 + englishCost($1) }
        } else {
          if readable.contains(end), !isRegistered, !typedOnPurpose, japaneseFirst(word) { continue }
          cost = englishCost(word)
        }
        if tuning.registered.contains(word) { cost = min(cost, tuning.registeredCost) }
        if unit { cost = min(cost, tuning.unitCost) } else if word.count == 1 { cost += tuning.singleLetterCost }
        let floor = readable.contains(end) ? tuning.readableMinimumCost : tuning.minimumCost
        cost = previous.cost + max(cost + (learned ?? 0) - (first ? tuning.afterSpaceBonus : 0), floor)
        let state = State(rid: noun, english: true)
        if let old = best[end][state], old.cost <= cost { continue }
        best[end][state] = (cost, Back(from: i, state: previous.state, kana: ""))
      }
    }
    guard
      let last = best[n].min(by: {
        $0.value.cost + scorer.transitionCost($0.key.rid, 0) < $1.value.cost + scorer.transitionCost($1.key.rid, 0)
      })
    else {
      // keys no arc reads (a symbol): as typed
      return ([Span(english: true, keys: typed, kana: "")], nil)
    }
    var state = last.key
    let total = last.value.cost + scorer.transitionCost(state.rid, 0)
    var spans: [Span] = []
    var position = n
    while position > 0, let back = best[position][state]?.back {
      var piece = Span(
        english: state.english, keys: String(Array(typed)[back.from..<position]), kana: back.kana)
      if state.pending { piece.pending = piece.keys }
      if let last = spans.last, !last.english, !piece.english {
        spans[spans.count - 1] = Span(
          english: false, keys: piece.keys + last.keys, kana: piece.kana + last.kana, pending: last.pending)
      } else if let last = spans.last, last.english, piece.english, last.keys.allSatisfy({ $0 == "-" }) {
        spans[spans.count - 1] = Span(english: true, keys: piece.keys + last.keys, kana: "")
      } else {
        spans.append(piece)
      }
      position = back.from
      state = back.state
    }
    return (spans.reversed(), total)
  }
}
