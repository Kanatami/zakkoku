// Tests of live conversion in the input controller (not in Mozc): the composition is shown converted, Enter
// commits what is shown, ESC shows the kana again, a result that arrives late replaces the text, and everything
// else stays Mozc's.

import AppKit
import Carbon
import GenmaiClient
import GenmaiProtocol
import GenmaiRenderer
import Testing

@testable import GenmaiMac

@MainActor
@Suite struct LiveConversionTests {
  /// What the fake AI hook shows for a composition (its kana → the text) and what it was told.
  final class Live {
    var texts: [String: String]
    var committed: [String] = []
    init(_ texts: [String: String]) { self.texts = texts }
  }

  static func key(_ code: Int, _ characters: String) -> KeyEventData {
    KeyEventData(
      type: .keyDown, characters: characters, charactersIgnoringModifiers: characters, modifierFlags: [],
      keyCode: UInt16(code))
  }
  static let letter = key(kVK_ANSI_I, "i")
  static let enter = key(kVK_Return, "\r")
  static let escape = key(kVK_Escape, "\u{1B}")
  static let space = key(kVK_Space, " ")

  /// A controller in hiragana mode with live conversion on.
  static func makeFixture(_ live: Live) -> ControllerFixture {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    f.controller.aiLiveConversionEnabled = { true }
    f.controller.aiLiveConversion = { output in live.texts[output.preedit.segment.map(\.value).joined()] }
    f.controller.aiLiveCommit = { live.committed.append($0) }
    return f
  }

  static func suggestion(_ reading: String, _ first: String) -> Output {
    GenmaiInputControllerTests.suggestionOutput(reading, first)
  }

  /// Mozc's answer to a commit: the result, no composition.
  static func committed(_ text: String) -> Output {
    var output = Output()
    output.consumed = true
    output.mode = .hiragana
    output.result.type = .string
    output.result.value = text
    return output
  }

  @Test func theConversionIsShownInsteadOfTheKana() {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かき", "柿") }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.controller.liveText == "柿")
    #expect(f.controller.composedString.string == "柿")
    #expect(f.mockClient.markedText?.string == "柿")
    #expect(f.controller.selectionRange() == NSRange(location: 1, length: 0))
    // No conversion for the composition: the kana, as without live conversion.
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かきく", "書きく") }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.controller.liveText == nil)
    #expect(f.mockClient.markedText?.string == "かきく")
    #expect(f.controller.selectionRange() == NSRange(location: 3, length: 0))
  }

