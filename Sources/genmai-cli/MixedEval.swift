// genmai-cli mixed-eval: experimental. Reads romaji keys typed without switching the input source as Japanese and
// English spans (`MixedInputLattice`) and compares them with the labels of a set.
//
//   genmai-cli mixed-eval --english-frequency FILE [--english-words FILE] [--romaji FILE] [--data FILE]
//                         [--weight W[,W...]] [--offset N[,N...]] [--min-zipf Z[,Z...]] [--errors] [--quiet]
//                         [--out FILE] <set.json>...
//
// A set is a list of {"keys": "testgaotita", "labels": "EEEEJJJJJJJ"} (one letter per key). Reported per set and
// tuning: the items read exactly as labelled, the items with a Japanese key read as English, and those with an
// English key read as Japanese. --errors prints the wrong items (not for sets of private text), --out writes the
// spans of the last tuning.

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
  let showErrors = flag("--errors")
  let gaps = numbers("--gap-cost", Double(standard.gapCost))
  let registered = option("--registered")
  let out = option("--out")
  guard let frequencyPath = option("--english-frequency"), !args.isEmpty else {
    fail("usage: genmai-cli mixed-eval --english-frequency FILE [--weight W,...] [--offset N,...] [--min-zipf Z,...] [--unknown-weight W,...] [--errors] [--out FILE] <set.json>...")
  }
  func text(_ path: String) -> String {
    guard let s = try? String(contentsOfFile: path, encoding: .utf8) else { fail("cannot read \(path)") }
    return s
  }
  let scorer: AIDictionaryScorer
  do { scorer = try AIDictionaryScorer(dataManager: try OssDataManager.create(path: dataPath)) } catch {
    fail("cannot load \(dataPath): \(error)")
  }
  var lattice = MixedInputLattice(
    scorer: scorer, table: RomajiTable(tsv: text(romajiPath)),
    english: EnglishWordModel(frequencies: text(frequencyPath), spellings: text(wordsPath)))
  if let registered { lattice.tuning.registered = Set(text(registered).split(whereSeparator: \.isNewline).map { $0.lowercased() }) }
  lattice.tuning.gapCost = Int(gaps[0])
  if let cost = option("--registered-cost").flatMap(Int.init) { lattice.tuning.registeredCost = cost }
  struct Item: Decodable {
    var keys: String
    var labels: String
  }
  var written: [[String: Any]] = []
  for path in args {
    guard let data = FileManager.default.contents(atPath: path),
      let items = try? JSONDecoder().decode([Item].self, from: data)
    else { fail("cannot read \(path)") }
    let name = URL(filePath: path).deletingPathExtension().lastPathComponent
    for weight in weights {
      for offset in offsets {
        for zipf in zipfs {
          for unknown in unknowns {
            lattice.tuning.weight = weight
            lattice.tuning.offset = Int(offset)
            lattice.tuning.minZipf = zipf
            lattice.tuning.unknownWeight = unknown
            var exact = 0
            var falseEnglish = 0
            var missedEnglish = 0
            let start = Date()
            written = []
            for item in items {
              let spans = lattice.segment(item.keys)
              let labels = spans.map { String(repeating: $0.symbol ? "P" : $0.english ? "E" : "J", count: $0.keys.count) }.joined()
              let pairs = zip(labels, item.labels)
              let wrongE = pairs.contains { $0 == "E" && $1 == "J" }
              let wrongJ = pairs.contains { $0 == "J" && $1 == "E" }
              if labels == item.labels { exact += 1 }
              if wrongE { falseEnglish += 1 }
              if wrongJ { missedEnglish += 1 }
              if showErrors, labels != item.labels {
                print("   \(item.keys) → " + spans.map { $0.symbol ? $0.keys : $0.english ? "[\($0.keys)]" : $0.kana }.joined(separator: " "))
              }
              written.append(["keys": item.keys, "labels": labels, "spans": spans.map { ["english": $0.english, "keys": $0.keys, "kana": $0.kana] as [String: Any] }])
            }
            print(
              String(
                format: "%@ weight %.2f offset %d min-zipf %.1f unknown %.1f: exact %d/%d (%.1f%%), Japanese read as English %d, English read as Japanese %d | %.2f ms per item",
                name, weight, Int(offset), zipf, unknown, exact, items.count,
                Double(exact) / Double(max(items.count, 1)) * 100, falseEnglish, missedEnglish,
                Date().timeIntervalSince(start) * 1000 / Double(max(items.count, 1))))
          }
        }
      }
    }
  }
  if let out, let data = try? JSONSerialization.data(withJSONObject: written, options: [.prettyPrinted, .withoutEscapingSlashes]) {
    try? data.write(to: URL(filePath: out))
  }
}
