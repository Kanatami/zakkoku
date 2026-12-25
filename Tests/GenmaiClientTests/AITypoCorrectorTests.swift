import Foundation
import GenmaiCore
import Testing

@testable import GenmaiClient

/// `AITypoCorrector` with the data set of the tests.
@Suite(.serialized) struct AITypoCorrectorTests {
  static let table = AIRomajiTable.system
  static let corrector: AITypoCorrector? = {
    guard let dataManager = try? OssDataManager.create(path: OssDataManager.defaultDataPath),
      let scorer = try? AIDictionaryScorer(dataManager: dataManager)
    else { return nil }
    return AITypoCorrector(scorer: scorer)
  }()

  @Test func keysBecomeTheKanaMozcShows() throws {
    let table = try #require(Self.table)
    func kana(_ keys: String) -> String { String(table.kana(Array(keys))) }
    #expect(kana("kyouhakaiginosiryouwotukuru") == "きょうはかいぎのしりょうをつくる")
    #expect(kana("tukutte") == "つくって")
    #expect(kana("tukkte") == "つっｋて")
    #expect(kana("tuktte") == "つｋって")
    #expect(kana("kanji") == "かんじ")
    #expect(kana("kannji") == "かんじ")
    #expect(kana("kani") == "かに")
    #expect(kana("kanni") == "かんい")
    #expect(kana("hon") == "ほん")
    #expect(kana("sinbun、yomu") == "しんぶん、よむ")
    #expect(kana("ky") == "ｋｙ")
  }

  @Test func theReadingBecomesKeysAgain() throws {
    let table = try #require(Self.table)
    for reading in ["きょうはかいぎのしりょうをつくる", "つｋって", "がっこうへいった", "しんぶん、よむ。", "こーひーをのんだ", "かんい", "ちゃっと"] {
      let units = try #require(table.units(Array(reading)))
      #expect(String(table.kana(AIRomajiTable.keys(units).keys)) == reading)
    }
    // no kana and no small letter: not a reading that was typed in romaji
    #expect(table.units(Array("きょうはABC")) == nil)
  }

  @Test func aCandidateIsOneKeyAway() throws {
    let corrector = try #require(Self.corrector)
    let candidates = Set(corrector.candidates(Array("しりょをつｋる")).map { String($0.reading) })
    #expect(candidates.contains("しりょをつくる"))  // u missing
    #expect(!candidates.contains("しりょをつｋる"))
    // a letter left over only where the reading typed has more of them
    #expect(!candidates.contains("しりょうをつｋる"))
    #expect(!candidates.contains { $0.contains("ｋ") || $0.contains("ｓ") })
    #expect(Set(corrector.candidates(Array("しりょをつくる")).map { String($0.reading) }).contains("しりょうをつくる"))
    let later = Set(corrector.candidates(Array("しりょをつｋる"), from: 4).map { String($0.reading) })
    #expect(later.contains("しりょをつくる"))
    #expect(later.allSatisfy { $0.hasPrefix("しりょを") })
  }

  /// The cost of a candidate from the lattice of the reading typed is the cost of its own lattice.
  @Test func theIncrementalCostIsTheCostOfTheWholeLattice() throws {
    let corrector = try #require(Self.corrector)
    for reading in ["きょうはかいぎのしりょをつくる", "がっこうへいｋった", "あたらしいけいかくをはぴょうした"] {
      let base = corrector.cost(reading)
      let all = corrector.corrections(for: reading, minGain: -1_000_000, limit: 10_000)
      #expect(all.count > 10)
      for c in all {
        #expect(base - corrector.cost(c.reading) == c.gain, "\(reading) → \(c.reading)")
      }
    }
  }

  @Test func theReadingMeantIsTheCheapest() throws {
    let corrector = try #require(Self.corrector)
    func first(_ reading: String) -> AITypoCorrector.Correction? {
      corrector.corrections(for: reading, minGain: AITypoCorrector.defaultMinGain, limit: 1, minTail: 1).first
    }
    // a vowel is missing: つかって (使って), the model chooses between it and つくって
    #expect(first("きょうはかいぎのしりょうをつｋってからいきます")?.reading == "きょうはかいぎのしりょうをつかってからいきます")
    #expect(first("きょうはかいぎのしりょうをつｋってからいきます")?.kind == "insert")
    #expect(first("がっこうへいｋった")?.reading == "がっこうへいった")
    #expect(first("らいしゅうのかいぎはごごさんじからにへんこうになりまいた")?.reading == "らいしゅうのかいぎはごごさんじからにへんこうになりました")
    #expect(first("あたらしいけいかくをはぴょうした")?.reading == "あたらしいけいかくをはっぴょうした")
    // typed as meant
    #expect(first("きょうはかいぎのしりょうをつくってからいきます") == nil)
    #expect(first("あたらしいけいかくをはっぴょうした") == nil)
    // the error is the last kana: the composition may go on
    #expect(first("きょうはかいぎのしりょうをつｋ") == nil)
  }

  @Test func headAndTailAreTheKanaAroundTheError() throws {
    let corrector = try #require(Self.corrector)
    let c = try #require(
      corrector.corrections(for: "しりょうをつｋってから", minGain: 0, limit: 1, minTail: 1).first)
    #expect(c.reading == "しりょうをつかってから")
    #expect(c.head == 6)
    #expect(c.tail == 4)
    // the kana before `from` were corrected already: they stay
    #expect(corrector.corrections(for: "しりょうをつｋってから", minGain: 0, limit: 1, from: 6, minTail: 1).first == c)
    #expect(corrector.corrections(for: "しりょうをつｋってから", minGain: 0, limit: 50, from: 7).isEmpty)
    #expect(
      corrector.corrections(for: "しりょをつくってから", minGain: -100_000, limit: 500, from: 4).allSatisfy {
        $0.head >= 4 && $0.reading.hasPrefix("しりょを")
      })
  }
}
