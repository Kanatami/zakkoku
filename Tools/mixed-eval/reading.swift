import Foundation
// 標準入力の1行ごとに、語ごとの「表記<TAB>読み（ひらがな）」をタブ区切り2列ずつで出す
while let line = readLine() {
  let s = line as NSString
  let tokenizer = CFStringTokenizerCreate(nil, s, CFRangeMake(0, s.length), kCFStringTokenizerUnitWord, Locale(identifier: "ja") as CFLocale)
  var fields: [String] = []
  var last = 0
  while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
    let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
    if r.location > last { fields += [s.substring(with: NSRange(location: last, length: r.location - last)), ""] }
    let surface = s.substring(with: NSRange(location: r.location, length: r.length))
    var reading = ""
    if let latin = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String {
      let m = NSMutableString(string: latin)
      CFStringTransform(m, nil, kCFStringTransformLatinHiragana, false)
      reading = m as String
    }
    fields += [surface, reading]
    last = r.location + r.length
  }
  if last < s.length { fields += [s.substring(from: last), ""] }
  print(fields.joined(separator: "\t"))
}
