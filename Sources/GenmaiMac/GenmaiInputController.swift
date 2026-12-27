// Port of mozc/src/mac/mozc_imk_input_controller.{h,mm} (3.35.6354), the platform-independent part.
//
// `GenmaiInputController` holds all the logic of GenmaiImkInputController (key handling, preedit, candidate
// window, mode switching, reconversion / undo, surrounding text, app launching). The IMKInputController
// subclass (`GenmaiImkInputController` in GenmaiImkInputController.swift) only forwards InputMethodKit calls to
// it, which lets the C++ unit tests (mozc_imk_input_controller_test.mm) be ported without an IMKServer.
//
// Mapping of the C++ dependencies:
// - `[self client]` / the `sender` argument -> `any TextInputClient` (IMKTextInput proxy).
// - `genmaiClient_` -> `any GenmaiClientProtocol`; `genmaiRenderer_` -> `any RendererInterface`.
// - `MacProcess::LaunchGenmaiTool` -> `any AppLauncher`; `NSWorkspace openURL` -> `urlOpener`.
// - `-markForStyle:atRange:` -> `markAttributes` (IMKInputController provides the real attributes).
// - `performSelector:afterDelay:0` -> a main-actor Task (runs after the current event is handled).

import AppKit
import Carbon
import GenmaiBase
import GenmaiClient
import GenmaiMacObjC
import GenmaiProtocol
import GenmaiRenderer

/// The subset of IMKTextInput used by the controller.
@MainActor
public protocol TextInputClient: AnyObject {
  func bundleIdentifier() -> String?
  func insertText(_ text: String, replacementRange: NSRange)
  func setMarkedText(_ text: NSAttributedString, selectionRange: NSRange, replacementRange: NSRange)
  func selectedRange() -> NSRange
  func markedRange() -> NSRange
  func length() -> Int
  func attributedSubstring(from range: NSRange) -> NSAttributedString?
  func selectInputMode(_ modeIdentifier: String)
  func overrideKeyboard(withKeyboardNamed keyboardUniqueName: String)
  /// `attributesForCharacterIndex:lineHeightRectangle:`; may raise an Objective-C exception in some apps.
  func attributes(forCharacterIndex index: Int, lineHeightRectangle: inout NSRect) -> [AnyHashable: Any]?
}

/// Mirrors the ControllerCallback protocol of mac/common.h (RendererReceiver -> controller).
@MainActor
public protocol ControllerCallback: AnyObject {
  func sendCommand(_ command: SessionCommand)
  func outputResult(_ output: Output)
}

// TODO(horo): This value should be get from system configuration.
//  DoubleClickInterval can be get from NSEvent (MacOSX ver >= 10.6)
let kDoubleTapInterval: TimeInterval = 0.5

let kMaxSurroundingLength = 20
/// Not in Mozc: the surrounding text length read for the AI conversion's left context.
let kMaxAISurroundingLength = AIConversionHook.maxContextLength
// In some apllications when the client's text length is large, getting the
// surrounding text takes too much time. So we set this limitation.
let kGetSurroundingTextClientLengthLimit = 1000

public let kRomanModeId = "com.apple.inputmethod.Roman"
public let kKatakanaModeId = "com.apple.inputmethod.Japanese.Katakana"
public let kHalfWidthKanaModeId = "com.apple.inputmethod.Japanese.HalfWidthKana"
public let kFullWidthRomanModeId = "com.apple.inputmethod.Japanese.FullWidthRoman"
public let kHiraganaModeId = "com.apple.inputmethod.Japanese"

public typealias CompositionMode = Genmai_Commands_CompositionMode

func getCompositionMode(_ modeID: String) -> CompositionMode {
  if modeID.isEmpty {
    GenmaiLog.error("mode_id is initialized.")
    return .direct
  }
  // The information for ID names was available at
  // HIToolbox.framework/Versions/A/Headers/TextServices.h
  // These IDs are also defined in Info.plist.
  switch modeID {
  case kRomanModeId: return .halfAscii
  case kKatakanaModeId: return .fullKatakana
  case kHalfWidthKanaModeId: return .halfKatakana
  case kFullWidthRomanModeId: return .fullAscii
  case kHiraganaModeId: return .hiragana
  default:
    GenmaiLog.error("The code should not reach here.")
    return .direct
  }
}

func getModeId(_ mode: CompositionMode) -> String {
  switch mode {
  case .direct, .halfAscii: return kRomanModeId
  case .fullKatakana: return kKatakanaModeId
  case .halfKatakana: return kHalfWidthKanaModeId
  case .fullAscii: return kFullWidthRomanModeId
  case .hiragana: return kHiraganaModeId
  default:
    GenmaiLog.error("The code should not reach here.")
    return kRomanModeId
  }
}

func canOpenLink(_ bundleID: String) -> Bool {
  // Should not open links during screensaver.
  bundleID != "com.apple.securityagent"
}

func canSelectedRange(_ bundleID: String) -> Bool {
  // Do not call selectedRange: method for the following
  // applications because it could lead to application crash.
  bundleID != "com.microsoft.Excel" && bundleID != "com.microsoft.Powerpoint"
    && bundleID != "com.microsoft.Word"
}

func canDisplayModeSwitch(_ bundleID: String) -> Bool {
  // Do not call selectInputMode: method for the following
  // applications because it could cause some unexpected behavior.
  // MS-Word: When the display mode goes to ASCII but there is no
  // compositions, it goes to direct input mode instead of Half-ASCII
  // mode.  When the first composition character is alphanumeric (such
  // like pressing Shift-A at first), that character is directly
  // inserted into application instead of composition starting "A".
  bundleID != "com.microsoft.Word"
}

func canSurroundingText(_ bundleID: String) -> Bool {
  // Disables the surrounding text feature for the following application
  // because calling attributedSubstringFromRange to it is very heavy.
  bundleID != "com.evernote.Evernote"
}

private let kNotFoundRange = NSRange(location: NSNotFound, length: 0)

@MainActor
public final class GenmaiInputController: ControllerCallback {
  /// stores the current preedit text
  public private(set) var composedString = NSMutableAttributedString()
  /// stores original key strokes.
  public private(set) var originalString = ""
  /// The position of cursor in the preedit.  If no cursor is found, its value should be -1.
  private var cursorPosition = -1
  /// stores the current input mode (Direct or conversion).
  public var mode: CompositionMode = .direct
  /// holds the character for the YEN_SIGN key in JIS keyboard.  This config is
  /// separated from |keyCodeMap_| because it is for DIRECT mode.
  public private(set) var yenSignCharacter: Genmai_Config_Config.YenSignCharacter = .yenSign
  /// indicates whether to suppress the suggestion.
  private var suppressSuggestion = false
  /// manages the mapping between Mac key code and mozc key events.
  public var keyCodeMap = KeyCodeMap()
  /// the Bundle ID of the client application which the controller communicates with.
  public private(set) var clientBundle = ""
  public var replacementRange = NSRange(location: NSNotFound, length: 0)
  /// used to handle double tapping.
  private var lastKeyDownTime: TimeInterval = 0
  private var lastKeyCode: UInt16 = 0
  /// controls the candidate windows.
  public var renderer: (any RendererInterface)?
  /// stores the command sent to |genmaiRenderer_|
  public private(set) var rendererCommand = RendererCommand()
  /// manages connection to the mozc server.
  public var genmaiClient: any GenmaiClientProtocol

  /// Not in Mozc: receives up to `kMaxAISurroundingLength` characters before the insertion point whenever the
  /// surrounding context is filled (the AI conversion's left context; Mozc's own preceding_text stays 20).
  public var aiSurroundingTextObserver: (@MainActor (String) -> Void)?

