# Security Policy

## Security Architecture & Invariants

VibeBean is engineered with a **fail-closed, local-first** security posture:

1. **Zero Cloud ASR / Private Audio**: Recordings captured from the hardware bean are decrypted on-device or on your private Mac bridge and transcribed strictly offline using a locally pinned `faster-whisper` model (`HF_HUB_OFFLINE=1`, `local_files_only=True`). Temporary audio files are stored with `0600` permissions and pruned automatically.
2. **Signed Device Requests**: Every mobile V1/V2 HTTP request is authenticated with HMAC-SHA256 over method, canonical path/query, timestamp, single-use persistent nonce, device ID, and SHA-256 body hash. Browser `Origin` headers and header/trailer smuggling are rejected before auth.
3. **One-Time QR Pairing**: Desktop pairing tickets expire in 5 minutes, are single-use, and store only salted hashes and derived key seeds in SQLite — raw secrets are never persisted in plaintext database rows or logs.
4. **Fail-Closed Read Projection**: The SQLite WAL projector runs in an isolated read-only subprocess with SQLite `set_authorizer` column whitelists, never modifies source databases, never invents `0` counts when a source is unavailable, and strips private IDs, tokens, and local filesystem paths before returning payloads.
5. **High-Risk Action Barrier & Idempotency**: Approval sign-offs, payments/transfers, external messaging, file sharing, account provisioning, and destructive actions are blocked across all voice, text dispatch, and promotion paths (`needs_confirmation`). Write mutations enforce per-family optimistic version locks (`expectedVersion`, `expectedTrackingVersion`, `expectedContentVersion`) and durable idempotency receipts (`action_receipts`).

## Reporting a Vulnerability

If you discover a security issue in VibeBean, please open a GitHub Security Advisory on `noahnan-max/VibeBean` or contact the maintainer privately before public disclosure. Do not include real tokens, private keys, or personal data in public issues.
