import Foundation

private struct TLSKey: Encodable {

    let dependency: Dependency
    let slice: Slice
    let tools: ToolchainLock
    let epoch: Int
    let implementation: [String: String]
    let inputs: [String: String]
}

extension DependencyBuilder {

    func buildTLSDependency(_ dependency: Dependency, slice: Slice, arch: String) throws -> URL {
        var dependencies: [String: URL] = [:]
        if dependency.id == "gnutls" {
            for name in ["gmp", "nettle", "libtasn1"] {
                guard let input = apple.dependencies.first(where: { $0.id == name && $0.slices.contains(slice.id) })
                else { throw BuildError("Missing \(name) for GnuTLS on \(slice.id)") }

                dependencies[name] = try materialize(input, slice: slice, arch: arch)
            }
        }

        let implementation = try Dictionary(uniqueKeysWithValues: [
            "Recipes/TLSRecipe.swift",
            "Model.swift",
            "MachO.swift",
            "Archive.swift"
        ].map { try ($0, digest(inputs.codeRoot.appendingPathComponent($0))) })
        let digests = try dependencies.mapValues { try fingerprint(tree($0, excluding: ["record.json"])) }
        let key = try fingerprint(TLSKey(
            dependency: dependency,
            slice: slice.selecting([arch]),
            tools: apple.toolchain,
            epoch: apple.sourceDateEpoch,
            implementation: implementation,
            inputs: digests
        ))
        let archive = try inputs.fetch(url: dependency.url, sha: dependency.sha256, zip: false)
        return try store.node(
            stage: "products",
            name: "dependencies/\(dependency.id)/\(slice.id)-\(arch)",
            key: key,
            dependencies: digests
        ) { output in
            // Autoconf and libtool split flags at spaces. Keep build paths independent of checkout names.
            let work = fm.temporaryDirectory.appendingPathComponent("mpvbuild-\(UUID().uuidString)")
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? remove(work) }

            for entry in try runner.run("/usr/bin/tar", ["-tf", archive.path]).split(separator: "\n") {
                try Archive.validatePath(String(entry))
                try require(entry.hasPrefix("\(dependency.id)-\(dependency.version)/"), "Unexpected TLS source root")
            }
            let entries = try runner.run("/usr/bin/tar", ["-tvf", archive.path]).split(separator: "\n")
            try require(entries.allSatisfy { $0.hasPrefix("-") || $0.hasPrefix("d") }, "Unsupported TLS archive entry")
            try runner.run("/usr/bin/tar", ["-xf", archive.path, "-C", work.path])

            let source = work.appendingPathComponent("\(dependency.id)-\(dependency.version)")
            let prefix = work.appendingPathComponent("install/usr/local")
            let sdk = work.appendingPathComponent("sdk")
            try fm.createSymbolicLink(at: sdk, withDestinationURL: runner.sdk(slice.sdk))
            var flags = ["-target", slice.triple(arch), "-isysroot", sdk.path]
            if slice.variant == "maccatalyst" {
                flags += ["-iframework", sdk.appendingPathComponent("System/iOSSupport/System/Library/Frameworks").path]
            }
            var linker = flags
            var pc: [String] = []
            for name in dependencies.keys.sorted() {
                let path = work.appendingPathComponent(name)
                try fm.createSymbolicLink(at: path, withDestinationURL: dependencies[name]!)
                flags.append("-I\(path.path)/include")
                linker.append("-L\(path.path)/lib")
                pc.append(path.appendingPathComponent("lib/pkgconfig").path)
            }
            flags += ["-O2", "-ffile-prefix-map=\(work.path)=/mpvbuild/tls"]
            let environment = [
                "CC": "/usr/bin/clang",
                "CXX": "/usr/bin/clang++",
                "CFLAGS": flags.joined(separator: " "),
                "CXXFLAGS": flags.joined(separator: " "),
                "CPPFLAGS": flags.joined(separator: " "),
                "LDFLAGS": linker.joined(separator: " "),
                "PKG_CONFIG_LIBDIR": pc.joined(separator: ":"),
                "PKG_CONFIG_PATH": ""
            ]
            let cpu = arch == "arm64" ? "aarch64" : arch
            var options = try [
                "--prefix=/usr/local",
                "--host=\(cpu)-apple-darwin",
                "--build=\(runner.run("/usr/bin/uname", ["-m"]))-apple-darwin",
                "--disable-shared",
                "--enable-static",
                "--with-pic",
                "--disable-doc",
                "--disable-dependency-tracking"
            ]
            if dependency.id == "gnutls" {
                options += [
                    "--with-included-unistring",
                    "--without-idn",
                    "--without-p11-kit",
                    "--without-brotli",
                    "--without-zlib",
                    "--without-zstd",
                    "--without-tpm",
                    "--without-tpm2",
                    "--disable-hardware-acceleration",
                    "--disable-libdane",
                    "--disable-tests",
                    "--disable-tools",
                    "--disable-nls"
                ]
            }
            try runner.run(source.appendingPathComponent("configure").path, options, cwd: source, env: environment)
            if dependency.id == "gnutls" {
                try runner.run("make", ["-C", "gl", "-j\(jobs)"], cwd: source, env: environment)
            }
            try runner.run("make", ["-C", "lib", "-j\(jobs)"], cwd: source, env: environment)
            try runner.run("make", ["-C", "lib", "install", "DESTDIR=\(work.path)/install"], cwd: source, env: environment)

            let library = dependency.libraries[0].library
            let binary = output.appendingPathComponent("lib/" + library)
            try mkdir(output.appendingPathComponent("lib/pkgconfig"))
            try fm.copyItem(at: prefix.appendingPathComponent("lib/" + library), to: binary)
            let headers = output.appendingPathComponent("include")
            try fm.copyItem(at: prefix.appendingPathComponent("include"), to: headers)
            let pcName = "lib/pkgconfig/\(dependency.id).pc"
            let config = try String(contentsOf: prefix.appendingPathComponent(pcName), encoding: .utf8)
            try put(config.replacingOccurrences(of: "/usr/local", with: "${pcfiledir}/../.."), output.appendingPathComponent(pcName))
            let objects = try MachO.validate(binary, slice: slice, arch: arch)
            try write(DependencyEvidence(
                component: dependency.id,
                slice: slice.id,
                architecture: arch,
                sdkDigest: dependency.sha256,
                runtimeDigests: [dependency.id: digest(binary)],
                objectCount: objects.count,
                headerCount: files(headers).filter { $0.pathExtension == "h" }.count,
                headerOverrides: [],
                binarySource: "Built static library and headers from checksum-locked source"
            ), output.appendingPathComponent("coverage.json"))
            return ["sha256", "all-linked-MachO-objects", "platform", "minimum-OS"]
        }
    }
}
