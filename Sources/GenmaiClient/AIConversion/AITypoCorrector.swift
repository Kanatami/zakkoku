// Readings the user may have meant when a key was mistyped (not part of Mozc).
//
// A mistyped key leaves a reading that converts badly (つｋって, しりょをつくる, いきまう). The reading typed is turned
// back into keys with the romaji table, every reading one key away is made (a key too many, a key missing, the key
// next to the right one, two keys in the wrong order) and each is priced with Mozc's dictionary: the cost of the
// cheapest path through the lattice of the reading (words + connections, `AIDictionaryScorer`'s costs). A reading
// that is much cheaper than the one typed is a likely correction; `gain` is the difference (Mozc costs are
// -500 × ln(probability), so 3000 means "400 times more likely as a text").
//
// A reading one key away differs from the one typed in a few kana only, so the path is not searched again for each:
// the costs of the paths to every position (`forward`) and from every position to the end (`suffix`) of the reading
// typed are computed once, and a candidate costs the words that touch the kana that changed.

import Foundation
import GenmaiBase
import GenmaiCore

/// The romaji table read both ways.
struct AIRomajiTable: Sendable {
  private var rules: [String: (output: [Character], pending: String)] = [:]
  private var prefixes: Set<String> = []
  /// kana → the keys that give it (the shortest first, then in the order of the table)
  private var spellings: [String: [String]] = [:]
  private var maxKanaLength = 1

  static let system: AIRomajiTable? = {
    guard let stream = ConfigFileStream.legacyOpen("system://romanji-hiragana.tsv") else { return nil }
    var lines: [String] = []
    while let line = stream.getline() { lines.append(line) }
    return AIRomajiTable(lines: lines)
  }()

  init(lines: [String]) {
    for line in lines {
      let f = line.trimmingCharacters(in: .newlines).split(separator: "\t", omittingEmptySubsequences: false)
      guard f.count >= 2, !f[0].isEmpty, !line.hasPrefix("#") else { continue }
      let input = String(f[0])
      guard rules[input] == nil else { continue }
      let output = Array(f[1])
      let pending = f.count > 2 ? String(f[2]) : ""
      rules[input] = (output, pending)
      for n in 1..<max(1, input.count) { prefixes.insert(String(input.prefix(n))) }
      if pending.isEmpty, !output.isEmpty, input.allSatisfy(Self.isKey) {
        spellings[String(output), default: []].append(input)
        maxKanaLength = max(maxKanaLength, output.count)
      }
    }
    for (kana, list) in spellings {
      // stable: the order of the table among spellings of the same length
      spellings[kana] = list.enumerated().sorted {
        ($0.element.count, $0.offset) < ($1.element.count, $1.offset)
      }.map(\.element)
    }
  }

  static func isKey(_ c: Character) -> Bool { c >= "a" && c <= "z" }

  static func fullWidth(_ c: Character) -> Character {
    guard isKey(c), let v = c.unicodeScalars.first?.value, let s = Unicode.Scalar(v + 0xFEE0) else { return c }
    return Character(s)
  }

  static func halfWidth(_ c: Character) -> Character? {
    guard c.unicodeScalars.count == 1, let v = c.unicodeScalars.first?.value, (0xFF41...0xFF5A).contains(v),
      let s = Unicode.Scalar(v - 0xFEE0)
    else { return nil }
    return Character(s)
  }

  /// What typing `keys` shows: the kana of the table, a letter that makes no kana in full width (つｋって), other
  /// characters as they are.
  func kana(_ keys: [Character]) -> [Character] {
    var out: [Character] = []
    out.reserveCapacity(keys.count)
    var pending = ""
    func resolve(final: Bool) {
      while !pending.isEmpty {
        let isPrefix = prefixes.contains(pending)
        if !final, isPrefix { return }
        if let rule = rules[pending] {
          out += rule.output
          if rule.pending == pending {
            out.append(Self.fullWidth(pending.removeFirst()))
          } else {
            pending = rule.pending
          }
          continue
        }
        var matched = false
        var n = pending.count - 1
        while n >= 1 {
          let head = String(pending.prefix(n))
          if let rule = rules[head], rule.pending != head {
            out += rule.output
            pending = rule.pending + pending.dropFirst(n)
            matched = true
            break
          }
          n -= 1
        }
        if !matched {
          out.append(Self.fullWidth(pending.removeFirst()))
        }
      }
    }
    for c in keys {
      if Self.isKey(c) {
        pending.append(c)
        resolve(final: false)
      } else {
        resolve(final: true)
        out.append(c)
      }
    }
    resolve(final: true)
    return out
  }

