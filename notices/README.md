# Third-party notices

The license texts and notice files that the dependencies of the built apps require, copied unchanged from the versions pinned in `Package.resolved`. `scripts/build-app` puts this directory into every app it builds, at `Contents/Resources/Notices`.

| directory | component and version | what the license asks for |
| --- | --- | --- |
| `swift-sdk` | modelcontextprotocol/swift-sdk 1.0.0 | Keep the license text (MIT for contributions not yet relicensed, Apache-2.0 for the rest). |
| `swift-system` | apple/swift-system 1.9.1 | Apache-2.0 with the Runtime Library Exception: a product that embeds the compiled library owes no attribution. The text is kept anyway. `LICENSE-liburing.txt` in that package covers Linux-only headers (`#ifdef __linux__`) that the macOS build does not compile. |
| `swift-log` | apple/swift-log 1.18.0 | Apache-2.0: keep the license and the `NOTICE.txt`. |
| `swift-crypto` | apple/swift-crypto 5.4.0 | Apache-2.0: keep the license and the `NOTICE.txt`. On macOS this package re-exports CryptoKit; its vendored BoringSSL is built for other platforms only. |
| `Yams` | jpsim/Yams 6.4.1 | MIT: keep the copyright notice and the permission notice. |
| `libyaml` | yaml/libyaml 0.2.7, vendored in Yams as `CYaml` | MIT: keep the copyright notice and the permission notice. Yams's own `LICENSE` does not carry it, so it is kept here from the upstream `License` file of tag 0.2.7. |

swift-nio, swift-atomics, swift-collections and swift-asn1 are resolved, but the built app contains none of their code (checked with `nm` on the release build: no NIO, Atomics, Collections or SwiftASN1 symbols), so their notices are not shipped. See `PROVENANCE.md`.
