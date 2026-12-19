// swift-tools-version:5.9
// PulseCore — логика поездки без iOS: модели, фильтр трека, черновик, движок, CSV.
// Исходники лежат в Shared/Core (их же компилируют обе цели приложения);
// Sources/PulseCore — символическая ссылка на них, чтобы тесты шли на Linux командой `swift test`.
import PackageDescription

let package = Package(
    name: "PulseCore",
    products: [.library(name: "PulseCore", targets: ["PulseCore"])],
    targets: [
        .target(name: "PulseCore"),
        .testTarget(name: "PulseCoreTests", dependencies: ["PulseCore"]),
    ],
    swiftLanguageVersions: [.v5]
)
