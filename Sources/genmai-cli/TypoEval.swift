// genmai-cli typo-eval: the numbers behind the correction of typing errors (`AITypoCorrector`).
// A set is a .json array of {query, answer, left_context[, meant]}: `query` is the reading typed, `meant` the
// reading meant if a key was mistyped (Tools/make_typos.py).
// - without --model: for each gain, how often a correction is offered and whether it is the reading meant
//   (a set typed correctly: every correction is one too many), and the time of the search;
// - with --model: also converts the reading typed and the corrections with the model and writes one row per item
//   to --out (readings, gains, the model's texts and scores) for choosing the thresholds.

import Foundation
import GenmaiAI
import GenmaiClient
import GenmaiCore

@MainActor func runTypoEval(_ arguments: [String]) async {
  args = arguments
  let limit = option("--limit").flatMap(Int.init)
  let minGain = option("--min-gain").flatMap(Int.init) ?? 0
  let useModel = flag("--model")
  let show = flag("--show")
  // every beginning of each reading (3 kana or more), as the composition is while it is typed
  let prefixes = flag("--prefixes")
  let profile = flag("--profile")
  let out = option("--out")
  let dataPath = option("--data") ?? OssDataManager.defaultDataPath
  guard !args.isEmpty else {
    fail("usage: genmai-cli typo-eval [--limit N] [--min-gain N] [--model] [--out FILE] [--show] [--data FILE] <set.json>...")
  }
  let corrector: AITypoCorrector
  let checker: AIReadingChecker
  do {
    let dataManager = try OssDataManager.create(path: dataPath)
    guard let c = AITypoCorrector(scorer: try AIDictionaryScorer(dataManager: dataManager)) else {
      fail("no romaji table")
    }
    corrector = c
    checker = try AIReadingChecker(dataManager: dataManager)
  } catch {
    fail("cannot load \(dataPath): \(error)")
  }
  let converter: GenmaiConverter? = useModel ? await loadConverter() : nil
  var rows: [[String: Any]] = []
  for path in args {
    guard let data = FileManager.default.contents(atPath: path),
      let json = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
    else { fail("cannot read \(path)") }
    var items = limit.map { Array(json.prefix($0)) } ?? json
    if prefixes {
      items = items.flatMap { item -> [[String: Any]] in
        guard let query = item["query"] as? String, query.count >= 3 else { return [] }
        return (3...query.count).map { n in
          var cut = item
          cut["query"] = String(query.prefix(n))
          cut["meant"] = nil
          cut["answer"] = n == query.count ? item["answer"] : []
          cut["rest"] = query.count - n
          return cut
        }
      }
    }
    let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    var times: [Double] = []
    var found: [(gain: Int, right: Bool)] = []
    var typos = 0
    var top3 = 0
    if profile {
      var n = 0
      var generate = 0.0
      var search = 0.0
      var lookups = 0
      for item in items {
        guard let typed = item["query"] as? String else { continue }
        let p = corrector.profile(typed)
        n += p.candidates
        generate += p.generate
        search += p.search
        lookups += p.lookups
      }
      let count = Double(max(1, items.count))
      print(
        String(
          format: "%@: per item %.0f candidates, making them %.1f ms, pricing them %.1f ms, %.0f lookups", name,
          Double(n) / count, generate * 1000 / count, search * 1000 / count, Double(lookups) / count))
      continue
    }
    for item in items {
      guard let typed = item["query"] as? String else { continue }
      let meant = item["meant"] as? String ?? typed
      if meant != typed { typos += 1 }
      let t = Date()
      let corrections = corrector.corrections(for: typed, minGain: minGain, limit: 3)
      times.append(Date().timeIntervalSince(t) * 1000)
      if let first = corrections.first {
        found.append((first.gain, first.reading == meant))
        if show {
          print(
            "  \(first.reading == meant ? "○" : "×") \(first.gain) [\(first.kind)] \(typed) → \(first.reading)"
              + (meant != typed && first.reading != meant ? "  | meant: \(meant)" : ""))
        }
      } else if show, meant != typed {
        print("  - \(typed)  | meant: \(meant)")
      }
      if corrections.contains(where: { $0.reading == meant }) { top3 += 1 }
      guard let converter else { continue }
      let context = item["left_context"] as? String ?? ""
      var row: [String: Any] = [
        "set": name, "typed": typed, "meant": meant, "answer": item["answer"] ?? [], "context": context,
        "rest": item["rest"] ?? 0,
      ]
      func convert(_ reading: String) async -> [String: Any] {
        guard let raw = try? await converter.convert(reading, context: context, options: GenmaiOptions()),
          let ranked = try? await converter.rerank(raw, context: context), let first = ranked.first
        else { return [:] }
        let literal = ranked.first { checker.isReadable($0.text, reading: reading) }
        // what the augmenter compares
        let rating = (try? await converter.rating(first.text, reading: reading, context: context)) ?? nil
        return [
          "text": first.text, "rerank": first.score, "score": rating ?? first.score,
          "raw": raw.map(\.score).max() ?? 0,
          "literal": literal?.text ?? "", "literal_score": literal?.score ?? 0,
          "off": checker.mismatch(first.text, reading: reading, limit: 3) ?? 4,
        ]
      }
      row["model"] = await convert(typed)
      var list: [[String: Any]] = []
      for c in corrections {
        var entry = await convert(c.reading)
        entry["reading"] = c.reading
        entry["gain"] = c.gain
        entry["kind"] = c.kind
        entry["tail"] = c.tail
        entry["head"] = c.head
        list.append(entry)
      }
      row["corrections"] = list
      rows.append(row)
    }
    times.sort()
    let median = times.isEmpty ? 0 : times[times.count / 2]
    let p90 = times.isEmpty ? 0 : times[min(times.count - 1, times.count * 9 / 10)]
    print(
      String(
        format: "%@: %d items (%d typed with an error), search median %.1f / p90 %.1f / max %.1f ms", name,
        items.count, typos, median, p90, times.last ?? 0))
    if typos > 0 { print("   the reading meant is among the first 3 corrections: \(top3)") }
    for gain in [0, 1000, 2000, 3000, 4000, 5000, 6000, 8000] where gain >= minGain {
      let offered = found.filter { $0.gain >= gain }
      let right = offered.filter(\.right).count
      print(
        "   gain ≥ \(gain): offered \(offered.count)"
          + (typos > 0 ? ", the reading meant \(right), another reading \(offered.count - right)" : " (all unwanted)"))
    }
  }
  if let out, let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]) {
    FileManager.default.createFile(atPath: out, contents: data)
  }
}
