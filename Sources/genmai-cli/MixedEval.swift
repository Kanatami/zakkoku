// genmai-cli mixed-eval: experimental. Reads romaji keys typed without switching the input source as Japanese and
// English spans (`MixedInputLattice`) and compares them with the labels of a set. Measured values and the ideas that
// did not work: Tools/mixed-eval/README.md.
//
//   genmai-cli mixed-eval --english-frequency FILE [--english-words FILE] [--romaji FILE] [--data FILE]
//                         [--style FILE] [--extra-words FILE] [--learn SET] [--learn-online SET]
//                         [--weight W[,W...]] [--offset N[,N...]] [--min-zipf Z[,Z...]] [--unknown-scale S[,S...]]
//                         [--errors] [--alternatives] [--out FILE] <set.json>...
//
// A set is a list of {"keys": "testgaotita", "labels": "EEEEJJJJJJJ"} (one letter per key; P: a symbol). Reported
// per set and tuning: the items read exactly as labelled, the items with a Japanese key read as English, and those
// with an English key read as Japanese.
//   --style         spelling<TAB>times typed (Tools/mixed-eval/mkstyle.py): `RomajiTable.learnStyle`
//   --extra-words   words the frequency list lacks, one per line, as frequent as --extra-zipf (2.5)
//   --learn         corrects every wrong item of SET in its order before the sets are read (the bias of a word)
//   --learn-online  the same after the sets, reporting the items that were right before their correction
//   --errors        prints the wrong items (not for sets of private text)
//   --out           writes the spans of the last set; with --alternatives also other readings of each item, one
//                   change each (Tools/mixed-eval/rescore.py)

import Foundation
import GenmaiBase
import GenmaiClient
import GenmaiCore

