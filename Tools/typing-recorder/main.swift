// ZakkokuTypingRecorder: records the keys typed on this Mac, with any input source and in every application, for the
// user's own analysis of their typing (the input method only sees the keys typed while it is selected).
//
// One JSON object per line in ~/Library/Application Support/Zakkoku/typing-log/keys-<date>.jsonl, next to the input
// method's own log (`TypingLog`), readable by the user only. Nothing is sent anywhere.
//   key:   t (Unix time), app, source (the input source), code, text, mods, repeat; for a deleting key while a
//          keyboard layout (ABC) is selected `removed`, the text it deleted as far as the keys since the last click /
//          cursor movement tell
//   click: the cursor may have moved
//   start / stop / gap: the recording began, ended, was interrupted (the system turned the event tap off)
// macOS does not deliver keys to event taps while secure input is on (password fields).
//
// Needs "Input Monitoring" (System Settings > Privacy & Security). `--request` asks for it and quits.

import AppKit
import Carbon

let folder = FileManager.default.homeDirectoryForCurrentUser
  .appending(path: "Library/Application Support/Zakkoku/typing-log", directoryHint: .isDirectory)

if CommandLine.arguments.contains("--request") {
  print(CGRequestListenEventAccess() ? "allowed" : "not allowed yet")
  exit(0)
}
guard CGPreflightListenEventAccess() else {
  // launchd starts it again (ThrottleInterval) until the permission is there
  exit(1)
}

@MainActor final class Recorder {
  var tap: CFMachPort?
  var file: (day: String, handle: FileHandle)?
  /// What was typed before the cursor with a keyboard layout since the cursor was last moved.
  var typed = ""
  var place = ""
  let dayFormat = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()

  func write(_ event: String, _ fields: [String: Any] = [:]) {
    let date = Date()
    var object = fields
    object["t"] = (date.timeIntervalSince1970 * 1000).rounded() / 1000
    object["ev"] = event
    guard
      let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    else { return }
    let day = date.formatted(dayFormat)
    let url = folder.appending(path: "keys-\(day).jsonl")
    if file?.day != day || !FileManager.default.fileExists(atPath: url.path) {
      try? file?.handle.close()
      file = nil
      let fm = FileManager.default
      try? fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      if !fm.fileExists(atPath: url.path) {
        fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
      }
      guard let handle = try? FileHandle(forWritingTo: url) else { return }
      _ = try? handle.seekToEnd()
      file = (day, handle)
    }
    try? file?.handle.write(contentsOf: data + Data("\n".utf8))
  }

  func source() -> String {
    guard let s = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
      let id = TISGetInputSourceProperty(s, kTISPropertyInputSourceID)
    else { return "" }
    return Unmanaged<CFString>.fromOpaque(id).takeUnretainedValue() as String
  }

  func handle(_ type: CGEventType, _ event: CGEvent) {
    switch type {
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
      write("gap")
      typed = ""
      if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
    case .leftMouseDown:
      typed = ""
      write("click", ["app": app()])
    case .keyDown: key(event)
    default: break
    }
  }

  func app() -> String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "" }

  func key(_ event: CGEvent) {
    var length = 0
    var units = [UniChar](repeating: 0, count: 16)
    event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
    let text = String(utf16CodeUnits: units, count: length)
    let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
    let flags = event.flags
    var mods: [String] = []
    if flags.contains(.maskCommand) { mods.append("cmd") }
    if flags.contains(.maskControl) { mods.append("ctrl") }
    if flags.contains(.maskAlternate) { mods.append("opt") }
    if flags.contains(.maskShift) { mods.append("shift") }
    if flags.contains(.maskAlphaShift) { mods.append("caps") }
    let source = source()
    let app = app()
    var fields: [String: Any] = ["app": app, "source": source, "code": code, "text": text]
    if !mods.isEmpty { fields["mods"] = mods }
    if event.getIntegerValueField(.keyboardEventAutorepeat) != 0 { fields["repeat"] = true }

    if place != app + source {
      place = app + source
      typed = ""
    }
    let command = flags.contains(.maskCommand) || flags.contains(.maskControl)
    if source.hasPrefix("com.apple.keylayout.") {
      if code == kVK_Delete {
        let rest: String
        if flags.contains(.maskCommand) {
          rest = typed.lastIndex(of: "\n").map { String(typed[...$0]) } ?? ""
        } else if flags.contains(.maskAlternate) {
          var s = typed[...]
          while let c = s.last, !(c.isLetter || c.isNumber) { s.removeLast() }
          while let c = s.last, c.isLetter || c.isNumber { s.removeLast() }
          rest = String(s)
        } else {
          rest = String(typed.dropLast())
        }
        if rest.count < typed.count { fields["removed"] = String(typed.dropFirst(rest.count)) }
        typed = rest
      } else if command || code == kVK_Escape
        || text.unicodeScalars.contains(where: { $0.value >= 0xF700 && $0.value <= 0xF8FF })
        || [kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Home, kVK_End].contains(code)
      {
        typed = ""  // the cursor moved, or the text changed otherwise (paste, undo)
      } else {
        typed += text == "\r" ? "\n" : text
        if typed.count > 2000 { typed = String(typed.suffix(1000)) }
      }
    }
    write("key", fields)
  }
}

let recorder = Recorder()
let mask = [CGEventType.keyDown, .leftMouseDown].reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
guard
  let tap = CGEvent.tapCreate(
    tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
    callback: { _, type, event, _ in
      MainActor.assumeIsolated { recorder.handle(type, event) }  // the tap is on the main run loop
      return Unmanaged.passUnretained(event)
    }, userInfo: nil)
else { exit(1) }
recorder.tap = tap
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
CGEvent.tapEnable(tap: tap, enable: true)
recorder.write("start")

signal(SIGTERM, SIG_IGN)
let stop = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
stop.setEventHandler {
  MainActor.assumeIsolated { recorder.write("stop") }
  exit(0)
}
stop.resume()

// an application without windows or a Dock icon: the input source and the front application stay up to date
NSApplication.shared.setActivationPolicy(.prohibited)
NSApplication.shared.run()
