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
  private var entries: [String: (output: String, pending: Int)] = [:]
  private var maxLength = 1

  public init(tsv: String) {
    for line in tsv.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
      guard fields.count >= 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
      // kana only: the symbols of the table (z/ → ・) are not part of a reading
      guard fields[1].unicodeScalars.allSatisfy({ (0x3041...0x3096).contains($0.value) || $0.value == 0x30FC }) else {
        continue
      }
      entries[String(fields[0])] = (String(fields[1]), fields.count > 2 ? fields[2].count : 0)
      maxLength = max(maxLength, fields[0].count)
    }
  }

  /// The kana the keys at `i` give and the number of keys they take (the longest entry, as the composer does).
  func mora(at i: Int, in keys: [Character]) -> (length: Int, kana: String)? {
    var length = min(maxLength, keys.count - i)
    while length > 0 {
      if let entry = entries[String(keys[i..<i + length])], length > entry.pending {
        return (length - entry.pending, entry.output)
      }
      length -= 1
    }
    return nil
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
  func logProbability(_ word: String, unknownWeight: Double) -> Double {
    let unknown = unknownWeight + spelling(word)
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
    public init() {}
  }

  public struct Span: Sendable, Equatable {
    public var english: Bool
    /// keys that are neither (a digit, a punctuation mark, a space): they end the words before them
    public var symbol = false
    public var keys: String
    /// the reading of a Japanese span
    public var kana: String
  }

  let scorer: AIDictionaryScorer
  let table: RomajiTable
  let english: EnglishWordModel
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
  }
  private struct Back {
    var from: Int
    var state: State
    var kana: String
  }

  /// The cheapest reading of `keys` as Japanese and English spans. Keys other than letters and "-" split the input.
  public func segment(_ keys: String) -> [Span] {
    var spans: [Span] = []
    var run = ""
    for c in keys {
      if c.isLetter && c.isASCII || c == "-" && !run.isEmpty {
        run.append(c)
      } else {
        spans += segmentRun(run)
        run = ""
        spans.append(Span(english: false, symbol: true, keys: String(c), kana: ""))
      }
    }
    return spans + segmentRun(run)
  }

  private func segmentRun(_ typed: String) -> [Span] {
    // a capital letter is typed on purpose: it is not part of a reading
    let capital = typed.map(\.isUppercase)
    let k = Array(typed.lowercased())
    let n = k.count
    guard n > 0 else { return [] }
    let noun = scorer.generalNounID
    var best = [[State: (cost: Int, back: Back?)]](repeating: [:], count: n + 1)
    best[0] = [State(rid: 0, english: false): (0, nil)]
    for i in 0..<n {
      let states = best[i]
      guard !states.isEmpty else { continue }
      // the kana from here on and the key position after each of them (0: inside the kana of one input)
      var kana: [Character] = []
      var ends: [Int] = []
      var position = i
      while position < n, kana.count < Self.maxKana, let mora = table.mora(at: position, in: k),
        !capital[position..<position + mora.length].contains(true)
      {
        // ー prolongs a kana: no reading starts with it
        if kana.isEmpty, mora.kana.first == "ー" { break }
        position += mora.length
        for (index, c) in mora.kana.enumerated() {
          kana.append(c)
          ends.append(index == mora.kana.count - 1 ? position : 0)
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
        for w in scorer.latticeWords(String(kana)) where ends[w.keyLength - 1] > 0 {
          if incoming[w.lid] == nil { incoming[w.lid] = cheapest(to: w.lid) { _ in true } }
          guard let previous = incoming[w.lid] else { continue }
          let to = ends[w.keyLength - 1]
          let state = State(rid: w.rid, english: false)
          let cost = previous.cost + w.cost
          if let old = best[to][state], old.cost <= cost { continue }
          best[to][state] = (cost, Back(from: i, state: previous.state, kana: String(kana[..<w.keyLength])))
        }
      }
      // a kana no word covers, as itself (keeps the right id: a gap, not a word)
      if let first = ends.first(where: { $0 > 0 }), let length = ends.firstIndex(of: first) {
        for (state, c) in states where !state.english {
          let cost = c.cost + tuning.gapCost * (length + 1)
          if let old = best[first][state], old.cost <= cost { continue }
          best[first][state] = (cost, Back(from: i, state: state, kana: String(kana[...length])))
        }
      }
      // an English word does not follow another one without a space
      guard let previous = cheapest(to: noun, from: { !$0.english }) else { continue }
      let readable = Set(ends)
      var end = i + 1
      while end <= min(n, i + Self.maxWordKeys), k[end - 1].isLetter {
        defer { end += 1 }
        let word = String(k[i..<end])
        let isRegistered = tuning.registered.contains(word)
        let typedOnPurpose = capital[i..<end].contains(true)
        if readable.contains(end), !isRegistered, !typedOnPurpose,
          word.count <= tuning.japaneseFirstLength || (english.zipf(word) ?? -1) < tuning.minZipf
        {
          continue
        }
        let ln = english.logProbability(word, unknownWeight: tuning.unknownWeight)
        var cost = Int(-AIDictionaryScorer.costPerNat * ln * tuning.weight) + tuning.offset
        if isRegistered { cost = min(cost, tuning.registeredCost) }
        cost += previous.cost + (word.count == 1 ? tuning.singleLetterCost : 0)
        let state = State(rid: noun, english: true)
        if let old = best[end][state], old.cost <= cost { continue }
        best[end][state] = (cost, Back(from: i, state: previous.state, kana: ""))
      }
    }
    guard
      var state = best[n].min(by: {
        $0.value.cost + scorer.transitionCost($0.key.rid, 0) < $1.value.cost + scorer.transitionCost($1.key.rid, 0)
      })?.key
    else {
      // keys no arc reads (a symbol): as typed
      return [Span(english: true, keys: typed, kana: "")]
    }
    var spans: [Span] = []
    var position = n
    while position > 0, let back = best[position][state]?.back {
      let piece = Span(
        english: state.english, keys: String(Array(typed)[back.from..<position]), kana: back.kana)
      if let last = spans.last, !last.english, !piece.english {
        spans[spans.count - 1] = Span(english: false, keys: piece.keys + last.keys, kana: piece.kana + last.kana)
      } else {
        spans.append(piece)
      }
      position = back.from
      state = back.state
    }
    return spans.reversed()
  }
}