  /// Not in Mozc: for a conversion key whose AI result is still being computed, a task to await before the key
  /// is sent (`AIConversionHook.conversionWait`, bounded by its timeout). Meanwhile this key and the keys after
  /// it are queued (reported as handled) and sent in order when the wait is over, so no thread ever blocks.
  /// Any other request to the converter (mode switch, commit, commands, candidate clicks) first sends the queued
  /// keys without waiting.
  public var aiConversionGate: (@MainActor (KeyEvent) -> Task<Void, Never>?)?

  /// Not in Mozc: after a key was answered with a suggestion window, a task that finishes when the AI conversion
  /// of that composition arrives (`AIConversionHook.suggestionUpdate`; true = it has a new top-1). The controller
  /// then re-requests the suggestion for the unchanged composition (MOVE_CURSOR to the current cursor position)
  /// and updates only the candidate window, unless anything happened meanwhile (another output, queued keys, the
  /// suggestion window closed).
  public var aiSuggestionUpdate: (@MainActor () -> Task<Bool, Never>?)?

  /// Not in Mozc: live conversion. The text to show instead of the kana of the composition in an output
  /// (`AIConversionHook.liveConversionText`; nil: the composition is shown as it is).
  public var aiLiveConversion: (@MainActor (Output) -> String?)?
  /// Not in Mozc: whether live conversion is on (`AIConversionHook.isLiveConversionEnabled`).
  public var aiLiveConversionEnabled: (@MainActor () -> Bool)?
  /// Not in Mozc: for Enter on a live conversion whose AI result is still being computed, a task to await before
  /// the text is committed (`AIConversionHook.liveCommitWait`, bounded). The key is queued like a conversion key.
  public var aiLiveCommitGate: (@MainActor () -> Task<Void, Never>?)?
  /// Not in Mozc: a live conversion was committed by inserting its text directly, without a result from Mozc
  /// (`AIConversionHook.noteLiveCommit`).
  public var aiLiveCommit: (@MainActor (String) -> Void)?

  /// Not in Mozc: Japanese and English typed in one composition (`mixed_input`; `AIConversionHook`). The space
  /// key, the key that changes the reading (shift + space) and the backspace key act on such a composition here.
  public var aiMixed: (any MixedInputHandling)?
  /// After this long without a key, the last word of such a composition is read as it is (`settleMixed`).
  public var mixedSettleDelay: Duration = .milliseconds(250)
  private var mixedSettleTask: Task<Void, Never>?
  private var mixedSettleGeneration = 0

  /// Not in Mozc: the log of everything typed (`typing_log`); nil or turned off: nothing is recorded.
  public var typingLog: TypingLog?

  /// Not in Mozc: the text the composition replaced when romaji typed with another input source was typed again
  /// (`retypeRomaji`); ESC on the composition puts it back. nil once anything of the composition was committed.
  public private(set) var retypedText: String?

  /// The live conversion shown as the marked text; nil: the composition is shown as it is.
  public private(set) var liveText: String?
  /// ESC showed the kana of the current composition again: no live conversion until the composition ends.
  private var liveSuppressed = false
  /// The key being evaluated is ESC: a composition of romaji typed again that ends by it is put back as it was.
  private var restoresRetypedText = false

  /// Incremented by every `processOutput`: an AI suggestion refresh scheduled before is stale.
  private var outputGeneration = 0
  private var displayedGeneration = 0
  /// The converter's last answer. The candidate window may still show the one before (`presentCandidates`).
  private var latestOutput = Output()
  /// The pending AI suggestion refresh (tests).
  private var pendingSuggestionRefresh: Task<Void, Never>?

  private struct QueuedKey {
    var key: KeyEvent
    var context: Context
    var sender: (any TextInputClient)?
    /// The converter's key whatever is composed (the space key after `MixedSpace.convert`).
    var direct = false
  }

  private var queuedKeys: [QueuedKey] = []
  private var isDraining = false
  /// The wait of the first queued key (tests).
  private var queueTask: Task<Void, Never>?
  private var queueGeneration = 0
  private var needsModeSync = false
  private let selectedInputMode: @MainActor () -> String?

  private let currentClient: @MainActor () -> (any TextInputClient)?
  private let toolLauncher: (any AppLauncher)?
  private let urlOpener: @MainActor (URL) -> Void
  private let markAttributes: @MainActor (Int32) -> [NSAttributedString.Key: Any]
  private let selectionRangeFallback: @MainActor () -> NSRange
  private let now: @MainActor () -> TimeInterval
  private let frontmostWindow: @MainActor () -> (name: String, owner: String)?
  private var pendingCandidateUpdates: [Task<Void, Never>] = []

  /// - Parameters:
  ///   - currentClient: `[self client]`.
  ///   - markAttributes: `-markForStyle:atRange:` for kTSMHiliteSelectedConvertedText / kTSMHiliteConvertedText.
  ///   - selectionRangeFallback: `[super selectionRange]`.
  public init(
    genmaiClient: any GenmaiClientProtocol,
    renderer: (any RendererInterface)?,
    currentClient: @escaping @MainActor () -> (any TextInputClient)?,
    toolLauncher: (any AppLauncher)?,
    selectedInputMode: @escaping @MainActor () -> String? = { nil },
    urlOpener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
    markAttributes: @escaping @MainActor (Int32) -> [NSAttributedString.Key: Any] =
      GenmaiInputController.defaultMarkAttributes,
    selectionRangeFallback: @escaping @MainActor () -> NSRange = { NSRange(location: NSNotFound, length: 0) },
    now: @escaping @MainActor () -> TimeInterval = { Date().timeIntervalSince1970 },
    frontmostWindow: @escaping @MainActor () -> (name: String, owner: String)? = {
      MacWindowUtil.getFrontmostWindowNameAndOwner()
    }
  ) {
    self.genmaiClient = genmaiClient
    self.renderer = renderer
    self.currentClient = currentClient
    self.toolLauncher = toolLauncher
    self.selectedInputMode = selectedInputMode
    self.urlOpener = urlOpener
    self.markAttributes = markAttributes
    self.selectionRangeFallback = selectionRangeFallback
    self.now = now
    self.frontmostWindow = frontmostWindow

    if let renderer, !renderer.activate() {
      GenmaiLog.error("Cannot activate renderer")
      self.renderer = nil
    }
    setupClientBundle(currentClient())
    setupCapability()
    rendererCommand.applicationInfo.processID = UInt32(ProcessInfo.processInfo.processIdentifier)
    // thread_id and receiver_handle are not used currently in Mac but
    // set some values to prevent warning.
    rendererCommand.applicationInfo.threadID = 0
    rendererCommand.applicationInfo.receiverHandle = 0
  }

  /// The attributes IMKInputController returns for the two highlight styles (used when no IMK server).
  public static func defaultMarkAttributes(_ style: Int32) -> [NSAttributedString.Key: Any] {
    let thick = style == Int32(kTSMHiliteSelectedConvertedText)
    return [
      .underlineStyle: thick ? NSUnderlineStyle.thick.rawValue : NSUnderlineStyle.single.rawValue,
      .markedClauseSegment: 0,
    ]
  }

  private var client: (any TextInputClient)? { currentClient() }

  // MARK: - IMKStateSetting Protocol

  public func activateServer(_ sender: (any TextInputClient)?) {
    // Not in Mozc: a newly focused client starts with an empty AI left context (until the surrounding text is
    // read at the next composition).
    needsModeSync = true
    aiSurroundingTextObserver?("")
    setupClientBundle(sender)
    typingLog?.focus(clientBundle, active: true)
    if rendererCommand.visible, let renderer {
      renderer.execCommand(rendererCommand)
    }
    handleConfig()

    if let (windowName, windowOwner) = frontmostWindow() {
      suppressSuggestion = MacWindowUtil.isSuppressSuggestionWindow(windowName, windowOwner)
    }
  }

