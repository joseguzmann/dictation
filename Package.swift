// swift-tools-version:5.9
// Sólo para que el editor (SourceKit) entienda el proyecto. Se compila con ./build.sh.
import PackageDescription
let package = Package(
    name: "Dictado",
    platforms: [.macOS(.v14)],
    targets: [.executableTarget(name: "Dictado", path: "Sources")]
)
