// genmai-cli live-eval: what live conversion shows while typing and what Enter commits.
//
//   genmai-cli live-eval [--typing-ms N[,N]] [--enter-delay-ms N[,N]] [--commit-wait-ms N] [--refine-delay-ms N]
//                        [--draft-beams N] [--limit N] [--errors]
//                        [--out-dir DIR] [--model DIR] <anco-format set.json>...
//
// Every item is typed in real time through the session layer (one kana every --typing-ms, default 120) and the
// input controller's part of live conversion is done as `GenmaiInputController` does it: after every key the text
// to show is asked from the hook (`liveConversionText`), a result that arrives later refreshes the suggestion
// (MOVE_CURSOR) and the text, and Enter waits for a result in flight (`liveCommitWait`, --commit-wait-ms, default
// the IME's) before it commits what is shown. Enter is tried --enter-delay-ms after the last kana (default 0 and
// one typing interval; the text is only read, then the composition is cancelled, so Mozc learns nothing).
//
// Reports per typing interval and Enter delay: the committed texts that are an answer, how many were the AI result
// of the whole reading (not an earlier result with kana after it), and Enter's wait; and for the typing: how long
// after a key the conversion of the composition including it was shown (and how often before the next key), and
// the rewrites: results that changed text shown converted before (more than the last two characters of the
// previous result).

import Foundation
import GenmaiAIClient
import GenmaiBase
import GenmaiClient
import GenmaiProtocol

private enum Arrival: Sendable {
  case update(Bool)
  case deadline
}

/// Waits for `update` until `deadline`, without blocking on the one that loses.
private func wait(for update: Task<Bool, Never>, until deadline: ContinuousClock.Instant) async -> Arrival {
  let (events, sink) = AsyncStream<Arrival>.makeStream()
  let work = Task.detached { sink.yield(.update(await update.value)) }
  let timer = Task.detached {
    try? await Task.sleep(until: deadline, clock: .continuous)
    sink.yield(.deadline)
  }
  var result = Arrival.deadline
  for await event in events {
    result = event
    break
  }
  work.cancel()
  timer.cancel()
  sink.finish()
  return result
}

private func milliseconds(_ d: Duration) -> Double {
  let (s, a) = d.components
  return Double(s) * 1000 + Double(a) / 1e15
}

@MainActor
private final class LiveEvalRunner {
  let hook: AIConversionHook
  let client: InProcessClient
  let typingInterval: Duration
  let enterDelays: [Duration]
  let commitWait: Duration?
  let clock = ContinuousClock()

  struct Commit {
    var text: String
    /// The text was the AI result of the whole reading.
    var current: Bool
    /// How long Enter waited for the result in flight (ms; 0: nothing to wait for).
    var waited: Double
  }

  struct ItemResult {
    var commits: [Commit] = []
    /// Per key: ms until the conversion of the composition including the key was shown; nil: not before the next
    /// key (or Enter).
    var shown: [Double?] = []
    var results = 0
    var rewrites = 0
    var kana = ""
    /// The time each call into the engine kept the main thread (ms), with the length of the composition: keys, and
    /// the refreshes that show an AI result.
    var keyCalls: [(length: Int, ms: Double)] = []
    var refreshCalls: [(length: Int, ms: Double)] = []
  }

  init(
    backend: SessionHandlerBackend, hook: AIConversionHook, typingInterval: Duration, enterDelays: [Duration],
    commitWait: Duration?
  ) {
    self.hook = hook
    self.typingInterval = typingInterval
    self.enterDelays = enterDelays
    self.commitWait = commitWait
    client = InProcessClient.make(backend: backend)
    var on = KeyEvent()
    on.specialKey = .on
    on.mode = .hiragana
    _ = client.sendKey(on)
  }

  /// MOVE_CURSOR to the current position: re-runs the suggestion (and with it the live conversion) of the unchanged
  /// composition, as `GenmaiInputController.requestSuggestionAgain`.
  private func refresh(_ output: Output) -> Output {
    var command = SessionCommand()
    command.type = .moveCursor
    command.cursorPosition = output.preedit.cursor
    return client.sendCommand(command) ?? output
  }

