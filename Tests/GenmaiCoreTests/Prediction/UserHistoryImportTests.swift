// Not in Mozc: `UserHistoryImport` (genmai-cli import-history).

import Foundation
import GenmaiBase
import Testing

@testable import GenmaiCore

@Suite(.scopedConfigEnvironment) struct UserHistoryImportTests {
  private typealias Entry = UserHistoryStorage.Entry

  private func entries(_ storage: UserHistoryStorage) -> [String] {
    var texts: [String] = []
    storage.forEachEntry { _, entry in
      texts.append(entry.value)
      return true
    }
    return texts
  }

  @Test func addsWhatTheStorageDoesNotHave() async {
    let file = makeUserHistoryTempFileOrDie()
    let storage = UserHistoryStorage(file.path)
    await storage.wait()
    var own = UserHistoryImport.entry(key: "きしゃ", value: "記者", time: 200)
    own.suggestionFreq = 7
    storage.insert(own)
    storage.insert(UserHistoryImport.entry(key: "あめ", value: "雨", time: 50))

    var removed = UserHistoryImport.entry(key: "かき", value: "柿", time: 400)
    removed.removed = true
    let stats = UserHistoryImport.merge(
      [
        UserHistoryImport.entry(key: "きしゃ", value: "記者", time: 900),  // there already: kept as it is
        UserHistoryImport.entry(key: "きしゃ", value: "汽車", time: 300),
        UserHistoryImport.entry(key: "はし", value: "橋", time: 100),
        UserHistoryImport.entry(key: "はし", value: "橋", time: 120),  // twice: the one used last
        removed,
        UserHistoryImport.entry(key: "よろしく", value: "よろしく。", time: 500),
        UserHistoryImport.entry(key: "", value: "空", time: 500),
      ], into: storage)
    #expect(stats == UserHistoryImport.Stats(added: 2, known: 1, skipped: 4))
    // the entry used last first
    #expect(entries(storage) == ["汽車", "記者", "橋", "雨"])
    #expect(storage.lookup(UserHistoryStorage.fingerprint("きしゃ", "記者")).entry.suggestionFreq == 7)
    #expect(storage.lookup(UserHistoryStorage.fingerprint("きしゃ", "記者")).entry.lastAccessTime == 200)
    #expect(storage.lookup(UserHistoryStorage.fingerprint("はし", "橋")).entry.lastAccessTime == 120)

    // what is saved is read again
    #expect(storage.save())
    let again = UserHistoryStorage(file.path)
    await again.wait()
    #expect(entries(again) == ["汽車", "記者", "橋", "雨"])
    // importing the same again adds nothing
    #expect(UserHistoryImport.merge([UserHistoryImport.entry(key: "はし", value: "橋", time: 100)], into: again).added == 0)
  }

  @Test func readsTabSeparatedLines() {
    let (parsed, links) = UserHistoryImport.parse(
      tsv: "はし\t橋\t123\n\nあめ\t雨\nbroken\n\t空\nかき\t柿\tx\nわたる\t渡る\t5\t橋を\n", time: 9)
    #expect(parsed.map(\.key) == ["はし", "あめ", "かき", "わたる"])
    #expect(parsed.map(\.value) == ["橋", "雨", "柿", "渡る"])
    #expect(parsed.map(\.lastAccessTime) == [123, 9, 9, 5])
    #expect(parsed.allSatisfy { $0.suggestionFreq == 1 })
    #expect(links == [UserHistoryImport.Link(previous: "橋を", key: "わたる", value: "渡る")])
  }

  /// A word typed after a text: every entry with that text gets the connection, as its oldest one and only while
  /// it has room.
  @Test func connectsWordsTypedAfterOneAnother() async {
    let file = makeUserHistoryTempFileOrDie()
    let storage = UserHistoryStorage(file.path)
    await storage.wait()
    let own = UserHistoryStorage.fingerprint("ふる", "降る")
    var rain = UserHistoryImport.entry(key: "あめが", value: "雨が", time: 10)
    rain.nextEntryFps = [own]
    storage.insert(rain)
    var full = UserHistoryImport.entry(key: "ゆきが", value: "雪が", time: 20)
    full.nextEntryFps = [1, 2, 3, 4, 5, 6]
    storage.insert(full)

    let stop = UserHistoryImport.entry(key: "やむ", value: "止む", time: 30)
    let links = [
      UserHistoryImport.Link(previous: "雨が", key: "やむ", value: "止む"),
      UserHistoryImport.Link(previous: "雪が", key: "やむ", value: "止む"),  // no room
      UserHistoryImport.Link(previous: "風が", key: "やむ", value: "止む"),  // no such entry
      UserHistoryImport.Link(previous: "雨が", key: "あがる", value: "上がる"),  // not in the history
      UserHistoryImport.Link(previous: "止む", key: "やむ", value: "止む"),  // itself
    ]
    #expect(UserHistoryImport.preview([stop], links: links, for: storage).linked == 1)
    #expect(storage.lookup(UserHistoryStorage.fingerprint("あめが", "雨が")).entry.nextEntryFps == [own])  // only a preview
    let stats = UserHistoryImport.merge([stop], links: links, into: storage)
    #expect(stats == UserHistoryImport.Stats(added: 1, known: 0, skipped: 0, linked: 1))
    let next = UserHistoryStorage.fingerprint("やむ", "止む")
    #expect(storage.lookup(UserHistoryStorage.fingerprint("あめが", "雨が")).entry.nextEntryFps == [next, own])
    #expect(storage.lookup(UserHistoryStorage.fingerprint("ゆきが", "雪が")).entry.nextEntryFps == [1, 2, 3, 4, 5, 6])
    #expect(storage.lookup(next).entry.nextEntryFps.isEmpty)
    // again: nothing to add
    #expect(UserHistoryImport.merge([stop], links: links, into: storage).linked == 0)
  }
}
