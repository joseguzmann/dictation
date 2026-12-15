import AppKit
import CoreAudio

// Carpeta del laboratorio (glosario, correcciones): la fija build.sh en el Info.plist.
let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DICTADO_DIR"]
    ?? (Bundle.main.object(forInfoDictionaryKey: "DictadoDir") as? String)
    ?? FileManager.default.currentDirectoryPath)

// Prueba del micrófono: graba 3 s y dice qué dispositivo usó y si los audífonos siguieron
// en calidad normal (en "modo llamada" la salida Bluetooth baja a 16 kHz).
if CommandLine.arguments.contains("--probar-mic") {
    func tasaSalida() -> Double {
        var id = AudioDeviceID(0), n = UInt32(MemoryLayout<AudioDeviceID>.size)
        var d = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &d, 0, nil, &n, &id)
        var r = Float64(0); n = UInt32(MemoryLayout<Float64>.size)
        d.mSelector = kAudioDevicePropertyNominalSampleRate
        AudioObjectGetPropertyData(id, &d, 0, nil, &n, &r)
        return r
    }
    let mic = Microfono()
    var muestras = 0, pico: Float = 0
    mic.alRecibir = { m in muestras += m.count; pico = max(pico, m.map(abs).max() ?? 0) }
    let antes = tasaSalida()
    do { try mic.iniciar() } catch { print("error: \(error)"); exit(1) }
    var durante = 0.0
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { durante = tasaSalida() }
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
        mic.detener()
        print("mic: \(mic.dispositivo) · \(muestras) muestras (\(String(format: "%.1f", Double(muestras) / 16000)) s a 16 kHz) · pico \(String(format: "%.3f", pico))")
        print("salida: \(antes) Hz antes · \(durante) Hz grabando")
        exit(0)
    }
    RunLoop.main.run()
}

let banderasCli: Set = ["--archivo", "--prompt", "--corregir", "--simular", "--pares", "--reunion"]
if CommandLine.arguments.contains(where: banderasCli.contains) {
    exit(Cli.correr(CommandLine.arguments, dir: dir))
}

let app = NSApplication.shared
let delegado = AppDelegate(dir: dir)
app.delegate = delegado
app.setActivationPolicy(.accessory)
app.run()
