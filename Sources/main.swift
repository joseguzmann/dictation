import AppKit

// Carpeta del laboratorio (glosario, correcciones): la fija build.sh en el Info.plist.
let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["DICTADO_DIR"]
    ?? (Bundle.main.object(forInfoDictionaryKey: "DictadoDir") as? String)
    ?? NSString(string: "~/dev/work-environment/laboratorio/dictado").expandingTildeInPath)

let banderasCli: Set = ["--archivo", "--prompt", "--corregir", "--simular", "--pares", "--reunion"]
if CommandLine.arguments.contains(where: banderasCli.contains) {
    exit(Cli.correr(CommandLine.arguments, dir: dir))
}

let app = NSApplication.shared
let delegado = AppDelegate(dir: dir)
app.delegate = delegado
app.setActivationPolicy(.accessory)
app.run()