  /// A kana of the reading and the keys that give it. `sokuon`: a っ typed by doubling the first key of the next.
  struct Unit {
    var spellings: [String]
    var sokuon = false
    /// Not typed with letters (punctuation, ー, digits): kept as it is.
    var literal: Character?
  }

  /// The reading as typed kana by kana, nil if it has a character that is no kana and no small letter.
  func units(_ reading: [Character]) -> [Unit]? {
    var units: [Unit] = []
    var i = 0
    while i < reading.count {
      let c = reading[i]
      if let letter = Self.halfWidth(c) {
        units.append(Unit(spellings: [String(letter)]))
        i += 1
        continue
      }
      if c == "ん" {
        units.append(Unit(spellings: ["nn"]))
        i += 1
        continue
      }
      var found = false
      var n = min(maxKanaLength, reading.count - i)
      while n >= 1 {
        if let list = spellings[String(reading[i..<(i + n)])] {
          units.append(Unit(spellings: Array(list.prefix(3))))
          i += n
          found = true
          break
        }
        n -= 1
      }
      if found { continue }
      guard !c.isASCII, !c.isLetter || c == "ー" else { return nil }
      units.append(Unit(spellings: [], literal: c))
      i += 1
    }
    // っ before a consonant is typed by doubling it
    for k in units.indices where units[k].spellings.first.map({ rules[$0]?.output == ["っ"] }) == true {
      if k + 1 < units.count, let next = units[k + 1].spellings.first?.first, !"aiueon".contains(next) {
        units[k].sokuon = true
      }
    }
    return units
  }

  /// The keys of `units`, with the spelling `variant` for the unit `index` (the first spelling for the others), and
  /// the range of the keys of that unit.
  static func keys(_ units: [Unit], variant: (index: Int, spelling: String)? = nil) -> (
    keys: [Character], range: Range<Int>
  ) {
    var keys: [Character] = []
    var range = 0..<0
    func spelling(_ k: Int) -> String? {
      variant?.index == k ? variant?.spelling : units[k].spellings.first
    }
    for k in units.indices {
      let start = keys.count
      if let literal = units[k].literal {
        keys.append(literal)
      } else if units[k].sokuon, let next = spelling(k + 1)?.first {
        keys.append(next)
      } else if let s = spelling(k) {
        keys += Array(s)
      }
      if variant?.index == k { range = start..<keys.count }
    }
    return (keys, range)
  }
}

public final class AITypoCorrector: Sendable {
  private let scorer: AIDictionaryScorer
  private let table: AIRomajiTable

  /// Dictionary words longer than this (in kana) are not looked up.
  static let maxKeyLength = 12
  /// Longer readings are not searched (the model converts and scores up to 40 kana as one sequence).
  public static let maxReadingLength = 40
  /// The cost of a character no word covers (a letter left over).
  static let gapCost = 10000

  // What a correction has to show to be taken (`genmai-cli typo-eval`; the measurements are in CLAUDE.md).
  /// The dictionary's gain below which a reading is not tried with the model.
  public static let defaultMinGain = 4000
  /// The readings tried with the model: the best, and the next if its gain is within `defaultGainSpread`.
  public static let defaultCandidates = 2
  public static let defaultGainSpread = 2000
  /// The kana that must have been typed after the error.
  public static let defaultMinTail = 1
  /// `AITypoAdvice.threshold`.
  public static let defaultThreshold = 16.0

  public struct Correction: Sendable, Equatable {
    public var reading: String
    /// How much cheaper the reading is than the one typed (Mozc's costs).
    public var gain: Int
    /// What undoes the typing error: remove, insert, replace, swap.
    public var kind: String
    /// The kana before the ones that differ.
    public var head: Int
    /// The kana after the ones that differ: how much was typed after the error.
    public var tail: Int

    public init(reading: String, gain: Int, kind: String, head: Int, tail: Int) {
      self.reading = reading
      self.gain = gain
      self.kind = kind
      self.head = head
      self.tail = tail
    }
  }

