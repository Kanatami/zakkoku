// AI conversion settings (not part of Mozc).
//
// Stored as a small JSON file in the user profile directory (`ai_conversion.json`, next to config1.db), so the
// Mozc Config proto and config1.db stay byte-compatible with Mozc. GenmaiApp's config dialog writes the file
// before it sends SET_CONFIG; the IME re-reads it when it receives the reload notification.

import Foundation
import GenmaiBase

public struct AIConversionSettings: Codable, Equatable, Sendable {
  /// AI conversion is off by default: the IME then behaves exactly like Mozc.
  public var enabled: Bool
  /// Maximum number of AI candidates (the AI top-1 plus alternatives) added to a segment's candidate list.
  public var candidateCount: Int
  /// The directory of the selected model; nil = `defaultModelDirectory(for: modelSize)`.
  public var modelDirectory: String?
  public var modelSize: AIModelSize { .default }
  /// Drops AI candidates that cannot be read as the input (`AIReadingChecker`). On by default; off only for
  /// evaluation.
  public var readingCheck: Bool
  /// Weight of Mozc's dictionary when choosing among AI candidates that differ only in kanji
  /// (`AIDictionaryScorer.rerank`; 0 = the model's order). No UI.
  public var dictionaryWeight: Double
  /// Weight of Mozc's dictionary when the AI's choice meets the dictionary's proposals (`AIDictionaryScorer.propose`,
  /// second round of `rerank`). No UI.
  public var dictionaryProposalWeight: Double
  /// Appends one line per AI conversion event to `<profile>/ai_debug.log` (`AIConversionDebugLog`). Off by
  /// default: the log contains the typed text and its left context.
  public var debugLog: Bool
  /// Live conversion (not in Mozc): while typing, the composition is shown converted (what the conversion key
  /// would give now) instead of as kana, and Enter commits that text. Needs `enabled`. Off by default.
  public var liveConversion: Bool
  /// Live conversion: how long Enter waits for the AI result of the last keystrokes before it commits what is
  /// shown (the last result followed by the kana typed since). No UI.
  public var liveCommitWaitMilliseconds: Int
  /// The typing pause after which the composition is searched for a typing error (`typoCorrection`). No UI.
  public var typoDelayMilliseconds: Int
  /// Learning from corrections (not in Mozc; `AIChoiceMemory`): a conversion the user commits with another text
  /// than the one shown is remembered and weighs on the AI conversion from then on. On by default.
  public var learnChoices: Bool
  /// Not in Mozc: the conversion key keeps the suggestions that were on screen. They follow the conversion's
  /// first candidate, before its other candidates (only for a conversion of one segment). In Mozc the conversion
  /// key gives the candidates with the reading typed, and the suggestions (which complete it) are reached with
  /// TAB only. On by default; no UI.
  public var suggestionsInConversion: Bool
  /// Not in Mozc: a composition with a mistyped key (つｋって, しりょをつくる) is converted as the reading the user
  /// most likely meant (`AITypoCorrector`), in the suggestion's first row and in the live conversion. The conversion
  /// key converts what was typed. On by default; no UI.
  public var typoCorrection: Bool
  /// Not in Mozc: everything typed with the input method is logged (`TypingLog` in GenmaiMac). Off by default; no
  /// UI. Independent of `enabled`.
  public var typingLog: Bool
  /// Not in Mozc: English words typed in hiragana mode stay as typed and the kana around them are converted
  /// (`MixedInput`; needs `liveConversion`). Off by default; switched in the input menu.
  public var mixedInput: Bool
  /// The words learned from corrections are also given to the model as hints in its prompt (no UI).
  public var choiceHints: Bool
  /// The words learned from corrections are scored by the model against the AI's top (no UI; off: only the hints).
  public var choiceScores: Bool

  public static let defaultCandidateCount = 5
  public static let candidateCountRange = 1...10
  public static let defaultDictionaryWeight = 0.2
  public static let dictionaryWeightRange = 0.0...2.0
  public static let defaultDictionaryProposalWeight = 1.0
  /// AJIMEE (200 sentences) typed at 120 ms per kana, Enter right after the last kana (M2 Pro, other work running):
  /// the conversion of the whole sentence was there within 100 ms for 129, 200 ms for 164, 400 ms for 191 and
  /// 600 ms for 198; the last two took 0.8 and 0.9 s.
  public static let defaultLiveCommitWaitMilliseconds = 600
  public static let liveCommitWaitRange = 0...2000
  public static let defaultTypoDelayMilliseconds = 50
  public static let typoDelayRange = 50...5000

