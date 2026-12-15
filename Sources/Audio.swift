import AVFoundation
import CoreAudio
import AudioToolbox

/// Micrófono → muestras Float 16 kHz mono.
///
/// Un AVAudioEngine NUEVO por grabación, destruido al terminar. Con auriculares Bluetooth
/// (WI-C310) el formato del dispositivo cambia entre sesiones (16 kHz en modo manos libres,
/// otro al soltarlo) y un engine reusado arrancaba con el formato viejo: la 2ª grabación
/// fallaba y el micrófono quedaba tomado.
final class Microfono {
    private var engine: AVAudioEngine?
    private var observador: NSObjectProtocol?
    var alRecibir: (([Float]) -> Void)?
    var alPerderDispositivo: (() -> Void)?

    /// Con audífonos Bluetooth, abrir SU micrófono los pasa a "modo llamada" (16 kHz): todo lo
    /// que suena por ellos se degrada (música, ruido blanco). Por defecto se graba con el
    /// micrófono de la Mac y los audífonos siguen sólo para escuchar.
    static var usarMicDeLaMac: Bool {
        get { UserDefaults.standard.object(forKey: "micDeLaMac") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "micDeLaMac") }
    }
    private(set) var dispositivo = "predeterminado"

    func iniciar() throws {
        detener()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        dispositivo = "predeterminado"
        if Microfono.usarMicDeLaMac, Microfono.entradaEsBluetooth(), let mac = Microfono.micIntegrado(),
           var id = Optional(mac.id), let au = input.audioUnit {
            let r = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                         &id, UInt32(MemoryLayout<AudioDeviceID>.size))
            if r == noErr { dispositivo = mac.nombre }
        }
        let fmt = input.inputFormat(forBus: 0)
        guard fmt.sampleRate > 0, fmt.channelCount > 0 else {
            throw NSError(domain: "dictado", code: 3, userInfo: [NSLocalizedDescriptionKey: "el micrófono no está disponible (\(fmt))"])
        }
        let destino = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!
        guard let conv = AVAudioConverter(from: fmt, to: destino) else {
            throw NSError(domain: "dictado", code: 2, userInfo: [NSLocalizedDescriptionKey: "no puedo convertir \(fmt)"])
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: fmt) { [weak self] buf, _ in
            let cap = AVAudioFrameCount(Double(buf.frameLength) * 16000 / fmt.sampleRate + 64)
            guard let out = AVAudioPCMBuffer(pcmFormat: destino, frameCapacity: cap) else { return }
            var entregado = false
            var err: NSError?
            conv.convert(to: out, error: &err) { _, estado in
                if entregado { estado.pointee = .noDataNow; return nil }
                entregado = true; estado.pointee = .haveData; return buf
            }
            guard err == nil, let p = out.floatChannelData?[0], out.frameLength > 0 else { return }
            self?.alRecibir?(Array(UnsafeBufferPointer(start: p, count: Int(out.frameLength))))
        }
        // si el dispositivo cambia en plena grabación (Bluetooth que se reconecta), el engine se
        // detiene solo: se avisa para cerrar la sesión limpia en vez de quedar "grabando" en falso
        observador = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                            object: engine, queue: .main) { [weak self] _ in
            self?.alPerderDispositivo?()
        }
        engine.prepare()
        do { try engine.start() } catch {
            input.removeTap(onBus: 0); engine.stop(); throw error
        }
        self.engine = engine
    }

    // MARK: dispositivos (CoreAudio)

    private static func propiedad<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ v: inout T) -> Bool {
        var dir = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var n = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(obj, &dir, 0, nil, &n, &v) == noErr
    }

    static func entradaEsBluetooth() -> Bool {
        var id = AudioDeviceID(0)
        guard propiedad(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &id) else { return false }
        var t = UInt32(0)
        guard propiedad(id, kAudioDevicePropertyTransportType, &t) else { return false }
        return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
    }

    /// El micrófono integrado de la Mac (transporte "built-in" con canales de entrada).
    static func micIntegrado() -> (id: AudioDeviceID, nombre: String)? {
        var dir = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var tam = UInt32(0)
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &dir, 0, nil, &tam) == noErr else { return nil }
        var ids = [AudioDeviceID](repeating: 0, count: Int(tam) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &dir, 0, nil, &tam, &ids) == noErr else { return nil }
        for id in ids {
            var t = UInt32(0)
            guard propiedad(id, kAudioDevicePropertyTransportType, &t), t == kAudioDeviceTransportTypeBuiltIn else { continue }
            var d = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                               mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
            var n = UInt32(0)
            guard AudioObjectGetPropertyDataSize(id, &d, 0, nil, &n) == noErr, n > 0 else { continue }
            let lista = UnsafeMutableRawPointer.allocate(byteCount: Int(n), alignment: 16); defer { lista.deallocate() }
            guard AudioObjectGetPropertyData(id, &d, 0, nil, &n, lista) == noErr else { continue }
            let bufs = UnsafeMutableAudioBufferListPointer(lista.assumingMemoryBound(to: AudioBufferList.self))
            guard bufs.reduce(0, { $0 + Int($1.mNumberChannels) }) > 0 else { continue }
            var nombre: CFString = "" as CFString
            _ = propiedad(id, kAudioObjectPropertyName, &nombre)
            return (id, nombre as String)
        }
        return nil
    }

    func detener() {
        if let o = observador { NotificationCenter.default.removeObserver(o); observador = nil }
        guard let e = engine else { return }
        e.inputNode.removeTap(onBus: 0)
        e.stop()
        e.reset()
        engine = nil                                  // suelta el dispositivo: se apaga el indicador
    }
}

