// genmai-cli learn-eval: what learning from corrections (`AIChoiceMemory`) does to the AI conversion.
//
//   genmai-cli learn-eval [--mode none|score|hints|both|rule] [--passes N] [--teach all|even] [--limit N]
//                         [--noise PERCENT] [--carry] [--measure-only SET.json]... [--out-dir DIR] [--model DIR]
//                         [--slack X] [--max-bias X] [--max-step X]
//                         [--show] <anco-format set.json>...
//
// Every item is typed and converted through the real session layer like `session-eval --settle idle` (the AI
// result is ready at SPACE). Pass 0 converts every item with an empty memory. In the passes 1...N (default 2) a
// simulated user corrects every wrong conversion (--teach even: only the items with an even index): the conversion
// shown is compared with the answer nearest to it and the differences are learned like a commit of that answer
// (`AIConversionHook.teach`); then ESC ESC cancels, so Mozc itself learns nothing and only the memory changes.
// Learning is online: a correction applies to the items after it in the same pass.
//
// Modes: none (learning off), score (the model scores the remembered words against its own: the default), hints
// (the remembered words are only given to the model as hints in its prompt), both, rule (a remembered word always
// replaces the word it was chosen over: a correction counts as if the model had preferred the shown text by 1000).
//
// Reports per pass the correct items (normalized like session-eval), the items fixed and broken against pass 0
// (with --teach even separately for the taught and the other items) and the corrections learned. --show lists the
// broken items. --out-dir writes <dir>/learn_<mode>_<teach>_<set>.json (every pass's outputs and the memory).
//
// --noise PERCENT: mistaken corrections. In pass 1 that share of the items converted correctly is "corrected" to
// the model's second candidate (a wrong text with the same reading); the later passes correct what is wrong then,
// so they show how fast a mode recovers.
//
// --carry: the sets share one memory, like the texts of one user. Pass 0 of every set comes first (empty memory),
// then the sets are taught one after the other, then a last pass measures every set with everything learned
// ("final"). A set given with --measure-only is not taught: its final pass shows what the corrections of the
// other sets do to texts they were not made in.
//
// --slack, --max-bias, --max-step: `AIChoiceMemory.Tuning`, to compare with the defaults.

import Foundation
import GenmaiAIClient
import GenmaiBase
import GenmaiClient

/// The answer nearest to `text` (edit distance in characters): what a user who changes as little as possible
/// would commit.
private func nearestAnswer(_ answers: [String], to text: String) -> String {
  func distance(_ a: [Character], _ b: [Character]) -> Int {
    var row = Array(0...b.count)
    for i in 0..<a.count {
      var previous = row[0]
      row[0] = i + 1
      for j in 0..<b.count {
        let current = row[j + 1]
        row[j + 1] = min(previous + (a[i] == b[j] ? 0 : 1), row[j] + 1, current + 1)
        previous = current
      }
    }
    return row[b.count]
  }
  let t = Array(text)
  return answers.min { distance(Array($0), t) < distance(Array($1), t) } ?? ""
}