  public init(
    enabled: Bool = false,
    candidateCount: Int = AIConversionSettings.defaultCandidateCount, modelDirectory: String? = nil,
    readingCheck: Bool = true,
    dictionaryWeight: Double = AIConversionSettings.defaultDictionaryWeight,
    dictionaryProposalWeight: Double = AIConversionSettings.defaultDictionaryProposalWeight, debugLog: Bool = false,
    liveConversion: Bool = false, learnChoices: Bool = true, choiceHints: Bool = false, choiceScores: Bool = true,
    liveCommitWaitMilliseconds: Int = AIConversionSettings.defaultLiveCommitWaitMilliseconds,
    typoDelayMilliseconds: Int = AIConversionSettings.defaultTypoDelayMilliseconds,
    suggestionsInConversion: Bool = true, typoCorrection: Bool = true,
    typingLog: Bool = false, mixedInput: Bool = false
  ) {
    self.enabled = enabled
    self.candidateCount = candidateCount
    self.modelDirectory = modelDirectory
    self.readingCheck = readingCheck
    self.dictionaryWeight = dictionaryWeight
    self.dictionaryProposalWeight = dictionaryProposalWeight
    self.debugLog = debugLog
    self.liveConversion = liveConversion
    self.learnChoices = learnChoices
    self.suggestionsInConversion = suggestionsInConversion
    self.typoCorrection = typoCorrection
    self.typingLog = typingLog
    self.mixedInput = mixedInput
    self.choiceHints = choiceHints
    self.choiceScores = choiceScores
    self.liveCommitWaitMilliseconds = liveCommitWaitMilliseconds
    self.typoDelayMilliseconds = typoDelayMilliseconds
  }

  enum CodingKeys: String, CodingKey {
    case enabled
    case candidateCount = "candidates"
    case modelDirectory = "model_directory"
    case readingCheck = "reading_check"
    case dictionaryWeight = "dictionary_weight"
    case dictionaryProposalWeight = "dictionary_proposal_weight"
    case debugLog = "debug_log"
    case liveConversion = "live_conversion"
    case learnChoices = "learn_choices"
    case suggestionsInConversion = "suggestions_in_conversion"
    case typoCorrection = "typo_correction"
    case typingLog = "typing_log"
    case mixedInput = "mixed_input"
    case choiceHints = "choice_hints"
    case choiceScores = "choice_scores"
    case liveCommitWaitMilliseconds = "live_commit_wait_ms"
    case typoDelayMilliseconds = "typo_delay_ms"
  }

  public init(from decoder: any Decoder) throws {
    // Every field is optional so that files written by older / newer versions still load.
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.init()
    enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? enabled
    candidateCount = try c.decodeIfPresent(Int.self, forKey: .candidateCount) ?? candidateCount
    modelDirectory = try c.decodeIfPresent(String.self, forKey: .modelDirectory)
    if modelDirectory?.isEmpty == true {
      modelDirectory = nil
    }
    // Ignore the retired model_size preference and legacy explicit paths to the old model.
    if let path = modelDirectory, URL(filePath: path).lastPathComponent == "genmai-310M" {
      modelDirectory = nil
    }
    readingCheck = try c.decodeIfPresent(Bool.self, forKey: .readingCheck) ?? readingCheck
    dictionaryWeight = try c.decodeIfPresent(Double.self, forKey: .dictionaryWeight) ?? dictionaryWeight
    dictionaryProposalWeight =
      try c.decodeIfPresent(Double.self, forKey: .dictionaryProposalWeight) ?? dictionaryProposalWeight
    debugLog = try c.decodeIfPresent(Bool.self, forKey: .debugLog) ?? debugLog
    liveConversion = try c.decodeIfPresent(Bool.self, forKey: .liveConversion) ?? liveConversion
    learnChoices = try c.decodeIfPresent(Bool.self, forKey: .learnChoices) ?? learnChoices
    suggestionsInConversion =
      try c.decodeIfPresent(Bool.self, forKey: .suggestionsInConversion) ?? suggestionsInConversion
    typoCorrection = try c.decodeIfPresent(Bool.self, forKey: .typoCorrection) ?? typoCorrection
    typingLog = try c.decodeIfPresent(Bool.self, forKey: .typingLog) ?? typingLog
    mixedInput = try c.decodeIfPresent(Bool.self, forKey: .mixedInput) ?? mixedInput
    choiceHints = try c.decodeIfPresent(Bool.self, forKey: .choiceHints) ?? choiceHints
    choiceScores = try c.decodeIfPresent(Bool.self, forKey: .choiceScores) ?? choiceScores
    liveCommitWaitMilliseconds =
      try c.decodeIfPresent(Int.self, forKey: .liveCommitWaitMilliseconds) ?? liveCommitWaitMilliseconds
    typoDelayMilliseconds =
      try c.decodeIfPresent(Int.self, forKey: .typoDelayMilliseconds) ?? typoDelayMilliseconds
  }

  /// The values clamped to their valid ranges.
  public var sanitized: AIConversionSettings {
    var s = self
    s.candidateCount = min(
      max(s.candidateCount, Self.candidateCountRange.lowerBound), Self.candidateCountRange.upperBound)
    s.dictionaryWeight = min(
      max(s.dictionaryWeight, Self.dictionaryWeightRange.lowerBound), Self.dictionaryWeightRange.upperBound)
    s.dictionaryProposalWeight = min(
      max(s.dictionaryProposalWeight, Self.dictionaryWeightRange.lowerBound), Self.dictionaryWeightRange.upperBound)
    s.liveCommitWaitMilliseconds = min(
      max(s.liveCommitWaitMilliseconds, Self.liveCommitWaitRange.lowerBound), Self.liveCommitWaitRange.upperBound)
    s.typoDelayMilliseconds = min(
      max(s.typoDelayMilliseconds, Self.typoDelayRange.lowerBound), Self.typoDelayRange.upperBound)
    return s
  }

