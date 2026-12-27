// Tests of Japanese and English typed in one composition (not in Mozc; setting `mixed_input`): how
// `AIConversionHook` reads the keys of a composition with `MixedInput`, what it shows, what the space key, the
// backspace key and the key that changes the reading do, and what is learned. The conversion server is the real
// one (the OSS data set), the model is `FakeAugmenter`.

import Foundation
import GenmaiBase
import GenmaiCore
import GenmaiProtocol
import Testing

@testable import GenmaiClient

private var mixedDataAvailable: Bool {
  FileManager.default.fileExists(atPath: OssDataManager.defaultDataPath)
    && FileManager.default.fileExists(atPath: MixedInput.defaultWordsPath)
}

@MainActor
@Suite(.serialized, .enabled(if: mixedDataAvailable, "Data/genmai.data or Data/mixed/english_words.tsv is missing"))
struct MixedInputTests {
  func withProfile(_ body: @MainActor () async throws -> Void) async throws {
    try await SystemUtil.withTempUserProfile { _ in
      try await ConfigHandler.withScopedHandlerForTesting {
        try await CharacterFormManager.withScopedManagerForTesting {
          try await body()
        }
      }
    }
  }

  /// A session with `mixed_input` on, its lattice built.
  func makeAI(
    _ fake: FakeAugmenter = FakeAugmenter { _, _ in [] }, mixedInput: Bool = true,
    storage: MixedInput.Storage = .memory
  ) async -> (SessionDriver, AIConversionHook) {
    let settings = AIConversionSettings(enabled: true, liveConversion: true, mixedInput: mixedInput)
    let hook = AIConversionHook(
      augmenter: fake, settings: settings, choices: AIChoiceMemory(storage: .memory),
      mixed: MixedInput(storage: storage))
    let ai = SessionDriver(SessionHandlerBackend(aiHook: hook))
    await hook.waitForReadingCheck()
    return (ai, hook)
  }

  /// What the composition shows after `keys` were typed.
  func shown(_ ai: SessionDriver, _ hook: AIConversionHook, _ keys: String) throws -> String {
    let output = try #require(ai.type(keys))
    return hook.liveConversionText(for: output) ?? SessionDriver.preedit(output)
  }

  /// The controller's commit of a live conversion: Mozc's composition is reverted, the text is noted.
  func commit(_ ai: SessionDriver, _ hook: AIConversionHook, _ text: String) {
    var revert = SessionCommand()
    revert.type = .revert
    _ = ai.client.sendCommand(revert)
    hook.noteLiveCommit(text)
  }

  @Test func englishWordsStayAsTypedAndTheKanaAreConverted() async throws {
    try await withProfile {
      let fake = FakeAugmenter { _, _ in [] }
      let (ai, hook) = await makeAI(fake)
      #expect(hook.mixed.isReady)
      #expect(hook.wantsKeys)
      let typed = try #require(ai.type("dockerdeugokasu"))
      #expect(SessionDriver.preedit(typed) == "どｃけｒでうごかす")
      // until the conversion of the Japanese part is there: its kana
      #expect(hook.liveConversionText(for: typed) == "dockerでうごかす")
      #expect(hook.isMixedShown)
      // the part is converted with the English word before it as its context, not the kana of the keys
      #expect(fake.prepared.last?.reading == "でうごかす")
      #expect(fake.prepared.last?.context == "docker")
      #expect(!fake.prepared.contains { $0.reading.contains("ｃ") })
      fake.lock.withLock { $0.results["でうごかす\u{0}docker"] = ["で動かす"] }
      #expect(hook.liveConversionText(for: typed) == "dockerで動かす")
    }
  }

  @Test func japaneseIsShownAsUsual() async throws {
    try await withProfile {
      let fake = FakeAugmenter { _, _ in [] }
      fake.lock.withLock { $0.results["はしをわたる\u{0}"] = ["橋を渡る"] }
      let (ai, hook) = await makeAI(fake)
      try #expect(shown(ai, hook, "hashiwowataru") == "橋を渡る")
      #expect(!hook.isMixedShown)
      #expect(hook.mixedSpace() == nil)
      #expect(hook.mixedBackspaceKeys() == nil)
    }
  }

  @Test func offByDefault() async throws {
    try await withProfile {
      #expect(!AIConversionSettings().mixedInput)
      let (ai, hook) = await makeAI(mixedInput: false)
      #expect(!hook.wantsKeys)
      try #expect(shown(ai, hook, "dockerdeugokasu") == "どｃけｒでうごかす")
      #expect(!hook.isMixedShown)
      #expect(!hook.cycleMixedReading())
    }
  }

