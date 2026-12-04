# Mac TLS identity spike: findings (Task 0)

Date: 2026-12-04. Machine: macOS 26 (Darwin 25.6), Swift 6.4.2, arm64, OpenSSL 4.1 as the test client.
The spike code was throwaway and lived outside the repo.

## Result

**Method A works: a private file keychain with an "any application" ACL on the key.**
It serves mutual TLS through `NWListener` on TLS 1.2 and TLS 1.3. After the binary was changed,
rebuilt and re-signed ad-hoc (new CDHash, run from both the same path and a new path), it loaded
the identity and signed with no prompt.

The control run shows the ACL is what makes this work. The same keychain, created with the
default creator-only ACL, loaded the identity after a rebuild but hung at the first signature,
waiting on a Keychain authorization prompt. The 20 s alarm killed it (exit 142).

Method B (`SecPKCS12Import` + `kSecImportToMemoryOnly`) also works on macOS 26 with a PKCS#12
made by `openssl pkcs12 -export` (OpenSSL 4 defaults: AES-256-CBC/PBKDF2, HMAC-SHA256 MAC).
It touches no keychain at all. It needs macOS 15+, and the app would have to build the
PKCS#12 bytes itself. That builder was **not** tested.

Neither method added anything to the login keychain or changed the user keychain search list
(`security list-keychains -d user` still lists only `login.keychain-db`).

## Method A: exact API sequence

Files (directory 0700): `identity/bounce.keychain-db` and `identity/keychain-password`
(32 bytes from `SecRandomCopyBytes`, written raw with `FileManager.createFile(..., attributes:
[.posixPermissions: 0o600])`).

### First run (keychain file does not exist)

1. `SecKeychainCreate(absolutePath, UInt32(pw.count), pwBytes, false /*promptUser*/, nil /*initialAccess*/, &kc)`.
   Use an **absolute** path.
2. `SecKeychainSetSettings(kc, &SecKeychainSettings(version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1), lockOnSleep: false, useLockInterval: false, lockInterval: UInt32(INT32_MAX)))`
   so the keychain does not auto-lock while the app runs.
3. Build the any-application access:
   - `SecAccessCreate("Bounce TLS key" as CFString, nil, &access)`
   - `SecAccessCopyACLList(access, &acls)`. For each `SecACL`:
     - `SecACLCopyAuthorizations(acl)`. **Skip** the ACL that contains `kSecACLAuthorizationChangeACL`
       (leave the owner ACL alone).
     - `SecACLCopyContents(acl, &apps, &desc, &prompt)`, then
       `SecACLSetContents(acl, nil /*applicationList nil = any application*/, desc, [] /*no prompt*/)`.
   - The default ACLs are: {Decrypt, Derive, ExportClear, ExportWrapped, MAC, Sign} with 1 trusted
     app (the creator); {ChangeACL} with 0 apps; {Encrypt} with any app.
4. Import the private key **with `SecItemImport`, as a SEC1 EC private key**:
   - From CryptoKit `P256.Signing.PrivateKey`, `x963Representation` is `04‖X‖Y‖D` (97 bytes).
     Build the SEC1 DER for P-256 by hand:
     ```
     30 77 02 01 01 04 20 <D: last 32 bytes>
     a0 0a 06 08 2a 86 48 ce 3d 03 01 07
     a1 44 03 42 00 <04‖X‖Y: first 65 bytes>
     ```
   - Either pass that DER with `format = .formatOpenSSL`, or wrap it in PEM
     `-----BEGIN EC PRIVATE KEY-----` with `format = .formatUnknown`. Both worked.
   - `var params = SecItemImportExportKeyParameters(); params.version = UInt32(SEC_KEY_IMPORT_EXPORT_PARAMS_VERSION); params.accessRef = Unmanaged.passUnretained(access)`
   - `SecItemImport(data, nil, &format, &itemType /*.itemTypePrivateKey*/, [], &params, kc, &out)`
     returns `errSecSuccess` with format 1 (OpenSSL), type 1 (private key), and 1 item.
5. Add the certificate:
   `SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: cert, kSecUseKeychain: kc, kSecAttrLabel: "Bounce TLS cert"])`.
   `cert` comes from `SecCertificateCreateWithData(nil, der)`.

### Every run (including the first)

6. If the keychain already exists: `SecKeychainOpen(absolutePath, &kc)`, then
   `SecKeychainUnlock(kc, UInt32(pw.count), pwBytes, true /*usePassword*/)`.
7. `SecIdentityCreateWithCertificate(kc, cert, &identity)`. Pass the keychain explicitly,
   because it is not in the search list. The cert is the one you stored; keep its DER on
   disk or in the keychain.
8. Optional sanity probe: `SecIdentityCopyPrivateKey` + `SecKeyCreateSignature(.ecdsaSignatureMessageX962SHA256)`.
   This is where a missing any-app ACL shows up as a hang or prompt, so it is a good place
   to fail fast with a timeout.

### TLS options (verified)

