// swift-tools-version: 6.2
import PackageDescription

let libkrun = Context.packageDirectory + "/build/lib"
let desktop = Context.packageDirectory + "/build/desktop"

let package = Package(
    name: "Harbor",
    platforms: [.macOS("26")],
    products: [
        .executable(name: "harbord", targets: ["harbord"]),
        .executable(name: "hb", targets: ["hb"]),
        .executable(name: "Harbor", targets: ["Harbor"]),
        .executable(name: "harbor-vm", targets: ["harbor-vm"]),
        .executable(name: "harbor-desktop", targets: ["harbor-desktop"]),
        .executable(name: "harbor-wim", targets: ["harbor-wim"]),
        .executable(name: "harbor-drives", targets: ["harbor-drives"]),
        .library(name: "HarborVMHooks", type: .dynamic, targets: ["HarborVMHooks"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.1"),
    ],
    targets: [
        .target(
            name: "HarborCore",
            dependencies: ["HarborScreen", .product(name: "Yams", package: "Yams")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(name: "harbord", dependencies: ["HarborCore"]),
        .executableTarget(name: "hb", dependencies: ["HarborCore"]),
        // Runs as root, installed once a user lets a desktop open its drives without a password.
        .executableTarget(name: "harbor-drives", dependencies: ["HarborCore"]),
        // libkrun with Harbor's patches, built by `just libkrun` into build/lib; at run time it sits next to harbor-vm.
        .executableTarget(
            name: "harbor-vm",
            dependencies: ["HarborNet"],
            cSettings: [.unsafeFlags(["-I\(libkrun)/include"])],
            linkerSettings: [
                .unsafeFlags(["-L\(libkrun)", "-lkrun", "-Xlinker", "-rpath", "-Xlinker", "@executable_path"]),
            ]
        ),
        .target(name: "HarborNet", linkerSettings: [.linkedFramework("vmnet")]),
        // Unpacks Windows from the image Microsoft hands out.
        .executableTarget(name: "harbor-wim", cSettings: [.unsafeFlags(["-O2"])]),
        // Runs a desktop: a libkrun of its own, with a GPU, built by `just desktop` into build/desktop.
        .executableTarget(
            name: "harbor-desktop",
            dependencies: ["HarborNet", "HarborScreen"],
            cSettings: [.unsafeFlags(["-I\(desktop)/include", "-fobjc-arc"])],
            linkerSettings: [
                .unsafeFlags(["-L\(desktop)", "-lkrun-desktop", "-Xlinker", "-rpath", "-Xlinker", "@executable_path"]),
                .linkedFramework("Metal"), .linkedFramework("Foundation"), .linkedFramework("IOSurface"),
                .linkedFramework("VideoToolbox"), .linkedFramework("CoreMedia"), .linkedFramework("CoreVideo"),
            ]
        ),
        .target(name: "HarborScreen", linkerSettings: [.linkedLibrary("bsm"), .linkedFramework("IOSurface")]),
        .target(name: "HarborVMHooks", publicHeadersPath: "."),
        .executableTarget(
            name: "Harbor",
            dependencies: ["HarborCore", "HarborScreen", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "HarborCoreTests", dependencies: ["HarborCore", .product(name: "Yams", package: "Yams")]),
    ]
)