  public init?(scorer: AIDictionaryScorer) {
    guard let table = AIRomajiTable.system else { return nil }
    self.scorer = scorer
    self.table = table
  }

  init(scorer: AIDictionaryScorer, table: AIRomajiTable) {
    self.scorer = scorer
    self.table = table
  }

  static let rows: [[Character]] = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map(Array.init)
  /// The keys around a key.
  static let neighbors: [Character: [Character]] = {
    var out: [Character: [Character]] = [:]
    for (y, row) in rows.enumerated() {
      for (x, c) in row.enumerated() {
        var near: [Character] = []
        for dy in -1...1 where rows.indices.contains(y + dy) {
          for dx in -1...1 where (dx != 0 || dy != 0) && rows[y + dy].indices.contains(x + dx) {
            near.append(rows[y + dy][x + dx])
          }
        }
        out[c] = near
      }
    }
    return out
  }()
  static let letters = Array("abcdefghijklmnopqrstuvwxyz")

  /// The readings one key away from `reading` (not `reading` itself), with what undoes the error. A reading with
  /// a letter left over is only kept if `reading` has more of them. `from`: the first kana that may differ.
  func candidates(_ reading: [Character], from: Int = 0) -> [(reading: [Character], kind: String)] {
    guard let units = table.units(reading) else { return [] }
    func letters(_ r: [Character]) -> Int { r.reduce(0) { $0 + (AIRomajiTable.halfWidth($1) == nil ? 0 : 1) } }
    let typedLetters = letters(reading)
    var seen: Set<[Character]> = [reading]
    var out: [(reading: [Character], kind: String)] = []
    func add(_ keys: [Character], _ kind: String) {
      let r = table.kana(keys)
      guard !seen.contains(r) else { return }
      seen.insert(r)
      if from > 0 {
        guard r.count >= from, r[..<from] == reading[..<from] else { return }
      }
      let n = letters(r)
      guard n == 0 || n < typedLetters else { return }
      out.append((r, kind))
    }
    func edits(_ keys: [Character], around range: Range<Int>?) {
      let lower = range.map { max(0, $0.lowerBound - 1) } ?? 0
      let upper = range.map { min(keys.count, $0.upperBound + 1) } ?? keys.count
      for i in lower..<upper where AIRomajiTable.isKey(keys[i]) {
        var k = keys
        k.remove(at: i)
        add(k, "remove")
        for x in Self.neighbors[keys[i]] ?? [] {
          k = keys
          k[i] = x
          add(k, "replace")
        }
        if i + 1 < keys.count, AIRomajiTable.isKey(keys[i + 1]), keys[i + 1] != keys[i] {
          k = keys
          k.swapAt(i, i + 1)
          add(k, "swap")
        }
      }
      for i in lower...upper {
        for x in Self.letters {
          var k = keys
          k.insert(x, at: i)
          add(k, "insert")
        }
      }
    }
    let base = AIRomajiTable.keys(units)
    guard table.kana(base.keys) == reading else { return [] }
    var first: Range<Int>?
    if from > 0 {
      // the keys of the kana from `from` on (one unit earlier: a key of the unit before may be part of the error)
      var kana = 0
      var keys = 0
      var start = 0
      for unit in units {
        if kana >= from { break }
        start = keys
        kana += unit.literal != nil ? 1 : table.kana(Array(unit.sokuon ? "xtu" : unit.spellings.first ?? "")).count
        keys += unit.literal != nil ? 1 : unit.sokuon ? 1 : unit.spellings.first?.count ?? 0
      }
      first = min(start + 1, base.keys.count)..<base.keys.count
    }
    edits(base.keys, around: first)
    for (index, unit) in units.enumerated() {
      for spelling in unit.spellings.dropFirst() {
        let other = AIRomajiTable.keys(units, variant: (index, spelling))
        if let first, other.range.upperBound < first.lowerBound { continue }
        guard table.kana(other.keys) == reading else { continue }
        edits(other.keys, around: other.range)
      }
    }
    return out
  }

