# Secure pairing, encryption and file sharing — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Every Bounce connection runs over mutually authenticated TLS between devices that were paired once (by QR or a 6-digit code). On top of that, files move in both directions, up to 3 at a time.

**Architecture:** Each device has a P-256 identity and a self-signed certificate, and its fingerprint is SHA-256 of the certificate DER. The Mac serves TLS on 8765 through Network.framework. The phone connects with `SSLSocket`, using a keystore `KeyManager` and a pinning `TrustManager`. Pairing messages run inside TLS. Every file uses its own phone-opened TLS connection: a JSON header line, then raw bytes. Pure logic (fingerprints, codes, proofs, QR URL, file names, part files, trust store) lives in small units with unit tests on both platforms. TLS, keystore and UI are checked by running both apps and the updated simulator.

**Tech Stack:** Swift 5.9 package (macOS 13+): Network.framework, Security, CryptoKit, CoreImage, SwiftUI/AppKit, XCTest. Kotlin Android (minSdk 26, compileSdk 36): AndroidKeyStore, javax.net.ssl, MediaStore. JUnit 4 and org.json are test-only dependencies. Python 3 `ssl` with the `openssl` CLI for the simulator.

**Spec:** `docs/superpowers/specs/2026-12-04-secure-pairing-file-sharing-design.md`

## Global Constraints

- Android minSdk 26, compileSdk 36. **No third-party runtime dependencies**; test-only dependencies (`testImplementation`) are allowed.
- macOS 13+. No new Swift package dependencies.
- Protocol `v: 2`, TCP port **8765**, discovery UDP **8766**.
- TLS:
  - 1.3 where both sides support it.
  - On API 26–28: TLS 1.2 with only these suites: `TLS_ECDHE_ECDSA_WITH_AES_128_GCM_SHA256`, `TLS_ECDHE_ECDSA_WITH_AES_256_GCM_SHA384`, `TLS_ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256`.
  - Nothing older. The client certificate is always required.
- Fingerprint = SHA-256(certificate DER). It is written as lowercase hex in stored files, base64url without padding in the QR, and as the first 16 hex characters in the discovery reply.
- Pairing:
  - Mode stays open **120 s**. The secret `S` is 16 random bytes and single-use.
  - QR URL: `bounce://pair?v=2&n=<name>&h=<ip1,ip2>&p=8765&fp=<b64url>&s=<b64url>`.
  - `code` = big-endian UInt32 of the first 4 bytes of SHA-256(UTF-8 `"bounce-pair"` ‖ macFp ‖ phoneFp), mod 1 000 000, zero-padded to 6 digits.
  - `proof` = HMAC-SHA256(key `S`, macFp ‖ phoneFp), sent base64url.
- Files:
  - Up to **3** in parallel per phone, with buffers ≥ **256 KiB**.
  - Write to `<name>.part`, then rename. Check free space ≥ size first.
  - Mac saves to `~/Downloads/Bounce/` and sets `com.apple.quarantine`. Android saves to MediaStore `Download/Bounce/`.
- Mac storage, all mode 0600 inside directories with mode 0700:
  - `~/Library/Application Support/Bounce/identity/` holds the identity.
  - `~/Library/Application Support/Bounce/trusted-phones.json` holds trust.
  - The menu app and the CLI share both.
- Commits: **never** add a `Co-Authored-By` trailer or any AI attribution line (CLAUDE.md).
- Shared test vectors, used on both platforms:
  - macFp = bytes `0x00…0x1f`, phoneFp = bytes `0x20…0x3f`, S = 16 × `0x11`.
  - code(macFp, phoneFp) = `"268257"`.
  - proof hex = `9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282`.
  - hexPrefix(macFp) = `"0001020304050607"`.
  - b64url(macFp) = `AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8`, b64url(S) = `EREREREREREREREREREREQ`.

## Review Focus

