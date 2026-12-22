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
    /// Pega el texto (⌘V) y después devuelve el portapapeles como estaba.
    static func pegar(_ s: String) {
        let pb = NSPasteboard.general
        let antes = pb.pasteboardItems?.compactMap { item -> NSPasteboardItem? in
            let copia = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copia.setData(d, forType: t) } }
            return copia
        } ?? []
        pb.clearContents(); pb.setString(s, forType: .string)
        let src = CGEventSource(stateID: .privateState)
        for abajo in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: abajo) else { continue }   // V
            e.flags = .maskCommand
            e.setIntegerValueField(.eventSourceUserData, value: marca)
            e.post(tap: .cgSessionEventTap)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            pb.clearContents(); if !antes.isEmpty { pb.writeObjects(antes) }
        }
    }

    /// Una tecla suelta (p. ej. 36 = Return), marcada como propia.
    static func tecla(_ codigo: CGKeyCode) {
        let src = CGEventSource(stateID: .privateState)
        for abajo in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: codigo, keyDown: abajo) else { continue }
            e.flags = []
            e.setIntegerValueField(.eventSourceUserData, value: marca)
            e.post(tap: .cgSessionEventTap)
        }
    }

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
        senalVista.esconder()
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

    /// Mientras dictás se ve sólo la señal (Senal.swift); este panel queda para avisos con texto.
    let senalVista = Senal()
    func senal(_ s: Senal.Estado) { ocultar?.cancel(); panel.orderOut(nil); senalVista.mostrar(s) }

    func borrador(_ t: String) {
        let antes = texto.stringValue.isEmpty
        texto.stringValue = t
        if antes != t.isEmpty { acomodar() }
    }

    /// Nivel del micrófono 0…1: el punto late (opacidad y tamaño).
    func nivel(_ x: Float) {
        senalVista.nivel(x)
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
        let w = DispatchWorkItem { [weak self] in
            self?.panel.orderOut(nil); self?.senalVista.esconder()
        }
        ocultar = w
        DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
    }
}