  public var liveCommitWait: Duration { .milliseconds(sanitized.liveCommitWaitMilliseconds) }
  public var typoDelay: Duration { .milliseconds(sanitized.typoDelayMilliseconds) }

  // MARK: - Model location

  /// Model storage in the user profile (shared app group on iOS).
  public static var modelsDirectory: URL {
    URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory)
      .appending(path: "models", directoryHint: .isDirectory)
  }

  /// `models/genmai-90M`.
  public static func defaultModelDirectory(for size: AIModelSize) -> URL {
    modelsDirectory.appending(path: size.modelName, directoryHint: .isDirectory)
  }

  /// Where `size` is installed (`model_directory` overrides the selected model's).
  public func modelDirectory(for size: AIModelSize) -> URL {
    if size == modelSize, let modelDirectory {
      return URL(filePath: (modelDirectory as NSString).expandingTildeInPath, directoryHint: .isDirectory)
    }
    return Self.defaultModelDirectory(for: size)
  }

  /// The selected model's directory: the one the IME loads.
  public var resolvedModelDirectory: URL { modelDirectory(for: modelSize) }

  // MARK: - Persistence

  public static let fileName = "ai_conversion.json"

  /// `<user profile>/ai_conversion.json`.
  public static var fileURL: URL {
    URL(filePath: SystemUtil.getUserProfileDirectory(), directoryHint: .isDirectory).appending(path: fileName)
  }

  /// Loads the settings; defaults if the file is missing or unreadable.
  public static func load(from url: URL = AIConversionSettings.fileURL) -> AIConversionSettings {
    guard let data = try? Data(contentsOf: url) else {
      return AIConversionSettings()
    }
    do {
      return try JSONDecoder().decode(AIConversionSettings.self, from: data).sanitized
    } catch {
      GenmaiLog.warning("Ignoring unreadable \(url.path): \(error)")
      return AIConversionSettings()
    }
  }

  /// Writes the settings atomically.
  public func save(to url: URL = AIConversionSettings.fileURL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(sanitized).write(to: url, options: .atomic)
  }
}

/// Whether the model files are present (checked without loading the model, so GenmaiApp does not need GenmaiAI), and
/// which release they are.
public enum AIModelStatus: Equatable, Sendable {
  /// `info`: nil when the model was not installed from a release (`genmai-cli prepare`, older versions).
  case found(URL, info: GenmaiModelInfo?)
  case missing(URL, missingFiles: [String])

  /// The files every model needs; besides them its Core ML model (`genmai*.mlmodelc` / `.mlpackage`).
  public static let requiredFiles = ["config.json", "tokenizer.json", AIModelInstaller.coreMLConfigFileName]

  public static func check(_ directory: URL) -> AIModelStatus {
    var missing = requiredFiles.filter {
      !FileManager.default.fileExists(atPath: directory.appending(path: $0).path)
    }
    if AIModelInstaller.coreMLModelFiles(in: directory).isEmpty {
      missing.append("genmai.mlmodelc")
    }
    return missing.isEmpty
      ? .found(directory, info: GenmaiModelInfo.load(from: directory)) : .missing(directory, missingFiles: missing)
  }

  public var isFound: Bool {
    if case .found = self { return true }
    return false
  }

  /// The installed model; nil when none is installed or it is not known which.
  public var installedSize: AIModelSize? {
    if case .found(_, let info?) = self { return info.size }
    return nil
  }

  /// Whether to install `release`: the installed model is another one, or an older release of it (a model without
  /// release info counts as outdated).
  public func needsInstall(_ release: GenmaiModelRelease) -> Bool {
    guard case .found(_, let info?) = self else { return true }
    return info.size != release.info.size
      || GenmaiModelRelease.compareVersions(info.version, release.info.version) == .orderedAscending
  }

  /// Identifies the installed model (size and modification date of the Core ML model's files): changes when the
  /// model is replaced, so that the IME reloads it.
  public static func identity(_ directory: URL) -> String? {
    let names = [AIModelInstaller.coreMLConfigFileName] + AIModelInstaller.coreMLModelFiles(in: directory)
    let parts = names.compactMap { name -> String? in
      guard
        let attributes = try? FileManager.default.attributesOfItem(atPath: directory.appending(path: name).path),
        let size = attributes[.size] as? Int, let date = attributes[.modificationDate] as? Date
      else {
        return nil
      }
      return "\(name):\(size)-\(date.timeIntervalSinceReferenceDate)"
    }
    return parts.isEmpty ? nil : parts.joined(separator: ",")
  }
}