  public func deactivateServer(_ sender: (any TextInputClient)?) {
    flushQueuedKeys()
    typingLog?.focus(clientBundle, active: false)
    outputGeneration += 1
    var clearCommand = RendererCommand()
    clearCommand.type = .update
    clearCommand.visible = false
    clearCommand.clearOutput()
    renderer?.execCommand(clearCommand)
  }

  /// Because we want to handle single Shift key pressing later, now I
  /// turned on NSFlagsChanged also.
  public nonisolated static let recognizedEvents: NSEvent.EventTypeMask = [.keyDown, .flagsChanged]

  /// This method is called when a user changes the input mode.
  public func setValue(_ value: Any?, client sender: (any TextInputClient)?) {
    flushQueuedKeys()
    var newMode: CompositionMode = .direct
    if let value = value as? String {
      newMode = getCompositionMode(value)
    }
    if newMode == .halfAscii && composedString.length == 0 {
      newMode = .direct
    }
    switchMode(newMode, client: sender)
    handleConfig()
  }

  // MARK: - internal methods

  /// Obtains the current configuration from the server and update client-specific configurations.
  public func handleConfig() {
    // Get the config and set client-side behaviors
    guard let config = genmaiClient.getConfig() else {
      GenmaiLog.error("Cannot obtain the current config")
      return
    }
    var inputMode: InputMode = .ascii
    if config.preeditMethod == .kana {
      inputMode = .kana
    }
    keyCodeMap.inputMode = inputMode
    yenSignCharacter = config.yenSignCharacter

    if config.useJapaneseLayout {
      // Apple does not have "Japanese" layout actually -- here sets
      // "US" layout, which means US-ASCII layout or JIS layout
      // depending on which type of keyboard is actually connected.
      client?.overrideKeyboard(withKeyboardNamed: "com.apple.keylayout.US")
    }
  }

  public func setupClientBundle(_ sender: (any TextInputClient)?) {
    if let bundleIdentifier = sender?.bundleIdentifier(), !bundleIdentifier.isEmpty {
      clientBundle = bundleIdentifier
    }
  }

  public func setupCapability() {
    var capability = Capability()
    if canSelectedRange(clientBundle) {
      capability.textDeletion = .deletePrecedingText
    } else {
      capability.textDeletion = .noTextDeletionCapability
    }
    genmaiClient.setClientCapability(capability)
  }

  /// Switches to a new mode and sync the current mode with the converter.
  public func switchMode(_ newMode: CompositionMode, client sender: (any TextInputClient)?) {
    flushQueuedKeys()
    if mode == newMode {
      return
    }

    if newMode == .direct {
      // Not in Mozc: a live conversion is committed as shown (OFF would commit its kana).
      if let liveText {
        commitLiveConversion(liveText, client: sender)
      }
      // Turn off the IME and commit the composing text.
      var keyEvent = KeyEvent()
      keyEvent.specialKey = .off
      if let output = genmaiClient.sendKey(keyEvent), output.hasResult {
        commitText(output.result.value, client: sender)
      }
      if composedString.length > 0 {
        updateComposedString(nil)
        latestOutput = Output()
        clearCandidates()
      }
      mode = .direct
      return
    }

    if mode == .direct {
      // Turn on the IME as the mode is changed from DIRECT to an active mode.
      var keyEvent = KeyEvent()
      keyEvent.specialKey = .on
      _ = genmaiClient.sendKey(keyEvent)
    }

    // Switch composition mode.
    var command = SessionCommand()
    command.type = .switchCompositionMode
    command.compositionMode = newMode
    _ = genmaiClient.sendCommand(command)
    mode = newMode
  }

  /// Switches the mode icon in the task bar according to |mode_|.
  public func switchDisplayMode() {
    if !canDisplayModeSwitch(clientBundle) {
      return
    }
    client?.selectInputMode(getModeId(mode))
  }

  /// Commits the specified text to the current client.
  public func commitText(_ text: String?, client sender: (any TextInputClient)?) {
    guard let text else { return }
    sender?.insertText(text, replacementRange: replacementRange)
    typingLog?.commit(text)
    replacementRange = kNotFoundRange
    retypedText = nil
  }

  /// Launches the word register tool with the current selection range.
  public func launchWordRegisterTool(_ client: (any TextInputClient)?) {
    var environment = [kWordRegisterEnvironmentName: ""]
    if canSelectedRange(clientBundle), let client {
      let selectedRange = client.selectedRange()
      if selectedRange.location != NSNotFound && selectedRange.length != NSNotFound
        && selectedRange.length > 0
      {
        if let text = client.attributedSubstring(from: selectedRange)?.string {
          environment[kWordRegisterEnvironmentName] = text
        }
      }
    }
    toolLauncher?.openApp(
      mode: AppScreen.wordRegisterDialog.rawValue, extraArg: "", environment: environment)
  }

  /// Conducts the reconvert event.  It could have several tricks such like invoking UNDO instead if
  /// nothing is selected.
  public func invokeReconvert(_ command: SessionCommand, client sender: (any TextInputClient)?) {
    flushQueuedKeys()
    if !canSelectedRange(clientBundle) {
      return
    }
    guard let sender else { return }
    let selectedRange = sender.selectedRange()
    if selectedRange.location == NSNotFound || selectedRange.length == NSNotFound {
      // the application does not support reconversion.
      return
    }

    var sendingCommand = command
    if selectedRange.length == 0 {
      // Not in Mozc: romaji typed with another input source right before the cursor is typed again here.
      if retypeRomajiBeforeCursor(selectedRange, client: sender) {
        return
      }
      // Currently no range is selected for reconversion.  Tries to
      // invoke UNDO instead.
      invokeUndo(sender)
      return
    }

    if !sendingCommand.hasText {
      guard let text = sender.attributedSubstring(from: selectedRange)?.string else {
        return
      }
      // Not in Mozc: selected romaji is typed again instead of being converted back to its reading (itself).
      if composedString.length == 0, let keys = Self.romajiKeys(text) {
        retypeRomaji(keys, replacing: text, range: selectedRange, before: nil, client: sender)
        return
      }
      sendingCommand.text = text
    }

    if let output = genmaiClient.sendCommand(sendingCommand) {
      replacementRange = selectedRange
      processOutput(output, client: sender)
    }
  }

  // MARK: - Romaji typed with another input source (not in Mozc)

  /// Longest run of romaji before the cursor that is typed again (UTF-16 units).
  static let maxRetypeLength = 200

  static func isRomajiLetter(_ scalar: Unicode.Scalar) -> Bool {
    ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
  }

  /// Digits and the punctuation typed inside Japanese text.
  static func isRomajiSymbol(_ scalar: Unicode.Scalar) -> Bool {
    ("0"..."9").contains(scalar) || "-,.!?".unicodeScalars.contains(scalar)
  }

  /// What is typed in the Japanese mode for romaji written with another input source: the letters in lowercase,
  /// digits and - , . ! ? as they are, spaces left out. nil when `text` has anything else or fewer than two
  /// letters.
  static func romajiKeys(_ text: String) -> String? {
    var keys = String.UnicodeScalarView()
    var letters = 0
    for scalar in text.unicodeScalars {
      if isRomajiLetter(scalar) {
        letters += 1
        keys.append(contentsOf: String(scalar).lowercased().unicodeScalars)
      } else if isRomajiSymbol(scalar) {
        keys.append(scalar)
      } else if scalar != " " {
        return nil
      }
    }
    return letters >= 2 ? String(keys) : nil
  }