1. **The link drops in the middle of a transfer** (Wi-Fi off, cable pulled, app killed). Expected: the receiver deletes the `.part`, both sides show "Failed", and no row stays stuck at "Receiving". *Tests: Task 9 `testPartFileDiscardOnShortStream`; Task 10/11 manual step "kill the link mid-transfer".*
2. **The same file name arrives twice at once** (two parallel transfers of `photo.jpg`). Expected: `photo.jpg` and `photo (1).jpg`, with nothing overwritten. *Tests: Task 9 `testReserveIsUniqueUnderConcurrency` (Mac) and `reserveTwiceGivesDistinctNames` (Android).*
3. **Pairing is cut short:** the window is closed, the 2 minutes run out, or Cancel is pressed on one side. Expected: nothing is stored on either side, and the phone shows "Pairing failed". *Tests: Task 4 `testExpiredSessionRejectsProof`, `testCodePairingNeedsBothConfirmations`.*
4. **Zero-byte files and files over 4 GB.** Expected: a 0-byte file completes. Sizes are `Int64`/`Long` from end to end, so nothing overflows. *Tests: Task 9 `testZeroByteFileCompletes`, `testSizeAbove4GBRoundTripsInHeader`.*
5. **A replayed or forged pairing proof** (proof reused, wrong secret, proof meant for another phone's fingerprint). Expected: rejected and the connection closed. *Tests: Task 4 `testProofIsSingleUse`, `testProofBoundToPhoneFingerprint`.*

---

## File Structure

**Mac (`mac/`)**
- `Package.swift`: add `.testTarget(name: "BounceCoreTests", dependencies: ["BounceCore"])`.
- `Sources/BounceCore/Security/Pairing.swift`: fingerprint, code, proof, hex prefix, base64url.
- `Sources/BounceCore/Security/PairingURL.swift`: builds the QR URL.
- `Sources/BounceCore/Security/SelfSignedCertificate.swift`: minimal DER/X.509 encoder.
- `Sources/BounceCore/Security/DeviceIdentity.swift`: key file, certificate, `SecIdentity` (the method comes from Task 0).
- `Sources/BounceCore/Security/TrustStore.swift`: trusted phones JSON.
- `Sources/BounceCore/Security/PairingSession.swift`: one open pairing window (secret, expiry, QR proof, code confirmations).
- `Sources/BounceCore/Files/FileName.swift`: sanitising, plus the thread-safe `DownloadFolder` name reservation.
- `Sources/BounceCore/Files/PartFile.swift`: `.part` writer.
- `Sources/BounceCore/Files/FileTransfer.swift`: transfer model and the 3-slot queue.
- Modified: `BounceMessage.swift`, `BounceServer.swift` (TLS, connection roles), `DiscoveryResponder.swift`, `BounceModel.swift`, `bounce/main.swift`.
- `Sources/BounceMenu/PairingWindow.swift` (new), `Sources/BounceMenu/FilesView.swift` (new), `Sources/BounceMenu/FileReceivedPanel.swift` (new). `Views.swift` and `AppDelegate.swift` are modified.
- `Tests/BounceCoreTests/*.swift`.

**Android (`android/app/src/main/java/com/bounce/app/`)**
- `security/Pairing.kt`, `security/PairingUri.kt`, `security/Identity.kt`, `security/Tls.kt`.
- `PairedMacs.kt`: stored paired Macs, kept inside `Prefs`.
- `PairActivity.kt`: QR deep-link landing and code pairing screen.
- `files/FileName.kt`, `files/TransferManager.kt`, `files/MediaStoreSink.kt`.
- `ShareActivity.kt`: share target.
- Modified: `BounceClient.kt`, `Discovery.kt`, `BounceService.kt`, `MainActivity.kt`, `AndroidManifest.xml`, `app/build.gradle.kts`.
- Tests: `android/app/src/test/java/com/bounce/app/...`, with fixture `android/app/src/test/resources/test-cert.der`.

**Other**
- `scripts/simulate_call.py`: TLS plus code pairing, using an `openssl`-made identity in `scripts/.sim-identity/` (git-ignored).
- `docs/PROTOCOL.md`: rewritten for v2.

---

### Task 0: Spike: a Mac TLS server identity that survives rebuilds

Network.framework needs a `SecIdentity`, which normally means the Keychain, and the spec rules out Keychain items tied to the ad-hoc signature. This task proves a method before anything is built on it. **It is throwaway: commit only the findings note.**

**Files:**
- Create: `scratch` package under the session scratchpad (not in the repo)
- Create: `docs/superpowers/notes/2026-12-04-mac-tls-identity-spike.md`

- [ ] **Step 1: Try method A, a private file keychain.** At `identity/bounce.keychain-db`, create the keychain with `SecKeychainCreate`. Its password is 32 random bytes stored in `identity/keychain-password` (0600). Import the P-256 key (CryptoKit `P256.Signing.PrivateKey`, `x963Representation` → `SecKeyCreateWithData`) and a self-signed cert (for the spike, made with `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256`). The key's `SecAccess` must allow **any application**. Then call `SecIdentityCreateWithCertificate(keychain, cert, &identity)`.
- [ ] **Step 2: Serve mutual TLS with it.** Use `NWListener` with `NWProtocolTLS.Options` and these settings:
  - `sec_protocol_options_set_local_identity`
  - `sec_protocol_options_set_peer_authentication_required(true)`
  - a verify block that logs the SHA-256 of the client leaf certificate and returns `true`
  - min TLS 1.2, with the three cipher suites from Global Constraints appended

  Connect with `openssl s_client -connect 127.0.0.1:9999 -cert c.pem -key c.key -tls1_2` and again with `-tls1_3`.
  Expected: both handshakes succeed, and the logged fingerprint equals `openssl x509 -in c.pem -outform der | shasum -a 256`.
- [ ] **Step 3: Check that it survives a rebuild.** Change one line, rebuild, and re-sign ad-hoc (`codesign --force --sign -`), then run again.
  Expected: no Keychain prompt, and the identity loads.
- [ ] **Step 4: Fallback, only if A fails.** Method B: generate a PKCS#12 in memory and use `SecPKCS12Import` with `kSecImportToMemoryOnly` (macOS 15+). On macOS 13–14, fall back to method A. Record which method works.
- [ ] **Step 5: Write the findings note** with the working method, its exact API sequence, and any gotchas. Commit it:

```bash
git add docs/superpowers/notes/2026-12-04-mac-tls-identity-spike.md
git commit -m "docs: findings from Mac TLS identity spike"
```

**Gate:** if neither method works without prompts, stop and report to the owner. Do not continue with Task 2.

---

### Task 1: Pairing crypto and test harnesses, on both platforms

**Files:**
- Modify: `mac/Package.swift`, `android/app/build.gradle.kts`
- Create: `mac/Sources/BounceCore/Security/Pairing.swift`, `mac/Sources/BounceCore/Security/PairingURL.swift`
- Create: `android/.../security/Pairing.kt`, `android/.../security/PairingUri.kt`
- Test: `mac/Tests/BounceCoreTests/PairingTests.swift`, `android/app/src/test/java/com/bounce/app/security/PairingTest.kt`

**Interfaces:**
- Produces (Swift, `public enum Pairing`):
  - `fingerprint(certificateDER: Data) -> Data`
  - `code(macFingerprint: Data, phoneFingerprint: Data) -> String`
  - `proof(secret: Data, macFingerprint: Data, phoneFingerprint: Data) -> Data`
  - `hexPrefix(_ fp: Data) -> String`
  - `hex(_ d: Data) -> String`
  - `base64url(_ d: Data) -> String`
  - `fromBase64url(_ s: String) -> Data?`
- Produces (Swift): `public struct PairingURL { name: String; hosts: [String]; port: UInt16; fingerprint: Data; secret: Data; var string: String }`
- Produces (Kotlin, `object Pairing`): the same seven functions over `ByteArray`. Use `java.util.Base64` and `MessageDigest`/`Mac` so they run on the JVM.
- Produces (Kotlin): `data class PairingUri(val name: String, val hosts: List<String>, val port: Int, val fingerprint: ByteArray, val secret: ByteArray) { companion object { fun parse(uri: String): PairingUri? } }`. It is parsed with `java.net.URI`.

- [ ] **Step 1: Add the test harnesses.**
  - Mac: add the `BounceCoreTests` test target.
  - Android: add `testImplementation("junit:junit:4.13.2")` and `testImplementation("org.json:json:20240303")`.
- [ ] **Step 2: Write the failing tests (Swift).**

```swift
let mac = Data(0..<32), phone = Data(32..<64), s = Data(repeating: 0x11, count: 16)
func testCode() { XCTAssertEqual(Pairing.code(macFingerprint: mac, phoneFingerprint: phone), "268257") }
func testProof() { XCTAssertEqual(Pairing.hex(Pairing.proof(secret: s, macFingerprint: mac, phoneFingerprint: phone)),
    "9859f4fb7354b7e5ea3de4c7444b43e6a3738389052995c3d7c4bef956d39282") }
func testPrefix() { XCTAssertEqual(Pairing.hexPrefix(mac), "0001020304050607") }
func testBase64url() {
    XCTAssertEqual(Pairing.base64url(mac), "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
    XCTAssertEqual(Pairing.fromBase64url("EREREREREREREREREREREQ"), s)
}
func testURL() {
    let u = PairingURL(name: "Studio Mac", hosts: ["192.168.1.5", "10.0.0.2"], port: 8765, fingerprint: mac, secret: s)
    XCTAssertEqual(u.string, "bounce://pair?v=2&n=Studio%20Mac&h=192.168.1.5,10.0.0.2&p=8765&fp=AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8&s=EREREREREREREREREREREQ")
}
```

- [ ] **Step 3: Write the failing Kotlin tests.** Use the same vectors. Add these parse cases:
  - The URL string from `testURL` parses to the same fields.
  - A missing `s`, a wrong `v` (`v=1`), a scheme other than `bounce`, or an `fp` that does not decode to 32 bytes all give `null`.
- [ ] **Step 4: Run both and confirm they fail.**
  - Run: `swift test --package-path mac` → compile failure (`Pairing` undefined).
  - Run: `cd android && ./gradlew testDebugUnitTest` → compile failure.
- [ ] **Step 5: Implement.** Use CryptoKit `SHA256`/`HMAC<SHA256>` in Swift and `MessageDigest`/`javax.crypto.Mac` in Kotlin. Percent-encode only `n`, with `.urlQueryAllowed` minus `&=+`.
- [ ] **Step 6: Run both test commands.** Expected: all pass.
- [ ] **Step 7: Commit.** `git commit -m "feat: pairing crypto helpers with shared test vectors"`

---

### Task 2: Mac identity and trust store

**Files:**
- Create: `mac/Sources/BounceCore/Security/SelfSignedCertificate.swift`, `DeviceIdentity.swift`, `TrustStore.swift`
- Test: `mac/Tests/BounceCoreTests/IdentityTests.swift`, `TrustStoreTests.swift`

**Interfaces:**
- Consumes: `Pairing.fingerprint`, `Pairing.hex` (Task 1). The `SecIdentity` method comes from the Task 0 note.
- Produces:
  - `enum SelfSignedCertificate { static func make(key: P256.Signing.PrivateKey, commonName: String, serial: Data) throws -> Data }` returns the DER. It is X.509 v3, ecdsa-with-SHA256, valid from now − 1 day to now + 20 years, with subject = issuer = `CN=<commonName>`.
  - `public final class DeviceIdentity`:
    - `let certificateDER: Data`, `let fingerprint: Data`
    - `func secIdentity() throws -> SecIdentity`
    - `static func loadOrCreate(directory: URL = DeviceIdentity.defaultDirectory, commonName: String) throws -> DeviceIdentity`
    - `static var defaultDirectory: URL`
  - `public struct TrustedPhone: Codable, Equatable { var fingerprint: String /*hex*/; var name: String; var deviceId: String?; var pairedAt: Date }`
  - `public final class TrustStore`:
    - `init(fileURL: URL = TrustStore.defaultURL)`
    - `private(set) var phones: [TrustedPhone]`
    - `func isTrusted(_ fp: Data) -> Bool`
    - `func add(_ p: TrustedPhone) -> TrustedPhone?` returns the replaced entry, if any.
    - `func remove(fingerprint: String)`
    - `func reload()`

- [ ] **Step 1: Write the failing tests.**

```swift
func testCertificateParsesAndVerifies() throws {
    let key = P256.Signing.PrivateKey()
    let der = try SelfSignedCertificate.make(key: key, commonName: "Bounce Test", serial: Data([1,2,3]))
    let cert = try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
    XCTAssertEqual(SecCertificateCopySubjectSummary(cert) as String?, "Bounce Test")
    let pub = try XCTUnwrap(SecCertificateCopyKey(cert))
    XCTAssertEqual(SecKeyCopyExternalRepresentation(pub, nil) as Data?, key.publicKey.x963Representation)
}
func testIdentityPersistsAndIsPrivate() throws {   // temp dir
    let a = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
    let b = try DeviceIdentity.loadOrCreate(directory: tmp, commonName: "X")
    XCTAssertEqual(a.fingerprint, b.fingerprint)
    XCTAssertEqual(try posixPermissions(tmp), 0o700)
    for f in try FileManager.default.contentsOfDirectory(atPath: tmp.path) { XCTAssertEqual(try posixPermissions(tmp.appendingPathComponent(f)), 0o600) }
    _ = try a.secIdentity()
}
func testTrustReplaceSameDeviceId() {
    let s = TrustStore(fileURL: tmpFile)
    _ = s.add(.init(fingerprint: "aa", name: "Pixel", deviceId: "d1", pairedAt: .now))
    let old = s.add(.init(fingerprint: "bb", name: "Pixel", deviceId: "d1", pairedAt: .now))
    XCTAssertEqual(old?.fingerprint, "aa"); XCTAssertEqual(s.phones.map(\.fingerprint), ["bb"])
    XCTAssertFalse(s.isTrusted(Data([0xaa])))
    XCTAssertEqual(TrustStore(fileURL: tmpFile).phones.count, 1)          // persisted
    XCTAssertEqual(try posixPermissions(tmpFile), 0o600)
}
func testCorruptTrustFileLoadsEmpty() { /* write "nonsense" → phones == [] , no crash */ }
```

- [ ] **Step 2: Run them.** `swift test --package-path mac --filter 'IdentityTests|TrustStoreTests'` → FAIL (compile).
- [ ] **Step 3: Implement.**
  - The key file is `identity/key.raw` (CryptoKit `rawRepresentation`, 0600) and the certificate is `identity/cert.der`.
  - `secIdentity()` follows the Task 0 method exactly.
  - Write the trust store atomically, then `chmod 0600`.
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit.** `git commit -m "feat(mac): device identity, self-signed certificate and trust store"`

---

### Task 3: Mac TLS server, connection roles and discovery fingerprint

**Files:**
- Modify: `mac/Sources/BounceCore/BounceServer.swift`, `DiscoveryResponder.swift`, `BounceMessage.swift`
- Test: `mac/Tests/BounceCoreTests/ServerTLSTests.swift`

**Interfaces:**
- Consumes: `DeviceIdentity`, `TrustStore` (Task 2).
- Produces:
  - `BounceServer.init(port: UInt16 = 8765, identity: DeviceIdentity, trust: TrustStore)`.
  - `public var pairingOpen: () -> Bool`: the server asks this inside the verify block.
  - `Peer` gains `public let fingerprint: Data`.
  - `public var onMessage: ((BounceMessage, Peer) -> Void)?` (unchanged signature). A connection from an **untrusted** fingerprint delivers only `pair` and `pair_confirm`. Any other type closes it.
  - `public func send(_:to:)` (unchanged).
  - `public func close(peerID: UUID)`.
  - `public func closeAll(fingerprint: Data)`, used by Forget.
  - `public var onFileConnection: ((FileConnection) -> Void)?` is declared here and filled in by Task 10. A first line whose `type` is `file_push`/`file_fetch` hands the raw `NWConnection` over and stops line framing.
  - `BounceMessage` gains:
    - `id: String?`, `index: Int?`, `size: Int64?`, `mime: String?`, `mode: String?`, `proof: String?`
    - `files: [FileEntry]?`, where `public struct FileEntry: Codable, Equatable { index: Int; name: String; size: Int64; mime: String? }`
  - `DiscoveryResponder.init(tcpPort: UInt16 = 8765, fingerprintPrefix: String)` replies `BOUNCE:8765:<prefix>`.

- [ ] **Step 1: Write the failing integration test.** Start a server on port 18765 with a temp identity and trust store. Drive a client from the test with `NWConnection` + TLS, presenting a second temp identity.

```swift
func testUntrustedRejectedOutsidePairing()      // handshake fails or connection is cancelled within 2 s; onMessage never fires
func testUntrustedOnlyPairMessagesWhilePairing() // pairingOpen = { true }; client sends {"v":2,"type":"hello"} → closed, no onMessage
                                                 // second client sends {"v":2,"type":"pair",...} → onMessage(type "pair", peer.fingerprint == client fp)
func testTrustedClientDeliversHello()            // trust.add(client fp) → hello arrives with peer.fingerprint set
func testPlaintextClientRejected()               // raw TCP "{"v":2,"type":"hello"}\n" → closed, nothing delivered
```

- [ ] **Step 2: Run them.** `swift test --package-path mac --filter ServerTLSTests` → FAIL.
- [ ] **Step 3: Implement.**
  - Options: identity, peer authentication required, min TLS 1.2, the three suites.
  - The verify block computes the leaf fingerprint and returns `trust.isTrusted(fp) || pairingOpen()`.
  - After `.ready`, read the leaf from `sec_protocol_metadata_access_peer_certificate_chain` to fill `Peer.fingerprint`.
  - Untrusted peers are tagged pairing-only.
  - Raise `maximumLength`/receive size to 256 KiB.
  - Reject any `v` other than 2 (close).
- [ ] **Step 4: Run the tests again.** Expected: PASS.
- [ ] **Step 5: Commit.** `git commit -m "feat(mac): mutual TLS server with pinned trust and pairing-only connections"`

---

### Task 4: Mac pairing session and model integration (Forget, offline phones, CLI)

**Files:**
- Create: `mac/Sources/BounceCore/Security/PairingSession.swift`
- Modify: `mac/Sources/BounceCore/BounceModel.swift`, `mac/Sources/bounce/main.swift`
- Test: `mac/Tests/BounceCoreTests/PairingSessionTests.swift`

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces:
  - `public final class PairingSession`:
    - `init(macFingerprint: Data, now: Date = Date(), duration: TimeInterval = 120)`
    - `let secret: Data`, `let expiresAt: Date`
    - `func isOpen(at: Date = Date()) -> Bool`
    - `func acceptQR(proof: Data, phoneFingerprint: Data, at: Date = Date()) -> Bool`: true only once and only while open. It uses a constant-time compare.
    - `func code(for phoneFingerprint: Data) -> String`
    - `func confirm(phoneFingerprint: Data, side: Side) -> Bool`, where `enum Side { case mac, phone }`. It returns true when **both** sides have confirmed while the session is open.
  - Additions to `BounceModel`:
    - `@Published pairing: PairingSession?` and `@Published pendingCode: (peerID: UUID, phoneFingerprint: Data, code: String, name: String)?`
    - `func openPairing()`, `func closePairing()`
    - `func confirmCode()`, `func rejectCode()`
    - `func forget(_ phoneID: String)`
    - `var macName: String` (`Host.current().localizedName`)
    - `var lanAddresses: [String]` (IPv4 from `getifaddrs`, no loopback)
    - `phones` now includes paired-but-offline phones from the trust store.
  - On the wire:
    - Mac → phone `{"v":2,"type":"paired","ok":true,"name":…}` or `{"v":2,"type":"paired","ok":false,"message":…}`.
    - Mac → phone `{"v":2,"type":"pair_code"}` acknowledges code mode, so the phone shows the code.
    - Mac → phone `{"v":2,"type":"pair_confirm","ok":…}`.

- [ ] **Step 1: Write the failing tests.**

```swift
func testQRProofAcceptedOnce()        // valid proof → true; same proof again → false   (testProofIsSingleUse)
func testProofBoundToPhoneFingerprint() // proof computed for phone A, presented with phone B fp → false
func testWrongSecretRejected()
func testExpiredSessionRejectsProof() // now+121 s → false; isOpen false
func testCodeMatchesVector()          // session(macFp: 0..<32).code(for: 32..<64) == "268257"
func testCodePairingNeedsBothConfirmations() // confirm(.mac) → false; confirm(.phone) → true; after expiry → false
```

- [ ] **Step 2: Run them.** `swift test --package-path mac --filter PairingSessionTests` → FAIL.
- [ ] **Step 3: Implement `PairingSession`.** Run the tests → PASS.
- [ ] **Step 4: Wire up the model.**
  - `pair` in mode `qr`: `acceptQR`, then `trust.add(...)`. A replaced entry keeps its history and colour by keeping `Phone.id` = `deviceId`. Then send `paired ok`, and the phone reconnects as trusted.
  - `pair` in mode `code`: set `pendingCode` and send `pair_code`.
  - `pair_confirm` from the phone, plus `confirmCode()` on the Mac: both are needed before storing and sending `paired ok`.
  - On any failure or expiry: send `paired ok:false` and close.
  - `forget`: `trust.remove`, then `server.closeAll(fingerprint:)`, then drop the phone from `phones`.
  - Opening pairing replaces any older session. The session ends when it expires or when a phone pairs.
- [ ] **Step 5: CLI.** `bounce` loads the shared identity and trust store. If the store is empty it prints `No paired phones — pair in the Bounce menu app` and keeps listening, and it reloads the store every 5 s. It never opens pairing.
- [ ] **Step 6: Build check.** `swift build --package-path mac` → no errors. Run `swift test --package-path mac` → all pass.
- [ ] **Step 7: Commit.** `git commit -m "feat(mac): pairing sessions, forget phone, shared trust for CLI"`

---

### Task 5: Mac pairing UI

**Files:**
- Create: `mac/Sources/BounceMenu/PairingWindow.swift`
- Modify: `mac/Sources/BounceMenu/Views.swift`, `AppDelegate.swift`

**Interfaces:**
- Consumes: from `BounceModel` (Task 4): `pairing`, `pendingCode`, `openPairing`, `closePairing`, `confirmCode`, `rejectCode`, `forget`, `macName`, `lanAddresses`. `PairingURL` (Task 1).
- Produces: `final class PairingWindowController { func show(model: BounceModel) }`, a floating `NSPanel` in the style of the existing panels.

- [ ] **Step 1: Build the pairing window.** It holds:
  - a QR image made by `CIQRCodeGenerator` from `PairingURL(... hosts: model.lanAddresses ...)`, with correction level `M` and scaled with `.none` interpolation
  - the countdown from `pairing.expiresAt`
  - the text "Or on the phone tap **Pair with code**"

  When `pendingCode` is set, the window switches to the large 6-digit code, the phone's name, and the **Pair** and **Cancel** buttons. Closing the window calls `closePairing()`.
- [ ] **Step 2: Add the popover entries.**
  - A **Pair a phone** button in the device row, also shown by default on the "waiting for phone" screen when the trust store is empty.
  - A per-phone context menu item **Forget phone…**, with an `NSAlert` confirmation. It replaces "Forget offline".
- [ ] **Step 3: Verify by running.** `make run`, click **Pair a phone**.
  Expected: the QR shows, the countdown runs, and the window closes itself at 0.
  `swift build --package-path mac` → no errors.
- [ ] **Step 4: Commit.** `git commit -m "feat(mac): pairing window with QR and code confirmation"`

---

### Task 6: Android identity, TLS client and paired-Mac selection

**Files:**
- Create: `android/.../security/Identity.kt`, `android/.../security/Tls.kt`, `android/.../PairedMacs.kt`
- Modify: `BounceClient.kt`, `Discovery.kt`, `Prefs.kt`
- Test: `android/app/src/test/java/com/bounce/app/security/TlsTest.kt`, `PairedMacsTest.kt`, `DiscoveryTest.kt`. Fixture: `test-cert.der`, made by `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj /CN=t -days 1 -outform der`. Record its fingerprint with `shasum -a 256`.

**Interfaces:**
- Consumes: `Pairing` (Task 1).
- Produces:
  - `object Identity`:
    - `fun ensure(): X509Certificate`: AndroidKeyStore alias `bounce-identity`, EC P-256, `PURPOSE_SIGN`, digests `NONE, SHA256, SHA384, SHA512`, subject `CN=Bounce <model>`, validity 20 years.
    - `fun fingerprint(): ByteArray`
    - `fun keyManager(): X509KeyManager`
  - `class PinningTrustManager(private val pinned: ByteArray?, private val onLeaf: (ByteArray) -> Unit = {}) : X509TrustManager`: it rejects a leaf whose fingerprint ≠ `pinned`. When `pinned == null` (code pairing only) it accepts and reports the leaf fingerprint.
  - `object Tls`:
    - `fun socket(host: String, port: Int, pinned: ByteArray?, onLeaf: (ByteArray) -> Unit = {}, timeoutMs: Int = 2500): SSLSocket`. It connects, sets the protocols (`TLSv1.3`+`TLSv1.2` when supported, else `TLSv1.2`) and the suites (Global Constraints suites plus the TLS 1.3 suites), then calls `startHandshake()`.
  - `data class PairedMac(val fingerprint: String, val name: String, val lastHosts: List<String>, val lastUsed: Long)`
  - `class PairedMacs(prefs storage)`: `all(): List<PairedMac>`, `add(mac: PairedMac)` (replaces by fingerprint), `remove(fingerprint: String)`, `touch(fingerprint: String, host: String)`, `toJson()`/`fromJson(String)`.
  - `Discovery.findMacs(context): List<Pair<String /*host*/, String /*fp prefix*/>>` and `Discovery.parseReply(text: String): String?`, which returns the prefix or `null`.
  - `BounceClient` connects only to paired Macs. It sends `v:2`. With nothing paired, its status is `Not paired — pair with your Mac`.

- [ ] **Step 1: Write the failing tests.**

```kotlin
@Test fun pinnedMatchAccepts()      // PinningTrustManager(fixtureFp).checkServerTrusted(arrayOf(fixtureCert), "ECDHE_ECDSA") no throw
@Test fun pinnedMismatchRejects()   // pinned = ByteArray(32) → CertificateException
@Test fun unpinnedReportsLeaf()     // pinned null → onLeaf receives fixtureFp
@Test fun parseDiscoveryReply()     // "BOUNCE:8765:0001020304050607" → "0001020304050607"; "BOUNCE:8765" → null; "HELLO" → null
@Test fun pairedMacsRoundTrip()     // add, touch, remove; fromJson(toJson()) equal; add same fp twice keeps one
@Test fun orderPrefersUsbThenLastUsed() // PairedMacs.order(macs, usbFingerprint = "bb") puts "bb" first, rest by lastUsed desc
```

- [ ] **Step 2: Run them.** `cd android && ./gradlew testDebugUnitTest` → FAIL.
- [ ] **Step 3: Implement.**
  - Candidates are tried in this order:
    1. USB loopback, pinned to each paired Mac in turn (the first that completes the handshake wins).
    2. Discovery replies whose prefix matches a paired Mac.
    3. Each Mac's `lastHosts`.
    4. The manual host.
  - On success, call `touch()`.
  - Increase socket buffers to 256 KiB.
- [ ] **Step 4: Run the tests again.** Expected: PASS. Build with `make apk` → BUILD SUCCESSFUL.
- [ ] **Step 5: Commit.** `git commit -m "feat(android): keystore identity, pinned TLS client, paired Mac selection"`

---

### Task 7: Android pairing screens and Forget

**Files:**
- Create: `android/.../PairActivity.kt`
- Modify: `AndroidManifest.xml` (VIEW intent filter: scheme `bounce`, host `pair`, `BROWSABLE`), `MainActivity.kt`, `BounceService.kt`

**Interfaces:**
- Consumes: `PairingUri`, `Pairing`, `Identity`, `Tls`, `PairedMacs`, `Discovery` (Tasks 1 and 6). The wire messages come from Task 4.
- Produces: `PairActivity`, with intent extra `mode` = `"qr"` (data URI) or `"code"`, and `BounceService.reconnect()`.

- [ ] **Step 1: QR landing.**
  - Parse the deep link. On failure, show "This QR code isn't a Bounce pairing code".
  - Try USB first, then each `h` host, with `pinned = fp`.
  - Send `pair` with `mode:"qr"`, `proof`, `device`, `deviceId`.
  - On `paired ok`: store the `PairedMac`, call `BounceService.reconnect()`, and show "Paired with <name>". On `ok:false` or timeout (10 s): show "Pairing failed".
- [ ] **Step 2: "Pair with code" from MainActivity.**
  - Discovery or manual host, `pinned = null`, capture the leaf fingerprint, send `pair` with `mode:"code"`.
  - On `pair_code`: show `Pairing.code(macFp, Identity.fingerprint())` large, with **Pair** and **Cancel**.
  - **Pair** sends `pair_confirm ok:true` and waits for `paired`. **Cancel** sends `ok:false` and closes.
  - Nothing is stored until `paired ok`.
- [ ] **Step 3: MainActivity card.** List the paired Macs with **Forget**. It confirms, then calls `PairedMacs.remove` and `reconnect()`. Show **Pair with code** when nothing is paired.
- [ ] **Step 4: Build.** `make apk` → BUILD SUCCESSFUL.
- [ ] **Step 5: Commit.** `git commit -m "feat(android): QR and code pairing screens, forget Mac"`

---

### Task 8: Simulator over TLS, plus an end-to-end check of the secured control channel

**Files:**
- Modify: `scripts/simulate_call.py`, `.gitignore` (add `scripts/.sim-identity/`), `Makefile` (`simulate` unchanged; add a `simulate-pair` target)

**Interfaces:**
- Consumes: the wire behaviour from Tasks 3–4.
- Produces: `python3 scripts/simulate_call.py --pair`, which pairs by code and prints the code. Without `--pair` it uses the stored identity and the pinned Mac fingerprint.

- [ ] **Step 1: Implement.**
  - The first run creates `scripts/.sim-identity/{key.pem,cert.pem}` via `openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes`.
  - Use `ssl.SSLContext(PROTOCOL_TLS_CLIENT)`, `check_hostname=False`, `verify_mode=CERT_NONE`, `load_cert_chain`.
  - Pin by comparing `sha256(getpeercert(binary_form=True))` with `scripts/.sim-identity/mac.fp`. On a mismatch, abort.
  - `--pair` computes the code the same way as `Pairing.code` and waits for Enter, then sends `pair_confirm`.
  - Every message uses `v: 2`.
  - There is no debug bypass on the Mac.
- [ ] **Step 2: End-to-end check.**
  - `make run`. **Pair a phone**. Run `python3 scripts/simulate_call.py --pair`. The codes match. Click Pair on the Mac and press Enter in the terminal. Then run `make simulate` → the incoming call panel shows.
  - Delete `scripts/.sim-identity/` and run `make simulate` → rejected (pairing mode closed).
  - `make usb` with the real phone → pair by QR, then a test alert arrives. Do the same over Wi-Fi with the cable unplugged.
  - Run `openssl s_client -connect <mac-ip>:8765` with no client cert → handshake fails.
- [ ] **Step 3: Commit.** `git commit -m "feat: simulator speaks TLS and pairs by code"`

---

### Task 9: File naming, part files and header framing (both platforms)

**Files:**
- Create: `mac/Sources/BounceCore/Files/FileName.swift`, `PartFile.swift`, `android/.../files/FileName.kt`
- Test: `mac/Tests/BounceCoreTests/FileNameTests.swift`, `PartFileTests.swift`, `android/app/src/test/java/com/bounce/app/files/FileNameTest.kt`

**Interfaces:**
- Produces (Swift):
  - `enum FileName { static func sanitize(_ raw: String) -> String; static func numbered(_ name: String, _ n: Int) -> String }`
  - `final class DownloadFolder { init(url: URL); func reserve(_ name: String) throws -> URL }`. It is thread-safe: it creates the empty final-name placeholder atomically (`O_CREAT|O_EXCL`), so parallel transfers never collide.
  - `final class PartFile { init(finalURL: URL) throws; func append(_ d: Data) throws; var written: Int64; func finish(expected: Int64) throws -> URL; func discard() }`. `finish` throws `PartFile.Error.sizeMismatch` when `written != expected`, and deletes the part file.
- Produces (Kotlin): `object FileName { fun sanitize(raw: String): String; fun numbered(name: String, n: Int): String }`.
- Sanitising rules:
  - Take the last component after `/` or `\`.
  - Drop characters below U+0020, U+007F, and `:`.
  - Trim whitespace.
  - Strip leading dots.
  - Cap at 120 characters, keeping the extension.
  - An empty result becomes `"file"`.

- [ ] **Step 1: Write the failing tests (identical vectors on both platforms).**

```text
"../../etc/passwd" → "passwd"        "C:\\Users\\x\\evil.exe" → "evil.exe"
".bashrc" → "bashrc"                 "a\u0000b\nc.txt" → "abc.txt"
"" → "file"    "..." → "file"        "photo.jpg" → "photo.jpg"
"résumé 📄.pdf" → "résumé 📄.pdf"     ("a"×300 + ".pdf") → 120 chars, ends with ".pdf"
numbered("photo.jpg", 1) → "photo (1).jpg"     numbered("README", 2) → "README (2)"
numbered("archive.tar.gz", 1) → "archive.tar (1).gz"
```

  Swift-only tests:
  - `testReserveIsUniqueUnderConcurrency`: 20 concurrent `reserve("photo.jpg")` calls give 20 distinct URLs (`photo.jpg`, `photo (1).jpg`, …).
  - `testZeroByteFileCompletes`: `finish(expected: 0)` gives a file of 0 bytes.
  - `testPartFileDiscardOnShortStream`: 10 bytes written, `finish(expected: 20)` throws, and neither the `.part` nor the final file is left.
  - `testSizeAbove4GBRoundTripsInHeader`: `BounceMessage(size: 5_000_000_000)` encodes and decodes to the same value.

  Kotlin-only tests:
  - `reserveTwiceGivesDistinctNames`, through a pure `FileName.nextFree(name, taken: Set<String>)`.
- [ ] **Step 2: Run them.** `swift test --package-path mac --filter 'FileName|PartFile'` and `./gradlew testDebugUnitTest` → FAIL.
- [ ] **Step 3: Implement.** Then run both test commands → PASS.
- [ ] **Step 4: Commit.** `git commit -m "feat: safe received-file names and part-file writer"`

---

### Task 10: Mac file transfers and the Files tab

**Files:**
- Create: `mac/Sources/BounceCore/Files/FileTransfer.swift`, `mac/Sources/BounceMenu/FilesView.swift`, `mac/Sources/BounceMenu/FileReceivedPanel.swift`
- Modify: `BounceServer.swift` (`FileConnection`), `BounceModel.swift`, `Views.swift`, `AppDelegate.swift`

**Interfaces:**
- Consumes: `onFileConnection` (Task 3), `DownloadFolder`, `PartFile` (Task 9), `FileEntry`.
- Produces:
  - `public final class FileConnection { let peer: Peer; let header: BounceMessage; func receive(max: Int, _ cb: (Data?, Bool, Error?) -> Void); func send(_ d: Data, done: (Error?) -> Void); func cancel() }`
  - `public struct FileTransfer: Identifiable { id: String /*"\(offerId)/\(index)"*/; name: String; size: Int64; direction: Direction /*.toMac,.toPhone*/; phoneID: String; transferred: Int64; state: State /*.queued,.active,.done(URL?),.failed(String),.cancelled*/; startedAt: Date? }`
  - On `BounceModel`:
    - `@Published transfers: [FileTransfer]`
    - `func sendFiles(_ urls: [URL], to phoneID: String)`: builds `file_offer` and keeps the URLs until `file_fetch`.
    - `func cancelTransfer(_ id: String)`: sends `file_cancel` and cancels the connection.
    - `var onFileReceived: ((FileTransfer) -> Void)?`

- [ ] **Step 1: Receive (phone → Mac).**
  - On `file_push`: sanitise and reserve the name, check `volumeAvailableCapacityForImportantUsage` ≥ size, then stream with `receive(max: 262144)` into a `PartFile`.
  - On EOF or a full count: `finish(expected:)`, set `com.apple.quarantine` (`0081;<hex now>;Bounce;<UUID>` via `setxattr`), and reply `file_done ok:true`.
  - On an error, cancel or disconnect: `discard()`, reply `file_done ok:false` where possible, and mark the transfer failed.
  - Progress updates go to the main queue at most 10 times per second.
  - A `file_cancel` from the phone on the control connection cancels the matching file connection and discards its part file.
- [ ] **Step 2: Serve (Mac → phone).** On `file_fetch`, look up the offered URL. Reply `file_data` with the size, then send 256 KiB chunks. Wait for `file_done`. Unknown id/index → `file_done ok:false "Unknown file"`.
- [ ] **Step 3: Build the Files tab.** It is a third segment next to Calls and Apps.
  - A drop zone (`onDrop` of `.fileURL`) and **Choose files…** (`NSOpenPanel`, multi-select).
  - A phone picker when more than one phone is connected (default: the selected filter, else the newest).
  - Rows show name, size, a progress bar, speed, time left and an ✕ cancel. Done rows have **Show in Finder**.
  - `FileReceivedPanel` offers **Open** and **Show in Finder**, and auto-hides after 6 s.
  - Nothing is ever opened automatically.
- [ ] **Step 4: Verify by running.**
  - Simulator: add `--push <file>` to `simulate_call.py` (it opens a second TLS connection and sends `file_push` and the bytes). Push 3 files in parallel, including a 0-byte file and a 2 GB file (`mkfile 2g /tmp/big`). The files appear in `~/Downloads/Bounce/`, and `xattr -p com.apple.quarantine` prints a value.
  - Push the same name twice → `name (1)`.
  - Kill the simulator mid-transfer → no `.part` left behind, and the row shows Failed.
  - `swift build --package-path mac` → no errors.
- [ ] **Step 5: Commit.** `git commit -m "feat(mac): file transfers over TLS and Files tab"`

---

### Task 11: Android file transfers, share target and notifications

**Files:**
- Create: `android/.../files/TransferManager.kt`, `android/.../files/MediaStoreSink.kt`, `android/.../ShareActivity.kt`
- Modify: `AndroidManifest.xml` (`ShareActivity`: `SEND` + `SEND_MULTIPLE`, `*/*`, transparent theme), `BounceClient.kt` (`file_offer`/`file_cancel` → `TransferManager`), `BounceService.kt`

**Interfaces:**
- Consumes: `Tls.socket` + the pinned fingerprint of the connected Mac (Task 6), `FileName` (Task 9), the wire messages from Task 10.
- Produces:
  - `class TransferManager(context: Context, private val connect: () -> SSLSocket?)`:
    - `fun push(uris: List<Uri>)`
    - `fun onOffer(json: JSONObject)`
    - `fun cancel(id: String, index: Int)`
    - It uses `Executors.newFixedThreadPool(3)`.
  - `object MediaStoreSink { fun open(context, name, mime, size): Pair<Uri, OutputStream>; fun commit(context, uri); fun discard(context, uri) }`. It writes to `Download/Bounce/` with `IS_PENDING=1` until commit (API 29+). On API 26–28 it uses public `Downloads/Bounce` with `WRITE_EXTERNAL_STORAGE` (`maxSdkVersion=28`) and the `PartFile` rules.

- [ ] **Step 1: Push (phone → Mac).**
  - Read the display name and size from `OpenableColumns`. Send `file_push` and stream 256 KiB chunks from `contentResolver.openInputStream`. Wait for `file_done`.
  - Show a progress notification per batch with **Cancel**. Show "Sent N files to <Mac>" when done.
  - Nothing connected → a toast saying "Not connected to your Mac".
- [ ] **Step 2: Fetch (Mac → phone).**
  - On `file_offer`, queue each entry and send `file_fetch` per file on its own socket.
  - Check `StatFs` free space ≥ size, otherwise send `file_done ok:false "Not enough space"`.
  - Stream into `MediaStoreSink`. Commit when the byte count matches, discard otherwise. Send `file_done`.
  - The "received" notification opens the file with `ACTION_VIEW` only when tapped.
- [ ] **Step 3: Build and verify on the device.**
  - `make apk && make install`.
  - Share 5 photos from Gallery → they arrive in `~/Downloads/Bounce/`, 3 at a time.
  - Send 3 files from the Mac Files tab → they appear in Files → Download/Bounce on the phone.
  - Cancel mid-transfer on each side → both sides show cancelled, and nothing partial is left.
  - Turn Wi-Fi off mid-transfer → Failed on both sides.
- [ ] **Step 4: Commit.** `git commit -m "feat(android): share target, parallel file transfers, MediaStore saving"`

---

### Task 12: Protocol doc, version 2.0.0, final pass

**Files:**
- Modify: `docs/PROTOCOL.md`, `android/app/build.gradle.kts` (versionCode 6, versionName `2.0.0`), `mac/Resources/Info.plist` (`2.0.0`, build 6), `CLAUDE.md` (protocol summary line: v2, TLS, pairing, files)

- [ ] **Step 1: Rewrite `PROTOCOL.md` for v2.** It covers:
  - the TLS requirements and suites
  - identity and fingerprint encodings
  - the discovery reply `BOUNCE:8765:<prefix>`
  - pairing (QR URL, `pair`/`pair_code`/`pair_confirm`/`paired`, the code and proof formulas with the shared vectors)
  - file control messages and file connections
  - the "Adding a new event" walkthrough, with test vectors updated
- [ ] **Step 2: Full check.**
  - `swift test --package-path mac` → all pass.
  - `cd android && ./gradlew testDebugUnitTest` → all pass.
  - `make app && make apk` → both build.
  - Repeat the Task 8 and Task 11 device checks once on the final build. Also confirm the hover ✕ remove still works (it is already in `Views.swift`).
- [ ] **Step 3: Commit.** `git commit -m "docs: protocol v2; bump to 2.0.0"`. Release only when the owner asks.