  /// The readings one key away from `reading` that are at least `minGain` cheaper, the cheapest first.
  /// `from`: the first kana that may differ (what is before was corrected already); `minTail`: the kana that must
  /// follow the ones that differ (the end of a composition being typed is an unfinished word, which a "correction"
  /// would complete: おんがくをうつく → おんがくをつく). Returns nothing when the task is cancelled.
  public func corrections(for reading: String, minGain: Int, limit: Int = 3, from: Int = 0, minTail: Int = 0)
    -> [Correction]
  {
    let r = Array(reading)
    guard r.count >= 2, r.count <= Self.maxReadingLength, from < r.count else { return [] }
    let candidates = candidates(r, from: from)
    guard !candidates.isEmpty, !Task.isCancelled else { return [] }
    let search = Search(scorer: scorer, reading: r)
    let base = search.cost
    var out: [Correction] = []
    for (i, c) in candidates.enumerated() {
      if i % 32 == 0, Task.isCancelled { return [] }
      var tail = 0
      while tail < r.count, tail < c.reading.count, r[r.count - 1 - tail] == c.reading[c.reading.count - 1 - tail] {
        tail += 1
      }
      guard tail >= minTail else { continue }
      let gain = base - search.cost(of: c.reading)
      if gain >= minGain {
        var head = 0
        while head < r.count - tail, head < c.reading.count - tail, r[head] == c.reading[head] { head += 1 }
        out.append(Correction(reading: String(c.reading), gain: gain, kind: c.kind, head: head, tail: tail))
      }
    }
    out.sort { ($0.gain, $1.reading) > ($1.gain, $0.reading) }
    return Array(out.prefix(limit))
  }

  /// Where the time of a search goes (evaluation): the candidates, the seconds to make them and to price them.
  public func profile(_ reading: String) -> (candidates: Int, generate: Double, search: Double, lookups: Int) {
    let r = Array(reading)
    var t = Date()
    let candidates = candidates(r)
    let generate = Date().timeIntervalSince(t)
    t = Date()
    let search = Search(scorer: scorer, reading: r)
    for c in candidates { _ = search.cost(of: c.reading) }
    return (candidates.count, generate, Date().timeIntervalSince(t), search.lookups.count)
  }

  /// The cost of the cheapest path through the lattice of `reading` (as `Search` computes it for the reading
  /// typed): for tests.
  func cost(_ reading: String) -> Int {
    Search(scorer: scorer, reading: Array(reading)).cost
  }

  /// The lattice of the reading typed and what a reading that differs in a few kana costs.
  private final class Search {
    let scorer: AIDictionaryScorer
    let r: [Character]
    let m: Int
    var lookups: [String: [AIDictionaryScorer.LatticeWord]] = [:]
    var words: [[AIDictionaryScorer.LatticeWord]] = []
    /// forward[j]: right id of the last word → the cost of the cheapest path that reads r[..<j]
    var forward: [[UInt16: Int]] = []
    /// (j, left id) → the cheapest way into a word with that left id at j
    var entries: [UInt64: Int] = [:]
    /// (j, right id) → the cost of the cheapest path from j to the end after a word with that right id
    var suffixes: [UInt64: Int] = [:]
    /// tails[j]: left id → the cheapest word at j with that left id and what follows it
    var tails: [[UInt16: Int]] = []
    /// reach[j]: the longest beginning r[j ..< j + n] that is the beginning of a longer word (-1: not looked up yet)
    var reach: [Int] = []
    static let far = Int.max / 4

    init(scorer: AIDictionaryScorer, reading: [Character]) {
      self.scorer = scorer
      r = reading
      m = reading.count
      words = (0..<m).map { lookup(r, $0) }
      reach = [Int](repeating: -1, count: m)
      tails = [[UInt16: Int]](repeating: [:], count: m + 1)
      for j in stride(from: m - 1, through: 0, by: -1) {
        var t: [UInt16: Int] = [:]
        for w in words[j] {
          let c = w.cost + suffix(j + w.keyLength, w.rid)
          if let old = t[w.lid], old <= c { continue }
          t[w.lid] = c
        }
        tails[j] = t
      }
      forward = [[UInt16: Int]](repeating: [:], count: m + 1)
      forward[0] = [0: 0]
      for j in 0..<m where !forward[j].isEmpty {
        for w in words[j] {
          let c = entry(j, w.lid) + w.cost
          if let old = forward[j + w.keyLength][w.rid], old <= c { continue }
          forward[j + w.keyLength][w.rid] = c
        }
        for (rid, c) in forward[j] {
          if let old = forward[j + 1][rid], old <= c + AITypoCorrector.gapCost { continue }
          forward[j + 1][rid] = c + AITypoCorrector.gapCost
        }
      }
    }