  /// The romaji `text` ends with: its last run of letters, digits and - , . ! ? that starts with a letter or a
  /// digit, with the spaces after it (kyouhaiitenkidesu. of 「です。kyouhaiitenkidesu. 」). Empty: none.
  static func romajiTail(_ text: String) -> Substring {
    let scalars = text.unicodeScalars
    var end = scalars.endIndex
    while end > scalars.startIndex, scalars[scalars.index(before: end)] == " " {
      end = scalars.index(before: end)
    }
    var start = end
    while start > scalars.startIndex {
      let previous = scalars.index(before: start)
      guard isRomajiLetter(scalars[previous]) || isRomajiSymbol(scalars[previous]) else { break }
      start = previous
    }
    while start < end, !isRomajiLetter(scalars[start]), !("0"..."9").contains(scalars[start]) {
      start = scalars.index(after: start)
    }
    guard start < end, romajiKeys(String(scalars[start..<end])) != nil else { return "" }
    return text[start...]
  }

  /// Types the romaji that ends at the cursor again (kyouha typed with the ABC layout → きょうは as a composition
  /// that replaces it). false: there is none (or the application does not tell).
  private func retypeRomajiBeforeCursor(_ selectedRange: NSRange, client sender: any TextInputClient) -> Bool {
    guard composedString.length == 0, canSurroundingText(clientBundle) else { return false }
    let location = selectedRange.location
    let total = sender.length()
    guard location > 0, total != NSNotFound, location <= total else { return false }
    let length = min(location, Self.maxRetypeLength + kMaxAISurroundingLength)
    guard
      let text = sender.attributedSubstring(from: NSRange(location: location - length, length: length))?.string
    else { return false }
    let tail = Self.romajiTail(text)
    guard !tail.isEmpty, tail.utf16.count <= Self.maxRetypeLength, let keys = Self.romajiKeys(String(tail)) else {
      return false
    }
    let range = NSRange(location: location - tail.utf16.count, length: tail.utf16.count)
    retypeRomaji(
      keys, replacing: String(tail), range: range, before: String(text[..<tail.startIndex]), client: sender)
    return true
  }

  /// Sends `keys` to the converter as typed in the hiragana mode; the composition replaces `range` of the client's
  /// text (`original`). `before`: the text before the range (the left context), if known.
  private func retypeRomaji(
    _ keys: String, replacing original: String, range: NSRange, before: String?,
    client sender: any TextInputClient
  ) {
    if mode != .hiragana {
      switchMode(.hiragana, client: sender)
      switchDisplayMode()
    }
    var context = Context()
    if suppressSuggestion {
      context.experimentalFeatures.append("google_search_box")
    }
    if let before {
      context.precedingText = String(before.suffix(kMaxSurroundingLength))
      aiSurroundingTextObserver?(String(before.suffix(kMaxAISurroundingLength)))
    }
    replacementRange = range
    retypedText = original
    var first = true
    var last: Output?
    for scalar in keys.unicodeScalars {
      var key = KeyEvent()
      key.keyCode = scalar.value
      key.mode = mode
      guard let output = genmaiClient.sendKey(key, context: first ? context : nil) else { break }
      first = false
      originalString.unicodeScalars.append(scalar)
      if output.hasResult {
        // (a setting that converts at punctuation: what was converted is committed by the next key)
        processOutput(output, client: sender)
        last = nil
      } else {
        last = output
      }
    }
    if let last {
      processOutput(last, client: sender)
    }
    if composedString.length == 0 {
      // nothing was composed: the text stays as it is
      replacementRange = kNotFoundRange
      retypedText = nil
    }
  }

  /// Conducts the undo command.
  public func invokeUndo(_ sender: (any TextInputClient)?) {
    flushQueuedKeys()
    if !canSelectedRange(clientBundle) {
      return
    }
    guard let sender else { return }
    let selectedRange = sender.selectedRange()
    if selectedRange.location == NSNotFound || selectedRange.length == NSNotFound
      // Some applications such like iTunes does not return NSNotFound
      // range but (0, 0).  However, the range starting with negative
      // location has to be invalid, then we can reject such apps.
      || selectedRange.location == 0
    {
      return
    }

    var command = SessionCommand()
    command.type = .undo
    if let output = genmaiClient.sendCommand(command) {
      processOutput(output, client: sender)
    }
  }

  /// Processes output fields such as preedit, output text, candidates, and modes.
  public func processOutput(_ output: Output?, client sender: (any TextInputClient)?) {
    guard let received = output else { return }
    if !received.consumed {
      return
    }
    let output = withoutMixedSuggestions(received)
    outputGeneration += 1
    latestOutput = output

    if output.hasURL, let url = URL(string: output.url) {
      openLink(url)
    }

    if output.hasResult {
      commitText(output.result.value, client: sender)
    }

    // Handles deletion range.  We do not even handle it for some
    // applications to prevent application crashes.
    if output.hasDeletionRange && canSelectedRange(clientBundle) {
      if composedString.length == 0 && replacementRange.location == NSNotFound, let sender {
        var selectedRange = sender.selectedRange()
        let deletionRange = output.deletionRange
        if selectedRange.location != NSNotFound || selectedRange.length != NSNotFound
          || selectedRange.location + Int(deletionRange.offset) > 0
        {
          // The offset is a negative value.  See protocol/commands.proto for
          // the details.
          selectedRange.location += Int(deletionRange.offset)
          selectedRange.length += Int(deletionRange.length)
          replacementRange = selectedRange
        }
      } else {
        // We have to consider the case that there is already
        // composition and/or we already set the position of the
        // composition by replacementRange_.  We do nothing here at this
        // time because we already found that it will involve several
        // buggy behaviors with Carbon apps and MS Office.
      }
    }

    let composing = output.hasPreedit && !output.preedit.segment.isEmpty
    // ESC on romaji typed again puts the text it replaced back (`evaluateKey`).
    let cancelledRetype = composing ? nil : retypedText
    if !composing {
      liveSuppressed = false
      retypedText = nil
    }
    defer {
      if let cancelledRetype, restoresRetypedText {
        commitText(cancelledRetype, client: sender)
      }
    }
    updateComposedString(output.preedit, live: composing ? liveConversion(for: output) : nil)
    presentCandidates(output, client: sender)
    scheduleMixedSettle(client: sender)

    if output.hasMode {
      var newMode = output.mode
      // Do not allow HALF_ASCII with empty composition.  This should be
      // handled in the converter, but just in case.
      if newMode == .halfAscii && (!output.hasPreedit || output.preedit.segment.isEmpty) {
        newMode = .direct
        switchMode(newMode, client: sender)
      }
      if newMode != mode {
        mode = newMode
        switchDisplayMode()
      }
    }

    if output.hasLaunchToolMode {
      switch output.launchToolMode {
      case .configDialog:
        toolLauncher?.openApp(mode: AppScreen.configDialog.rawValue, extraArg: "", environment: [:])
      case .dictionaryTool:
        toolLauncher?.openApp(mode: AppScreen.dictionaryTool.rawValue, extraArg: "", environment: [:])
      case .wordRegisterDialog:
        launchWordRegisterTool(sender)
      default:
        // do nothing
        break
      }
    }

    // Handle callbacks.
    if output.hasCallback && output.callback.hasSessionCommand {
      let callbackCommand = output.callback.sessionCommand
      if callbackCommand.type == .convertReverse {
        invokeReconvert(callbackCommand, client: sender)
      } else if callbackCommand.type == .undo {
        invokeUndo(sender)
      } else if let outputForCallback = genmaiClient.sendCommand(callbackCommand) {
        processOutput(outputForCallback, client: sender)
      }
    }
  }

  // MARK: - IMKServerInput Protocol

