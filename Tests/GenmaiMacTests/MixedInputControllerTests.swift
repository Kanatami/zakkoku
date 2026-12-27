// End-to-end tests of Japanese and English typed in one composition (not in Mozc; setting `mixed_input`): the
// input controller with real key events, the real conversion server and `AIConversionHook`, as GenmaiIME connects
// them. The model never has a result, so the Japanese parts stay kana.

import AppKit
import Carbon
import Foundation
import GenmaiBase
import GenmaiClient
import GenmaiCore
import GenmaiProtocol
import Testing

@testable import GenmaiMac

/// A model without results.
private final class IdleAugmenter: ConversionAugmenter {
  let status = AIConversionStatus.ready
  func configure(_ settings: AIConversionSettings) {}
  func prepare(reading: String, context: String) {}
  func convert(reading: String, context: String, maxResults: Int) async throws -> [String] { [] }
  func readyResult(reading: String, context: String, maxResults: Int) -> [String]? { nil }
  func resultUpdate(reading: String, context: String) -> Task<Bool, Never>? { nil }
  func resultInfo(reading: String, context: String) -> AIResultInfo? { nil }
  func setDictionaryAdvice(_ advice: AIDictionaryAdvice?) {}
}

private var mixedDataAvailable: Bool {
  ossDataAvailable && FileManager.default.fileExists(atPath: MixedInput.defaultWordsPath)
}

@MainActor
@Suite(.serialized, .enabled(if: mixedDataAvailable, "Data/genmai.data or Data/mixed/english_words.tsv is missing"))
struct MixedInputControllerTests {
  func withFixture(_ body: @MainActor (IMEFixture, AIConversionHook) async throws -> Void) async throws {
    try await withIMEEnvironment {
      let settings = AIConversionSettings(enabled: true, liveConversion: true, mixedInput: true)
      let hook = AIConversionHook(
        augmenter: IdleAugmenter(), settings: settings, choices: AIChoiceMemory(storage: .memory),
        mixed: MixedInput(storage: .memory))
      let f = try IMEFixture(aiHook: hook)
      await hook.waitForReadingCheck()
      try #require(hook.mixed.isReady)
      f.controller.mixedSettleDelay = .milliseconds(5)
      try await body(f, hook)
    }
  }

  @Test func englishIsShownAsTypedWithoutSuggestions() async throws {
    try await withFixture { f, _ in
      f.type("dockerwotukau")
      #expect(f.marked == "dockerをつかう")
      // Mozc's suggestions are for the kana of the keys
      #expect(await f.candidateWindow() == nil)
      f.enter()
      #expect(f.committed == ["dockerをつかう"])
      #expect(f.marked == "")
      // Japanese is as before
      f.type("kaki")
      #expect(f.marked == "かき")
      #expect(await f.candidateWindow() != nil)
    }
  }

  @Test func spaceAfterAnEnglishWordCommitsItWithASpace() async throws {
    try await withFixture { f, _ in
      f.type("swift")
      #expect(f.marked == "swift")
      #expect(f.space())
      #expect(f.committed == ["swift "])
      #expect(f.marked == "")
      // the composition ended in Mozc too
      f.type("ka")
      #expect(f.marked == "か")
    }
  }

  @Test func spaceAfterKanaConvertsThemAndCommitsWhatIsBefore() async throws {
    try await withFixture { f, _ in
      f.type("dockerwotukau")
      #expect(f.space())
      #expect(f.committed == ["docker"])
      // (the space key waits for the model like any conversion key)
      await f.controller.waitForQueuedKeys()
      // Mozc's conversion of the keys typed after the word
      #expect(f.marked == "を使う")
      f.enter()
      #expect(f.committed == ["docker", "を使う"])
    }
  }

  @Test func backspaceDeletesOneLetterOfAnEnglishWord() async throws {
    try await withFixture { f, hook in
      f.type("docke")
      #expect(f.marked == "docke")
      // Mozc would delete け: two keys
      f.backspace()
      #expect(f.controller.originalString == "dock")
      #expect(hook.mixedBackspaceKeys() == nil || f.marked == "dock")
      f.type("er")
      #expect(f.marked == "docker")
      f.enter()
      #expect(f.committed == ["docker"])
    }
  }

  @Test func shiftSpaceChangesTheReading() async throws {
    try await withFixture { f, hook in
      f.type("token")
      #expect(f.marked == "とけｎ")
      #expect(f.press(kVK_Space, " ", modifiers: .shift))
      #expect(f.marked == "token")
      f.enter()
      #expect(f.committed == ["token"])
      #expect(hook.mixed.bias(of: "token") < 0)
    }
  }

  @Test func aPauseShowsTheWordAsTyped() async throws {
    try await withFixture { f, _ in
      f.type("data")
      #expect(f.marked == "だた")
      await f.controller.waitForMixedSettle()
      #expect(f.marked == "data")
      // typing on reads the keys again
      f.type("ru")
      await f.controller.waitForMixedSettle()
      #expect(!f.marked.isEmpty)
    }
  }
}