  @Test func offShowsTheKana() {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    f.controller.aiLiveConversion = nil
    f.controller.aiLiveConversionEnabled = { false }
    f.mockGenmaiClient.sendKeyHandler = { key in
      key.specialKey == .enter ? Self.committed("かき") : Self.suggestion("かき", "柿")
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.controller.liveText == nil)
    #expect(f.mockClient.markedText?.string == "かき")
    // Enter is Mozc's.
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.count == 2)
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
    #expect(f.mockClient.insertedText == "かき")
  }

  /// The text shown is a candidate of the suggestion window: Mozc commits it (and learns it).
  @Test func enterCommitsThroughMozc() {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かき", "柿") }
    f.mockGenmaiClient.sendCommandHandler = { command in
      switch command.type {
      case .moveCursor: Self.suggestion("かき", "柿")
      case .submitCandidate: Self.committed("柿")
      default: nil
      }
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.count == 1)  // Enter was not sent as a key
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.moveCursor, .submitCandidate])
    #expect(f.mockGenmaiClient.sendCommandCalls.last?.command.id == 0)
    #expect(f.mockClient.insertedText == "柿")
    #expect(f.controller.composedString.length == 0)
    #expect(f.controller.liveText == nil)
    #expect(live.committed.isEmpty)  // Mozc reported the result
  }

  /// The text shown is no candidate (the last result extended by the kana typed since): it is inserted as shown,
  /// Mozc's composition is reverted and the hook is told what was committed.
  @Test func enterInsertsATextThatIsNoCandidate() {
    let live = Live(["かきく": "柿く"])
    let f = Self.makeFixture(live)
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かきく", "書きく") }
    f.mockGenmaiClient.sendCommandHandler = { command in
      command.type == .moveCursor ? Self.suggestion("かきく", "書きく") : nil
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "柿く")
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.count == 1)
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.moveCursor, .revert])
    #expect(f.mockClient.insertedText == "柿く")
    #expect(live.committed == ["柿く"])
    #expect(f.controller.composedString.length == 0)
    #expect(f.controller.liveText == nil)
  }

  /// Nothing converted (no AI result yet, or the conversion is the kana): Enter is Mozc's and commits the kana.
  @Test func enterWithoutAConversionIsMozcs() {
    let live = Live([:])
    let f = Self.makeFixture(live)
    f.mockGenmaiClient.sendKeyHandler = { key in
      key.specialKey == .enter ? Self.committed("かき") : Self.suggestion("かき", "柿")
    }
    f.mockGenmaiClient.sendCommandHandler = { command in
      command.type == .moveCursor ? Self.suggestion("かき", "柿") : nil
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "かき")
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.last?.key.specialKey == .enter)
    #expect(f.mockClient.insertedText == "かき")
  }

  /// Enter while the AI result of the last keystrokes is still being computed: the key waits (bounded by the hook),
  /// then commits the result that arrived.
  @Test func enterWaitsForTheResultInFlight() async {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    var first = "柿"
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かき", "柿") }
    f.mockGenmaiClient.sendCommandHandler = { command in
      switch command.type {
      case .moveCursor: Self.suggestion("かき", first)
      case .submitCandidate: Self.committed(first)
      default: nil
      }
    }
    let (stream, release) = AsyncStream<Void>.makeStream()
    let gate = Task { for await _ in stream { break } }
    f.controller.aiLiveCommitGate = { gate }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockClient.insertedText == nil)  // waiting
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
    // the result arrives during the wait
    live.texts["かき"] = "牡蠣"
    first = "牡蠣"
    release.yield()
    await gate.value
    for _ in 0..<100 where f.mockClient.insertedText == nil {
      await Task.yield()
    }
    #expect(f.mockClient.insertedText == "牡蠣")
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.moveCursor, .submitCandidate])
    #expect(f.mockGenmaiClient.sendKeyCalls.count == 1)
  }

  /// ESC shows the kana of the composition again (once more: Mozc cancels it); the composition stays kana until
  /// it ends.
  @Test func escapeShowsTheKanaAgain() {
    let live = Live(["かき": "柿", "かきく": "柿く"])
    let f = Self.makeFixture(live)
    var reading = "かき"
    f.mockGenmaiClient.sendKeyHandler = { key in
      if key.specialKey == .escape {
        var cancelled = Output()
        cancelled.consumed = true
        cancelled.mode = .hiragana
        return cancelled
      }
      return Self.suggestion(reading, "柿")
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "柿")
    #expect(f.controller.handleEvent(Self.escape, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.count == 1)  // ESC was not sent
    #expect(f.controller.liveText == nil)
    #expect(f.mockClient.markedText?.string == "かき")
    // more kana: still as typed
    reading = "かきく"
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "かきく")
    // the second ESC is Mozc's
    #expect(f.controller.handleEvent(Self.escape, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.last?.key.specialKey == .escape)
    #expect(f.controller.composedString.length == 0)
    // the next composition is live again
    reading = "かき"
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "柿")
  }

  /// The AI result arrives after the key was answered: the text is replaced, with or without a suggestion window.
  @Test func aLateResultReplacesTheText() async {
    for window in [true, false] {
      let live = Live([:])
      let f = Self.makeFixture(live)
      var answer = Self.suggestion("かき", "柿")
      if !window {
        answer.clearCandidateWindow()
      }
      f.mockGenmaiClient.sendKeyHandler = { _ in answer }
      f.mockGenmaiClient.sendCommandHandler = { command in command.type == .moveCursor ? answer : nil }
      let (stream, release) = AsyncStream<Void>.makeStream()
      let update = Task { () -> Bool in
        for await _ in stream { break }
        return true
      }
      var asked = 0
      f.controller.aiSuggestionUpdate = {
        asked += 1
        return asked == 1 ? update : nil
      }
      #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
      #expect(f.mockClient.markedText?.string == "かき")
      live.texts["かき"] = "柿"
      release.yield()
      await f.controller.waitForAISuggestionRefresh()
      #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.moveCursor])
      #expect(f.mockClient.markedText?.string == "柿")
      #expect(f.controller.liveText == "柿")
    }
  }

  /// A result for a composition that changed meanwhile is dropped: the text of the new composition stays.
  @Test func aStaleResultIsIgnored() async {
    let live = Live([:])
    let f = Self.makeFixture(live)
    var reading = "かき"
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion(reading, "柿") }
    f.mockGenmaiClient.sendCommandHandler = { _ in Self.suggestion("かき", "柿") }
    let (stream, release) = AsyncStream<Void>.makeStream()
    let update = Task { () -> Bool in
      for await _ in stream { break }
      return true
    }
    var asked = 0
    f.controller.aiSuggestionUpdate = {
      asked += 1
      return asked == 1 ? update : nil
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    reading = "かきく"
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    live.texts["かき"] = "柿"
    release.yield()
    _ = await update.value
    for _ in 0..<20 { await Task.yield() }
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
    #expect(f.mockClient.markedText?.string == "かきく")
  }

  /// SPACE is Mozc's: its conversion is shown with its segments, and Enter then is Mozc's too.
  @Test func theConversionKeyIsMozcs() {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    var converted = Self.suggestion("牡蠣", "牡蠣")
    converted.preedit.segment[0].annotation = .highlight
    converted.candidateWindow.category = .conversion
    f.mockGenmaiClient.sendKeyHandler = { key in
      switch key.specialKey {
      case .space: converted
      case .enter: Self.committed("牡蠣")
      default: Self.suggestion("かき", "柿")
      }
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    #expect(f.mockClient.markedText?.string == "柿")
    #expect(f.controller.handleEvent(Self.space, client: f.mockClient))
    #expect(f.controller.liveText == nil)
    #expect(f.mockClient.markedText?.string == "牡蠣")
    #expect(f.controller.handleEvent(Self.enter, client: f.mockClient))
    #expect(f.mockGenmaiClient.sendKeyCalls.last?.key.specialKey == .enter)
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
    #expect(f.mockClient.insertedText == "牡蠣")
  }

  /// The client ends the composition (focus moved, mouse click): what is shown is committed, not its kana.
  @Test func commitCompositionCommitsWhatIsShown() {
    let live = Live(["かき": "柿"])
    let f = Self.makeFixture(live)
    f.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かき", "柿") }
    f.mockGenmaiClient.sendCommandHandler = { command in
      command.type == .submitCandidate ? Self.committed("柿") : nil
    }
    #expect(f.controller.handleEvent(Self.letter, client: f.mockClient))
    f.controller.commitComposition(f.mockClient)
    #expect(f.mockClient.insertedText == "柿")
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.submitCandidate])
    #expect(f.controller.composedString.length == 0)

    // no candidate with the text: inserted as shown
    let other = Live(["かき": "牡蠣"])
    let g = Self.makeFixture(other)
    g.mockGenmaiClient.sendKeyHandler = { _ in Self.suggestion("かき", "柿") }
    #expect(g.controller.handleEvent(Self.letter, client: g.mockClient))
    g.controller.commitComposition(g.mockClient)
    #expect(g.mockClient.insertedText == "牡蠣")
    #expect(g.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.revert])
    #expect(other.committed == ["牡蠣"])
    #expect(g.controller.composedString.length == 0)
  }
}