  /// Updates |composedString_| from the result of a key event and puts the updated composed string to
  /// the client application. Not in Mozc: `live` (a live conversion) is shown instead of the preedit's kana, as one
  /// underlined clause with the cursor at its end.
  public func updateComposedString(_ preedit: Genmai_Commands_Preedit?, live: String? = nil) {
    // If the last and the current composed string length is 0,
    // we don't update the composition.
    if composedString.length == 0 && (preedit?.segment.isEmpty ?? true) {
      return
    }

    composedString.deleteCharacters(in: NSRange(location: 0, length: composedString.length))
    cursorPosition = -1
    liveText = nil
    if let preedit, let live, !live.isEmpty, !preedit.segment.isEmpty {
      liveText = live
      composedString.append(
        NSAttributedString(string: live, attributes: markAttributes(Int32(kTSMHiliteConvertedText))))
      cursorPosition = composedString.length
    } else if let preedit {
      cursorPosition = Int(preedit.cursor)
      for segment in preedit.segment {
        let highlightAttributes = markAttributes(Int32(kTSMHiliteSelectedConvertedText))
        let underlineAttributes = markAttributes(Int32(kTSMHiliteConvertedText))
        let attributes = segment.annotation == .highlight ? highlightAttributes : underlineAttributes
        composedString.append(NSAttributedString(string: segment.value, attributes: attributes))
      }
    }
    if composedString.length == 0 {
      originalString = ""
      replacementRange = kNotFoundRange
    }

    typingLog?.compose(
      kana: preedit?.segment.map { $0.key.isEmpty ? $0.value : $0.key }.joined() ?? "", shown: composedString.string,
      live: liveText != nil, cursor: cursorPosition)

    // Update the composed string of the client applications.
    client?.setMarkedText(
      composedString, selectionRange: selectionRange(), replacementRange: replacementRange)
  }

  public func commitComposition(_ sender: (any TextInputClient)?) {
    flushQueuedKeys()
    if composedString.length == 0 {
      return
    }
    // Not in Mozc: a live conversion is committed as shown, through Mozc when it is one of its candidates.
    if let liveText {
      commitLiveConversion(liveText, client: sender)
      return
    }
    commitText(composedString.string, client: sender)

    var command = SessionCommand()
    command.type = .submit
    _ = genmaiClient.sendCommand(command)
    latestOutput = Output()
    clearCandidates()
    updateComposedString(nil)
  }

  /// Clears all candidate data in |candidates_|.
  public func clearCandidates() {
    outputGeneration += 1
    rendererCommand.type = .update
    rendererCommand.visible = false
    rendererCommand.clearOutput()
    renderer?.execCommand(rendererCommand)
  }

  /// |selecrionRange| method is defined at IMKInputController class and
  /// means the position of cursor actually.
  public func selectionRange() -> NSRange {
    cursorPosition == -1
      ? selectionRangeFallback()  // default behavior defined at super class
      : NSRange(location: cursorPosition, length: 0)
  }

  func delayedUpdateCandidates() {
    guard let renderer else { return }
    displayedGeneration = outputGeneration

    // If there is no candidate, the candidate window is closed.
    if rendererCommand.output.candidateWindow.candidate.isEmpty {
      rendererCommand.visible = false
      renderer.execCommand(rendererCommand)
      return
    }

    // The candidate window position is not recalculated if the
    // candidate already appears on the screen.  Therefore, if a user
    // moves client application window by mouse, candidate window won't
    // follow the move of window.  This is done because:
    //  - some applications like Emacs or Google Chrome don't return the
    //    cursor position correctly.  The candidate window moves
    //    frequently with those application, which irritates users.
    //  - Kotoeri does this too.
    if rendererCommand.visible {
      // Call ExecCommand anyway to update other information like candidate words.
      renderer.execCommand(rendererCommand)
      return
    }

    rendererCommand.visible = true

    var preeditRect = NSRect.zero
    let position = Int(rendererCommand.output.candidateWindow.position)
    // Some applications throws error when we call attributesForCharacterIndex.
    if let client {
      var clientData: [AnyHashable: Any]?
      let exception = GenmaiTryObjC {
        clientData = client.attributes(forCharacterIndex: position, lineHeightRectangle: &preeditRect)
      }
      if let exception {
        GenmaiLog.error(
          "Exception from [\(clientBundle)] \(exception.name.rawValue),\(exception.reason ?? "")")
      } else {
        // IMKBaseline: Left-bottom of the composition.
        let baseline = (clientData?["IMKBaseline"] as? NSValue)?.pointValue ?? .zero
        // IMKTextOrientation: 0: vertical writing, 1: horizontal writing.
        // IMKLineHeight: Height of the composition (in horizontal writing).
        let rightOffset = Int32(preeditRect.size.width)
        let topOffset = Int32(-preeditRect.size.height)
        rendererCommand.preeditRectangle.left = Int32(baseline.x)
        rendererCommand.preeditRectangle.right = Int32(baseline.x) + rightOffset
        rendererCommand.preeditRectangle.top = Int32(baseline.y) + topOffset
        rendererCommand.preeditRectangle.bottom = Int32(baseline.y)
      }
    }

    renderer.execCommand(rendererCommand)
  }

  /// Updates |candidates_| from the result of a key event.
  public func updateCandidates(_ output: Output?) {
    guard let output else {
      clearCandidates()
      return
    }
    rendererCommand.type = .update
    rendererCommand.output = output
    if let typingLog {
      let window = output.candidateWindow
      typingLog.candidates(
        window.candidate.map(\.value),
        focused: window.hasFocusedIndex ? window.candidate.first { $0.index == window.focusedIndex }?.value : nil)
    }

    // Runs delayedUpdateCandidates in the next event loop.
    // This is because some applications like Google Docs with Chrome returns
    // incorrect cursor position if we call attributesForCharacterIndex here.
    let generation = outputGeneration
    let task = Task { @MainActor [weak self] () -> Void in
      guard let self, self.outputGeneration == generation else { return }
      self.delayedUpdateCandidates()
    }
    pendingCandidateUpdates.append(task)
  }

  /// Waits until the scheduled `delayedUpdateCandidates` calls have run (tests).
  public func waitForPendingCandidateUpdates() async {
    let tasks = pendingCandidateUpdates
    pendingCandidateUpdates.removeAll()
    for task in tasks {
      await task.value
    }
  }

  /// Opens a link specified by the URL.
  public func openLink(_ url: URL) {
    // Open a link specified by |url|.  Any opening link behavior should
    // call this method because it checks the capability of application.
    // On some application like login window of screensaver, opening
    // link behavior should not happen because it can cause some
    // security issues.
    if canOpenLink(clientBundle) {
      urlOpener(url)
    }
  }

  /// Fills the surrounding context (preceding_text). Returns false if fails to get
  /// the surrounding context from the client.
  @discardableResult
  public func fillSurroundingContext(_ context: inout Context, client: any TextInputClient) -> Bool {
    let totalLength = client.length()
    if totalLength == 0 || totalLength == NSNotFound || totalLength > kGetSurroundingTextClientLengthLimit {
      return false
    }
    let selectedRange = client.selectedRange()
    if selectedRange.location == NSNotFound || selectedRange.length == NSNotFound {
      return false
    }
    var precedingRange = NSRange(location: 0, length: selectedRange.location)
    if selectedRange.location > kMaxSurroundingLength {
      precedingRange = NSRange(
        location: selectedRange.location - kMaxSurroundingLength, length: kMaxSurroundingLength)
    }
    if let precedingString = client.attributedSubstring(from: precedingRange)?.string {
      context.precedingText = precedingString
    }
    if let aiSurroundingTextObserver {
      let length = min(selectedRange.location, kMaxAISurroundingLength)
      let range = NSRange(location: selectedRange.location - length, length: length)
      aiSurroundingTextObserver(client.attributedSubstring(from: range)?.string ?? "")
    }
    return true
  }

