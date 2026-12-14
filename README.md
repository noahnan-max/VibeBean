<p align="center">
  <img src="docs/assets/vibebean-icon.png" width="128" height="128" alt="VibeBean App Icon" />
</p>

<h1 align="center">VibeBean</h1>

<p align="center">
  <strong>Local-first iOS companion &amp; agent bridge for the soundcore Work (D3200) clip-on recorder.</strong><br/>
  Turn hardware voice presses into offline transcripts, safe AI agent lookups, Feishu confirmation cards, and one-tap mobile task actions.
</p>

<p align="center">
  <a href="README.zh-CN.md">简体中文</a> ·
  <a href="ARCHITECTURE.md">Architecture</a> ·
  <a href="docs/v2-plan/MOBILE_API_V2.md">API v2 Contract</a> ·
  <a href="SECURITY.md">Security</a> ·
  <a href="LICENSE">MIT License</a>
</p>

---

## Why VibeBean

Clip-on voice recorders capture thoughts effortlessly, yet vendor apps lock audio in proprietary clouds and leave transcripts disconnected from your real task workflow. **VibeBean** pairs a quiet, obsidian-and-ceramic native iOS app with a private loopback Mac bridge so every button press on your recorder flows straight into your own AI assistant — **without cloud ASR, without silent high-risk mutations, and without engineering jargon in the UI**.

```mermaid
flowchart LR
    B["Hardware Recorder<br/>soundcore Work D3200"] -- "BLE (OpenBeanKit)" --> APP["VibeBean iOS App<br/>Now · Tasks · Recordings"]
    APP -- "HMAC-SHA256 Signed V1/V2 API" --> BR["Mac Bridge Server (:3196)<br/>Offline Whisper ASR · Risk Guard · WAL Projector"]
    BR -- "Read-Only WAL Snapshot" --> AG["Local Agent State<br/>Tasks · Follow-ups · Escalations"]
    BR -- "Signed Workbench / Voice Bridge" --> WF["Authoritative Task Actions<br/>&amp; Feishu Confirmation Cards"]
    BR -- "Loopback Token" --> DSK["Desktop Console<br/>One-Time QR Pairing &amp; Feed"]
```

---

## Core Capabilities

| Area | What You Get |
|---|---|
| **One-Tap Dual-Mode Switching** | Switch directly on the Home screen between **⚡ Control AI** (fast offline Whisper + AI agent lookup + interactive Feishu cards) and **🎙️ Feishu Minutes** (unlimited all-day recording). Destination & mode lock at recording start so mid-recording toggles never cross-route. |
| **Unlimited All-Day Feishu Minutes** | Resumable BLE `FrameSpool` transfer, disk-streaming Ogg Opus & SHA-256 verification (zero full-file RAM buffer), `2 MiB` background chunked V2 upload, lossless RFC 7845 Ogg Opus auto-splitting (`≤ 5.5h/part`, 0 lost samples), idempotent Feishu Drive/Minutes upload, and hardware highlight-mark preservation. |
| **Device-Sheet BLE Handover** | One-tap temporary Bluetooth release (`VibeBean` ↔ Official App) with persistent reconnect suppression, offline-file sync warning, and active-recording guardrails for firmware OTA or live subtitles. |
| **Effortless Hardware Capture** | Background BLE listener via `OpenBeanKit`, automatic encrypted audio sync, SHA-256 integrity checks, resilient two-stage upload outbox, and two-mode AI capture (`Command` vs `Note`). |
| **3-Tab Executive Mobile Workspace** | **Now** (live bean status, decision cards with 1-tap complete/park, bottom quick-dispatch bar), **Tasks** (unified agent tasks with progress stages, timelines, and authoritative actions), and **Recordings** (searchable transcripts & one-tap promotion to agent tasks). |
| **Authoritative Mobile Actions (P2)** | 10 version-locked task actions (`complete`, `ignore`, `reopen`, `park`, `resume`, `resolve`, `cancel_escalation`, `supplement`, `cancel_work`, `retry_work`), 5-second undo bar, full-transcript voice supplements, quick text/dictation dispatch, and one-tap note-to-agent promotion. |
| **Offline Speech Recognition** | Strictly local `faster-whisper` subprocess with VAD silence filtering, customizable hotword prompt, and digest-bound audio/transcript verification — audio never leaves your private host. |
| **Strict Safety Guardrails** | Zero-trust risk classifier blocks approvals, payments, external messages, file sharing, account changes, and destructive commands across voice, text dispatch, and note promotion. High-risk requests always require explicit confirmation in Feishu. |
| **One-Time QR Pairing** | 5-minute single-use pairing tickets with atomic exchange, scoped device grants (`read_work`, `dispatch_voice`, `operate_tasks`), mid-flight revocation checks, and cross-gateway cache fencing. |

