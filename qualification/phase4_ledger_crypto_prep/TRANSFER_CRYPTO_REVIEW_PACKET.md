# Independent Cryptographic Review Packet: Device-to-Device Transfer Groundwork

> **Status: NOT REVIEWED — DISABLED / OFFLINE ONLY.**
> **Policy decision:** Prefer an **established, independently reviewed cryptographic protocol** over custom encryption. Treat `qualification/phase4_bootstrap/SecureTransferProtocol.swift` (custom v2 commitment-based SAS state machine) as an **experimental offline state-machine testbed only — do NOT ship or wire it to any live transport**.

## Scope Under Review
- Experimental prototype (not for production): `qualification/phase4_bootstrap/SecureTransferProtocol.swift` (PR #32, commit `f19bdae`, protocol version `2`).
- Related at-rest format: Claude's `qualification/phase4/UpdateExport.swift` (PR #33, `CTNMEXP` v1 encrypted backup file format — PBKDF2-HMAC-SHA256 600k–10M rounds, 32-byte salt, 1 MiB AES-256-GCM chunks).

## Recommended Standard Protocol Direction (Replace Custom v2 Before Live Use)
Instead of hardening or shipping a custom handshake/framing protocol, future device-to-device transfer should use an **established, independently reviewed protocol** with audited platform or library implementations:

| Option | When to Use | Why Preferred Over Custom v2 | Remaining Review Needs |
|---|---|---|---|
| **1. TLS 1.3 with pinned ephemeral/device certificates (via OS `Network.framework` / `NWProtocolTLS`), paired via QR code / out-of-band SHA-256 fingerprint** *(Recommended default)* | Camera-assisted or copy-paste pairing between two user devices on local LAN / Wi-Fi Direct | Standard, widely audited handshake & record layer; built-in forward secrecy, constant-time primitives, replay/reordering protection, CSPRNG, streaming record framing, and OS security patches | Certificate pinning lifecycle, local-network permissions, pairing UX, and post-receipt verification (`UpdateTrust` / `UpdateBackup`) |
| **2. Audited SPAKE2+ (RFC 9383) or CPace PAKE + TLS 1.3 / Noise** *(Fallback if no QR/camera)* | User enters a short pairing code manually without a camera | Standardized, formally analyzed PAKE resisting offline dictionary/key-substitution attacks (unlike ad-hoc SAS code) | Select and pin an audited, permissively licensed library; audit Swift bindings and persistent rate limiting |
| **3. Noise Protocol Framework (`Noise_XX` / `Noise_IK`) via audited library** *(Alternative for custom peer framing)* | Only if platform TLS 1.3 cannot express the chosen transport | Formal security proofs and cross-language test vectors | Library audit/pinning, streaming framing, and key-rotation lifecycle |

- **Payload layer reuse:** Carry already-signed `UpdateManifest` / `UpdatePackage` artifacts or Claude's `CTNMEXP` v1 encrypted backup files (PR #33) *inside* the standard encrypted transport rather than inventing a second encryption format.
- **Keep #34 isolated:** Do not integrate or enable any transfer code until PR #32 passes native CI, Phase 3 is accepted, and an independent reviewer signs off on the chosen standard protocol + transport threat model.

## Intended Purpose & Non-Goals
- **Allowed future payloads:** `.signedReleaseManifest`, `.verifiedAppPackage`, `.encryptedBackupBundle` (e.g., `CTNMEXP` v1), `.nonSecretAppConfig`.
- **Explicitly forbidden:** Apple Account credentials, 2FA codes, Anisette `adi.pb`/GS tokens, signing private keys, pairing records/private keys.
- **Not a replacement for release signing or backup encryption:** Receivers must still run `UpdateTrust`/`UpdatePackage.inspect` or `UpdateBackup.verify` after receipt.

## Threat Model
1. Active network attacker (MitM) attempting key substitution, downgrade, reflection, or chunk tampering/injection.
2. Adaptive key-search attacker trying to choose an ephemeral key after seeing the peer's public key to collide a 6-digit SAS.
3. Replay, reordering, duplication, truncation, or cross-session splicing of chunk frames.
4. Malformed or adversarial timestamps (`distantPast`/`distantFuture`/`NaN`/infinity) or excessive session lifetime.
5. Secret smuggling (forbidden payload disguised under an allowed `TransferPayloadKind`).
6. Brute-force / repeated SAS guessing across process restarts.
7. Passive observer inspecting cleartext handshake metadata (`kind`, `totalBytes`, `payloadSHA256`).
8. Memory exhaustion (experimental 16 MiB in-memory framing cap) or key material lingering after session end.

## Current Experimental Prototype Summary (v2 — Reference Only, Do Not Ship)
1. **Round 1 (Sender → Receiver):** `TransferOffer(header, senderKeyCommitment)` where
   `senderKeyCommitment = SHA256("Continuum Commitment v2\n" || sessionID || senderNonce(32B) || senderPubKey(32B))`.
2. **Round 2 (Receiver → Sender):** `TransferResponse(sessionID, receiverPubKey(32B), receiverNonce(32B))`.
3. **Round 3 (Sender → Receiver):** `TransferReveal(sessionID, senderPubKey(32B), senderNonce(32B))`. Receiver verifies commitment **before** computing X25519 shared secret.
4. **Transcript & KDF:**
   `transcript = SHA256("Continuum P2P Transfer v2\n" || sessionID || kind || totalBytes || totalChunks || payloadSHA256 || createdAtEpochSeconds || expiresAtEpochSeconds || commitment || senderNonce || receiverNonce || senderPubKey || receiverPubKey)`.
   `HKDF<SHA256>(ikm: sharedSecret, salt: transcript, info: ...)` derives distinct keys for `s2r`, `r2s`, `confirm-s2r`, `confirm-r2s`, and 4-byte `sas` (`% 1_000_000`).
5. **Bilateral confirmation:** Each peer displays the 6-digit SAS, collects explicit user confirmation, emits `TransferPeerConfirmation(sessionID, direction, HMAC-SHA256(confirmKey, "Continuum Confirm v2\n" || direction || sas || transcript))`, and refuses `sealChunks`/`openChunk` until **both** local confirmation and peer confirmation MAC succeed.
6. **Chunk framing:** `AES-256-GCM` with 96-bit big-endian monotonic chunk counter nonce and AAD binding `v2|sessionID|kind|createdAt|expiresAt|chunkIndex|totalChunks|isFinal`, strict `expectedChunkIndex` progression, and final SHA-256 check.

## Known Open Findings in the Experimental v2 Prototype (Why It Should Be Replaced)
1. **Comparison timing (`SecureTransferProtocol.swift`, `acceptPeerConfirmation`):** Uses `confirmation.mac == expectedMAC` (`Data.==`), which is not guaranteed constant-time on all platforms. Replace with a constant-time byte comparison helper (or `CryptoKit` `HMAC.isValidAuthenticationCode`).
2. **Rate limiter durability (`TransferRateLimiter`):** Currently in-memory only; killing and relaunching the app resets the failure counter. Must be persisted atomically if brute-force lockout across restarts is required.
3. **Cleartext handshake metadata (`TransferOffer.header`):** `kind`, `totalBytes`, and `payloadSHA256` are visible to passive observers before encryption. Decide whether to encrypt metadata inside Round 4 (post-confirmation) before sealing payload chunks.
4. **CSPRNG explicitness (`randomBytes`):** Uses `UInt8.random(in: 0...255)`. Explicitly confirm `SystemRandomNumberGenerator` vs calling `SecRandomCopyBytes` (Darwin) / `getrandom` (Linux).
5. **Timestamp precision & clock skew:** `Int64(raw.rounded(.down))` truncates sub-second precision, and both peers require synchronized clocks within the 5-minute window. Confirm handling of skewed offline devices.
6. **Swift ARC / CoW zeroization:** Clearing `Data` references (`receivedBuffer = Data()`, `localNonce = Data()`) does not cryptographically wipe freed heap pages. Evaluate whether sensitive buffers should be wiped in-place or kept out of Swift `Data` copies.
7. **Streaming vs in-memory framing:** `16 MiB` experimental cap holds the full payload in memory on both ends; larger Continuum IPAs / `CTNMEXP` backups require disk-backed streaming with bounded per-chunk memory and `UpdateFile` durability.
8. **Protocol choice:** **Recommended resolution:** replace this custom v2 message schedule with **TLS 1.3 + pinned certificates (via `Network.framework`)** or an audited **SPAKE2+ (RFC 9383) / CPace / Noise** library rather than maintaining custom cryptography.

## Exit Criteria Before Enabling Any Live Transport
- [ ] Standard protocol chosen (recommended: TLS 1.3 with out-of-band certificate pinning; optional audited RFC 9383 SPAKE2+ if camera-free short code is needed) — custom v2 retired from production path.
- [ ] Independent cryptographic review completed with **zero** open High or Medium findings.
- [ ] Durable failure rate limiting and streaming/disk-backed framing implemented for large IPA / `CTNMEXP` payloads.
- [ ] Cross-language test vectors generated and verified against a second independent implementation (e.g., Python, matching PR #33's `UpdateExportTests` pattern).
- [ ] Separate transport-layer threat model reviewed (LAN/Wi-Fi Direct/Multipeer discovery, permissions, backgrounding, cancellation, partial-file cleanup).
- [ ] Explicit owner/coordinator authorization before adding any network/transport code.
