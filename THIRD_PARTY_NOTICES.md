# Third-Party Notices

VibeBean builds on or integrates with the following open-source projects and hardware protocols:

## OpenBean / OpenBeanKit

- Upstream repository: https://github.com/imraywang/openbean
- License: Apache License 2.0
- Role: Local Bluetooth LE protocol layer and decryption utilities for the soundcore Work (D3200) clip-on recorder. `openbean/` is intentionally excluded from this repository via `.gitignore`; clone it alongside `ios-app/` when building the iOS target (see [README.md](README.md)).

### Hardware Trademark Notice

This project is not affiliated with, endorsed by, or sponsored by Anker Innovations.
"soundcore" and "Anker" are trademarks of their respective owners and are referenced strictly to identify the compatible hardware device.

## faster-whisper

- Upstream repository: https://github.com/SYSTRAN/faster-whisper
- License: MIT License
- Role: Local offline CTranslate2 Whisper speech-to-text inference used by `bridge-server/python/transcribe_bean.py` (strictly offline with `local_files_only=True`).

## FFmpeg / ffprobe

- Upstream project: https://ffmpeg.org/
- Role: External CLI tools invoked locally by the bridge server to validate and decode Ogg Opus audio streams.