  func run(_ item: EvalItem) async -> ItemResult {
    hook.noteSurroundingText(item.context)
    var context = Context()
    context.precedingText = String(item.context.suffix(20))
    var result = ItemResult()
    var output = Output()
    /// The last AI result shown (the conversion of a whole reading).
    var lastResult: String?
    var keys = 0

    /// What the composition shows for `output`; notes a new AI result.
    func show(_ output: Output) -> (text: String, current: Bool) {
      let live = hook.liveConversionText(for: output)
      let text = live ?? output.preedit.segment.map(\.value).joined()
      let current = hook.isLiveConversionCurrent(for: output)
      if current, text != lastResult {
        if let lastResult {
          // text shown converted before changed (the last two characters are okurigana / particles in flux)
          let old = Array(lastResult)
          let common = zip(old, Array(text)).prefix { $0 == $1 }.count
          if common < old.count - 2 {
            result.rewrites += 1
          }
        }
        result.results += 1
        lastResult = text
      }
      return (text, current)
    }

    /// Shows the results that arrive until `deadline`; returns when the result of the composition was shown
    /// (nil: not until the deadline).
    func follow(until deadline: ContinuousClock.Instant, since key: ContinuousClock.Instant) async -> Double? {
      var shownAfter: Double? = show(output).current ? milliseconds(clock.now - key) : nil
      while clock.now < deadline, let update = hook.suggestionUpdate() {
        guard case .update(let changed) = await wait(for: update, until: deadline) else { break }
        guard changed else { break }
        let began = clock.now
        output = refresh(output)
        _ = hook.liveConversionText(for: output)
        result.refreshCalls.append((keys, milliseconds(clock.now - began)))
        if show(output).current, shownAfter == nil {
          shownAfter = milliseconds(clock.now - key)
        }
      }
      return shownAfter
    }

    let start = clock.now
    var first = true
    for c in item.query {
      let at = start + typingInterval * keys
      try? await clock.sleep(until: at)
      var key = KeyEvent()
      key.keyString = String(c)
      key.mode = .hiragana
      let pressed = clock.now
      output = client.sendKey(key, context: first ? context : nil) ?? output
      first = false
      keys += 1
      _ = hook.liveConversionText(for: output)
      result.keyCalls.append((keys, milliseconds(clock.now - pressed)))
      let isLast = keys == item.query.count
      // the last key is followed until the first Enter
      let deadline = isLast ? start + typingInterval * (keys - 1) + (enterDelays.first ?? .zero) : at + typingInterval
      result.shown.append(await follow(until: deadline, since: pressed))
    }
    result.kana = output.preedit.segment.map(\.value).joined()
    let lastKey = start + typingInterval * (keys - 1)
    for delay in enterDelays {
      _ = await follow(until: lastKey + delay, since: lastKey)
      try? await clock.sleep(until: lastKey + delay)
      // Enter: wait for the result in flight (bounded), ask the suggestion again, commit what is shown
      let pressed = clock.now
      var waited = 0.0
      if let gate = hook.liveCommitWait(timeout: commitWait) {
        await gate.value
        waited = milliseconds(clock.now - pressed)
      }
      output = refresh(output)
      let shown = show(output)
      result.commits.append(Commit(text: shown.text, current: shown.current, waited: waited))
    }
    var escape = KeyEvent()
    escape.specialKey = .escape
    _ = client.sendKey(escape)
    _ = client.sendKey(escape)
    return result
  }
}

