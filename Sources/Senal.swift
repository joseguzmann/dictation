import AppKit
import QuartzCore

/// La señal mientras dictás: una cápsula chica abajo al centro, sin texto (el texto va
/// directo a tu app). Diseño revisado por dos jurados (diseño Apple + crítico adversarial):
/// - rojo SÓLO para "micrófono abierto" (punto; en manos libres, un cuadrito de stop);
/// - en silencio, palitos que ondulan lento (no puntos suspensivos, que leen "cargando");
/// - procesando: punto blanco y un brillo que recorre las barras (no gris, que lee "apagado");
/// - fondo plano y borde de 1 px, sin degradé ni halo (ensuciaban).
final class Senal {
    enum Estado { case grabando, manosLibres, procesando }

    // geometría (pt)
    static let alto: CGFloat = 28
    static let nBarras = 9, anchoBarra: CGFloat = 2.5, sep: CGFloat = 3
    static let maxBarra: CGFloat = 16, minBarra: CGFloat = 4
    static let centroPunto: CGFloat = alto / 2                 // concéntrico con la curva de la cápsula
    static let inicioOnda: CGFloat = 27
    static var ancho: CGFloat { inicioOnda + CGFloat(nBarras) * anchoBarra + CGFloat(nBarras - 1) * sep + 14 }
    static let rojo = NSColor(srgbRed: 1, green: 69 / 255, blue: 58 / 255, alpha: 1)   // systemRed oscuro

    let raiz = CALayer()
    private let panel: NSPanel
    private let punto = CALayer()
    private var barras: [CALayer] = []
    private var estado = Estado.grabando
    private var objetivo: CGFloat = 0, suave: CGFloat = 0
    private var reloj: Timer?
    private let t0 = CACurrentMediaTime()
    /// para las pruebas: un tiempo fijo en vez del reloj
    var tiempoFijo: Double?

    init() {
        let f = NSRect(x: 0, y: 0, width: Senal.ancho, height: Senal.alto)
        panel = NSPanel(contentRect: f, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let v = NSView(frame: f); v.wantsLayer = true; v.layer = raiz
        panel.contentView = v

        raiz.frame = f
        raiz.cornerRadius = Senal.alto / 2
        raiz.backgroundColor = NSColor(srgbRed: 28 / 255, green: 28 / 255, blue: 30 / 255, alpha: 0.94).cgColor
        raiz.borderWidth = 1
        raiz.borderColor = NSColor(white: 1, alpha: 0.13).cgColor
        raiz.addSublayer(punto)
        for _ in 0..<Senal.nBarras {
            let b = CALayer(); b.cornerRadius = Senal.anchoBarra / 2
            raiz.addSublayer(b); barras.append(b)
        }
    }

    func mostrar(_ s: Estado) {
        estado = s
        if s == .procesando { objetivo = 0 }
        if !panel.isVisible {
            let pantalla = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
            if let f = pantalla?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: f.midX - Senal.ancho / 2, y: f.minY + 46))
            }
        }
        panel.alphaValue = 1
        dibujar()
        if reloj == nil {
            let r = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in self?.dibujar() }
            RunLoop.main.add(r, forMode: .common)
            reloj = r
        }
        panel.orderFrontRegardless()
    }

    /// Para las pruebas de diseño: fija estado y nivel sin ventana.
    func fijar(_ s: Estado, nivel: CGFloat) { estado = s; objetivo = nivel; suave = nivel; dibujar() }

    func nivel(_ x: Float) { if estado != .procesando { objetivo = CGFloat(max(0, min(1, x))) } }

    /// Se va con un fundido corto (no desaparece de golpe).
    func esconder() {
        guard panel.isVisible else { return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2; panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.panel.alphaValue == 0 else { return }   // si volvió a mostrarse, no
            self.panel.orderOut(nil); self.reloj?.invalidate(); self.reloj = nil
            self.objetivo = 0; self.suave = 0
        })
    }

    func dibujar() {
        let t = tiempoFijo ?? (CACurrentMediaTime() - t0)
        suave += (objetivo - suave) * (objetivo > suave ? 0.35 : 0.08)
        let habla = suave > 0.06
        CATransaction.begin(); CATransaction.setDisableActions(true)

        // punto: rojo que respira en silencio (fijo si hablás); cuadrito de stop en manos
        // libres; blanco en procesando
        let d: CGFloat = 7
        let c = Senal.centroPunto
        punto.frame = CGRect(x: c - d / 2, y: Senal.alto / 2 - d / 2, width: d, height: d)
        punto.cornerRadius = estado == .manosLibres ? 1.5 : d / 2
        punto.backgroundColor = (estado == .procesando ? NSColor(white: 1, alpha: 0.9) : Senal.rojo).cgColor
        punto.opacity = estado == .procesando || habla ? 1 : Float(0.8 + 0.2 * cos(t * 2 * .pi / 1.6))

        let n = Senal.nBarras
        for (i, b) in barras.enumerated() {
            let pos = CGFloat(i) / CGFloat(n - 1)
            let campana = exp(-pow((pos - 0.5) / 0.28, 2))             // 1 al centro
            var h: CGFloat, alfa: CGFloat
            switch estado {
            case .procesando:
                // un brillo que recorre las barras de izquierda a derecha cada 0.9 s
                let x = CGFloat(t.truncatingRemainder(dividingBy: 0.9) / 0.9) * 1.6 - 0.3
                let brillo = exp(-pow((pos - x) / 0.14, 2))
                h = Senal.minBarra; alfa = 0.3 + 0.6 * brillo
            default:
                // reposo: 4→5 pt con una fase que viaja lento (2 s); con voz, la onda
                let reposo = Senal.minBarra + CGFloat(0.5 + 0.5 * sin(t * 2 * .pi / 2 - Double(i) * 0.7))
                let vaiven = 0.78 + 0.22 * sin(CGFloat(t) * 9 + CGFloat(i) * 1.1) * sin(CGFloat(t) * 3.3 + CGFloat(i) * 0.6)
                let voz = Senal.maxBarra * min(1, pow(suave, 0.7) * 1.2) * (0.25 + 0.75 * campana) * vaiven
                h = max(reposo, min(Senal.maxBarra, voz))
                alfa = habla ? 0.5 + 0.42 * campana : 0.45
            }
            let x = Senal.inicioOnda + CGFloat(i) * (Senal.anchoBarra + Senal.sep)
            b.frame = CGRect(x: x, y: (Senal.alto - h) / 2, width: Senal.anchoBarra, height: h)
            b.backgroundColor = NSColor(white: 1, alpha: alfa).cgColor
        }
        CATransaction.commit()
    }
}
