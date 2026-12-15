import AppKit
import ApplicationServices

/// Escribe texto en la app que tenga el foco, como si fuera el teclado.
enum Escritor {
    /// Marca de los eventos propios: el monitor de teclas los ignora.
    static let marca: Int64 = 0xD1C7AD0

    static func escribir(_ s: String) {
        let src = CGEventSource(stateID: .privateState)
        var u = Array(s.utf16)
        var i = 0
        while i < u.count {
            var n = min(16, u.count - i)
            // no partir un par sustituto (emoji, etc.)
            if n < u.count - i, UTF16.isLeadSurrogate(u[i + n - 1]) { n -= 1 }
            u.withUnsafeMutableBufferPointer { p in
                let base = p.baseAddress! + i
                for abajo in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: abajo) else { continue }
                    e.flags = []                       // que el ⌥ sostenido no altere las letras
                    e.setIntegerValueField(.eventSourceUserData, value: marca)
                    e.keyboardSetUnicodeString(stringLength: n, unicodeString: base)
                    // a nivel de sesión, no de hardware: así no pisa el estado real del ⌥ sostenido
                    e.post(tap: .cgSessionEventTap)
                }
            }
            usleep(3000)
            i += n
        }
    }
}

extension Escritor {
    /// Borra `n` caracteres hacia atrás (tecla ⌫), para reescribir el borrador.
    static func borrar(_ n: Int) {
        guard n > 0 else { return }
        let src = CGEventSource(stateID: .privateState)
        for _ in 0..<n {
            for abajo in [true, false] {
                guard let e = CGEvent(keyboardEventSource: src, virtualKey: 51, keyDown: abajo) else { continue }
                e.flags = []
                e.setIntegerValueField(.eventSourceUserData, value: marca)
                e.post(tap: .cgSessionEventTap)
            }
            usleep(1500)
        }
    }
}

/// La app y la ventana activas: el título dice en qué workspace estás.
enum Contexto {
    static func actual() -> (app: String, titulo: String) {
        guard let app = NSWorkspace.shared.frontmostApplication else { return ("", "") }
        let ax = AXUIElementCreateApplication(app.processIdentifier)
        var ventana: CFTypeRef?
        var titulo = ""
        if AXUIElementCopyAttributeValue(ax, kAXFocusedWindowAttribute as CFString, &ventana) == .success,
           let v = ventana {
            var t: CFTypeRef?
            if AXUIElementCopyAttributeValue(v as! AXUIElement, kAXTitleAttribute as CFString, &t) == .success {
                titulo = t as? String ?? ""
            }
        }
        return (app.localizedName ?? "", titulo)
    }
}

