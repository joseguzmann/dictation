import AVFoundation
import CoreAudio
import AudioToolbox

/// Micrófono → muestras Float 16 kHz mono.
///
/// Con AVCaptureSession, que abre SÓLO la entrada. AVAudioEngine también tomaba la salida:
/// al cambiar de micrófono reconfiguraba los audífonos, macOS avisaba "cambió la
/// configuración", se reabría, y en bucle (25 veces en 6 s): el audio que estabas
/// escuchando se cortaba y no se grababa nada.
final class Microfono: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private var sesion: AVCaptureSession?
    private var observador: NSObjectProtocol?
    private let cola = DispatchQueue(label: "dictado.mic")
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

    private func elegir() -> AVCaptureDevice? {
        let pred = AVCaptureDevice.default(for: .audio)
        guard Microfono.usarMicDeLaMac, Microfono.entradaEsBluetooth() else { return pred }
        let integrados = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio,
                                                          position: .unspecified).devices
        if let mac = Microfono.micIntegrado(),
           let d = integrados.first(where: { $0.localizedName == mac.nombre }) { return d }
        return integrados.first(where: { !$0.uniqueID.contains(":input") && $0.transportType == Int32(kAudioDeviceTransportTypeBuiltIn) }) ?? pred
    }

    func iniciar() throws {
        detener()
        guard let disp = elegir() else {
            throw NSError(domain: "dictado", code: 3, userInfo: [NSLocalizedDescriptionKey: "no hay micrófono disponible"])
        }
        dispositivo = disp.localizedName
        let s = AVCaptureSession()
        let entrada = try AVCaptureDeviceInput(device: disp)
        guard s.canAddInput(entrada) else {
            throw NSError(domain: "dictado", code: 4, userInfo: [NSLocalizedDescriptionKey: "no puedo usar \(disp.localizedName)"])
        }
        s.addInput(entrada)
        let salida = AVCaptureAudioDataOutput()
        salida.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
                                AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false]
        salida.setSampleBufferDelegate(self, queue: cola)
        guard s.canAddOutput(salida) else {
            throw NSError(domain: "dictado", code: 2, userInfo: [NSLocalizedDescriptionKey: "no puedo leer el micrófono"])
        }
        s.addOutput(salida)
        // sólo si el micrófono ELEGIDO se desconecta (no ante cualquier cambio de audio)
        observador = NotificationCenter.default.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification,
                                                            object: disp, queue: .main) { [weak self] _ in
            self?.alPerderDispositivo?()
        }
        s.startRunning()
        sesion = s
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let bloque = CMSampleBufferGetDataBuffer(sb) else { return }
        var largo = 0
        var p: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(bloque, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &largo,
                                          dataPointerOut: &p) == kCMBlockBufferNoErr, let p else { return }
        let n = largo / MemoryLayout<Float>.size
        guard n > 0 else { return }
        let m = p.withMemoryRebound(to: Float.self, capacity: n) { Array(UnsafeBufferPointer(start: $0, count: n)) }
        alRecibir?(m)
    }

    func detener() {
        if let o = observador { NotificationCenter.default.removeObserver(o); observador = nil }
        sesion?.stopRunning()                         // suelta el dispositivo: se apaga el indicador
        sesion = nil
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
    var maxFrase: Double = 19                     // < Whisper.maxSegundos (incluye los 200 ms previos)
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
        alNivel?(max(0, min(1, (db - ruido - 4) / 26)))     // relativo al ruido de la sala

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
        } else if desdeBorrador >= 15 && seg > 0.5 {   // cada ~0,45 s, desde el primer medio segundo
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
