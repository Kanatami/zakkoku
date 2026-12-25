// Tests of the memory of the user's corrections (not a port of a C++ test): what a correction is, how it moves the
// biases, which alternatives a text gets, how the model's scores decide, persistence.

import Foundation
import Synchronization
import Testing

@testable import GenmaiClient

@Suite struct AIChoiceMemoryTests {
  typealias Correction = AIChoiceMemory.Correction
  typealias Piece = AIConversionMerger.Piece

  static let period = Correction(reading: "きかん", shown: "期間", chosen: "機関")

  /// A memory that is not saved, with a clock that stands still (biases fade with time).
  static func makeMemory() -> AIChoiceMemory {
    AIChoiceMemory(storage: .memory, now: { Date(timeIntervalSince1970: 1_800_000_000) })
  }

  @Test func wordDropsTheKanaBothTextsShare() {
    #expect(AIChoiceMemory.word(Correction(reading: "きかんの", shown: "期間の", chosen: "機関の")) == Self.period)
    #expect(
      AIChoiceMemory.word(Correction(reading: "おきかんを", shown: "お期間を", chosen: "お機関を")) == Self.period)
    // okurigana that differs stays
    #expect(
      AIChoiceMemory.word(Correction(reading: "おこなう", shown: "行う", chosen: "行なう"))
        == Correction(reading: "おこな", shown: "行", chosen: "行な"))
    // two reading characters remain
    #expect(
      AIChoiceMemory.word(Correction(reading: "きの", shown: "木の", chosen: "気の"))
        == Correction(reading: "きの", shown: "木の", chosen: "気の"))
    // kana against kanji: nothing shared
    #expect(
      AIChoiceMemory.word(Correction(reading: "はるき", shown: "はるき", chosen: "陽稀"))
        == Correction(reading: "はるき", shown: "はるき", chosen: "陽稀"))
    #expect(AIChoiceMemory.word(Correction(reading: "きかん", shown: "期間", chosen: "期間")) == nil)
    // a whole phrase is not a word
    #expect(
      AIChoiceMemory.word(
        Correction(reading: "きょうはいいてんきですねとかれはいった", shown: "今日はいい天気ですねと彼は言った", chosen: "今日は良い天気ですねと彼は行った"))
        == nil)
  }

  @Test func differencesOfTheSameSegments() {
    let shown = [Piece(key: "きょうは", value: "今日は"), Piece(key: "きかんの", value: "期間の"), Piece(key: "はなしです", value: "話です")]
    var committed = shown
    #expect(AIChoiceMemory.differences(shown: shown, committed: committed).isEmpty)
    committed[1].value = "機関の"
    let differences = AIChoiceMemory.differences(shown: shown, committed: committed)
    #expect(differences.map(\.correction) == [Self.period])
    #expect(differences.map(\.text) == ["今日は機関の話です"])
    // two corrections: each text has one of them
    committed[2].value = "噺です"
    let two = AIChoiceMemory.differences(shown: shown, committed: committed)
    #expect(two.map(\.correction) == [Self.period, Correction(reading: "はなし", shown: "話", chosen: "噺")])
    #expect(two.map(\.text) == ["今日は機関の話です", "今日は期間の噺です"])
  }

  @Test func differencesOfACommittedText() {
    let shown = [Piece(key: "きょうは", value: "今日は"), Piece(key: "きかんの", value: "期間の"), Piece(key: "はなしです", value: "話です")]
    let differences = AIChoiceMemory.differences(shown: shown, committedText: "今日は機関の話です")
    #expect(differences.map(\.correction) == [Self.period])
    #expect(differences.map(\.text) == ["今日は機関の話です"])
    #expect(AIChoiceMemory.differences(shown: shown, committedText: "今日は期間の話です").isEmpty)
    // a text that does not read as the segments: nothing
    #expect(AIChoiceMemory.differences(shown: shown, committedText: "あ").isEmpty)
    // segments resized by the user: cut at the shown segments
    let resized = [Piece(key: "きょうはきかんの", value: "今日は機関の"), Piece(key: "はなしです", value: "話です")]
    #expect(AIChoiceMemory.differences(shown: shown, committed: resized).map(\.correction) == [Self.period])
  }

  @Test func aCorrectionMakesTheChosenTextWinInItsSituation() {
    let memory = Self.makeMemory()
    // the model preferred the shown text by 5
    memory.learn(Self.period, margin: 5)
    let lead = memory.bias(reading: "きかん", surface: "機関") - memory.bias(reading: "きかん", surface: "期間")
    #expect(abs(lead - (5 + AIChoiceMemory.slack)) < 1e-9)
    let alternatives = memory.alternatives(reading: "きょうはきかんのはなしです", top: "今日は期間の話です")
    #expect(alternatives.map(\.text) == ["今日は機関の話です"])
    #expect(alternatives.first?.replaced == "期間")
    #expect(abs((alternatives.first?.advantage ?? 0) - (5 + AIChoiceMemory.slack)) < 1e-9)
    // the chosen word on top: nothing to score
    #expect(memory.alternatives(reading: "きょうはきかんのはなしです", top: "今日は機関の話です").isEmpty)
    // the reading is not in the composition: nothing
    #expect(memory.alternatives(reading: "きょうははれです", top: "今日は晴れです").isEmpty)
    // only the occurrence that reads as the remembered reading where it stands
    #expect(memory.alternatives(reading: "ごがつのきかんきかん", top: "五月の期間器官").map(\.text) == ["五月の機関器官"])
  }

  @Test func theModelsScoresDecide() async {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 5)
    let advice = AIChoiceAdvice(memory)
    let reading = "きょうはきかんのはなしです"
    let texts = ["今日は期間の話です", "今日は期間の噺です"]
    // The same situation (the model prefers 期間 by 5): the chosen word wins, the other candidates follow.
    let same = await advice.apply(texts, reading: reading) { pool in
      pool.map { $0.contains("機関") ? -15.0 : -10.0 }
    }
    #expect(same == ["今日は機関の話です", "今日は期間の話です", "今日は期間の噺です"])
    #expect(memory.keptSurfaces(reading: reading).isEmpty)
    // A context in which the model prefers 期間 by 9 (more than 5 + slack): it stays, on purpose.
    let sure = await advice.apply(texts, reading: reading) { pool in
      pool.map { $0.contains("機関") ? -19.0 : -10.0 }
    }
    #expect(sure == texts)
    #expect(memory.keptSurfaces(reading: reading) == ["期間"])
    // A text that cannot be scored: no change.
    let unscored = await advice.apply(texts, reading: reading) { pool in pool.map { _ in nil } }
    #expect(unscored == texts)
    // Nothing remembered for the composition: the model is not asked.
    let asked = Mutex(0)
    let other = await advice.apply(["今日は晴れです"], reading: "きょうははれです") { pool in
      asked.withLock { $0 += 1 }
      return pool.map { _ in 0.0 }
    }
    #expect(other == ["今日は晴れです"])
    #expect(asked.withLock { $0 } == 0)
  }

  @Test func correctingBackMovesTheBiasesTheOtherWay() {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 5)
    // In another context the model prefers 期間 by 6, the memory showed 機関 (6 < 7) and the user took 期間 back:
    // the model's score of the shown text (機関) minus the chosen one (期間) is -6.
    memory.learn(Correction(reading: "きかん", shown: "機関", chosen: "期間"), margin: -6)
    let lead = memory.bias(reading: "きかん", surface: "機関") - memory.bias(reading: "きかん", surface: "期間")
    // 期間 wins there by the slack: 6 - lead = slack
    #expect(abs(lead - (6 - AIChoiceMemory.slack)) < 1e-9)
    let entries = memory.entries
    #expect(entries.map(\.surface) == ["期間", "機関"])
    #expect(entries.map(\.chosen) == [1, 1])
    #expect(entries.map(\.replaced) == [1, 1])
    // A correction the biases already cover changes nothing.
    let before = memory.bias(reading: "きかん", surface: "機関")
    memory.learn(Self.period, margin: -3)
    #expect(memory.bias(reading: "きかん", surface: "機関") == before)
    #expect(memory.entries.map(\.chosen) == [1, 2])
  }

  @Test func aCorrectionCountsAtOnceAndIsWeighedWhenTheScoresArrive() {
    let memory = Self.makeMemory()
    memory.learn(Self.period)
    func lead() -> Double {
      memory.bias(reading: "きかん", surface: "機関") - memory.bias(reading: "きかん", surface: "期間")
    }
    #expect(abs(lead() - (AIChoiceMemory.defaultMargin + AIChoiceMemory.slack)) < 1e-9)
    memory.refine(Self.period, margin: 1)
    #expect(abs(lead() - (1 + AIChoiceMemory.slack)) < 1e-9)
    #expect(memory.entries.map(\.chosen) == [0, 1])
    // only once
    memory.refine(Self.period, margin: 9)
    #expect(abs(lead() - (1 + AIChoiceMemory.slack)) < 1e-9)
    // a correction taken back before its scores arrived
    let other = Correction(reading: "はし", shown: "橋", chosen: "箸")
    memory.learn(other)
    #expect(memory.bias(reading: "はし", surface: "箸") > 0)
    #expect(memory.revert(other))
    #expect(memory.bias(reading: "はし", surface: "箸") == 0)
    #expect(!memory.revert(other))
    #expect(memory.entries.count == 2)
  }

  /// A commit the user undoes: its corrections are taken back, with or without their scores, to what the two
  /// surfaces were before.
  @Test func aCorrectionIsTakenBack() {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 1)
    let before = memory.entries
    let back = Correction(reading: "きかん", shown: "機関", chosen: "期間")
    memory.learn(back, margin: 6)
    #expect(memory.bias(reading: "きかん", surface: "期間") > 0)
    #expect(memory.revert(back))
    #expect(memory.entries == before)
    #expect(!memory.revert(back))
    // the first correction of a word leaves nothing
    let other = Correction(reading: "はし", shown: "橋", chosen: "箸")
    memory.learn(other)
    memory.refine(other, margin: 3)
    #expect(memory.revert(other))
    #expect(memory.entries == before)
  }

  /// A candidate deleted from the history: what was learned for the readings of its words is forgotten.
  @Test func aDeletedCandidateIsForgotten() {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 1)
    memory.learn(Correction(reading: "はし", shown: "橋", chosen: "箸"), margin: 1)
    #expect(memory.forget(wordsIn: "国の機関が", reading: "くにのきかんが") == 2)
    #expect(memory.entries.map(\.reading) == ["はし", "はし"])
    #expect(memory.forget(wordsIn: "国の機関が", reading: "くにのきかんが") == 0)
    // another word with the same reading as a remembered one is not it
    #expect(memory.forget(wordsIn: "端を", reading: "はしを") == 0)
    #expect(memory.entries.count == 2)
  }

  @Test func wordsInsideKanjiRunsAndOtherWords() {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 5)
    // inside a run of kanji the remembered surface is found as a string
    #expect(memory.alternatives(reading: "きかんげんてい", top: "期間限定").map(\.text) == ["機関限定"])
    #expect(memory.alternatives(reading: "こくさいきかんの", top: "国際期間の").map(\.text) == ["国際機関の"])
    // a third word the model wrote for the reading: the chosen word competes with it by its own bias
    let third = memory.alternatives(reading: "きかんが", top: "器官が")
    #expect(third.map(\.text) == ["機関が"])
    #expect(abs((third.first?.advantage ?? 0) - (5 + AIChoiceMemory.slack) / 2) < 1e-9)
    // the reading inside other words' readings (てい|きかん|こう): 定期刊行 is not cut
    #expect(memory.alternatives(reading: "ていきかんこうの", top: "定期刊行の").isEmpty)
  }

  @Test func oneKanaReadingsNeedAKnownSurface() {
    let memory = Self.makeMemory()
    memory.learn(Correction(reading: "は", shown: "歯", chosen: "葉"), margin: 3)
    // the particle は is not a remembered surface: no alternative
    #expect(memory.alternatives(reading: "きょうはいい", top: "今日はいい").isEmpty)
    #expect(memory.alternatives(reading: "はがおちる", top: "歯が落ちる").map(\.text) == ["葉が落ちる"])
  }

  @Test func severalWordsInOneText() async {
    let memory = Self.makeMemory()
    memory.learn(Self.period, margin: 2)
    memory.learn(Correction(reading: "はなし", shown: "話", chosen: "噺"), margin: 2)
    let advice = AIChoiceAdvice(memory)
    let result = await advice.apply(["期間の話"], reading: "きかんのはなし") { pool in
      pool.map { text in -10.0 - (text.contains("機関") ? 2 : 0) - (text.contains("噺") ? 2 : 0) }
    }
    #expect(result.first == "機関の噺")
  }

  @Test func hintsAreTheChosenWordsInReadingOrder() {
    let memory = Self.makeMemory()
    memory.learn(Correction(reading: "はなし", shown: "話", chosen: "噺"), margin: 2)
    memory.learn(Self.period, margin: 5)
    #expect(memory.hints(reading: "きょうはきかんのはなしです").map(\.surface) == ["機関", "噺"])
    #expect(memory.hints(reading: "きょうははれです").isEmpty)
  }

  @Test func biasesFadeWithoutUse() {
    let clock = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    let memory = AIChoiceMemory(storage: .memory, now: { clock.withLock { $0 } })
    memory.learn(Self.period, margin: 5)
    let fresh = memory.bias(reading: "きかん", surface: "機関")
    clock.withLock { $0 += AIChoiceMemory.halfLife }
    #expect(abs(memory.bias(reading: "きかん", surface: "機関") - fresh / 2) < 1e-9)
    // committed as shown: used now, the bias stays what it is
    memory.noteCommitted(reading: "きかんの", text: "機関の")
    clock.withLock { $0 += 1 }
    #expect(abs(memory.bias(reading: "きかん", surface: "機関") - fresh / 2) < 1e-3)
  }

  @Test func savedAndLoaded() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: "genmai-choices-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appending(path: AIChoiceMemory.fileName)
    let memory = AIChoiceMemory(storage: .file(url))
    memory.learn(Self.period, margin: 5)
    memory.save()
    let loaded = AIChoiceMemory(storage: .file(url))
    #expect(loaded.entries.map(\.surface) == ["期間", "機関"])
    #expect(abs(loaded.bias(reading: "きかん", surface: "機関") - (5 + AIChoiceMemory.slack) / 2) < 1e-3)
    #expect(loaded.alternatives(reading: "きかんの", top: "期間の").map(\.text) == ["機関の"])
    // forgetting one word, then everything
    #expect(loaded.forget(surface: "機関") == 1)
    #expect(loaded.entries.map(\.surface) == ["期間"])
    loaded.clear()
    loaded.save()
    #expect(AIChoiceMemory(storage: .file(url)).isEmpty)
    // an unreadable file is ignored
    try Data("{".utf8).write(to: url)
    #expect(AIChoiceMemory(storage: .file(url)).isEmpty)
  }
}
