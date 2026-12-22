import AppKit
import AVFoundation
import ServiceManagement

/// Frases cerradas → Whisper → corrección → se escriben en la app activa, EN ORDEN.
/// Los borradores (para el HUD) sólo corren si no hay una frase final esperando.
final class Tuberia {
    let glosario: Glosario
    let whisper: Whisper
    var contexto: Glosario.Workspace?
    var app = "", titulo = ""
    var alEscribir: ((_ texto: String, _ id: String) -> Void)?
    /// En pruebas (línea de comandos) no se escribe en el registro ni en el corpus.
    static var modoPrueba = false
    static var limpiezaActiva: Bool {
        get { UserDefaults.standard.object(forKey: "limpieza") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "limpieza") }
    }
    var alBorrador: ((String) -> Void)?
    /// La frase se descartó (silencio, alucinación): hay que borrar su borrador escrito.
    var alDescartar: (() -> Void)?
    var alVaciarse: (() -> Void)?

    private let cola = DispatchQueue(label: "dictado.whisper")
    private let lock = NSLock()
    private var finales: [[Float]] = []
    private var borrador: [Float]?
    private var sesion = ""              // lo escrito en este dictado (va al prompt)
    private var generacion = 0           // cancelar invalida lo que estaba en vuelo
    private let registro: URL

    init(glosario: Glosario, whisper: Whisper) {
        self.glosario = glosario; self.whisper = whisper
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dictado")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        registro = d.appendingPathComponent("registro.jsonl")
    }

    func nuevaSesion() { lock.lock(); sesion = ""; finales = []; borrador = nil; generacion += 1; lock.unlock() }
    func cancelar() { nuevaSesion() }

    func final(_ m: [Float]) {
        lock.lock(); finales.append(m); borrador = nil; lock.unlock()
        cola.async { self.drenar() }
    }

    func borrador(_ m: [Float]) {
        lock.lock(); if finales.isEmpty { borrador = m }; lock.unlock()
        cola.async { self.drenar() }
    }

    var ocupada: Bool { lock.lock(); defer { lock.unlock() }; return !finales.isEmpty }

    private func drenar() {
        while true {
            lock.lock()
            let gen = generacion
            if !finales.isEmpty {
                let m = finales.removeFirst(); let previo = sesion
                lock.unlock()
                procesarFinal(m, previo: previo, gen: gen)
            } else if let b = borrador {
                borrador = nil; let previo = sesion
                lock.unlock()
                let t = Tuberia.sinRepetir(whisper.transcribir(b, prompt: glosario.prompt(contexto: contexto, previo: previo), rapido: true) ?? "")
                lock.lock(); let vigente = gen == generacion && finales.isEmpty; lock.unlock()
                if vigente, !t.isEmpty, !esBasura(t) {
                    let c = unir(glosario.corregir(t), despuesDe: previo)
                    DispatchQueue.main.async { self.alBorrador?(c) }
                }
            } else {
                lock.unlock()
                DispatchQueue.main.async { if !self.ocupada { self.alVaciarse?() } }
                return
            }
        }
    }

    private func procesarFinal(_ m: [Float], previo: String, gen: Int) {
        let t0 = Date()
        var crudo = whisper.transcribir(m, prompt: glosario.prompt(contexto: contexto, previo: previo)) ?? ""
        // Con audio corto la lista de términos puede desorientar a Whisper ("Me refiero con
        // OpenCode" → "Medreview Europe, GONGOPEENCOS"). Si inventó palabras, se repite sin
        // prompt y gana la versión con menos palabras inexistentes.
        if Double(m.count) / 16000 <= 4, glosario.inventadas(crudo) > 0,
           let sin = whisper.transcribir(m, prompt: ""), !sin.isEmpty,
           glosario.inventadas(sin) < glosario.inventadas(crudo) {
            crudo = sin
        }
        let descartar = { DispatchQueue.main.async { self.alDescartar?() } }
        guard !crudo.isEmpty, !esBasura(crudo) else { descartar(); return }
        let corregido = glosario.corregir(crudo)
        let escrito = Tuberia.limpiezaActiva ? Limpieza.limpiar(corregido).texto : corregido
        guard !escrito.isEmpty else { descartar(); return }     // era sólo una muletilla
        lock.lock()
        guard gen == generacion else { lock.unlock(); return }
        let pegado = unir(escrito, despuesDe: sesion)
        sesion += pegado
        lock.unlock()
        let ms = Int(Date().timeIntervalSince(t0) * 1000)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd_HHmmss_SSS"
        let id = f.string(from: Date())
        DispatchQueue.main.async { self.alEscribir?(pegado, id) }
        let meta: [String: Any] = ["ts": ISO8601DateFormatter().string(from: Date()), "app": app, "titulo": titulo,
                                   "contexto": contexto?.nombre ?? "", "seg": Double(m.count) / 16000, "ms": ms,
                                   "crudo": crudo, "final": corregido, "escrito": escrito, "id": id]
        guard !Tuberia.modoPrueba else { return }
        anotar(meta)
        Corpus.guardar(id: id, audio: m, meta: meta.merging(["fuente": "dictado", "prompt": glosario.prompt(contexto: contexto, previo: previo)]) { a, _ in a })
    }

    /// Las frases se cortan en las pausas: si la anterior no terminó en punto, la nueva
    /// sigue la oración (minúscula, salvo nombres propios).
    private func unir(_ t: String, despuesDe s: String) -> String {
        guard let ult = s.last else { return t }
        var t = t
        if !".?!…:".contains(ult), let primera = t.split(separator: " ").first,
           primera != "I", glosario.esComun(String(primera)) {
            t = t.prefix(1).lowercased() + t.dropFirst()
        }
        return " " + t
    }

    /// Con la ventana rápida y audio muy corto, Whisper a veces repite la frase entera
    /// ("Después. Después. Después."): queda una sola vez.
    static func sinRepetir(_ t: String) -> String {
        let pal = t.split(separator: " ").map(String.init)
        let norm = pal.map { $0.lowercased().filter { $0.isLetter || $0.isNumber } }
        let n = pal.count
        guard n >= 2 else { return t }
        for largo in 1...(n / 2) where n % largo == 0 {
            let bloque = Array(norm[0..<largo])
            if stride(from: largo, to: n, by: largo).allSatisfy({ Array(norm[$0..<($0 + largo)]) == bloque }) {
                return (t.hasPrefix(" ") ? " " : "") + pal[(n - largo)...].joined(separator: " ")
            }
        }
        return t
    }

    /// Lo que Whisper inventa ante silencio o ruido (aprendido de YouTube): se descarta.
    static let alucinaciones: Set<String> = [
        "gracias", "¡gracias!", "gracias!", "muchas gracias.", "¡muchas gracias!", "chao.", "adiós.",
        "gracias.", "gracias por ver el video.", "gracias por ver.", "¡gracias por ver!", "thank you.",
        "thanks for watching!", "thanks for watching.", "you", "...", "…", "¡suscríbete!", "suscríbete al canal.",
        "subtítulos realizados por la comunidad de amara.org", "subtitulado por la comunidad de amara.org",
    ]

    private func esBasura(_ t: String) -> Bool {
        let l = t.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if Tuberia.alucinaciones.contains(l) || l.contains("amara.org") { return true }
        if l.hasPrefix("[") || l.hasPrefix("(") && l.hasSuffix(")") { return true }   // [música], (risas)
        return glosario.esEcoDelPrompt(t)
    }

    private func anotar(_ d: [String: Any]) {
        guard var linea = try? JSONSerialization.data(withJSONObject: d) else { return }
        linea.append(0x0A)
        if let h = try? FileHandle(forWritingTo: registro) { h.seekToEndOfFile(); h.write(linea); try? h.close() }
        else { try? linea.write(to: registro) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let dir: URL
    let glosario: Glosario
    let whisper = Whisper()
    let mic = Microfono()
    let seg = Segmentador()
    let hud = HUD()
    lazy var tuberia = Tuberia(glosario: glosario, whisper: whisper)
    lazy var vigia = Vigia(glosario: glosario)
    var idsSesion: [String] = [], frasesSesion: [String] = []
    var idsVigilados: [String] = [], frasesVigiladas: [String] = []
    var recientes: [String] = []                  // últimos dictados (para ⇧⌥ aprender de la selección)
    var item: NSStatusItem!
    var menuContexto: NSMenuItem!

    // ⌥ derecho: mantener = dictar mientras está apretada; tocar = manos libres hasta el próximo toque
    enum Modo { case inactivo, apretada(Date), fijo }
    var modo = Modo.inactivo
    var terminarAlSoltar = false
    var grabando = false
    var textoSesion = ""
    static let teclaDerecha: UInt = 0x40         // NX_DEVICERALTKEYMASK (⌥ derecho)

    init(dir: URL) { self.dir = dir; glosario = Glosario(dir: dir) }

    func applicationDidFinishLaunching(_ n: Notification) {
        armarMenu()
        let opciones = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opciones) {
            hud.mostrar(estado: "Dictado necesita Accesibilidad", texto: "Ajustes › Privacidad › Accesibilidad › activar Dictado, y volvé a abrirlo.")
            hud.esconder(en: 8)
        }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }

        seg.alCerrar = { [weak self] m in self?.tuberia.final(m) }
        seg.alBorrador = { [weak self] m in self?.tuberia.borrador(m) }
        seg.alNivel = { [weak self] x in DispatchQueue.main.async {
            self?.hud.nivel(x)
            if x > 0.35 { self?.ultimaVoz = Date() }
        } }
        mic.alPerderDispositivo = { [weak self] in
            guard let self, self.grabando else { return }
            // el micrófono elegido se desconectó: se abre el que haya y la sesión sigue
            self.log("se desconectó el micrófono: abro otro")
            do { try self.mic.iniciar() } catch {
                self.log("no pude reabrir: \(error)"); self.terminar()
            }
        }
        mic.alRecibir = { [weak self] m in self?.colaAudio.async { self?.seg.agregar(m) } }
        vigia.log = { [weak self] m in self?.log(m) }
        vigia.alAprender = { [weak self] pares in self?.avisarAprendido(pares) }
        vigia.alVerificar = { [weak self] final in
            guard let self else { return }
            Corpus.verificar(ids: self.idsVigilados, textoFinal: final, escritos: self.frasesVigiladas)
        }
        tuberia.alEscribir = { [weak self] t, id in
            guard let self else { return }
            let t = self.conEspacioInicial(t)
            self.reemplazarProvisional(con: t)      // el borrador escrito pasa a ser la versión final
            self.provisional = ""
            self.ultimoEscrito = (self.tuberia.app, Date())
            self.textoSesion += t
            self.idsSesion.append(id); self.frasesSesion.append(t)
            self.idsVigilados = self.idsSesion; self.frasesVigiladas = self.frasesSesion
            if !self.enTerminal { self.vigia.seguir(self.textoSesion) }
            self.log("escribí \(t.count) caracteres")
        }
        // Mientras hablás, la frase en curso se escribe directo en tu app y se va
        // corrigiendo (sólo se borra y reescribe la parte que cambió).
        tuberia.alBorrador = { [weak self] t in
            guard let self, self.grabando || self.tuberia.ocupada else { return }
            guard !self.enTerminal else { return }   // en terminales, sólo la frase final
            self.reemplazarProvisional(con: self.conEspacioInicial(t))
        }
        tuberia.alDescartar = { [weak self] in self?.reemplazarProvisional(con: "") }
        tuberia.alVaciarse = { [weak self] in
            guard let self, !self.grabando else { return }
            self.reemplazarProvisional(con: "")    // un borrador sin frase final no queda escrito
            self.hud.esconder(en: 0.2)
            self.soltarEnter()
        }

        // glosario siempre al día: si tiene más de 20 h y no estás dictando, se rearma solo
        Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in self?.rearmarSiViejo() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in self?.rearmarSiViejo() }

        NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in self?.tecla(e) }
        armarTapEnter()
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in self?.tecla(e); return e }

        DispatchQueue.global().async {
            do {
                try self.whisper.arrancar()
                _ = self.whisper.transcribir([Float](repeating: 0, count: 16000), prompt: "")   // calentar Metal
                DispatchQueue.main.async { self.item.button?.image = AppDelegate.icono("mic") }
            } catch {
                DispatchQueue.main.async { self.hud.mostrar(estado: "Error", texto: error.localizedDescription) }
            }
        }
    }

    func applicationWillTerminate(_ n: Notification) { whisper.detener() }

    let colaAudio = DispatchQueue(label: "dictado.audio")

    // MARK: tecla

    /// ¿El ⌥ derecho está FÍSICAMENTE apretado? (estado del hardware, no de los eventos)
    static func derechaApretada() -> Bool {
        CGEventSource.flagsState(.hidSystemState).rawValue & UInt64(teclaDerecha) != 0
    }

    func tecla(_ e: NSEvent) {
        if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == Escritor.marca { return }
        if e.type == .keyDown {
            switch modo {
            case .apretada(let t0):
                // ⌥+tecla al toque = estaba escribiendo un símbolo (@, ~), no dictando.
                // Sólo en el primer segundo y sin nada escrito: si no, son las letras que
                // teclea la propia app (antes esto cortaba el dictado tras la 1ª frase).
                if Date().timeIntervalSince(t0) < 1.0 && textoSesion.isEmpty && !escribiendo {
                    log("⌥+tecla \(e.keyCode): cancelo"); cancelar()
                }
            case .fijo where e.keyCode == 53:     // Esc corta el manos libres
                log("Esc: cancelo"); cancelar()
            default: break
            }
            return
        }
        guard e.keyCode == 61 else { return }     // ⌥ derecho
        let abajo = e.modifierFlags.rawValue & AppDelegate.teclaDerecha != 0
        log("⌥ \(abajo ? "abajo" : "arriba") modo=\(modo) grabando=\(grabando)")
        // ⇧ + ⌥ derecho (sin estar dictando): aprender de lo que tengas seleccionado
        if abajo, case .inactivo = modo, e.modifierFlags.contains(.shift) {
            aprenderDeSeleccion(); return
        }
        if abajo {
            switch modo {
            case .inactivo: empezar(); modo = .apretada(Date())
            case .fijo: terminarAlSoltar = true
            case .apretada:                       // se perdió el "soltar": arrancar limpio
                terminar(); empezar(); modo = .apretada(Date())
            }
        } else {
            if terminarAlSoltar { terminarAlSoltar = false; terminar(); return }
            if case .apretada(let t0) = modo {
                if Date().timeIntervalSince(t0) < 0.35 {
                    // toque corto. Manos libres SÓLO con doble toque: con uno solo se activaba sin
                    // querer (al usar ⌥ para otra cosa), grababa una conversación y el Enter
                    // terminó ejecutando lo dictado en una terminal.
                    if let previo = toqueAnterior, Date().timeIntervalSince(previo) < 0.6 {
                        toqueAnterior = nil
                        modo = .fijo; ultimaVoz = Date()
                        log("doble toque: manos libres")
                        hud.senal(.manosLibres)
                    } else {
                        toqueAnterior = Date()
                        cancelar()                // un toque suelto no graba nada
                    }
                } else { terminar() }
            } else if case .inactivo = modo, grabando { terminar() }
        }
    }

    /// Red de seguridad: si en modo "mantener" el ⌥ ya no está apretado físicamente
    /// (se perdió el evento de soltar), se termina igual.
    var toqueAnterior: Date?
    var ultimaVoz = Date()

    func vigilar() {
        guard grabando else { return }
        // manos libres se apaga solo si no hablás por 20 s
        if case .fijo = modo, Date().timeIntervalSince(ultimaVoz) > 20 {
            log("manos libres: 20 s sin voz → termino"); terminar(); return
        }
        if case .apretada(let t0) = modo, Date().timeIntervalSince(t0) > 0.5, !AppDelegate.derechaApretada() {
            log("vigía: ⌥ suelto sin evento → termino"); terminar(); return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.vigilar() }
    }

    var escribiendo = false
    /// Lo que está escrito en tu app como borrador (todavía puede cambiar).
    var provisional = ""

    /// Escribe `nuevo` en lugar del borrador actual: borra sólo lo que difiere y teclea el resto.
    /// Terminales (OpenCode, Claude Code en Ghostty…): las apps de terminal reciben mal las
    /// teclas sintéticas (se perdían comas y signos) y su "campo" es la pantalla entera, así que
    /// ahí el texto se PEGA, sin borradores, y el vigía no aprende.
    static let terminales: Set = ["Ghostty", "Terminal", "iTerm2", "iTerm", "Warp", "kitty", "Alacritty", "WezTerm", "Hyper", "Tabby"]
    var enTerminal: Bool { AppDelegate.terminales.contains(tuberia.app) }

    func reemplazarProvisional(con nuevo: String) {
        let a = Array(provisional), b = Array(nuevo)
        var comun = 0
        while comun < a.count, comun < b.count, a[comun] == b[comun] { comun += 1 }
        guard comun < a.count || comun < b.count else { return }
        escribiendo = true
        Escritor.borrar(a.count - comun)
        if enTerminal, comun == a.count { Escritor.pegar(String(b[comun...])) }
        else { Escritor.escribir(String(b[comun...])) }
        provisional = nuevo
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.escribiendo = false }
    }

    /// "No sé.Como": si dictás de nuevo en la misma app, la primera frase lleva un espacio.
    func conEspacioInicial(_ t: String) -> String {
        if textoSesion.isEmpty, let ult = ultimoEscrito, ult.app == tuberia.app,
           Date().timeIntervalSince(ult.cuando) < 180, !t.hasPrefix(" ") { return " " + t }
        return t
    }

    var ultimoEscrito: (app: String, cuando: Date)?
    private lazy var archivoLog: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Dictado/depuracion.log")
    func log(_ m: String) {
        let l = "\(ISO8601DateFormatter().string(from: Date())) \(m)\n"
        if let h = try? FileHandle(forWritingTo: archivoLog) { h.seekToEndOfFile(); h.write(l.data(using: .utf8)!); try? h.close() }
        else { try? l.data(using: .utf8)!.write(to: archivoLog) }
    }

    /// ⇧⌥ derecho con el texto ya corregido seleccionado: aprende de una (es intencional).
    func aprenderDeSeleccion() {
        let previos = recientes + (textoSesion.isEmpty ? [] : [textoSesion])
        DispatchQueue.global().async {
            guard let sel = Aprendizaje.seleccion()?.trimmingCharacters(in: .whitespacesAndNewlines), !sel.isEmpty else {
                DispatchQueue.main.async { self.hud.mostrar(estado: "Seleccioná el texto ya corregido y apretá ⇧⌥"); self.hud.esconder(en: 2.5) }
                return
            }
            // el dictado reciente que más se parece a la selección
            var mejor: (tramo: String, p: Double)?
            for d in previos.reversed() {
                if let (tramo, p) = Aprendizaje.ubicar(sel, en: d), p >= 0.5, mejor == nil || p > mejor!.p { mejor = (tramo, p) }
            }
            DispatchQueue.main.async {
                guard let m = mejor else {
                    self.hud.mostrar(estado: "No encuentro ese texto entre tus últimos dictados"); self.hud.esconder(en: 2.5); return
                }
                let pares = Aprendizaje.pares(dictado: m.tramo, editado: sel, glosario: self.glosario)
                self.log("⇧⌥: «\(m.tramo)» → «\(sel)»; pares \(pares.map { "\($0.de)→\($0.a)" })")
                let nuevos = Aprendizaje.registrar(pares, manual: true)
                if nuevos.isEmpty {
                    self.hud.mostrar(estado: "No veo nada que aprender", texto: "es igual a lo dictado, o es un cambio de contenido")
                    self.hud.esconder(en: 2.5)
                } else { self.avisarAprendido(nuevos) }
            }
        }
    }

    func avisarAprendido(_ pares: [Aprendizaje.Par]) {
        glosario.recargar()
        let lista = pares.map { "\($0.de) → \($0.a)" }.joined(separator: " · ")
        log("aprendí: \(lista)")
        guard !grabando else { return }
        hud.mostrar(estado: "Aprendí", texto: lista); hud.esconder(en: 2.5)
    }

    func etiquetaContexto() -> String { tuberia.contexto.map { " · \($0.nombre)" } ?? "" }

    func empezar() {
        let c = Contexto.actual()
        tuberia.app = c.app; tuberia.titulo = c.titulo
        tuberia.contexto = glosario.workspace(para: c.titulo + " " + c.app)
        menuContexto.title = "Contexto: " + (tuberia.contexto?.nombre ?? "general") + " (\(c.app))"
        // el dictado anterior: aprender de lo que hayas corregido, guardarlo en recientes
        vigia.cerrar()
        if !textoSesion.isEmpty { recientes.append(textoSesion); if recientes.count > 15 { recientes.removeFirst() } }
        if glosario.recargarSiCambio() { log("glosario recargado (cambió en disco)") }
        tuberia.nuevaSesion()
        provisional = ""
        textoSesion = ""; idsSesion = []; frasesSesion = []
        colaAudio.sync { seg.reiniciar() }
        do { try mic.iniciar() } catch {
            log("micrófono NO arrancó: \(error)")
            mic.detener()
            hud.mostrar(estado: "Micrófono", texto: error.localizedDescription); hud.esconder(en: 4); modo = .inactivo; return
        }
        grabando = true
        log("empiezo · mic: \(mic.dispositivo) · \(c.app) · \(tuberia.contexto?.nombre ?? "general")")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.vigilar() }
        item.button?.image = AppDelegate.icono("mic.fill")
        hud.senal(.grabando)
    }

    // MARK: Enter cierra el dictado

    /// Enter mientras dictás: se RETIENE, se cierra el dictado, se espera a que se escriba la
    /// última frase y recién ahí se manda el Enter. Si pasara directo, el chat enviaría el
    /// mensaje sin la última frase y ésta caería después en la caja vacía.
    /// Esc en manos libres también se retiene: es para cancelar el dictado, no para tu app.
    var dictando: Bool { grabando || tuberia.ocupada || !provisional.isEmpty }
    var enterPendiente = false
    private var turnoEnter = 0
    private var tapEnter: CFMachPort?

    func armarTapEnter() {
        let mascara = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let yo = Unmanaged.passUnretained(self).toOpaque()
        tapEnter = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                     eventsOfInterest: mascara, callback: { _, tipo, evento, ctx in
            let app = Unmanaged<AppDelegate>.fromOpaque(ctx!).takeUnretainedValue()
            if tipo == .tapDisabledByTimeout || tipo == .tapDisabledByUserInput {
                if let t = app.tapEnter { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(evento)
            }
            return app.filtrar(evento) ? nil : Unmanaged.passUnretained(evento)
        }, userInfo: yo)
        guard let t = tapEnter else { log("no pude escuchar Enter (¿Accesibilidad?)"); return }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
    }

    /// true = el evento se retiene (no llega a tu app).
    func filtrar(_ e: CGEvent) -> Bool {
        guard e.getIntegerValueField(.eventSourceUserData) != Escritor.marca, dictando else { return false }
        let codigo = e.getIntegerValueField(.keyboardEventKeycode)
        let otros = e.flags.intersection([.maskShift, .maskCommand, .maskControl])
        if (codigo == 36 || codigo == 76) && otros.isEmpty {        // Return / Enter del teclado numérico
            log("Enter: cierro el dictado y lo mando al terminar de escribir")
            enterPendiente = true
            turnoEnter += 1
            let turno = turnoEnter
            terminar()
            if !tuberia.ocupada { soltarEnter() }
            // por si algo se traba: a los 6 s se manda igual (sólo si es el mismo Enter)
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                if self?.turnoEnter == turno { self?.soltarEnter() }
            }
            return true
        }
        if codigo == 53, case .fijo = modo {                         // Esc en manos libres
            log("Esc: cancelo"); cancelar(); return true
        }
        return false
    }

    func soltarEnter() {
        guard enterPendiente else { return }
        enterPendiente = false
        // un respiro para que la app procese las últimas letras tecleadas
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { Escritor.tecla(36) }
    }

    func terminar() {
        modo = .inactivo
        guard grabando else { return }
        grabando = false
        log("termino")
        mic.detener()
        colaAudio.sync { seg.vaciar() }
        item.button?.image = AppDelegate.icono("mic")
        if tuberia.ocupada { hud.senal(.procesando) } else { reemplazarProvisional(con: ""); hud.esconder(en: 0.2) }
    }

    func cancelar() {
        modo = .inactivo; terminarAlSoltar = false
        guard grabando else { return }
        grabando = false
        mic.detener()
        colaAudio.sync { seg.reiniciar() }
        tuberia.cancelar()
        reemplazarProvisional(con: "")            // cancelar no deja el borrador escrito
        item.button?.image = AppDelegate.icono("mic")
        hud.esconder()
    }

    // MARK: menú

    static func icono(_ n: String) -> NSImage? {
        let i = NSImage(systemSymbolName: n, accessibilityDescription: "Dictado"); i?.isTemplate = true; return i
    }

    func armarMenu() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = AppDelegate.icono("mic.slash")
        let m = NSMenu()
        let info = NSMenuItem(title: "⌥ derecho: mantener = dictar · tocar = manos libres", action: nil, keyEquivalent: "")
        info.isEnabled = false
        m.addItem(info)
        menuContexto = NSMenuItem(title: "Contexto: —", action: nil, keyEquivalent: "")
        menuContexto.isEnabled = false
        m.addItem(menuContexto)
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Editar correcciones…", action: #selector(abrirCorrecciones), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: "Editar términos extra…", action: #selector(abrirExtra), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: "Recargar glosario y correcciones", action: #selector(recargar), keyEquivalent: "r"))
        m.addItem(NSMenuItem(title: "Reconstruir glosario desde los workspaces", action: #selector(reconstruirDesdeMenu), keyEquivalent: ""))
        m.addItem(NSMenuItem(title: "Abrir registro de dictados", action: #selector(abrirRegistro), keyEquivalent: ""))
        m.addItem(.separator())
        let aprendi = NSMenuItem(title: "Ver lo aprendido…", action: #selector(abrirAprendidas), keyEquivalent: "")
        m.addItem(aprendi)
        m.addItem(NSMenuItem(title: "Ver candidatas (1 corrección)…", action: #selector(abrirCandidatas), keyEquivalent: ""))
        let ayuda = NSMenuItem(title: "Enseñar: seleccioná el texto corregido + ⇧⌥ derecho", action: nil, keyEquivalent: "")
        ayuda.isEnabled = false
        m.addItem(ayuda)
        m.addItem(.separator())
        let limp = NSMenuItem(title: "Limpiar muletillas (eh…, \"revisa lo\" → revísalo)", action: #selector(alternarLimpieza(_:)), keyEquivalent: "")
        limp.state = Tuberia.limpiezaActiva ? .on : .off
        m.addItem(limp)
        let corpus = NSMenuItem(title: "Guardar audio para entrenar con tu voz", action: #selector(alternarCorpus(_:)), keyEquivalent: "")
        corpus.state = Corpus.activo ? .on : .off
        m.addItem(corpus)
        let micMac = NSMenuItem(title: "Con audífonos Bluetooth, grabar con el micrófono de la Mac", action: #selector(alternarMic(_:)), keyEquivalent: "")
        micMac.state = Microfono.usarMicDeLaMac ? .on : .off
        m.addItem(micMac)
        m.addItem(NSMenuItem(title: "Abrir carpeta del corpus", action: #selector(abrirCorpus), keyEquivalent: ""))
        m.addItem(.separator())
        let login = NSMenuItem(title: "Abrir al iniciar sesión", action: #selector(alternarLogin(_:)), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(login)
        m.addItem(NSMenuItem(title: "Salir", action: #selector(salir), keyEquivalent: "q"))
        for i in m.items where i.action != nil { i.target = self }
        item.menu = m
    }

    @objc func abrirCorrecciones() { NSWorkspace.shared.open(dir.appendingPathComponent("correcciones.tsv")) }
    @objc func abrirExtra() { NSWorkspace.shared.open(dir.appendingPathComponent("glosario/extra.txt")) }
    @objc func abrirRegistro() {
        NSWorkspace.shared.open(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Dictado/registro.jsonl"))
    }
    @objc func recargar() {
        glosario.recargar()
        hud.mostrar(estado: "Glosario recargado", texto: "\(glosario.global.count) términos"); hud.esconder(en: 1.5)
    }
    var rearmando = false
    func rearmarSiViejo() {
        guard !grabando, !rearmando else { return }
        let g = dir.appendingPathComponent("glosario/glosario.json")
        let fecha = (try? FileManager.default.attributesOfItem(atPath: g.path)[.modificationDate] as? Date) ?? .distantPast
        guard Date().timeIntervalSince(fecha) > 20 * 3600 else { return }
        log("glosario de hace \(Int(Date().timeIntervalSince(fecha) / 3600)) h: lo rearmo")
        reconstruir(silencioso: true)
    }

    @objc func reconstruirDesdeMenu() { reconstruir(silencioso: false) }

    func reconstruir(silencioso: Bool) {
        rearmando = true
        if !silencioso { hud.mostrar(estado: "Reconstruyendo glosario…", texto: "lee los workspaces de fuentes.tsv (~1 min)") }
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = [self.dir.appendingPathComponent("glosario/construir.py").path]
            let tubo = Pipe(); p.standardOutput = tubo; p.standardError = tubo
            try? p.run(); p.waitUntilExit()
            let out = String(data: tubo.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                self.rearmando = false
                self.glosario.recargar()
                self.log("glosario: \(out.split(separator: "\n").first.map(String.init) ?? "") (salida \(p.terminationStatus))")
                guard !silencioso || p.terminationStatus != 0, !self.grabando else { return }
                self.hud.mostrar(estado: p.terminationStatus == 0 ? "Glosario listo" : "Falló el glosario",
                                 texto: out.split(separator: "\n").first(where: { $0.hasPrefix("ERROR") || $0.contains("archivos") }).map(String.init) ?? "")
                self.hud.esconder(en: 5)
            }
        }
    }
    @objc func alternarLogin(_ i: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { hud.mostrar(estado: "Inicio de sesión", texto: error.localizedDescription); hud.esconder(en: 4) }
        i.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
    @objc func abrirAprendidas() {
        if !FileManager.default.fileExists(atPath: Glosario.aprendidasURL.path) {
            try? "# Aprendido de tus correcciones. Formato de correcciones.tsv. Borrá la línea que esté mal.\n".write(to: Glosario.aprendidasURL, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(Glosario.aprendidasURL)
    }
    @objc func abrirCandidatas() {
        if !FileManager.default.fileExists(atPath: Aprendizaje.candidatasURL.path) {
            try? "# todavía no hay candidatas\n".write(to: Aprendizaje.candidatasURL, atomically: true, encoding: .utf8)
        }
        NSWorkspace.shared.open(Aprendizaje.candidatasURL)
    }
    @objc func alternarLimpieza(_ i: NSMenuItem) { Tuberia.limpiezaActiva.toggle(); i.state = Tuberia.limpiezaActiva ? .on : .off }
    @objc func alternarCorpus(_ i: NSMenuItem) { Corpus.activo.toggle(); i.state = Corpus.activo ? .on : .off }
    @objc func abrirCorpus() {
        try? FileManager.default.createDirectory(at: Corpus.dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(Corpus.dir)
    }
    @objc func alternarMic(_ i: NSMenuItem) { Microfono.usarMicDeLaMac.toggle(); i.state = Microfono.usarMicDeLaMac ? .on : .off }
    @objc func salir() { NSApp.terminate(nil) }
}