  /// `-handleEvent:client:`.
  public func handleEvent(_ event: KeyEventData?, client sender: (any TextInputClient)?) -> Bool {
    guard let event else { return false }
    if event.type != .keyDown && event.type != .flagsChanged {
      return false
    }

    // Handle KANA key and EISU key.  We explicitly handles this here
    // for mode switch because some text area such like iPhoto person
    // name editor does not call setValue:forTag:client: method.
    if event.type == .keyDown {
      // TIS can reactivate this client without IMK sending setValue. Read the
      // selection on the first key, after the source switch has settled.
      if needsModeSync {
        needsModeSync = false
        if mode == .direct, composedString.length == 0,
          !keyCodeMap.isModeSwitchingKey(event), selectedInputMode() == kHiraganaModeId
        {
          switchMode(.hiragana, client: sender)
        }
      }
      let currentTime = now()
      let elapsedTime = currentTime - lastKeyDownTime
      let isDoubleTap = event.keyCode == lastKeyCode && elapsedTime < kDoubleTapInterval
      lastKeyDownTime = currentTime
      lastKeyCode = event.keyCode

      // these calling of switchMode: can be duplicated if the
      // application sends the setValue:forTag:client: and handleEvent:
      // at the same key event, but that's okay because switchMode:
      // method does nothing if the new mode is same as the current
      // mode.
      if Int(event.keyCode) == kVK_JIS_Kana {
        switchMode(.hiragana, client: sender)
        switchDisplayMode()
        if isDoubleTap {
          var command = SessionCommand()
          command.type = .convertReverse
          invokeReconvert(command, client: sender)
        }
      } else if Int(event.keyCode) == kVK_JIS_Eisu {
        if isDoubleTap {
          var command = SessionCommand()
          command.type = .commitRawText
          sendCommand(command)
        }
        let newMode: CompositionMode = composedString.length == 0 ? .direct : .halfAscii
        switchMode(newMode, client: sender)
        switchDisplayMode()
      }
    }

    if keyCodeMap.isModeSwitchingKey(event) {
      // Special hack for Eisu/Kana keys.  Sometimes those key events
      // come to this method but we should ignore them because some
      // applications like PhotoShop is stuck.
      return true
    }

    // Get the Mozc key event
    guard var keyEvent = keyCodeMap.getGenmaiKeyEvent(event) else {
      // Modifier flags change (not submitted to the server yet), or
      // unsupported key pressed.
      return false
    }

    // If the key event is turn on event, the key event has to be sent
    // to the server anyway.
    if mode == .direct && !genmaiClient.isDirectModeCommand(keyEvent) {
      // Yen sign special hack: although the current mode is DIRECT,
      // backslash is sent instead of yen sign for JIS yen key with no
      // modifiers.  This behavior is based on the configuration.
      if Int(event.keyCode) == kVK_JIS_Yen && event.modifierFlags.isEmpty
        && yenSignCharacter == .backslash
      {
        commitText("\\", client: sender)
        return true
      }
      return false
    }

    // Send the key event to the server actually
    if keyEvent.hasKeyCode && isPrint(keyEvent.keyCode), let scalar = UnicodeScalar(keyEvent.keyCode) {
      originalString.unicodeScalars.append(scalar)
    }

    var context = Context()
    if suppressSuggestion {
      // TODO(komatsu, horo): Support Google Omnibox too.
      context.experimentalFeatures.append("google_search_box")
    }
    keyEvent.mode = mode

    if composedString.length == 0 && canSelectedRange(clientBundle) && canSurroundingText(clientBundle),
      let sender
    {
      fillSurroundingContext(&context, client: sender)
    }
    if !queuedKeys.isEmpty {
      queuedKeys.append(QueuedKey(key: keyEvent, context: context, sender: sender))
      return true
    }
    if let wait = gate(for: keyEvent) {
      queuedKeys.append(QueuedKey(key: keyEvent, context: context, sender: sender))
      let generation = queueGeneration
      queueTask = Task { [weak self] in
        await wait.value
        self?.drainQueuedKeys(generation, waited: true)
      }
      return true
    }
    return evaluateKey(keyEvent, context: context, client: sender)
  }

  /// Sends a key to the converter and shows its answer; a key that acts on a live conversion (Enter, ESC) is
  /// handled here instead.
  private func evaluateKey(
    _ keyEvent: KeyEvent, context: Context, client sender: (any TextInputClient)?, direct: Bool = false
  ) -> Bool {
    let keyName = typingLog == nil ? "" : Self.logName(keyEvent)
    if !direct {
      typingLog?.key(
        keyName, mode: "\(keyEvent.mode)", app: clientBundle,
        before: context.hasPrecedingText ? context.precedingText : nil)
      if handleMixedKey(keyEvent, client: sender) || handleLiveConversionKey(keyEvent, client: sender) {
        return true
      }
    }
    guard let output = genmaiClient.sendKey(keyEvent, context: context) else {
      return false
    }
    if !output.consumed { typingLog?.passed(keyName) }

    restoresRetypedText =
      keyEvent.hasSpecialKey && keyEvent.specialKey == .escape && keyEvent.modifierKeys.isEmpty
    processOutput(output, client: sender)
    restoresRetypedText = false
    return output.consumed
  }

  /// A key in the typing log: the character or the name of the key, after its modifiers (ctrl+shift+r, backspace).
  static func logName(_ key: KeyEvent) -> String {
    var name = key.modifierKeys.map { "\($0)" }
    if key.hasSpecialKey {
      name.append("\(key.specialKey)")
    } else if key.hasKeyCode, let scalar = Unicode.Scalar(key.keyCode) {
      name.append(String(Character(scalar)))
    } else if key.hasKeyString {
      name.append(key.keyString)
    }
    return name.joined(separator: "+")
  }

  /// The task to await before `key` is evaluated, if any: the AI result a conversion key or a live conversion's
  /// Enter needs is still being computed.
  private func gate(for key: KeyEvent, direct: Bool = false) -> Task<Void, Never>? {
    // The space key on Japanese and English commits like Enter: it waits for the part in flight.
    if !direct, let aiMixed, Self.isMixedSpaceKey(key), isLiveComposition {
      aiMixed.settleMixed(final: true)
      if aiMixed.isMixedShown { return aiLiveCommitGate?() }
    }
    if let wait = aiConversionGate?(key) {
      return wait
    }
    if Self.isLiveCommitKey(key), isLiveComposition {
      return aiLiveCommitGate?()
    }
    return nil
  }

  // MARK: - Live conversion (not in Mozc)

