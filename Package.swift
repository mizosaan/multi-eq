// swift-tools-version: 6.0
//
// multi-eq: 1 つの音源（システム出力のタップ、または仮想オーディオデバイス）を
// 複数の出力デバイスへ同時に配信し、出力ごとに EQ / エフェクトを掛ける macOS 用ツール。
import Foundation
import PackageDescription

// CLI バイナリに Info.plist を埋め込むためのパス。
// Process Tap（システム音声の録音）は TCC の「画面収録とシステムオーディオ録音」許可の対象で、
// 許可ダイアログの文言として NSAudioCaptureUsageDescription が参照される。
// .app バンドルではない単体バイナリでは __TEXT,__info_plist セクションに埋め込むのが定石。
let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let infoPlistPath = "\(packageDir)/Resources/Info.plist"

let package = Package(
    name: "multi-eq",
    // Synchronization.Atomic（リングバッファのロックフリー実装に使用）が macOS 15 以降のため。
    // Process Tap 自体は 14.2 以降で利用可能。
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "multieq", targets: ["multieq"]),
        // メニューバー常駐の GUI アプリ。scripts/build-app.sh で .app バンドルにまとめる
        .executable(name: "MultiEQApp", targets: ["MultiEQApp"]),
        .library(name: "MultiEQCore", targets: ["MultiEQCore"]),
    ],
    targets: [
        .target(
            name: "MultiEQCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFAudio"),
            ]
        ),
        .executableTarget(
            name: "multieq",
            dependencies: ["MultiEQCore"],
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", infoPlistPath,
                ])
            ]
        ),
        .executableTarget(
            name: "MultiEQApp",
            dependencies: ["MultiEQCore"],
            linkerSettings: [.linkedFramework("ServiceManagement")]
        ),
        .testTarget(
            name: "MultiEQCoreTests",
            dependencies: ["MultiEQCore"]
        ),
    ]
)