```swift
let tls = NWProtocolTLS.Options()
let sec = tls.securityProtocolOptions
sec_protocol_options_set_local_identity(sec, sec_identity_create(identity)!)
sec_protocol_options_set_peer_authentication_required(sec, true)
sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
for s: tls_ciphersuite_t in [.ECDHE_ECDSA_WITH_AES_128_GCM_SHA256,
                             .ECDHE_ECDSA_WITH_AES_256_GCM_SHA384,
                             .ECDHE_ECDSA_WITH_CHACHA20_POLY1305_SHA256] {
    sec_protocol_options_append_tls_ciphersuite(sec, s)
}
sec_protocol_options_set_verify_block(sec, { _, trust, complete in
    let t = sec_trust_copy_ref(trust).takeRetainedValue()
    let leaf = (SecTrustCopyCertificateChain(t) as! [SecCertificate]).first!
    let fp = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)   // pin check goes here
    complete(true)
}, queue)
let listener = try NWListener(using: NWParameters(tls: tls, tcp: .init()), on: 8765)
```

Observed with this configuration:

| Client (`openssl s_client`) | Result |
|---|---|
| `-tls1_2` with client cert | OK, ECDHE-ECDSA-AES256-GCM-SHA384 (0xc02c) |
| `-tls1_2 -cipher` each of the 3 allowed suites | OK: 0xc02b, 0xc02c, 0xcca9 |
| `-tls1_3` with client cert | OK, TLS_AES_256_GCM_SHA384 (0x1302) |
| `-tls1_2 -cipher ECDHE-ECDSA-AES128-SHA256 / -AES128-SHA / -AES256-SHA` | refused (alert 40, server -9858) |
| `-tls1_1` | refused (alert 70, server -9836 bad protocol version) |
| no client cert, TLS 1.3 | refused (alert 116 certificate required, server -9863) |
| no client cert, TLS 1.2 | refused (alert 40, server -9858) |

So appending suites **restricts** TLS 1.2 to exactly those suites. TLS 1.3 suites are not affected.
The verify block's SHA-256 of the client leaf (`488e9a54…54b0b68`) matched
`openssl x509 -in c.pem -outform der | shasum -a 256` on every handshake.

## What failed and why

- **`SecItemAdd([kSecClass: kSecClassKey, kSecValueRef: <SecKeyCreateWithData key>, kSecUseKeychain: kc, ...])`
  returns -50 (errSecParam)**, with or without `kSecAttrAccess`, and with or without
  `kSecAttrIsPermanent` / `kSecAttrKeySizeInBits`. A key built in memory by `SecKeyCreateWithData`
  cannot be added to a legacy file keychain this way. `SecKeyCreateWithData` is therefore
  **not** part of the working path; use `SecItemImport` (step 4).
- **`SecItemImport` of a PKCS#8 key** (CryptoKit `pemRepresentation` "BEGIN PRIVATE KEY" with
  `.formatUnknown`, or `derRepresentation` with `.formatOpenSSL`) returns **-25257
  errSecUnknownFormat**. Only SEC1 ("EC PRIVATE KEY") is accepted.
- **Default creator-only ACL** (`SecAccessCreate(..., nil, ...)` without opening the ACLs)
  works for the binary that created the item. After a rebuild and ad-hoc re-sign, the first
  signature blocks on an authorization prompt (the run was killed by the timeout). This is the
  failure the spec predicted.

## Gotchas for Task 2

- All of the SecKeychain / SecAccess / SecACL APIs are deprecated since 10.10. Each call site
  produces a deprecation warning, but they work on macOS 26. Keep them in one file.
- `SecKeychainCreate` fails if the file already exists (errSecDuplicateKeychain). Branch on
  existence: create and import on the first run, open and unlock afterwards. If the password
  file is lost while the keychain remains, delete both and regenerate (this means re-pairing).
- The created `bounce.keychain-db` is mode **0644** (umask). It is still protected by the 0700
  directory and its password, but `chmod 0600` it after creating it (verified: it still opens, unlocks and signs after chmod). securityd also leaves a
  zero-byte lock file (`.fl<hex>`) in the same directory. Expect it and do not treat it as junk
  to delete while running.
- The private keychain is **not** added to the search list, and you should not add it.
  `SecItemCopyMatching` will not find its items unless you pass `kSecMatchSearchList: [kc]` or
  `kSecUseKeychain`. `SecIdentityCreateWithCertificate(kc, ...)` with the explicit keychain is
  all you need.
- The any-app ACL as implemented also opens ExportClear/ExportWrapped (they share one ACL
  entry with Sign). The real protection is the 0600 password file, which is the same trust
  level as the spec's "key in a 0600 file". If you want to narrow it, split the ACL; this was
  not tested.
- With TLS 1.3, `openssl s_client` sends its client certificate after the server's Finished
  message. If the client closes stdin at once (`echo |`), the server sees -9816 "closed with
  no notification" before `.ready`. Keep the client open for a moment (`sleep 2 |`) when
  testing.
- The ad-hoc signing identifier comes from the file name, so the CDHash differs per path as
  well as per build. Both kinds of change were tested and loaded silently.
- CryptoKit `P256.Signing.PrivateKey(pemRepresentation:)` accepts OpenSSL's PKCS#8 PEM. For
  generation in-app, use `P256.Signing.PrivateKey()` and `x963Representation` to build SEC1
  as shown above.

## Method B notes (fallback / alternative, macOS 15+)

`SecPKCS12Import(p12, [kSecImportExportPassphrase: "...", kSecImportToMemoryOnly: true], &items)`
returns `items[0][kSecImportItemIdentity]`. That identity signed and served both TLS versions
with no keychain involvement. Using it in Bounce needs code that writes a PKCS#12 (PFX with
PBES2 and a MAC) from the key and cert, and that code does not exist yet. It would also leave
macOS 13–14 on method A anyway. **Recommendation: implement method A only.**