  /// Enter without modifiers.
  static func isLiveCommitKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && (key.specialKey == .enter || key.specialKey == .virtualEnter) && key.modifierKeys.isEmpty
      && !key.hasKeyCode
  }

  /// A composition as typed: no conversion or prediction in progress, the cursor at its end, no temporary input
  /// mode. Live conversion only replaces the text of such a composition.
  static func isPlainComposition(_ output: Output) -> Bool {
    guard output.consumed, !output.hasResult, output.hasPreedit, !output.preedit.segment.isEmpty,
      !output.preedit.segment.contains(where: { $0.annotation == .highlight }),
      output.status.mode == output.status.comebackMode
    else {
      return false
    }
    if output.hasCandidateWindow, !output.candidateWindow.candidate.isEmpty,
      output.candidateWindow.category != .suggestion
    {
      return false
    }
    let length = output.preedit.segment.reduce(0) { $0 + $1.value.unicodeScalars.count }
    return Int(output.preedit.cursor) == length
  }

  /// Live conversion applies to the composition on screen (shown converted or not yet).
  private var isLiveComposition: Bool {
    !liveSuppressed && aiLiveConversionEnabled?() == true && Self.isPlainComposition(latestOutput)
  }

  /// The live conversion to show for `output`; nil: its composition as it is.
  private func liveConversion(for output: Output) -> String? {
    guard !liveSuppressed, let aiLiveConversion, Self.isPlainComposition(output) else {
      return nil
    }
    return aiLiveConversion(output)
  }

  /// Enter commits the live conversion on screen, ESC shows the kana again (a second ESC goes to Mozc and
  /// cancels the composition). Every other key is Mozc's: SPACE converts, the arrows move the cursor, etc.
  private func handleLiveConversionKey(_ key: KeyEvent, client sender: (any TextInputClient)?) -> Bool {
    if Self.isLiveCommitKey(key) {
      guard isLiveComposition else { return false }
      // An AI result that arrived since the last output (the wait before this key, or a refresh not run yet).
      requestSuggestionAgain(latestOutput, client: sender)
      guard let liveText else { return false }  // nothing converted: Mozc commits the kana
      commitLiveConversion(liveText, client: sender)
      return true
    }
    if key.hasSpecialKey, key.specialKey == .escape, key.modifierKeys.isEmpty, !key.hasKeyCode, liveText != nil {
      liveSuppressed = true
      updateComposedString(latestOutput.preedit)
      return true
    }
    return false
  }

  /// Commits the live conversion `text`. When it is a candidate of the suggestion window, Mozc commits it
  /// (SUBMIT_CANDIDATE: learned like a user choice, reported as the result). Otherwise (the AI result of the last
  /// keystrokes did not arrive in time, or romaji is pending after it) the text is inserted as shown and Mozc's
  /// composition is reverted.
  private func commitLiveConversion(_ text: String, client sender: (any TextInputClient)?) {
    let shown = latestOutput
    if shown.hasCandidateWindow, shown.candidateWindow.category == .suggestion,
      let candidate = shown.candidateWindow.candidate.first(where: { $0.value == text })
    {
      var command = SessionCommand()
      command.type = .submitCandidate
      command.id = candidate.id
      if let output = genmaiClient.sendCommand(command), output.consumed {
        processOutput(output, client: sender)
        return
      }
    }
    commitInserted(text, client: sender)
  }

  /// Inserts `text` for the composition and reverts Mozc's composition (no result from Mozc).
  private func commitInserted(_ text: String, client sender: (any TextInputClient)?) {
    commitText(text, client: sender)
    liveSuppressed = false
    var command = SessionCommand()
    command.type = .revert
    if let output = genmaiClient.sendCommand(command), output.consumed {
      processOutput(output, client: sender)
    } else {
      endComposition()
    }
    aiLiveCommit?(text)
  }

  private func endComposition() {
    latestOutput = Output()
    clearCandidates()
    updateComposedString(nil)
  }

  // MARK: - Japanese and English in one composition (not in Mozc, `mixed_input`)

  /// The space key without modifiers.
  static func isMixedSpaceKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && key.specialKey == .space && key.modifierKeys.isEmpty && !key.hasKeyCode
  }

  /// Shift + space: the key that changes how the composition is read.
  static func isMixedCycleKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && key.specialKey == .space && key.modifierKeys == [.shift] && !key.hasKeyCode
  }

  static func isBackspaceKey(_ key: KeyEvent) -> Bool {
    key.hasSpecialKey && key.specialKey == .backspace && key.modifierKeys.isEmpty && !key.hasKeyCode
  }

  /// `output` without Mozc's suggestions if its composition is shown as Japanese and English: they are
  /// suggestions for the kana of the keys (どcけr for docker).
  private func withoutMixedSuggestions(_ output: Output) -> Output {
    guard let aiMixed, output.hasCandidateWindow, output.candidateWindow.category == .suggestion,
      aiLiveConversionEnabled?() == true, Self.isPlainComposition(output), aiMixed.isMixedShown
    else { return output }
    var output = output
    output.clearCandidateWindow()
    return output
  }

  /// The keys that act on a composition typed as Japanese and English:
  ///
  /// - shift + space shows the next of its other readings (an English word as kana, kana as an English word);
  /// - space after an English word commits the text with a space; after kana it commits the text up to the last
  ///   English word and converts the kana after it as usual;
  /// - backspace after an English word deletes one letter (Mozc deletes a kana: two letters of docker).
  ///
  /// False: the key is not one of them, or the composition is Japanese only.
  private func handleMixedKey(_ key: KeyEvent, client sender: (any TextInputClient)?) -> Bool {
    guard let aiMixed, isLiveComposition else { return false }
    if Self.isMixedCycleKey(key) {
      guard aiMixed.cycleMixedReading() else { return false }
      showMixedAgain(client: sender)
      return true
    }
    if Self.isMixedSpaceKey(key) {
      switch aiMixed.mixedSpace() {
      case .space(let text):
        commitInserted(text + " ", client: sender)
      case .convert(let prefix, let keys):
        commitInserted(prefix, client: sender)
        typeAgain(keys, client: sender)
        guard composedString.length > 0 else { return true }
        // the space key converts what was typed again, after its AI result if that is in flight
        queuedKeys.insert(QueuedKey(key: key, context: Context(), sender: sender, direct: true), at: 0)
        drainQueuedKeys(queueGeneration, waited: false)
      case nil:
        return false
      }
      return true
    }
    if Self.isBackspaceKey(key), let keys = aiMixed.mixedBackspaceKeys() {
      var command = SessionCommand()
      command.type = .revert
      guard genmaiClient.sendCommand(command)?.consumed == true else { return false }
      typeAgain(keys, client: sender)
      return true
    }
    return false
  }

  /// Sends `keys` to the converter as typed in the hiragana mode and shows the composition after the last one
  /// (Mozc's composition was reverted before; its text is still on screen until then).
  private func typeAgain(_ keys: String, client sender: (any TextInputClient)?) {
    let scalars = Array(keys.unicodeScalars)
    var last: Output?
    aiMixed?.setMixedReplay(true)
    for (index, scalar) in scalars.enumerated() {
      if index == scalars.count - 1 { aiMixed?.setMixedReplay(false) }
      var key = KeyEvent()
      key.keyCode = scalar.value
      key.mode = mode
      guard let output = genmaiClient.sendKey(key, context: nil) else { break }
      if output.hasResult {
        processOutput(output, client: sender)
        last = nil
      } else {
        last = output
      }
    }
    aiMixed?.setMixedReplay(false)
    if let last {
      processOutput(last, client: sender)
      if composedString.length > 0 { originalString = keys }
    } else if composedString.length > 0 {
      endComposition()
    }
  }

  /// Shows the composition again after its reading changed (the conversion of its Japanese parts may follow).
  private func showMixedAgain(client sender: (any TextInputClient)?) {
    if let refreshed = requestSuggestionAgain(latestOutput, client: sender) {
      refreshAfterSearch(refreshed, client: sender)
    }
  }

  /// After a typing pause the last word of the composition is read as it is: name typed and left alone is the
  /// English word, although なめ could go on (なめらか).
  private func scheduleMixedSettle(client sender: (any TextInputClient)?) {
    mixedSettleGeneration += 1
    mixedSettleTask?.cancel()
    mixedSettleTask = nil
    guard let aiMixed, aiMixed.mixedSettles, isLiveComposition else { return }
    let generation = mixedSettleGeneration
    let delay = mixedSettleDelay
    mixedSettleTask = Task { [weak self] in
      do { try await Task.sleep(for: delay) } catch { return }
      guard let self, generation == self.mixedSettleGeneration, self.queuedKeys.isEmpty, self.isLiveComposition,
        aiMixed.settleMixed(final: false)
      else { return }
      self.showMixedAgain(client: sender)
    }
  }

  /// Waits for the scheduled reading after a typing pause (tests).
  public func waitForMixedSettle() async {
    await mixedSettleTask?.value
  }

  // MARK: - AI suggestion refresh (not in Mozc)

  /// A composition with Mozc's suggestion window (desktop suggestion, cursor at the end, no temporary input mode:
  /// MOVE_CURSOR to the end then changes nothing but the suggestion).
  static func canRefreshSuggestion(_ output: Output) -> Bool {
    guard output.consumed, !output.hasResult, output.hasPreedit, !output.preedit.segment.isEmpty,
      output.hasCandidateWindow, output.candidateWindow.category == .suggestion,
      !output.candidateWindow.candidate.isEmpty, output.status.mode == output.status.comebackMode
    else {
      return false
    }
    let length = output.preedit.segment.reduce(0) { $0 + $1.value.unicodeScalars.count }
    return Int(output.preedit.cursor) == length
  }

  /// The AI result of the composition in `output` can still change what is on screen: its suggestion window, or
  /// (live conversion) its text.
  private func canRefresh(_ output: Output) -> Bool {
    Self.canRefreshSuggestion(output) || (aiLiveConversionEnabled?() == true && Self.isPlainComposition(output))
  }

  private func presentCandidates(_ output: Output, client sender: (any TextInputClient)?) {
    guard canRefresh(output), let update = aiSuggestionUpdate?() else {
      updateCandidates(output)
      return
    }
    // Keep the last rendered suggestion in place until its replacement is ready.
    // Conversion windows belong to a different interaction and must close.
    let hasSuggestions = Self.canRefreshSuggestion(output)
    if !hasSuggestions {
      updateCandidates(output)  // live conversion: only the text will change
    } else if rendererCommand.visible && rendererCommand.output.candidateWindow.category != .suggestion {
      clearCandidates()
    }
    let generation = outputGeneration
    pendingSuggestionRefresh = Task { [weak self] in
      let changed = await update.value
      guard let self, generation == self.outputGeneration, self.queuedKeys.isEmpty else { return }
      guard changed else {
        if hasSuggestions { self.updateCandidates(output) }
        return
      }
      if let refreshed = self.requestSuggestionAgain(output, client: sender) {
        self.refreshAfterSearch(refreshed, client: sender)
      }
    }
  }

  /// Asks for the suggestion of the unchanged composition in `shown` again (MOVE_CURSOR to its cursor position) and
  /// shows the answer: the candidate window and, with live conversion, the text. nil when Mozc did not answer with
  /// the same composition (whatever it answered is shown).
  @discardableResult
  private func requestSuggestionAgain(_ shown: Output, client sender: (any TextInputClient)?) -> Output? {
    var command = SessionCommand()
    command.type = .moveCursor
    command.cursorPosition = shown.preedit.cursor
    guard let received = genmaiClient.sendCommand(command), received.consumed else {
      updateCandidates(shown)
      return nil
    }
    let output = withoutMixedSuggestions(received)
    if output.hasResult || output.preedit != shown.preedit {
      processOutput(output, client: sender)
      return nil
    }
    latestOutput = output
    let live = liveConversion(for: output)
    if live != liveText {
      updateComposedString(output.preedit, live: live)
    }
    if displayedGeneration != outputGeneration || output.candidateWindow != rendererCommand.output.candidateWindow {
      outputGeneration += 1
      updateCandidates(output)
    }
    return output
  }

  /// The conversion is on screen; the search for a typing error may still replace it after a typing pause.
  private func refreshAfterSearch(_ output: Output, client sender: (any TextInputClient)?) {
    guard canRefresh(output), let update = aiSuggestionUpdate?() else { return }
    let generation = outputGeneration
    pendingSuggestionRefresh = Task { [weak self] in
      guard await update.value, let self, generation == self.outputGeneration, self.queuedKeys.isEmpty else { return }
      self.requestSuggestionAgain(output, client: sender)
    }
  }

  /// Waits for the scheduled AI suggestion refreshes (tests).
  public func waitForAISuggestionRefresh() async {
    while let task = pendingSuggestionRefresh {
      pendingSuggestionRefresh = nil
      await task.value
    }
  }

  /// Sends the queued keys in order after the AI wait of the first one; stops at a later key that needs its
  /// own wait (e.g. more kana and SPACE typed during the wait).
  private func drainQueuedKeys(_ generation: Int, waited: Bool) {
    // (called again by a key that queues another one before the rest: the loop below goes on with it)
    guard generation == queueGeneration, !isDraining else { return }  // flushed meanwhile
    isDraining = true
    defer { isDraining = false }
    var skipGate = waited
    while let next = queuedKeys.first {
      if !skipGate, let wait = gate(for: next.key, direct: next.direct) {
        queueTask = Task { [weak self] in
          await wait.value
          self?.drainQueuedKeys(generation, waited: true)
        }
        return
      }
      skipGate = false
      queuedKeys.removeFirst()
      sendQueued(next)
    }
  }

  /// Waits until the queued keys were sent (tests).
  public func waitForQueuedKeys() async {
    while let task = queueTask, !queuedKeys.isEmpty {
      await task.value
    }
  }

  /// Sends all queued keys now, without waiting (before any other request to the converter).
  public func flushQueuedKeys() {
    guard !queuedKeys.isEmpty else { return }
    queueGeneration += 1
    let keys = queuedKeys
    queuedKeys = []
    keys.forEach(sendQueued)
  }

  /// A queued key that Mozc does not consume cannot be passed back to the application any more; during a
  /// composition (the only time keys are queued) Mozc consumes practically every key.
  private func sendQueued(_ queued: QueuedKey) {
    _ = evaluateKey(queued.key, context: queued.context, client: queued.sender, direct: queued.direct)
  }

  /// `-handleEvent:` for NSEventTypeCursorUpdate: re-sends the marked text.
  public func handleCursorUpdate() {
    client?.setMarkedText(
      composedString, selectionRange: selectionRange(), replacementRange: replacementRange)
  }

  // MARK: - ControllerCallback

  public func sendCommand(_ command: SessionCommand) {
    // Candidate IDs belong to the composition that produced the displayed rows.
    if command.type == .selectCandidate && (displayedGeneration != outputGeneration || !queuedKeys.isEmpty) {
      return
    }
    flushQueuedKeys()
    guard let output = genmaiClient.sendCommand(command) else {
      return
    }
    processOutput(output, client: client)
  }

  public func outputResult(_ output: Output) {
    if !output.hasResult {
      return
    }
    commitText(output.result.value, client: client)
  }

  // MARK: - callbacks (menu items)

  /// "Reconversion" menu item.
  public func reconversionClicked() {
    var command = SessionCommand()
    command.type = .convertReverse
    invokeReconvert(command, client: client)
  }

  /// "Configure Mozc..." menu item.
  public func configClicked() {
    toolLauncher?.openApp(mode: AppScreen.configDialog.rawValue, extraArg: "", environment: [:])
  }

  /// "Dictionary Tool..." menu item.
  public func dictionaryToolClicked() {
    toolLauncher?.openApp(mode: AppScreen.dictionaryTool.rawValue, extraArg: "", environment: [:])
  }

  /// "Add a word..." menu item.
  public func registerWordClicked() {
    launchWordRegisterTool(client)
  }

  /// "About Mozc..." menu item.
  public func aboutDialogClicked() {
    toolLauncher?.openApp(mode: AppScreen.aboutDialog.rawValue, extraArg: "", environment: [:])
  }
}