@MainActor
func runLiveEval(_ arguments: [String]) async {
  setvbuf(stdout, nil, _IOLBF, 0)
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
  func numbers(_ name: String, _ fallback: [Int]) -> [Int] {
    option(name).map { $0.split(separator: ",").compactMap { Int($0) } } ?? fallback
  }
  let typing = numbers("--typing-ms", [120])
  let enterDelays = option("--enter-delay-ms").map { $0.split(separator: ",").compactMap { Int($0) } }
  let commitWait = option("--commit-wait-ms").flatMap(Int.init).map { Duration.milliseconds($0) }
  let refineDelay = option("--refine-delay-ms").flatMap(Int.init)
  let draftBeams = option("--draft-beams").flatMap(Int.init)
  let limit = option("--limit").flatMap(Int.init)
  let outDir = option("--out-dir")
  let model = option("--model")
  let errors = flag("--errors")
  if args.isEmpty || typing.isEmpty {
    fail(
      "usage: genmai-cli live-eval [--typing-ms N[,N]] [--enter-delay-ms N[,N]] [--commit-wait-ms N] [--refine-delay-ms N] [--draft-beams N] [--limit N] [--errors] [--out-dir D] <set.json>..."
    )
  }

  // A temporary user profile: no learning data of the user is read or written.
  let profile = FileManager.default.temporaryDirectory.appending(path: "genmai-live-eval-\(getpid())")
  try? FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: profile) }
  SystemUtil.setUserProfileDirectory(profile.path)

  var settings = AIConversionSettings(enabled: true, liveConversion: true, learnChoices: false)
  if let refineDelay { settings.refineDelayMilliseconds = refineDelay }
  if let draftBeams { settings.draftBeams = draftBeams }
  if flag("--no-typo-correction") { settings.typoCorrection = false }
  if let model {
    settings.modelDirectory = model
  } else if let e = ProcessInfo.processInfo.environment["GENMAI_MODEL_DIR"] {
    settings.modelDirectory = e
  }
  let hook = AIConversionHook.makeGenmai(settings: settings)
  await hook.genmai?.waitUntilLoaded()
  guard hook.augmenter.status == .ready else {
    fail("the AI model is not available: \(hook.augmenter.status) (\(settings.resolvedModelDirectory.path))")
  }
  let backend = SessionHandlerBackend(aiHook: hook)
  guard backend.isAvailable else {
    fail("the Genmai engine is not available: \(String(describing: backend.loadError))")
  }
  await hook.waitForReadingCheck()
  print(
    "live-eval: Enter waits at most \(Int(milliseconds(commitWait ?? settings.liveCommitWait))) ms, exact conversion after \(settings.sanitized.refineDelayMilliseconds) ms, \(settings.sanitized.draftBeams) draft beams, model \(settings.resolvedModelDirectory.path)")

  for path in args {
    var items = (try? loadSet(path)) ?? []
    if let limit { items = Array(items.prefix(limit)) }
    let name = URL(filePath: path).deletingPathExtension().lastPathComponent
    for interval in typing {
      let delays = enterDelays ?? [0, interval]
      let runner = LiveEvalRunner(
        backend: backend, hook: hook, typingInterval: .milliseconds(interval),
        enterDelays: delays.map { Duration.milliseconds($0) }, commitWait: commitWait)
      var results: [LiveEvalRunner.ItemResult] = []
      let start = Date()
      for item in items {
        results.append(await runner.run(item))
      }
      let count = max(items.count, 1)
      let keys = results.reduce(0) { $0 + $1.shown.count }
      let shown = results.flatMap { $0.shown.compactMap { $0 } }
      let rewrites = results.reduce(0) { $0 + $1.rewrites }
      let updates = results.reduce(0) { $0 + $1.results }
      print(
        String(
          format:
            "%@ [typing %d ms]: %d items, %d keys (%.0f s) | conversion shown before the next key %.1f%% of the keys, after median %.0f / p90 %.0f ms | %d results shown, %d rewrote earlier text (%.1f%%; %.2f per item, %d items)",
          name, interval, items.count, keys, Date().timeIntervalSince(start),
          Double(shown.count) / Double(max(keys, 1)) * 100, median(shown), percentile(shown, 0.9), updates, rewrites,
          Double(rewrites) / Double(max(updates, 1)) * 100, Double(rewrites) / Double(count),
          results.filter { $0.rewrites > 0 }.count))
      for (from, to) in [(1, 20), (21, 40), (41, 80), (81, 160), (161, Int.max)] {
        let key = results.flatMap { $0.keyCalls.filter { (from...to).contains($0.length) }.map(\.ms) }
        let refresh = results.flatMap { $0.refreshCalls.filter { (from...to).contains($0.length) }.map(\.ms) }
        guard !key.isEmpty else { continue }
        print(
          String(
            format:
              "   composition of %d%@ kana: a key keeps the main thread median %.0f / p90 %.0f / max %.0f ms, showing a result %.0f / %.0f / %.0f ms",
            from, to == Int.max ? " or more" : "-\(to)", median(key), percentile(key, 0.9), key.max() ?? 0,
            median(refresh), percentile(refresh, 0.9), refresh.max() ?? 0))
      }
      var document: [[String: Any]] = []
      for (d, delay) in delays.enumerated() {
        var right = 0
        var current = 0
        var kana = 0
        var waits: [Double] = []
        var wrong: [String] = []
        for (item, r) in zip(items, results) {
          let commit = r.commits[d]
          let answers = Set(item.answers.map(scoreNorm))
          let ok = answers.contains(scoreNorm(commit.text))
          if ok { right += 1 }
          if commit.current { current += 1 }
          if commit.text == r.kana && !ok { kana += 1 }
          if commit.waited > 0 { waits.append(commit.waited) }
          if !ok {
            wrong.append(
              "   \(commit.current ? " " : "*") \(item.query) → \(commit.text)  正解:\(item.answers[0])")
          }
        }
        print(
          String(
            format:
              "   Enter %d ms after the last kana: correct %d/%d (%.1f%%) | the result of the whole reading %.1f%%, kana as typed %d | waited for %d (median %.0f / p90 %.0f / max %.0f ms)",
            delay, right, items.count, Double(right) / Double(count) * 100, Double(current) / Double(count) * 100,
            kana, waits.count, median(waits), percentile(waits, 0.9), waits.max() ?? 0))
        if errors {
          for w in wrong { print(w) }
        }
        document.append([
          "enter_delay_ms": delay, "correct": right,
          "items": zip(items, results).map { item, r in
            [
              "query": item.query, "answers": item.answers, "committed": r.commits[d].text,
              "current": r.commits[d].current, "waited_ms": r.commits[d].waited, "rewrites": r.rewrites,
              "results": r.results,
            ] as [String: Any]
          },
        ])
      }
      if let outDir {
        try? FileManager.default.createDirectory(at: URL(filePath: outDir), withIntermediateDirectories: true)
        let url = URL(filePath: outDir).appending(path: "live_\(name)_\(interval)ms.json")
        let doc: [String: Any] = [
          "typing_ms": interval, "commit_wait_ms": milliseconds(commitWait ?? settings.liveCommitWait),
          "refine_delay_ms": settings.sanitized.refineDelayMilliseconds, "enter": document,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys]) {
          try? data.write(to: url)
        }
      }
    }
  }
}
