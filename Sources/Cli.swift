import Foundation

/// Modo línea de comandos, sin interfaz: sirve para evaluar con el MISMO código que dicta.
///   Dictado --archivo a.wav [--contexto mi-proyecto] [--sin-glosario] [--sin-correccion]
///   Dictado --prompt [--contexto mi-proyecto]
///   Dictado --corregir "texto crudo"
enum Cli {
    /// Pasa un WAV por el MISMO segmentador + tubería que la app, a velocidad real,
    /// e imprime cuándo se "escribe" cada frase (en vez de teclearla).
    static func simular(_ a: String, g: Glosario, ctx: Glosario.Workspace?) -> Int32 {
        guard let m = Whisper.leerWav(URL(fileURLWithPath: a)) else { print("no pude leer \(a)"); return 1 }
        let w = Whisper()
        do { try w.arrancar() } catch { print(error.localizedDescription); return 1 }
        let t = Tuberia(glosario: g, whisper: w)
        t.contexto = ctx
        let seg = Segmentador()
        let t0 = Date()
        func ts() -> String { String(format: "%5.2fs", Date().timeIntervalSince(t0)) }
        var cierres: [Double] = []
        seg.alCerrar = { f in cierres.append(Date().timeIntervalSince(t0)); print("\(ts())  ┤ pausa: frase de \(String(format: "%.1f", Double(f.count) / 16000))s"); t.final(f) }
        seg.alBorrador = { t.borrador($0) }
        t.alEscribir = { texto, _ in print("\(ts())  ✍︎ escribe: «\(texto)»") }
        t.alBorrador = { print("\(ts())    borrador: \($0)") }
        var listo = false
        t.alVaciarse = { if listo { w.detener(); exit(0) } }
        DispatchQueue.global().async {
            var i = 0
            while i < m.count {
                let n = min(320, m.count - i)            // 20 ms, como el micrófono
                seg.agregar(Array(m[i..<(i + n)])); i += n
                Thread.sleep(forTimeInterval: 0.02)
            }
            print("\(ts())  (fin del audio: se suelta la tecla)")
            seg.vaciar(); listo = true
            DispatchQueue.main.async { if !t.ocupada { t.alVaciarse?() } }
        }
        RunLoop.main.run()
        return 0
    }

    static func correr(_ args: [String], dir: URL) -> Int32 {
        func valor(_ f: String) -> String? { args.firstIndex(of: f).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        Tuberia.modoPrueba = true
        let g = Glosario(dir: dir)
        if let i = args.firstIndex(of: "--pares"), i + 2 < args.count {
            let ps = Aprendizaje.pares(dictado: args[i + 1], editado: args[i + 2], glosario: g)
            print(ps.isEmpty ? "(nada que aprender)" : ps.map { "\($0.de) → \($0.a)" }.joined(separator: " · "))
            if args.contains("--registrar") {
                let n = Aprendizaje.registrar(ps, manual: args.contains("--manual"))
                print(n.isEmpty ? "  (queda como candidata)" : "  aprendido: " + n.map { "\($0.de) → \($0.a)" }.joined(separator: " · "))
            }
            return 0
        }
        let ctx = valor("--contexto").flatMap { g.workspace(nombre: $0) ?? g.workspace(para: $0) }

        if args.contains("--prompt") { print(g.prompt(contexto: ctx, previo: "")); return 0 }
        if let t = valor("--corregir") {
            let c = g.corregir(t)
            // la limpieza trabaja por frase (en la app cada frase es una línea)
            print(args.contains("--limpiar")
                  ? c.split(separator: "\n", omittingEmptySubsequences: false).map { Limpieza.limpiar(String($0)).texto }.joined(separator: "\n")
                  : c)
            return 0
        }
        if let a = valor("--simular") { return simular(a, g: g, ctx: ctx) }
        if let r = valor("--reunion") {
            // acepta la carpeta de la reunión o su .md de Acta
            var u = URL(fileURLWithPath: NSString(string: r).expandingTildeInPath)
            if u.pathExtension == "md" { u = u.deletingPathExtension() }
            let w = Whisper()
            do { try w.arrancar() } catch { print(error.localizedDescription); return 1 }
            defer { w.detener() }
            do {
                _ = try Reunion.procesar(carpeta: u, glosario: g, whisper: w, alCorpus: !args.contains("--sin-corpus")) {
                    print($0); fflush(stdout)
                }
            } catch { print("error: \(error)"); return 1 }
            return 0
        }
        guard let a = valor("--archivo") else {
            FileHandle.standardError.write("uso: Dictado --archivo a.wav [--contexto ws] [--sin-glosario] [--sin-correccion]\n".data(using: .utf8)!)
            return 2
        }
        guard let m = Whisper.leerWav(URL(fileURLWithPath: a)) else { print("no pude leer \(a)"); return 1 }
        let w = Whisper()
        do { try w.arrancar() } catch { print(error.localizedDescription); return 1 }
        let p = args.contains("--sin-glosario") ? "" : g.prompt(contexto: ctx, previo: "")
        let crudo = w.transcribir(m, prompt: p) ?? ""
        w.detener()        // si lo arrancó esta llamada, no queda un servidor huérfano ocupando la GPU
        print(args.contains("--sin-correccion") ? crudo : g.corregir(crudo))
        return 0
    }
}