    var cost: Int { suffix(0, 0) }

    func lookup(_ reading: [Character], _ j: Int) -> [AIDictionaryScorer.LatticeWord] {
      let key = String(reading[j..<min(reading.count, j + AITypoCorrector.maxKeyLength)])
      if let cached = lookups[key] { return cached }
      let found = scorer.latticeWords(key)
      lookups[key] = found
      return found
    }

    func suffix(_ j: Int, _ rid: UInt16) -> Int {
      if j >= m { return scorer.transitionCost(rid, 0) }
      let key = UInt64(j) << 16 | UInt64(rid)
      if let cached = suffixes[key] { return cached }
      var best = AITypoCorrector.gapCost + suffix(j + 1, rid)
      for (lid, tail) in tails[j] {
        let c = scorer.transitionCost(rid, lid) + tail
        if c < best { best = c }
      }
      suffixes[key] = best
      return best
    }

    /// Whether a word that starts at j can go on after r[j ..< a] (with other kana than the reading typed has).
    func reaches(_ j: Int, _ a: Int) -> Bool {
      if reach[j] < 0 {
        // the beginnings that go on are a prefix of the lengths: bisect
        var low = 0
        var high = min(m - j, AITypoCorrector.maxKeyLength - 1)
        while low < high {
          let middle = (low + high + 1) / 2
          if scorer.hasLongerKey(String(r[j..<(j + middle)])) { low = middle } else { high = middle - 1 }
        }
        reach[j] = low
      }
      return a - j <= reach[j]
    }

    func entry(_ j: Int, _ lid: UInt16) -> Int {
      let key = UInt64(j) << 16 | UInt64(lid)
      if let cached = entries[key] { return cached }
      var best = Self.far
      for (rid, c) in forward[j] {
        let x = c + scorer.transitionCost(rid, lid)
        if x < best { best = x }
      }
      entries[key] = best
      return best
    }

    /// The cost of the cheapest path through the lattice of `other`.
    func cost(of other: [Character]) -> Int {
      let n = other.count
      var a = 0
      while a < m, a < n, r[a] == other[a] { a += 1 }
      var s = 0
      while s < m - a, s < n - a, r[m - 1 - s] == other[n - 1 - s] { s += 1 }
      let b = m - s  // r[b...] == other[end...]
      let end = n - s
      var total = Self.far
      // states inside the kana that changed: position → right id → cost
      var inside = [[UInt16: Int]](repeating: [:], count: max(0, end - a) + 1)
      func reach(_ e: Int, _ rid: UInt16, _ c: Int) {
        if e >= end {
          let x = c + suffix(e - end + b, rid)
          if x < total { total = x }
        } else if let old = inside[e - a][rid], old <= c {
          return
        } else {
          inside[e - a][rid] = c
        }
      }
      if a >= end {
        for (rid, c) in forward[a] { reach(a, rid, c) }
      }
      // words that start before the change and reach into it
      for j in max(0, a - AITypoCorrector.maxKeyLength + 1)..<a where !forward[j].isEmpty && reaches(j, a) {
        for w in lookup(other, j) where w.keyLength > a - j {
          reach(j + w.keyLength, w.rid, entry(j, w.lid) + w.cost)
        }
      }
      if a < end {
        for j in a..<end {
          let states = j == a ? forward[a] : inside[j - a]
          guard !states.isEmpty else { continue }
          var into: [UInt16: Int] = [:]
          for w in lookup(other, j) {
            let h: Int
            if let cached = into[w.lid] {
              h = cached
            } else if j == a {
              h = entry(a, w.lid)
              into[w.lid] = h
            } else {
              var best = Self.far
              for (rid, c) in states {
                let x = c + scorer.transitionCost(rid, w.lid)
                if x < best { best = x }
              }
              h = best
              into[w.lid] = h
            }
            reach(j + w.keyLength, w.rid, h + w.cost)
          }
          for (rid, c) in states { reach(j + 1, rid, c + AITypoCorrector.gapCost) }
        }
      }
      return total
    }
  }
}
