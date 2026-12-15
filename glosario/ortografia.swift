// Lee palabras por stdin (una por línea) y escribe las que el corrector de macOS
// NO conoce ni en español ni en inglés. Las que conoce, Whisper ya las escribe bien.
import AppKit
let sc = NSSpellChecker.shared
let idiomas = ["es", "en"].filter { sc.availableLanguages.contains($0) || sc.setLanguage($0) }
func conocida(_ w: String) -> Bool {
    for l in idiomas {
        let r = sc.checkSpelling(of: w, startingAt: 0, language: l, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
        if r.location == NSNotFound { return true }
    }
    return false
}
if CommandLine.arguments.contains("--idiomas") { print(sc.availableLanguages); exit(0) }
// "despues", "nesecito": palabras normales mal escritas (sin tilde, c/s). Si alguna
// sugerencia del corrector SUENA igual, la palabra es común, no un nombre propio.
func suena(_ s: String) -> String {
    s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
        .replacingOccurrences(of: "z", with: "s").replacingOccurrences(of: "ce", with: "se")
        .replacingOccurrences(of: "ci", with: "si").replacingOccurrences(of: "v", with: "b")
}
func pareceComun(_ w: String) -> Bool {
    guard w.count >= 3 else { return false }
    for l in idiomas {
        let g = sc.guesses(forWordRange: NSRange(location: 0, length: (w as NSString).length), in: w, language: l, inSpellDocumentWithTag: 0) ?? []
        if g.contains(where: { suena($0) == suena(w) }) { return true }
    }
    return false
}
while let w = readLine() {
    let p = w.trimmingCharacters(in: .whitespaces)
    if p.isEmpty { continue }
    // probamos la palabra tal cual y en minúscula (los nombres propios "Google" los conoce)
    if CommandLine.arguments.contains("--conocidas") {
        if conocida(p) { print(p) }                         // modo inverso, rápido
    } else if !conocida(p) && !pareceComun(p) { print(p) }
}
