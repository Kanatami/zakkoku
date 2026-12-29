// 使い方: tisreg register <Zakkoku.app のパス>   入力ソースを登録するだけ（有効化・選択はしない）
//         tisreg enable|disable <入力ソースID>
//         tisreg select <入力ソースID>          有効な入力ソースを選ぶ
//         tisreg list <bundle ID の先頭>        その bundle の入力ソースの状態
//         tisreg current                        現在の入力ソース
import Carbon
import Foundation

func p(_ src: TISInputSource, _ k: CFString) -> String {
  guard let v = TISGetInputSourceProperty(src, k) else { return "-" }
  let o = Unmanaged<CFTypeRef>.fromOpaque(v).takeUnretainedValue()
  if CFGetTypeID(o) == CFBooleanGetTypeID() { return CFBooleanGetValue((o as! CFBoolean)) ? "1" : "0" }
  return "\(o)"
}
func all(_ includeAll: Bool) -> [TISInputSource] {
  TISCreateInputSourceList(nil, includeAll).takeRetainedValue() as! [TISInputSource]
}
let a = CommandLine.arguments
guard a.count >= 2 else {
  print("usage")
  exit(64)
}
switch a[1] {
case "register":
  let st = TISRegisterInputSource(URL(fileURLWithPath: a[2]) as CFURL)
  print("register status=\(st)")
case "enable", "disable":
  guard let s = all(true).first(where: { p($0, kTISPropertyInputSourceID) == a[2] }) else {
    print("NOT_FOUND \(a[2])")
    exit(1)
  }
  let st = a[1] == "enable" ? TISEnableInputSource(s) : TISDisableInputSource(s)
  print("\(a[1]) \(a[2]) status=\(st)")
case "select":
  let f = [kTISPropertyInputSourceID as String: a[2]] as CFDictionary
  guard let l = TISCreateInputSourceList(f, false)?.takeRetainedValue() as? [TISInputSource], let s = l.first else {
    print("NOT_ENABLED \(a[2])")
    exit(1)
  }
  print("select \(a[2]) status=\(TISSelectInputSource(s))")
case "list":
  let enabled = Set(all(false).map { p($0, kTISPropertyInputSourceID) })
  for s in all(true) where p(s, kTISPropertyInputSourceID).hasPrefix(a[2]) {
    let id = p(s, kTISPropertyInputSourceID)
    print(
      "  \(id)  enabled=\(p(s, kTISPropertyInputSourceIsEnabled)) inEnabledList=\(enabled.contains(id) ? 1 : 0) selectable=\(p(s, kTISPropertyInputSourceIsSelectCapable)) selected=\(p(s, kTISPropertyInputSourceIsSelected))"
    )
  }
case "current":
  let cur = TISCopyCurrentKeyboardInputSource().takeRetainedValue()
  print("current=\(p(cur, kTISPropertyInputSourceID))")
  print(
    "enabled=\(all(false).map { p($0, kTISPropertyInputSourceID) }.filter { !$0.contains("Palette") && !$0.contains("PressAndHold") && !$0.contains("ironwood") })"
  )
default:
  print("usage")
  exit(64)
}