/// Corta el audio en frases usando las pausas (detector de voz por energía).
///
/// Cada pausa ≥ `pausa` cierra una frase y la manda a transcribir: así el texto se va
/// escribiendo de a poco mientras hablás, frase por frase. Mientras una frase está
/// abierta, cada ~0,7 s se pide un borrador para el HUD.
final class Segmentador {
    static let tasa = 16000
    private let marco = 480                          // 30 ms
    var pausa: Double = 0.6                          // segundos de silencio que cierran la frase
    var maxFrase: Double = 20
    var minVoz = 8                                   // marcos de 30 ms con voz para que cuente como frase

    var alCerrar: (([Float]) -> Void)?
    var alBorrador: (([Float]) -> Void)?
    var alNivel: ((Float) -> Void)?                  // 0…1 para el HUD

    private var pendiente: [Float] = []
    private var frase: [Float] = []
    private var previo: [[Float]] = []               // 300 ms antes de que arranque la voz
    private var enFrase = false
    private var marcosVoz = 0, seguidos = 0, silencio = 0
    private var ruido: Float = -60, calibrados = 0
    private var desdeBorrador = 0
    /// Muestras vistas desde reiniciar(), y dónde empezó la última frase cerrada
    /// (para las marcas de tiempo de la segunda pasada de reuniones).
    private(set) var vistas = 0
    private(set) var inicioFrase = 0

    func reiniciar() {
        pendiente = []; frase = []; previo = []; enFrase = false
        marcosVoz = 0; seguidos = 0; silencio = 0; desdeBorrador = 0; calibrados = 0; ruido = -60
        vistas = 0; inicioFrase = 0
    }

    func agregar(_ m: [Float]) {
        pendiente += m
        while pendiente.count >= marco {
            let f = Array(pendiente[0..<marco]); pendiente.removeFirst(marco)
            procesar(f)
        }
    }

    /// Fin del dictado: lo que quedó abierto se transcribe.
    func vaciar() {
        if enFrase { cerrar() }
        reiniciar()
    }

    private func procesar(_ f: [Float]) {
        vistas += f.count
        var e: Float = 0
        for x in f { e += x * x }
        let db = 10 * log10(e / Float(f.count) + 1e-10)
        // piso de ruido: se calibra al inicio y sigue al ruido ambiente fuera de la voz
        // (tope -45 dB: si arrancás a hablar apenas apretás la tecla, la voz no puede
        // pasar por "ruido de fondo" — así se perdía la primera palabra)
        if calibrados < 6 { ruido = min(calibrados == 0 ? db : min(ruido, db), -45); calibrados += 1 }
        else if !enFrase || db < ruido + 6 { ruido += (db < ruido ? 0.3 : 0.02) * (db - ruido) }
        let esVoz = db > max(ruido + 11, -52)
        alNivel?(max(0, min(1, (db + 60) / 45)))

        if !enFrase {
            previo.append(f); if previo.count > 10 { previo.removeFirst() }
            seguidos = esVoz ? seguidos + 1 : 0
            if seguidos >= 3 {                       // 90 ms de voz seguida: arranca la frase
                enFrase = true
                frase = previo.flatMap { $0 }; previo = []
                inicioFrase = vistas - frase.count
                marcosVoz = seguidos; silencio = 0; desdeBorrador = 0
            }
            return
        }
        frase += f
        desdeBorrador += 1
        if esVoz { marcosVoz += 1; silencio = 0 } else { silencio += 1 }

        let seg = Double(frase.count) / Double(Segmentador.tasa)
        if Double(silencio * marco) / Double(Segmentador.tasa) >= pausa || seg >= maxFrase {
            cerrar()
        } else if desdeBorrador >= 23 && seg > 0.8 {   // ~0,7 s
            desdeBorrador = 0
            alBorrador?(frase)
        }
    }

    private func cerrar() {
        // se recorta el silencio del final dejando 150 ms
        let sobra = max(0, silencio - 5) * marco
        let audio = Array(frase.dropLast(min(sobra, frase.count)))
        let vozSuficiente = marcosVoz >= minVoz      // < 240 ms de voz = un golpe, no una frase
        enFrase = false; frase = []; marcosVoz = 0; silencio = 0; seguidos = 0
        if vozSuficiente { alCerrar?(audio) }
    }
}