func runMixedEval(_ arguments: [String]) {
  var args = arguments
  func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...i + 1)
    return value
  }
  func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
  }
  func numbers(_ name: String, _ standard: Double) -> [Double] {
    option(name).map { $0.split(separator: ",").compactMap { Double($0) } } ?? [standard]
  }
  let dataPath = option("--data") ?? OssDataManager.defaultDataPath
  let romajiPath = option("--romaji") ?? "Vendor/mozc/src/data/preedit/romanji-hiragana.tsv"
  let wordsPath = option("--english-words") ?? "/usr/share/dict/words"
  let standard = MixedInputLattice.Tuning()
  let weights = numbers("--weight", standard.weight)
  let offsets = numbers("--offset", Double(standard.offset))
  let zipfs = numbers("--min-zipf", standard.minZipf)
  let unknowns = numbers("--unknown-weight", standard.unknownWeight)
  let scales = numbers("--unknown-scale", standard.unknownScale)
  let learnPath = option("--learn")
  let learnStep = option("--learn-step").flatMap(Int.init) ?? 250
  let learnRounds = option("--learn-rounds").flatMap(Int.init) ?? 40
  let learnSlack = option("--learn-slack").flatMap(Int.init) ?? 250
  let minimumCost = option("--minimum-cost").flatMap(Int.init)
  let showErrors = flag("--errors")
  let alternatives = flag("--alternatives")
  let confident = flag("--confident")
  let typing = flag("--typing")
  let prefixes = flag("--prefixes")
  let settled = flag("--settled")
  let liberalOffset = option("--liberal-offset").flatMap(Int.init) ?? -2500
  let gaps = numbers("--gap-cost", Double(standard.gapCost))
  let registered = option("--registered")
  let stylePath = option("--style")
  let extraWords = option("--extra-words")
  let extraZipf = option("--extra-zipf").flatMap(Double.init) ?? 2.5
  let onlinePath = option("--learn-online")
  let readableMinimum = option("--readable-minimum-cost").flatMap(Int.init)
  let styleCap = option("--style-cap").flatMap(Int.init) ?? 3000
  let out = option("--out")
  guard let frequencyPath = option("--english-frequency"), !args.isEmpty else {
    fail(
      "usage: genmai-cli mixed-eval --english-frequency FILE [--weight W,...] [--offset N,...] [--min-zipf Z,...] [--unknown-weight W,...] [--errors] [--out FILE] <set.json>..."
    )
  }
  func text(_ path: String) -> String {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return s
  }
  let scorer: AIDictionaryScorer
  do { scorer = try AIDictionaryScorer(dataManager: try OssDataManager.create(path: dataPath)) } catch {
    fail("cannot load \(dataPath): \(error)")
  }
  var table = RomajiTable(tsv: text(romajiPath))
  if let stylePath {
    // lines of spelling<TAB>times typed
    var counts: [String: Int] = [:]
    for line in text(stylePath).split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: "\t")
      if fields.count == 2, let count = Int(fields[1]) { counts[String(fields[0])] = count }
    }
    table.learnStyle(counts, cap: styleCap)
  }
  var lattice = MixedInputLattice(
    scorer: scorer, table: table,
    english: EnglishWordModel(frequencies: text(frequencyPath), spellings: text(wordsPath)))
  if let registered {
    lattice.tuning.registered = Set(text(registered).split(whereSeparator: \.isNewline).map { $0.lowercased() })
  }
  lattice.tuning.gapCost = Int(gaps[0])
  if let minimumCost { lattice.tuning.minimumCost = minimumCost }
  if let bonus = option("--after-space-bonus").flatMap(Int.init) { lattice.tuning.afterSpaceBonus = bonus }
  if let cost = option("--pending-cost").flatMap(Int.init) { lattice.tuning.pendingCost = cost }
  if let readableMinimum { lattice.tuning.readableMinimumCost = readableMinimum }
  if let extraWords {
    lattice.english.add(text(extraWords).split(whereSeparator: \.isNewline).map { $0.lowercased() }, zipf: extraZipf)
  }
  if let cost = option("--registered-cost").flatMap(Int.init) { lattice.tuning.registeredCost = cost }
  struct Item: Decodable {
    var keys: String
    var labels: String
  }
  func labelsOf(_ spans: [MixedInputLattice.Span]) -> String {
    spans.map { String(repeating: $0.symbol ? "P" : $0.english ? "E" : "J", count: $0.keys.count) }.joined()
  }
  func load(_ path: String) -> [Item] {
    guard let data = FileManager.default.contents(atPath: path),
      let items = try? JSONDecoder().decode([Item].self, from: data)
    else { fail("cannot read \(path)") }
    // a hyphen between two English words is part of one word (cloud-init); another hyphen that is not a long
    // vowel may be read either way ("?")
    return items.map { item in
      let keys = Array(item.keys)
      var labels = Array(item.labels)
      for i in labels.indices where keys[i] == "-" && labels[i] == "P" {
        let joins = i > 0 && i + 1 < labels.count && labels[i - 1] == "E" && labels[i + 1] == "E"
        labels[i] = joins ? "E" : "?"
      }
      return Item(keys: item.keys, labels: String(labels))
    }
  }
  func same(_ predicted: String, _ gold: String) -> Bool {
    predicted.count == gold.count && zip(predicted, gold).allSatisfy { $1 == "?" || $0 == $1 }
  }
  /// The user corrects every wrong item, in the order of the set: a word that should have been English gets
  /// cheaper, a span that should not have been one more expensive, until the item is read as labelled.
  func learn(_ items: [Item], online: Bool = false) {
    var right = [Int](repeating: 0, count: 4)
    var mixed = (right: 0, all: 0)
    var japanese = (right: 0, all: 0)
    var unlearnable = 0
    for (index, item) in items.enumerated() {
      let gold = Array(item.labels)
      let keys = Array(item.keys.lowercased())
      var spans = lattice.segment(item.keys)
      let wasRight = same(labelsOf(spans), item.labels)
      if wasRight { right[index * 4 / max(items.count, 1)] += 1 }
      if item.labels.contains("E") {
        mixed = (mixed.right + (wasRight ? 1 : 0), mixed.all + 1)
      } else {
        japanese = (japanese.right + (wasRight ? 1 : 0), japanese.all + 1)
      }
      let before = lattice.tuning.bias
      for _ in 0..<learnRounds where !same(labelsOf(spans), item.labels) {
        var position = 0
        for span in spans {
          defer { position += span.keys.count }
          if span.english, !span.symbol, gold[position..<position + span.keys.count].contains("J") {
            lattice.tuning.bias[span.keys.lowercased(), default: 0] += learnStep
          }
        }
        let predicted = Array(labelsOf(spans))
        var start = 0
        while start < gold.count {
          guard gold[start] == "E" else {
            start += 1
            continue
          }
          var end = start
          while end < gold.count, gold[end] == "E" { end += 1 }
          if predicted[start..<end].contains("J")
            || (start > 0 && predicted[start - 1] == "E" && gold[start - 1] != "E")
            || (end < gold.count && predicted[end] == "E" && gold[end] != "E")
          {
            lattice.tuning.bias[String(keys[start..<end]), default: 0] -= learnStep
          }
          start = end
        }
        spans = lattice.segment(item.keys)
      }
      if !same(labelsOf(spans), item.labels) {
        // nothing the user could teach makes this item right: nothing is learned from it
        lattice.tuning.bias = before
        unlearnable += 1
      } else if learnSlack > 0 {
        for (word, bias) in lattice.tuning.bias where bias != before[word] ?? 0 {
          lattice.tuning.bias[word] = bias + (bias < (before[word] ?? 0) ? -learnSlack : learnSlack)
        }
      }
    }
    if online {
      print(
        "online (right before its correction, every item corrected): with English \(mixed.right)/\(mixed.all), Japanese only \(japanese.right)/\(japanese.all)"
      )
      return
    }
    let quarter = max(items.count / 4, 1)
    print(
      "learned from \(items.count) items: \(lattice.tuning.bias.count) words with a bias, \(unlearnable) items not learnable; right before the correction, by quarter: "
        + right.map { String(format: "%.1f%%", Double($0) / Double(quarter) * 100) }.joined(separator: " "))
  }
  var written: [[String: Any]] = []
  if let learnPath {
    lattice.tuning.unknownScale = scales[0]
    learn(load(learnPath))
  }
  for path in args {
    let items = load(path)
    let name = URL(filePath: path).deletingPathExtension().lastPathComponent
    for weight in weights {
      for offset in offsets {
        for zipf in zipfs {
          for unknown in unknowns {
            for scale in scales {
              lattice.tuning.unknownScale = scale
              lattice.tuning.weight = weight
              lattice.tuning.offset = Int(offset)
              lattice.tuning.minZipf = zipf
              lattice.tuning.unknownWeight = unknown
              var exact = 0
              var falseEnglish = 0
              var missedEnglish = 0
              var prefixCount = 0
              var prefixWrong = 0
              let start = Date()
              written = []
              for item in items {
                var spans = lattice.segment(item.keys, banned: [], required: [], typing: typing).spans
                // what the IME shows: unknown letters among kana are no English (`isConfident`)
                if confident, !lattice.isConfident(spans) {
                  spans = spans.map {
                    $0.english && !$0.symbol ? MixedInputLattice.Span(english: false, keys: $0.keys, kana: $0.keys) : $0
                  }
                }
                if prefixes {
                  // every beginning of the item as it is typed: how often English shows where the item has none
                  let keys = Array(item.keys)
                  let gold = Array(item.labels)
                  for length in 1..<keys.count {
                    let part = lattice.segment(
                      String(keys[..<length]), banned: [], required: [], typing: true, settled: settled
                    ).spans
                    guard lattice.isConfident(part) || !confident else {
                      prefixCount += 1
                      continue
                    }
                    prefixCount += 1
                    var position = 0
                    var wrong = false
                    for span in part {
                      // English over keys of a Japanese word, other than the last word being typed
                      if span.english, !span.symbol,
                        gold[position..<position + span.keys.count].allSatisfy({ $0 == "J" })
                      {
                        wrong = true
                      }
                      position += span.keys.count
                    }
                    if wrong {
                      prefixWrong += 1
                      if showErrors {
                        print(
                          "   … "
                            + part.suffix(3).map {
                              $0.symbol ? $0.keys : $0.english ? "[\($0.keys)]" : $0.kana + $0.pending
                            }.joined(separator: " "))
                      }
                    }
                  }
                }
                let labels = labelsOf(spans)
                let pairs = zip(labels, item.labels)
                let wrongE = pairs.contains { $0 == "E" && $1 == "J" }
                let wrongJ = pairs.contains { $0 == "J" && $1 == "E" }
                if same(labels, item.labels) { exact += 1 }
                if wrongE { falseEnglish += 1 }
                if wrongJ { missedEnglish += 1 }
                if showErrors, !same(labels, item.labels) {
                  print(
                    "   \(item.keys) → "
                      + spans.map { $0.symbol ? $0.keys : $0.english ? "[\($0.keys)]" : $0.kana }.joined(separator: " ")
                  )
                }
                func json(_ spans: [MixedInputLattice.Span]) -> [[String: Any]] {
                  spans.map { ["english": $0.english, "keys": $0.keys, "kana": $0.kana] }
                }
                var record: [String: Any] = ["keys": item.keys, "labels": labels, "spans": json(spans)]
                if alternatives {
                  // other readings of the item, one change each: without one of the English words, or with one that
                  // a reading with cheaper English (and readable spellings as English) has
                  func ranges(_ spans: [MixedInputLattice.Span]) -> [Range<Int>] {
                    var position = 0
                    var result: [Range<Int>] = []
                    for span in spans {
                      if span.english { result.append(position..<position + span.keys.count) }
                      position += span.keys.count
                    }
                    return result
                  }
                  let cost = lattice.segment(item.keys, banned: [], required: []).cost
                  let mine = ranges(spans)
                  var liberal = lattice
                  liberal.tuning.offset += liberalOffset
                  liberal.tuning.japaneseFirstLength = 1
                  liberal.tuning.minZipf = -100
                  let others = ranges(liberal.segment(item.keys)).filter { !mine.contains($0) }
                  var seen: Set<String> = [labels]
                  var list: [[String: Any]] = []
                  func add(_ result: (spans: [MixedInputLattice.Span], cost: Int?)) {
                    guard let c = result.cost, let cost, seen.insert(labelsOf(result.spans)).inserted else { return }
                    list.append([
                      "spans": json(result.spans), "cost": c - cost, "right": same(labelsOf(result.spans), item.labels),
                    ])
                  }
                  for range in mine { add(lattice.segment(item.keys, banned: [range], required: [])) }
                  for range in others { add(lattice.segment(item.keys, banned: [], required: [range])) }
                  if others.count > 1 { add(lattice.segment(item.keys, banned: [], required: others)) }
                  record["alternatives"] = list
                  record["right"] = same(labels, item.labels)
                }
                written.append(record)
              }
              print(
                String(
                  format:
                    "%@ weight %.2f offset %d min-zipf %.1f unknown %.1f scale %.1f: exact %d/%d (%.1f%%), Japanese read as English %d, English read as Japanese %d | %.2f ms per item",
                  name, weight, Int(offset), zipf, unknown, scale, exact, items.count,
                  Double(exact) / Double(max(items.count, 1)) * 100, falseEnglish, missedEnglish,
                  Date().timeIntervalSince(start) * 1000 / Double(max(items.count, 1))))
              if prefixes { print("   beginnings with English over Japanese keys: \(prefixWrong)/\(prefixCount)") }
            }
          }
        }
      }
    }
  }
  if let onlinePath { learn(load(onlinePath), online: true) }
  if let out,
    let data = try? JSONSerialization.data(withJSONObject: written, options: [.prettyPrinted, .withoutEscapingSlashes])
  {
    try? data.write(to: URL(filePath: out))
  }
}
