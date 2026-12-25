// Tests of typing romaji again that was written with another input source (not in Mozc): the reconversion command
// (the kana key twice, Ctrl+Shift+R, the menu) takes the romaji before the cursor or in the selection and sends it
// to the converter as keys; the composition replaces it, and ESC puts it back.

import AppKit
import Carbon
import GenmaiClient
import GenmaiProtocol
import Testing

@testable import GenmaiMac

@MainActor
@Suite struct RomajiRetypeTests {
  /// A converter that composes the keys it gets as they are (the test does not need kana).
  static func echo(_ f: ControllerFixture) {
    var typed = ""
    f.mockGenmaiClient.sendKeyHandler = { key in
      if key.hasSpecialKey {
        typed = ""
        var output = Output()
        output.consumed = true
        output.mode = .hiragana
        return output
      }
      typed.unicodeScalars.append(UnicodeScalar(key.keyCode)!)
      return GenmaiInputControllerTests.suggestionOutput(typed, typed)
    }
  }

  static func keys(_ f: ControllerFixture) -> String {
    String(String.UnicodeScalarView(f.mockGenmaiClient.sendKeyCalls.compactMap { UnicodeScalar($0.key.keyCode) }))
  }

  @Test func theRomajiATextEndsWith() {
    #expect(GenmaiInputController.romajiTail("です。kyouhaiitenkidesu.") == "kyouhaiitenkidesu.")
    #expect(GenmaiInputController.romajiTail("Hello world") == "world")
    #expect(GenmaiInputController.romajiTail("abc. 12gatsu25nichi  ") == "12gatsu25nichi  ")
    #expect(GenmaiInputController.romajiTail("(kyou") == "kyou")
    #expect(GenmaiInputController.romajiTail("x, -ka") == "ka")
    // nothing to type again: no letters at the end, one letter, another script
    #expect(GenmaiInputController.romajiTail("今日は").isEmpty)
    #expect(GenmaiInputController.romajiTail("abc 123").isEmpty)
    #expect(GenmaiInputController.romajiTail("は a").isEmpty)
    #expect(GenmaiInputController.romajiTail("").isEmpty)
    #expect(GenmaiInputController.romajiKeys("Kyouha iitenki desu.") == "kyouhaiitenkidesu.")
    #expect(GenmaiInputController.romajiKeys("今日ha") == nil)
    #expect(GenmaiInputController.romajiKeys("a") == nil)
  }

  @Test func theRomajiBeforeTheCursorIsTypedAgain() {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    Self.echo(f)
    var surrounding: [String] = []
    f.controller.aiSurroundingTextObserver = { surrounding.append($0) }
    f.mockClient.attributedString = NSAttributedString(string: "晴れです。Kyouha")
    f.mockClient.expectedRange = NSRange(location: 11, length: 0)
    f.controller.reconversionClicked()
    #expect(Self.keys(f) == "kyouha")
    #expect(f.mockGenmaiClient.sendKeyCalls.allSatisfy { $0.key.mode == .hiragana })
    // the text before the romaji is the context, not the romaji
    #expect(f.mockGenmaiClient.sendKeyCalls.first?.context?.precedingText == "晴れです。")
    #expect(f.mockGenmaiClient.sendKeyCalls.dropFirst().allSatisfy { $0.context == nil })
    #expect(surrounding == ["晴れです。"])
    // the composition replaces the romaji
    #expect(f.controller.replacementRange == NSRange(location: 5, length: 6))
    #expect(f.mockClient.markedText?.string == "kyouha")
    #expect(f.controller.retypedText == "Kyouha")
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
  }

  @Test func escapePutsTheTextBack() {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    Self.echo(f)
    f.mockClient.attributedString = NSAttributedString(string: "Swift")
    f.mockClient.expectedRange = NSRange(location: 5, length: 0)
    f.controller.reconversionClicked()
    #expect(f.mockClient.markedText?.string == "swift")
    #expect(f.controller.handleEvent(LiveConversionTests.escape, client: f.mockClient))
    #expect(f.controller.composedString.length == 0)
    #expect(f.mockClient.insertedText == "Swift")
    #expect(f.controller.retypedText == nil)
  }

  /// A composition that ends another way (everything deleted) does not bring the romaji back.
  @Test func deletingTheCompositionDoesNotPutItBack() {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    Self.echo(f)
    f.mockClient.attributedString = NSAttributedString(string: "ka")
    f.mockClient.expectedRange = NSRange(location: 2, length: 0)
    f.controller.reconversionClicked()
    #expect(f.controller.retypedText == "ka")
    let delete = KeyEventData(
      type: .keyDown, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}", modifierFlags: [],
      keyCode: UInt16(kVK_Delete))
    #expect(f.controller.handleEvent(delete, client: f.mockClient))
    #expect(f.controller.composedString.length == 0)
    #expect(f.mockClient.insertedText == nil)
    #expect(f.controller.retypedText == nil)
  }

  @Test func selectedRomajiIsTypedAgainWithoutItsSpaces() {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    Self.echo(f)
    f.mockClient.attributedString = NSAttributedString(string: "あ kyouha iitenki い")
    f.mockClient.expectedRange = NSRange(location: 2, length: 14)
    f.controller.reconversionClicked()
    #expect(Self.keys(f) == "kyouhaiitenki")
    #expect(f.controller.replacementRange == NSRange(location: 2, length: 14))
    #expect(f.mockGenmaiClient.sendCommandCalls.isEmpty)
  }

  /// Anything else is Mozc's: a selection with other text is converted back, without romaji before the cursor the
  /// last commit is undone.
  @Test func otherTextIsMozcs() {
    let f = ControllerFixture()
    f.controller.mode = .hiragana
    Self.echo(f)
    f.mockGenmaiClient.sendCommandHandler = { _ in Output() }
    f.mockClient.attributedString = NSAttributedString(string: "今日ha晴れ")
    f.mockClient.expectedRange = NSRange(location: 0, length: 4)
    f.controller.reconversionClicked()
    #expect(f.mockGenmaiClient.sendKeyCalls.isEmpty)
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.convertReverse])
    #expect(f.mockGenmaiClient.sendCommandCalls.first?.command.text == "今日ha")

    f.mockClient.expectedRange = NSRange(location: 6, length: 0)
    f.controller.reconversionClicked()
    #expect(f.mockGenmaiClient.sendKeyCalls.isEmpty)
    #expect(f.mockGenmaiClient.sendCommandCalls.map(\.command.type) == [.convertReverse, .undo])
  }

  /// From the direct mode the Japanese mode is turned on first.
  @Test func theJapaneseModeIsTurnedOn() {
    let f = ControllerFixture()
    f.controller.mode = .direct
    Self.echo(f)
    f.mockClient.attributedString = NSAttributedString(string: "neko")
    f.mockClient.expectedRange = NSRange(location: 4, length: 0)
    f.controller.reconversionClicked()
    #expect(f.controller.mode == .hiragana)
    #expect(f.mockGenmaiClient.sendKeyCalls.first?.key.specialKey == .on)
    #expect(f.mockGenmaiClient.sendKeyCalls.dropFirst().compactMap { UnicodeScalar($0.key.keyCode) }.map(String.init)
      == ["n", "e", "k", "o"])
    #expect(f.mockClient.markedText?.string == "neko")
  }
}