/// Píldora flotante abajo al centro: un punto que late con tu voz, el estado, y el
/// borrador de la frase que estás diciendo. Fondo oscuro SÓLIDO: con el material translúcido
/// se transparentaba el texto de atrás y parecía duplicado.
final class HUD {
    private let panel: NSPanel
    private let fondo = NSView()
    private let punto = NSView()
    private let estado = NSTextField(labelWithString: "")
    private let texto = NSTextField(labelWithString: "")
    private var ocultar: DispatchWorkItem?
    private let ancho: CGFloat = 520

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 40),
                        styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        fondo.wantsLayer = true
        fondo.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.96).cgColor
        fondo.layer?.cornerRadius = 20
        fondo.layer?.borderWidth = 0.5
        fondo.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.12).cgColor
        panel.contentView = fondo

        punto.wantsLayer = true
        punto.layer?.backgroundColor = NSColor.systemRed.cgColor
        punto.layer?.cornerRadius = 5
        estado.font = .systemFont(ofSize: 12.5, weight: .semibold)
        estado.textColor = NSColor(calibratedWhite: 0.92, alpha: 1)
        texto.font = .systemFont(ofSize: 13)
        texto.textColor = NSColor(calibratedWhite: 0.72, alpha: 1)
        texto.lineBreakMode = .byTruncatingHead       // se ve el final de lo que estás diciendo
        texto.maximumNumberOfLines = 1
        for v in [punto, estado, texto] as [NSView] { fondo.addSubview(v) }
    }

    /// Reacomoda: sin borrador, una sola línea (40 px); con borrador, dos (62 px).
    private func acomodar() {
        let conTexto = !texto.stringValue.isEmpty
        let alto: CGFloat = conTexto ? 62 : 40
        var f = panel.frame
        f.origin.y += f.height - alto; f.size = NSSize(width: ancho, height: alto)
        if panel.isVisible { panel.setFrame(f, display: true) } else { panel.setContentSize(f.size) }
        fondo.frame = NSRect(x: 0, y: 0, width: ancho, height: alto)
        let yEstado = alto - 28
        punto.frame = NSRect(x: 18, y: yEstado + 4, width: 10, height: 10)
        estado.frame = NSRect(x: 36, y: yEstado, width: ancho - 54, height: 18)
        texto.frame = NSRect(x: 36, y: 12, width: ancho - 54, height: 18)
        texto.isHidden = !conTexto
    }

    func mostrar(estado e: String, texto t: String = "", grabando: Bool = false) {
        ocultar?.cancel()
        if modoSenal {                                // volver de la señal a la píldora con texto
            modoSenal = false; panel.orderOut(nil)
            estado.isHidden = false
            fondo.layer?.cornerRadius = 20; fondo.layer?.borderWidth = 0.5
            fondo.layer?.backgroundColor = NSColor(calibratedWhite: 0.11, alpha: 0.96).cgColor
            fondo.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.12).cgColor
            punto.layer?.backgroundColor = NSColor.systemRed.cgColor
            for v in barras { v.isHidden = true }
        }
        estado.stringValue = e
        texto.stringValue = t
        punto.isHidden = !grabando
        punto.alphaValue = 1
        estado.frame.origin.x = grabando ? 36 : 18
        acomodar()
        if !grabando { estado.frame.origin.x = 18; texto.frame.origin.x = 18 }
        if !panel.isVisible {
            let pantalla = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let f = pantalla?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: f.midX - ancho / 2, y: f.minY + 70))
            }
            panel.orderFrontRegardless()
        }
    }

    enum Senal { case grabando, manosLibres, procesando }
    private var barras: [NSView] = []
    private var modoSenal = false
    private var senalActual = Senal.grabando
    private let anchoSenal: CGFloat = 58, altoSenal: CGFloat = 26

    /// Mientras dictás: una píldora chica sin texto (el texto va en tu app), con barras que se
    /// mueven con tu voz. Rojo = escuchando (borde rojo = manos libres); gris = terminando.
    func senal(_ s: Senal) {
        ocultar?.cancel()
        senalActual = s
        estado.isHidden = true; texto.isHidden = true; punto.isHidden = true
        if barras.isEmpty {
            for _ in 0..<5 {
                let v = NSView(); v.wantsLayer = true; v.layer?.cornerRadius = 1.5
                fondo.addSubview(v); barras.append(v)
            }
        }
        let color = s == .procesando ? NSColor.systemGray : NSColor.systemRed
        for v in barras { v.isHidden = false; v.layer?.backgroundColor = color.cgColor }
        fondo.layer?.cornerRadius = altoSenal / 2
        fondo.layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 0.92).cgColor
        fondo.layer?.borderWidth = s == .manosLibres ? 1.5 : 0.5
        fondo.layer?.borderColor = (s == .manosLibres ? NSColor.systemRed : NSColor(calibratedWhite: 1, alpha: 0.25)).cgColor
        let pantalla = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let f = pantalla?.visibleFrame {
            panel.setFrame(NSRect(x: f.midX - anchoSenal / 2, y: f.minY + 46, width: anchoSenal, height: altoSenal), display: true)
        }
        fondo.frame = NSRect(x: 0, y: 0, width: anchoSenal, height: altoSenal)
        modoSenal = true
        dibujarBarras(s == .procesando ? 0.15 : 0.05)
        panel.orderFrontRegardless()
    }

    private func dibujarBarras(_ n: CGFloat) {
        let pesos: [CGFloat] = [0.55, 0.85, 1, 0.8, 0.6]
        let ancho: CGFloat = 3, sep: CGFloat = 4
        let x0 = (anchoSenal - (5 * ancho + 4 * sep)) / 2
        for (i, v) in barras.enumerated() {
            let azar = CGFloat.random(in: 0.75...1.0)
            let h = max(4, min(altoSenal - 10, 4 + (altoSenal - 12) * n * pesos[i] * azar * 1.6))
            v.frame = NSRect(x: x0 + CGFloat(i) * (ancho + sep), y: (altoSenal - h) / 2, width: ancho, height: h)
        }
    }

    func borrador(_ t: String) {
        let antes = texto.stringValue.isEmpty
        texto.stringValue = t
        if antes != t.isEmpty { acomodar() }
    }

    /// Nivel del micrófono 0…1: el punto late (opacidad y tamaño).
    func nivel(_ x: Float) {
        if modoSenal { if senalActual != .procesando { dibujarBarras(CGFloat(max(0, min(1, x)))) }; return }
        guard !punto.isHidden else { return }
        let n = CGFloat(max(0, min(1, x)))
        punto.alphaValue = 0.45 + 0.55 * n
        let d = 8 + 6 * n
        let c = NSPoint(x: 23, y: punto.frame.midY)
        punto.frame = NSRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
        punto.layer?.cornerRadius = d / 2
    }

    func esconder(en s: Double = 0) {
        ocultar?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.panel.orderOut(nil) }
        ocultar = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }
}
