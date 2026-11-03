// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "TermHub",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "TermHub", targets: ["TermHub"]),
    ],
    dependencies: [
        // Fase 0: wrapper de la comunidad sobre libghostty (XCFramework precompilado).
        // Versión exacta a propósito: la API de libghostty no es estable.
        .package(url: "https://github.com/Lakr233/libghostty-spm.git", exact: "2.2.2026100902"),
        // SQLite local: hosts, grupos y metadatos. El esquema es neutral (ver docs/design/esquema-bd.md).
        .package(url: "https://github.com/groue/GRDB.swift.git", .upToNextMajor(from: "7.0.0")),
        // Editor interno: tree-sitter, números de línea y buscar. Exacta: el tema se ajusta a esta versión.
        .package(url: "https://github.com/CodeEditApp/CodeEditSourceEditor.git", exact: "0.15.2"),
    ],
    targets: [
        .target(
            name: "TermHubCore",
            dependencies: [.product(name: "GRDB", package: "GRDB.swift")]
        ),
        .executableTarget(
            name: "TermHub",
            dependencies: [
                "TermHubCore",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
                .product(name: "CodeEditSourceEditor", package: "CodeEditSourceEditor"),
            ],
            // Íconos de Simple Icons (CC0-1.0).
            resources: [.copy("Resources/OSIcons")]
        ),
        .testTarget(name: "TermHubCoreTests", dependencies: ["TermHubCore"]),
    ],
    swiftLanguageModes: [.v6]
)
