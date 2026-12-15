import Foundation

/// whisper.cpp corriendo como servidor LOCAL (127.0.0.1): el modelo queda cargado en la
/// GPU y cada frase tarda ~0,5 s. Nada sale de la máquina.
final class Whisper {
    /// Ventana de audio del codificador: 1024 cuadros = 20,48 s (el máximo es 1500 = 30 s).
    /// Whisper siempre procesaba 30 s aunque la frase durara 2: con 1024 cada frase tarda
    /// ~360 ms en vez de ~540-900 ms, y el texto sale igual o mejor (medido con eval/).
    /// Nada puede mandar más de `maxSegundos` de una vez: lo largo se parte en tramos.
    static let ventana = 1024
    static let maxSegundos = 20.0
    /// 8177 y no 8178: un servidor viejo en 8178 (sin la ventana corta) se reusaba tal cual.
    static let puerto = 8177
    static let modelo = NSString(string: "~/Library/Caches/whisper.cpp/ggml-large-v3-turbo.bin").expandingTildeInPath
    static let binario = "/opt/homebrew/bin/whisper-server"

    private var proceso: Process?
    private let url = URL(string: "http://127.0.0.1:\(Whisper.puerto)/inference")!

    /// Levanta el servidor si no hay uno ya escuchando. Espera hasta que responda.
    func arrancar() throws {
        if vivo() { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Whisper.binario)
        p.arguments = ["-m", Whisper.modelo, "--host", "127.0.0.1", "--port", "\(Whisper.puerto)",
                       "-l", "es", "-nt", "-sns", "-t", "6", "-ac", "\(Whisper.ventana)"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        proceso = p
        for _ in 0..<100 { if vivo() { return }; Thread.sleep(forTimeInterval: 0.1) }
        throw NSError(domain: "dictado", code: 1, userInfo: [NSLocalizedDescriptionKey: "whisper-server no arrancó"])
    }

    func detener() { proceso?.terminate(); proceso = nil }

    func vivo() -> Bool {
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(Whisper.puerto)/")!)
        req.timeoutInterval = 0.5
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: req) { _, r, _ in
            ok = (r as? HTTPURLResponse)?.statusCode == 200; sem.signal()
        }.resume()
        sem.wait()
        return ok
    }

    /// Fragmentos descartados por "no hay voz" (para el informe de la segunda pasada).
    private(set) var descartados = 0

    /// Transcribe muestras PCM 16 kHz mono. Bloqueante (se llama desde la cola del transcriptor).
    /// Descarta lo que Whisper inventa sobre ruido: criterio de Whisper, "no hay voz" probable
    /// (no_speech_prob > 0,6) Y texto dudoso (avg_logprob < −0,8) → vacío.
    /// `rapido`: para los borradores (se reemplazan enseguida). Ventana de ~10 s en vez de 20 si
    /// la frase entra: ~185 ms en vez de ~350. Más chica que 512 Whisper duplica o inventa.
    func transcribir(_ muestras: [Float], prompt: String, rapido: Bool = false) -> String? {
        let max = Int(Whisper.maxSegundos * 16000)
        let ctx = rapido && muestras.count <= 9 * 16000 ? 512 : Whisper.ventana
        guard muestras.count > max else { return transcribirUno(muestras, prompt: prompt, ctx: ctx) }
        // más largo que la ventana: por tramos (si no, Whisper ignoraría el final)
        var partes: [String] = [], i = 0
        while i < muestras.count {
            let j = min(muestras.count, i + max)
            if let t = transcribirUno(Array(muestras[i..<j]), prompt: prompt, ctx: Whisper.ventana), !t.isEmpty { partes.append(t) }
            i = j
        }
        return partes.joined(separator: " ")
    }

    private func transcribirUno(_ muestras: [Float], prompt: String, ctx: Int) -> String? {
        let wav = Whisper.wav(muestras)
        let borde = "dictado-\(UUID().uuidString)"
        var cuerpo = Data()
        func campo(_ n: String, _ v: String) {
            cuerpo.append("--\(borde)\r\nContent-Disposition: form-data; name=\"\(n)\"\r\n\r\n\(v)\r\n".data(using: .utf8)!)
        }
        campo("response_format", "verbose_json")
        campo("temperature", "0.0")
        campo("language", "es")
        campo("audio_ctx", "\(ctx)")
        if !prompt.isEmpty { campo("prompt", prompt) }
        cuerpo.append("--\(borde)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\nContent-Type: audio/wav\r\n\r\n".data(using: .utf8)!)
        cuerpo.append(wav)
        cuerpo.append("\r\n--\(borde)--\r\n".data(using: .utf8)!)

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("multipart/form-data; boundary=\(borde)", forHTTPHeaderField: "Content-Type")
        req.httpBody = cuerpo
        let sem = DispatchSemaphore(value: 0)
        var texto: String?
        URLSession.shared.dataTask(with: req) { d, _, _ in
            if let d, let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let segs = j["segments"] as? [[String: Any]] ?? []
                let buenos = segs.filter {
                    let nv = $0["no_speech_prob"] as? Double ?? 0, lp = $0["avg_logprob"] as? Double ?? 0
                    return !(nv > 0.6 && lp < -0.8) && lp > -1.5
                }
                if segs.isEmpty {
                    texto = (j["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    if buenos.count < segs.count { self.descartados += segs.count - buenos.count }
                    texto = buenos.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            sem.signal()
        }.resume()
        sem.wait()
        return texto
    }

    static func wav(_ m: [Float]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let n = UInt32(m.count * 2)
        d.append("RIFF".data(using: .ascii)!); u32(36 + n); d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(16000); u32(32000); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(n)
        var pcm = [Int16](repeating: 0, count: m.count)
        for (i, v) in m.enumerated() { pcm[i] = Int16(max(-1, min(1, v)) * 32767) }
        pcm.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }

    /// Lee un WAV PCM16 mono 16 kHz (para el modo línea de comandos / evaluación).
    static func leerWav(_ url: URL) -> [Float]? {
        guard let d = try? Data(contentsOf: url), d.count > 44 else { return nil }
        // buscar el chunk "data"
        var i = 12
        while i + 8 <= d.count {
            let id = String(data: d[i..<i + 4], encoding: .ascii)
            let len = Int(d[i + 4]) | Int(d[i + 5]) << 8 | Int(d[i + 6]) << 16 | Int(d[i + 7]) << 24
            if id == "data" {
                let cuerpo = d[(i + 8)..<min(d.count, i + 8 + len)]
                return cuerpo.withUnsafeBytes { p in
                    p.bindMemory(to: Int16.self).map { Float(Int16(littleEndian: $0)) / 32768 }
                }
            }
            i += 8 + len
        }
        return nil
    }
}
