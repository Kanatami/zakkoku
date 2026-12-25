// Tests of the typing log (not in Mozc): what the user typed, deleted, gave up and committed can be read back.

import Carbon
import Foundation
import GenmaiClient
import GenmaiProtocol
import Testing

@testable import GenmaiMac

@MainActor
@Suite struct TypingLogTests {
  static func folder() -> URL {
    FileManager.default.temporaryDirectory.appending(path: "typing-log-\(UUID().uuidString)", directoryHint: .isDirectory)
  }

  static func events(_ folder: URL) throws -> [[String: Any]] {
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
    return try files.flatMap { file in
      try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map {
        try #require(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
      }
    }
  }

  @Test func whatWasDeletedAndPutIn() {
    #expect(TypingLog.change(from: "しりょ", to: "しりょう") == (3, "", "う"))
    #expect(TypingLog.change(from: "しりょう", to: "しりょ") == (3, "う", ""))
    #expect(TypingLog.change(from: "きょうのしりょを", to: "きょうのしろゆを") == (5, "りょ", "ろゆ"))
    #expect(TypingLog.change(from: "ああ", to: "あ") == (1, "あ", ""))
  }

  @Test func theLogTellsCorrectionsAndCancellations() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let log = TypingLog(isEnabled: { true }, directory: { folder })
    log.compose(kana: "しりょ", shown: "思慮", live: true, cursor: 2)
    log.compose(kana: "し", shown: "死", live: true, cursor: 1)
    log.compose(kana: "", shown: "", live: false, cursor: -1)
    log.compose(kana: "しろ", shown: "城", live: true, cursor: 1)
    log.commit("城")
    log.compose(kana: "", shown: "", live: false, cursor: -1)
    log.flush()
    let events = try Self.events(folder)
    #expect(events.map { $0["ev"] as? String } == ["compose", "compose", "end", "compose", "commit", "end"])
    #expect(events[1]["removed"] as? String == "りょ")
    #expect(events[1]["shown_before"] as? String == "思慮")
    #expect(events[2]["cancelled"] as? String == "し")
    #expect(events[5]["committed"] as? String == "城")
    #expect(events[0]["c"] as? Int == 1)
    #expect(events[5]["c"] as? Int == 2)
    let file = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first)
    let mode = try FileManager.default.attributesOfItem(atPath: folder.appending(path: file).path)[.posixPermissions]
    #expect(mode as? Int == 0o600)
  }

  /// Romaji that becomes kana is no correction; a letter the user deletes is one.
  @Test func romajiBecomingKanaIsNoCorrection() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let log = TypingLog(isEnabled: { true }, directory: { folder })
    for kana in ["ｋ", "か", "かｎ", "かんｊ", "かんじ", "かんじｋ", "かんじ"] {
      log.compose(kana: kana, shown: kana, live: false, cursor: kana.count)
    }
    log.flush()
    #expect(try Self.events(folder).map { $0["removed"] as? String } == [nil, nil, nil, nil, nil, nil, "ｋ"])
  }

  @Test func nothingIsWrittenWhenOff() {
    let folder = Self.folder()
    let log = TypingLog(isEnabled: { false }, directory: { folder })
    log.compose(kana: "あ", shown: "あ", live: false, cursor: 1)
    log.commit("あ")
    log.flush()
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(!AIConversionSettings().typingLog)
  }

  /// Through the controller: Enter on a live conversion.
  @Test func theControllerLogsAKeyTheTextShownAndTheCommit() throws {
    let folder = Self.folder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let f = LiveConversionTests.makeFixture(.init(["かき": "柿"]))
    let log = TypingLog(isEnabled: { true }, directory: { folder })
    f.controller.typingLog = log
    f.mockGenmaiClient.sendKeyHandler = { _ in LiveConversionTests.suggestion("かき", "柿") }
    f.mockGenmaiClient.sendCommandHandler = { command in
      switch command.type {
      case .moveCursor: LiveConversionTests.suggestion("かき", "柿")
      case .submitCandidate: LiveConversionTests.committed("柿")
      default: nil
      }
    }
    _ = f.controller.handleEvent(LiveConversionTests.letter, client: f.mockClient)
    _ = f.controller.handleEvent(LiveConversionTests.enter, client: f.mockClient)
    log.flush()
    let events = try Self.events(folder)
    #expect(events.compactMap { $0["key"] as? String } == ["i", "enter"])
    let compose = try #require(events.first { $0["ev"] as? String == "compose" })
    #expect(compose["kana"] as? String == "かき")
    #expect(compose["shown"] as? String == "柿")
    #expect(events.last?["committed"] as? String == "柿")
  }
}
