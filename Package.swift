// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "ScanStudio",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "ScanStudio", targets: ["ScanStudio"])],
    targets: [.executableTarget(name: "ScanStudio"), .testTarget(name: "ScanStudioTests", dependencies: ["ScanStudio"])]
)
