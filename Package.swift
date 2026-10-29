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
    ],
    targets: [
        .target(name: "TermHubCore"),
        .executableTarget(
            name: "TermHub",
            dependencies: [
                "TermHubCore",
                .product(name: "GhosttyTerminal", package: "libghostty-spm"),
            ],
            // Íconos de Simple Icons (CC0-1.0).
            resources: [.copy("Resources/OSIcons")]
        ),
        .testTarget(name: "TermHubCoreTests", dependencies: ["TermHubCore"]),
    ],
    swiftLanguageModes: [.v6]
)