@MainActor
func runLearnEval(_ arguments: [String]) async {
  var args = arguments
  func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return v
  }
  func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
  }
  setvbuf(stdout, nil, _IOLBF, 0)  // a line per pass, also into a pipe
  let mode = option("--mode") ?? "score"
  guard ["none", "score", "hints", "both", "rule"].contains(mode) else {
    fail("--mode must be none, score, hints, both or rule")
  }
  let passes = option("--passes").flatMap(Int.init) ?? 2
  let teach = option("--teach") ?? "all"
  guard teach == "all" || teach == "even" else { fail("--teach must be all or even") }
  let limit = option("--limit").flatMap(Int.init)
  let noise = option("--noise").flatMap(Int.init) ?? 0
  var tuning = AIChoiceMemory.Tuning()
  if let v = option("--slack").flatMap(Double.init) { tuning.slack = v }
  if let v = option("--max-bias").flatMap(Double.init) { tuning.maxBias = v }
  if let v = option("--max-step").flatMap(Double.init) { tuning.maxStep = v }
  let outDir = option("--out-dir")
  let model = option("--model")
  let show = flag("--show")
  let carry = flag("--carry")
  var measured: [String] = []
  while let path = option("--measure-only") {
    measured.append(path)
  }
  if args.isEmpty {
    fail(
      "usage: genmai-cli learn-eval [--mode none|score|hints|both|rule] [--passes N] [--teach all|even] [--limit N] [--noise PERCENT] [--carry] [--measure-only SET.json]... [--out-dir D] [--show] <set.json>..."
    )
  }
  if !measured.isEmpty && !carry {
    fail("--measure-only needs --carry")
  }

  // A temporary user profile: no learning data of the user is read or written.
  let profile = FileManager.default.temporaryDirectory.appending(path: "genmai-learn-eval-\(getpid())")
  try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: profile) }
  SystemUtil.setUserProfileDirectory(profile.path)

  var settings = AIConversionSettings(
    enabled: true, learnChoices: mode != "none", choiceHints: mode == "hints" || mode == "both",
    choiceScores: mode == "score" || mode == "both" || mode == "rule")
  if let model {
    settings.modelDirectory = model
  } else if let e = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] {
    settings.modelDirectory = e
  }
  let hook = AIConversionHook.makeGenmai(settings: settings)
  hook.choices.tuning = tuning
  await hook.genmai?.waitUntilLoaded()
  guard hook.augmenter.status == .ready else {
    fail("the AI model is not available: \(hook.augmenter.status) (\(settings.resolvedModelDirectory.path))")
  }
  let backend = SessionHandlerBackend(aiHook: hook)
  guard backend.isAvailable else {
    fail("the Zakkoku engine is not available: \(String(describing: backend.loadError))")
  }
  await hook.waitForReadingCheck()
  print(
    "learn-eval: mode \(mode), teach \(teach), \(passes) passes\(noise > 0 ? ", noise \(noise) %" : "")\(carry ? ", one memory for all sets" : ""), slack \(tuning.slack), max bias \(tuning.maxBias), max step \(tuning.maxStep), model \(settings.resolvedModelDirectory.path)"
  )
  let runner = SessionEvalRunner(backend: backend, hook: hook, settle: .idle)

  /// One set with what its passes gave.
  final class SetRun {
    let name: String
    let items: [EvalItem]
    let taught: Bool
    var baseline: [Bool] = []
    var baselineOutputs: [String] = []
    var document: [[String: Any]] = []
    init(name: String, items: [EvalItem], taught: Bool) {
      self.name = name
      self.items = items
      self.taught = taught
    }
  }

  /// Converts every item of `set` once. `teaching`: wrong conversions are corrected (and in pass 1 the mistaken
  /// corrections of --noise are made). Prints the pass's line and keeps its outputs.
  func runPass(_ set: SetRun, label: String, pass: Int, teaching: Bool) async {
    let items = set.items
    var correct: [Bool] = []
    var outputs: [[String: Any]] = []
    var taught = 0
    var unteachable = 0
    var learned = 0
    var mistaken = 0
    var broken: [String] = []
    let start = Date()
    for (index, item) in items.enumerated() {
      let teaches = teaching && mode != "none" && (teach == "all" || index % 2 == 0)
      let answers = Set(item.answers.map(scoreNorm))
      var corrections: [AIChoiceMemory.Correction] = []
      var corrected = false
      var mistake = false
      let r = await runner.run(item) { top in
        guard teaches else { return }
        var target: String?
        if !answers.contains(scoreNorm(top)) {
          target = nearestAnswer(item.answers, to: top)
        } else if pass == 1, (index * 7919 + 13) % 100 < noise,
          let other = hook.lastConversion?.texts.first(where: { $0 != top && !answers.contains(scoreNorm($0)) })
        {
          // a mistaken correction: the user picks a wrong candidate
          target = other
          mistake = true
        }
        guard let target else { return }
        corrected = true
        corrections = await hook.teach(committedText: target, margin: mode == "rule" ? 1000 : nil)
      }
      let ok = answers.contains(scoreNorm(r.top))
      correct.append(ok)
      if corrected {
        if mistake {
          mistaken += 1
        } else {
          taught += 1
          if corrections.isEmpty { unteachable += 1 }
        }
        learned += corrections.count
      }
      if pass == 0 {
        set.baselineOutputs.append(r.top)
      } else if set.baseline[index] && !ok {
        broken.append(
          "   broken: \(item.query) [\(item.context.suffix(24))] 正解:\(item.answers[0]) 学習前:\(set.baselineOutputs[index]) 学習後:\(r.top)"
        )
      }
      outputs.append([
        "query": item.query, "answers": item.answers, "left_context": item.context, "output": r.top,
        "correct": ok, "taught": corrected, "mistaken": mistake,
        "corrections": corrections.map { ["reading": $0.reading, "shown": $0.shown, "chosen": $0.chosen] },
      ])
    }
    if pass == 0 { set.baseline = correct }
    let count = max(items.count, 1)
    let right = correct.filter { $0 }.count
    var line = String(
      format: "%@ [%@ %@]: correct %d/%d (%.1f%%)", set.name, mode, label, right, items.count,
      Double(right) / Double(count) * 100)
    if pass > 0 {
      func changes(_ keep: (Int) -> Bool) -> (fixed: Int, broken: Int, total: Int, right: Int) {
        var result = (fixed: 0, broken: 0, total: 0, right: 0)
        for i in items.indices where keep(i) {
          result.total += 1
          if correct[i] { result.right += 1 }
          if !set.baseline[i] && correct[i] { result.fixed += 1 }
          if set.baseline[i] && !correct[i] { result.broken += 1 }
        }
        return result
      }
      let all = changes { _ in true }
      line += "  fixed \(all.fixed), broken \(all.broken)"
      if teach == "even", set.taught {
        let even = changes { $0 % 2 == 0 }
        let odd = changes { $0 % 2 == 1 }
        line +=
          "  | taught half: \(even.right)/\(even.total) fixed \(even.fixed) broken \(even.broken)"
          + "  | other half: \(odd.right)/\(odd.total) fixed \(odd.fixed) broken \(odd.broken)"
      }
      if teaching {
        line += "  | corrected \(taught) items (\(unteachable) gave no correction), \(learned) corrections"
        if mistaken > 0 { line += ", \(mistaken) mistaken corrections" }
      }
      line += ", memory \(hook.choices.entries.count) entries"
    }
    line += String(format: "  (%.0f s)", Date().timeIntervalSince(start))
    print(line)
    if show {
      for b in broken { print(b) }
    }
    set.document.append(["pass": label, "items": outputs])
  }

  func load(_ path: String, taught: Bool) -> SetRun {
    var items = (try? loadSet(path)) ?? []
    if let limit { items = Array(items.prefix(limit)) }
    return SetRun(name: URL(filePath: path).deletingPathExtension().lastPathComponent, items: items, taught: taught)
  }
  let sets = args.map { load($0, taught: true) } + measured.map { load($0, taught: false) }

  func forget() {
    hook.choices.clear()
    hook.augmenter.invalidateDictionaryResults()
  }

  if carry {
    forget()
    for set in sets {
      await runPass(set, label: "pass 0", pass: 0, teaching: false)
    }
    for set in sets where set.taught {
      for pass in 1...max(passes, 1) {
        await runPass(set, label: "pass \(pass)", pass: pass, teaching: true)
      }
    }
    for set in sets {
      await runPass(set, label: "final", pass: passes + 1, teaching: false)
    }
  } else {
    for set in sets {
      forget()
      for pass in 0...passes {
        await runPass(set, label: "pass \(pass)", pass: pass, teaching: pass > 0)
      }
    }
  }

  if let outDir {
    let memory = hook.choices.entries.map {
      [
        "reading": $0.reading, "surface": $0.surface, "bias": $0.bias, "chosen": $0.chosen, "replaced": $0.replaced,
      ] as [String: Any]
    }
    try? FileManager.default.createDirectory(at: URL(filePath: outDir), withIntermediateDirectories: true)
    for set in sets {
      // without --carry the memory written is the last set's
      let doc: [String: Any] = [
        "mode": mode, "teach": teach, "noise": noise, "carry": carry, "taught": set.taught, "passes": set.document,
        "memory": memory,
      ]
      let suffix = (noise > 0 ? "_noise\(noise)" : "") + (carry ? "_carry" : "")
      let url = URL(filePath: outDir).appending(path: "learn_\(mode)_\(teach)\(suffix)_\(set.name).json")
      if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: url)
      }
    }
  }
}
