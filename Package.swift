// swift-tools-version: 6.2
import PackageDescription

let libkrun = Context.packageDirectory + "/build/lib"

let package = Package(
    name: "Harbor",
    platforms: [.macOS("26")],
    products: [
        .executable(name: "harbord", targets: ["harbord"]),
        .executable(name: "hb", targets: ["hb"]),
        .executable(name: "Harbor", targets: ["Harbor"]),
        .executable(name: "harbor-vm", targets: ["harbor-vm"]),
        .library(name: "HarborVMHooks", type: .dynamic, targets: ["HarborVMHooks"]),
    ],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
        .package(url: "https://github.com/jpsim/Yams.git", from: "6.2.1"),
    ],
    targets: [
        .target(
            name: "HarborCore",
            dependencies: [.product(name: "Yams", package: "Yams")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(name: "harbord", dependencies: ["HarborCore"]),
        .executableTarget(name: "hb", dependencies: ["HarborCore"]),
        // libkrun with Harbor's patches, built by `just libkrun` into build/lib; at run time it sits next to harbor-vm.
        .executableTarget(
            name: "harbor-vm",
            cSettings: [.unsafeFlags(["-I\(libkrun)/include"])],
            linkerSettings: [
                .unsafeFlags(["-L\(libkrun)", "-lkrun", "-Xlinker", "-rpath", "-Xlinker", "@executable_path"]),
                .linkedFramework("vmnet"),
            ]
        ),
        .target(name: "HarborVMHooks", publicHeadersPath: "."),
        .executableTarget(
            name: "Harbor",
            dependencies: ["HarborCore", .product(name: "SwiftTerm", package: "SwiftTerm")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(name: "HarborCoreTests", dependencies: ["HarborCore", .product(name: "Yams", package: "Yams")]),
    ]
)