  @Test func settingsAreReadFromTheFile() throws {
    let json = Data(#"{"enabled": true, "live_conversion": true, "mixed_input": true}"#.utf8)
    try #expect(JSONDecoder().decode(AIConversionSettings.self, from: json).mixedInput)
    let saved = try JSONEncoder().encode(AIConversionSettings(mixedInput: true))
    #expect(String(decoding: saved, as: UTF8.self).contains(#""mixed_input":true"#))
  }

  /// While the user types on, a word whose keys can be kana is no English word; after a pause it is.
  @Test func aWordThatCanBeKanaIsEnglishAfterAPause() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      let typed = try #require(ai.type("data"))
      #expect(hook.liveConversionText(for: typed) == nil)
      #expect(hook.mixedSettles)
      #expect(hook.settleMixed(final: false))
      #expect(hook.liveConversionText(for: typed) == "data")
      #expect(!hook.mixedSettles)
      #expect(!hook.settleMixed(final: false))
      // the next key starts over
      let next = try shown(ai, hook, "s")
      #expect(next != "datas" || !hook.mixedSettles)
    }
  }

  @Test func symbolsAndDigitsNextToEnglishStayAsTyped() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      @MainActor func text(_ keys: String) throws -> String {
        let text = try shown(ai, hook, keys)
        ai.special(.escape)
        return text
      }
      try #expect(text("python3wotukau") == "python3をつかう")
      try #expect(text("/usr/localnioku") == "/usr/localにおく")
      // punctuation and brackets next to Japanese have the Japanese form
      try #expect(text("desu.dockerha,") == "です。dockerは、")
      try #expect(text("(docker)wotukau") == "（docker）をつかう")
    }
  }

  @Test func theSpaceKeyCommitsEnglishAndConvertsKana() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      ai.type("dockerdeugokasu")
      #expect(hook.mixedSpace() == .convert(prefix: "docker", keys: "deugokasu"))
      ai.special(.escape)
      ai.type("gitdecommit")
      #expect(hook.mixedSpace() == .space(text: "gitでcommit"))
      ai.special(.escape)
      ai.type("swift")
      #expect(hook.mixedSpace() == .space(text: "swift"))
      #expect(hook.mixedBackspaceKeys() == "swif")
    }
  }

  /// The key that changes the reading makes a word English that was read as kana; committing it teaches the word.
  @Test func aChangedReadingIsLearned() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      let typed = try #require(ai.type("token"))
      hook.settleMixed(final: true)
      #expect(hook.liveConversionText(for: typed) == nil)
      #expect(hook.cycleMixedReading())
      #expect(hook.liveConversionText(for: typed) == "token")
      commit(ai, hook, "token")
      #expect(hook.mixed.bias(of: "token") < 0)
      // from now on it is English without the key
      let again = try #require(ai.type("token"))
      hook.settleMixed(final: true)
      #expect(hook.liveConversionText(for: again) == "token")
    }
  }

  /// The other way: an English word the user wanted as kana.
  @Test func anEnglishWordTheUserDidNotWantIsLearned() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      let typed = try #require(ai.type("data"))
      hook.settleMixed(final: true)
      #expect(hook.liveConversionText(for: typed) == "data")
      #expect(hook.cycleMixedReading())
      #expect(hook.liveConversionText(for: typed) == nil)
      // the key goes back to the first reading after the last one
      var texts: [String?] = []
      for _ in 0..<MixedInput.maxAlternatives + 1 where hook.cycleMixedReading() {
        texts.append(hook.liveConversionText(for: typed))
      }
      #expect(texts.contains("data"))
      while hook.liveConversionText(for: typed) != nil { #expect(hook.cycleMixedReading()) }
      commit(ai, hook, "だた")
      #expect(hook.mixed.bias(of: "data") > 0)
      let again = try #require(ai.type("data"))
      hook.settleMixed(final: true)
      #expect(hook.liveConversionText(for: again) == nil)
    }
  }

  /// What was changed in the words typed before stays when the key is pressed for a later word.
  @Test func anEarlierChangeStays() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      ai.type("token")
      #expect(hook.cycleMixedReading())
      let typed = try #require(ai.type("dename"))
      #expect(hook.liveConversionText(for: typed) == "tokenでなめ")
      #expect(hook.cycleMixedReading())
      #expect(hook.liveConversionText(for: typed) == "tokenでname")
    }
  }

  /// Nothing is learned from a composition the user cancelled.
  @Test func aCancelledCompositionTeachesNothing() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      ai.type("token")
      #expect(hook.cycleMixedReading())
      ai.special(.escape)
      ai.type("ka")
      #expect(hook.mixed.bias(of: "token") == 0)
    }
  }

  /// How the user spells the kana is counted when a composition is committed, and what was learned is saved.
  @Test func spellingsAreCountedAndSaved() async throws {
    try await withProfile {
      let url = URL(filePath: SystemUtil.getUserProfileDirectory()).appending(path: "mixed-test.json")
      let (ai, hook) = await makeAI(storage: .file(url))
      ai.type("sitekita")
      ai.special(.enter)
      #expect(hook.mixed.count(of: "si") == 1)
      #expect(hook.mixed.count(of: "shi") == 0)
      ai.type("token")
      #expect(hook.cycleMixedReading())
      commit(ai, hook, "token")
      hook.mixed.save()
      let loaded = MixedInput(storage: .file(url))
      #expect(loaded.count(of: "si") == 1)
      #expect(loaded.bias(of: "token") == hook.mixed.bias(of: "token"))
      #expect(loaded.bias(of: "token") < 0)
      // clearing the conversion history forgets it
      hook.userHistoryCleared()
      #expect(hook.mixed.bias(of: "token") == 0)
      #expect(hook.mixed.count(of: "si") == 0)
    }
  }

  /// A capital letter switches Mozc to its alphanumeric mode: the composition is Mozc's from then on.
  @Test func aCapitalLetterLeavesTheCompositionToMozc() async throws {
    try await withProfile {
      let (ai, hook) = await makeAI()
      ai.type("docker")
      #expect(hook.isMixedShown)
      let typed = try #require(ai.type("D"))
      #expect(!hook.isMixedShown)
      #expect(hook.liveConversionText(for: typed) == nil)
    }
  }
}