---

## Repository Layout

```text
VibeBean/
├── ARCHITECTURE.md               # System topology & fail-closed design overview
├── bridge-server/                # Node.js 24 + SQLite WAL + Python offline ASR/projector
│   ├── src/                      # HTTP server, V1/V2 auth, risk guard, actions, dispatch, Feishu cards
│   ├── python/                   # Offline faster-whisper worker & read-only SQLite WAL projector
│   └── test/                     # 197 Node tests + 25 Python tests
├── ios-app/                      # Native SwiftUI iOS app + SwiftPM core library
│   ├── Sources/FrankBeanCore/    # HMAC signer, V2 API & Minutes clients, local cache, state machines, display mapper
│   ├── Sources/App/              # VibeBean SwiftUI UI, tactile design system, BLE manager, chunked uploader, AppIcon
│   ├── Tests/FrankBeanCoreTests/ # 123 Swift unit tests
│   ├── project.yml               # XcodeGen project specification
│   └── scripts/                  # Headless build & device install scripts
└── docs/v2-plan/                 # UX blueprint, data governance, frozen API v2 contract, HTML prototype
```

---

## Quick Start

### 1. Run Bridge Server Checks & Tests

Requires **Node.js 22/24+** (built-in `node:sqlite`), **Python 3.9+**, and **FFmpeg / ffprobe** (for the offline audio integration test).

```bash
cd bridge-server
node --run check
node --run test
python3 -m unittest discover -s test -p "test_*.py" -v
```

See [bridge-server/README.md](bridge-server/README.md) for full configuration options (`bridge.json`), offline `faster-whisper` setup, and dry-run mode.

### 2. Build & Test the iOS App

VibeBean depends on [`OpenBeanKit`](https://github.com/imraywang/openbean) (Apache-2.0) as a local sibling package:

```bash
# Clone OpenBean into the repository root (ignored by git)
git clone https://github.com/imraywang/openbean.git openbean

# Run Swift core test suite (123 tests)
cd ios-app
swift test

# Generate the Xcode project (optional, requires xcodegen)
xcodegen generate

# Headless iOS build verification (no signing required)
xcodebuild -project FrankBean.xcodeproj -scheme FrankBean \
  -configuration Debug -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

To install onto your own iPhone with your Apple Developer Team:

```bash
DEVICE_ID=<your-iphone-udid> DEVELOPMENT_TEAM=<your-apple-team-id> \
  ios-app/scripts/install-ios.sh --launch
```

---

## Verification Status

All automated suites pass on the clean-room release snapshot:

- **Bridge Server (Node.js)**: `197 / 197` passing
- **Offline ASR & SQLite WAL Projector (Python)**: `25 / 25` passing
- **iOS Core (SwiftPM)**: `123 / 123` passing
- **iOS App Build (`xcodebuild -configuration Release generic/platform=iOS`)**: `** BUILD SUCCEEDED **`

---

## License & Notices

Released under the [MIT License](LICENSE). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for `OpenBean` (Apache-2.0), `faster-whisper`, and hardware trademark attributions.
