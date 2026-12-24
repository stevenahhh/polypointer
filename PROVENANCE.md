# Provenance

Every external source used by this repository, with its license. Licenses were read from the checkouts resolved by `Package.resolved`. Versions match `Package.resolved`; update both together. The license texts and notice files that these licenses require are kept unchanged in `notices/` and copied into every app that `scripts/build-app` builds.

| source | license | use |
| --- | --- | --- |
| [modelcontextprotocol/swift-sdk](https://github.com/modelcontextprotocol/swift-sdk) 1.0.0 | Apache-2.0 for new and relicensed code; MIT for contributions not yet relicensed (the `LICENSE` file describes the transition); documentation CC-BY-4.0 | MCP protocol implementation, linked by the `MCPHost` target only (direct dependency, pinned `exact:`) |
| [apple/swift-system](https://github.com/apple/swift-system) 1.9.1 | Apache-2.0 with the Runtime Library Exception (its liburing header notice applies to Linux only) | Transitive dependency of the MCP SDK (`SystemPackage`) |
| [apple/swift-log](https://github.com/apple/swift-log) 1.18.0 | Apache-2.0 (its `NOTICE.txt` credits code derived from SwiftNIO, Apache-2.0) | Transitive dependency of the MCP SDK (`Logging`) |
| [apple/swift-crypto](https://github.com/apple/swift-crypto) 5.4.0 | Apache-2.0 (its `NOTICE.txt` credits Wycheproof test vectors and SwiftNIO files, both Apache-2.0; it vendors BoringSSL under its own licenses) | Transitive dependency of the MCP SDK (`Crypto`) |
| [apple/swift-asn1](https://github.com/apple/swift-asn1) 1.8.1 | Apache-2.0 | Resolved through swift-crypto; not linked into this product (the built app has no SwiftASN1 symbols) |
| [jpsim/Yams](https://github.com/jpsim/Yams) 6.4.1 | MIT | Transitive dependency of the MCP SDK (`Yams`) |
| [yaml/libyaml](https://github.com/yaml/libyaml) 0.2.7, vendored by Yams as `CYaml` | MIT (the copyright notice is not in Yams's `LICENSE`; it is kept in `notices/libyaml/License`) | Parser and emitter under Yams |
| [apple/swift-nio](https://github.com/apple/swift-nio) 2.106.1 | Apache-2.0 (its `NOTICE.txt` lists llhttp and cpp_magic.h under MIT and FreeBSD sha1 under BSD-3-Clause) | Resolved because the MCP SDK manifest declares it; used only by SDK examples and conformance targets, not linked into this product |
| [apple/swift-atomics](https://github.com/apple/swift-atomics) 1.3.1 | Apache-2.0 | Transitive dependency through swift-nio, not linked into this product |
| [apple/swift-collections](https://github.com/apple/swift-collections) 1.7.8 | Apache-2.0 | Transitive dependency through swift-nio, not linked into this product |

The app icon has no external source: `icon/AppIcon.svg` was drawn for this repository from the kite of its own cursors (`Sources/OverlayUI/CursorPanel.swift`) and holds no artwork, font or symbol of anyone else. Only the measures of its rounded square, 824 of 1024 pixels with a corner radius of 185.4, are Apple's for a macOS icon; the size was checked against the fallback icons that macOS 27.3 ships. `scripts/make-icon` turns the drawing into the icon of the app with `sips` and `iconutil`, which are part of macOS.
