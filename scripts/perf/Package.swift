// swift-tools-version: 6.0

import PackageDescription

// Hand-run KDBX open/save benchmark. Run it through `benchmark.sh`, which
// builds in release with `-enable-testing` so the phases can be timed one by
// one through KDBXKit internals.
let package = Package(
    name: "KDBXBenchmark",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../../Packages/KDBXKit"),
        .package(path: "../../Packages/KDBXXML"),
        .package(path: "../../Packages/OneTimeCodes"),
    ],
    targets: [
        // `AppModels/` symlinks the app's model files, so the app-model and
        // search-index phases time the shipping code.
        .executableTarget(
            name: "kdbx-benchmark",
            dependencies: [
                .product(name: "KDBXKit", package: "KDBXKit"),
                .product(name: "KDBXXML", package: "KDBXXML"),
                .product(name: "OneTimeCodes", package: "OneTimeCodes"),
            ]
        ),
    ]
)
