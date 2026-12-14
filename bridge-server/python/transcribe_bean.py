"""One local Ogg file in, a digest-bound transcript out. No remote provider."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import wave

DEFAULT_PROMPT = "Frank, VibeBean, GTM, Roadmap, OKR, SKU"
MAX_AUDIO_BYTES = 10 * 1024 * 1024
MIN_SPEECH_MS = 300
MAX_REQUEST = 16384


def parse_request(raw):
    if len(raw) > MAX_REQUEST:
        raise ValueError("BEAN_INVALID_INPUT")
    request = json.loads(raw)
    required = {"path", "sha256", "modelPath"}
    if (not isinstance(request, dict) or not required.issubset(request)
            or set(request) - required - {"initial_prompt"}
            or not all(isinstance(v, str) and "\x00" not in v for v in request.values())
            or not re.fullmatch("[a-f0-9]{64}", request["sha256"])
            or not all(Path(request[k]).is_absolute() for k in ("path", "modelPath"))
            or len(request.get("initial_prompt", "").encode("utf-8")) > 2048):
        raise ValueError("BEAN_INVALID_INPUT")
    return request


def verify_audio(source, expected):
    try:
        if not stat.S_ISREG(source.lstat().st_mode):
            raise ValueError("BEAN_AUDIO_FILE_REJECTED")
        fd = os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise ValueError("BEAN_AUDIO_FILE_REJECTED") from None
    with os.fdopen(fd, "rb") as handle:
        info = os.fstat(handle.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.getuid()
                or info.st_mode & 0o077 or not 0 < info.st_size <= MAX_AUDIO_BYTES):
            raise ValueError("BEAN_AUDIO_FILE_REJECTED")
        payload = handle.read(MAX_AUDIO_BYTES + 1)
    if not payload.startswith(b"OggS") or len(payload) != info.st_size:
        raise ValueError("BEAN_AUDIO_FILE_REJECTED")
    if hashlib.sha256(payload).hexdigest() != expected:
        raise ValueError("BEAN_AUDIO_CHANGED")


def correct_hotwords(text):
    # Preserve names like 弗兰克林, and never rewrite negations, amounts or decisions.
    return re.sub(r"弗兰克(?!林|福)", "Frank", text.strip())


def check_model(model):
    if not model.is_dir() or model.is_symlink():
        raise ValueError("BEAN_LOCAL_MODEL_UNAVAILABLE")
    model_real = model.resolve(strict=True)
    # HuggingFace cache snapshots symlink model files into sibling ../../blobs/<hash>.
    allowed_roots = [model_real]
    if model_real.parent.name == "snapshots":
        for blobs_dir in (model_real.parent.parent / "blobs", model_real.parent.parent.parent / "blobs"):
            if blobs_dir.is_dir():
                allowed_roots.append(blobs_dir.resolve(strict=True))
    # Validate both formats when present, including broken or escaping links.
    vocabularies = [name for name in ("vocabulary.txt", "vocabulary.json")
                    if os.path.lexists(model / name)]
    if not vocabularies:
        raise ValueError("BEAN_LOCAL_MODEL_UNAVAILABLE")
    for name in ("model.bin", "config.json", "tokenizer.json", *vocabularies):
        entry = model / name
        try:
            target = entry.resolve(strict=True)
            info = target.stat()
        except (OSError, RuntimeError):
            raise ValueError("BEAN_LOCAL_MODEL_UNAVAILABLE") from None
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or not any(target.is_relative_to(root) for root in allowed_roots)):
            raise ValueError("BEAN_LOCAL_MODEL_UNAVAILABLE")


def probe_duration(source):
    result = subprocess.run([
        "/opt/homebrew/bin/ffprobe", "-v", "error", "-protocol_whitelist", "file",
        "-f", "ogg", "-show_entries", "format=duration", "-of", "json", str(source)
    ], capture_output=True, timeout=12, check=True)
    seconds = float(json.loads(result.stdout)["format"]["duration"])
    if not math.isfinite(seconds) or seconds <= 0:
        raise ValueError("BEAN_INVALID_DURATION")
    return seconds


def decode(source, output):
    subprocess.run([
        "/opt/homebrew/bin/ffmpeg", "-v", "error", "-xerror", "-nostdin",
        "-protocol_whitelist", "file", "-f", "ogg", "-i", str(source),
        "-map", "0:a:0", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "wav", "pipe:1"
    ], stdout=output, stderr=subprocess.DEVNULL, timeout=60, check=True)
    output.seek(0)


def is_silent(wav):
    # Reject digital silence before loading the model. Whisper VAD handles background noise.
    with wave.open(wav, "rb") as stream:
        # A piped WAV can have an unknown length in the header.
        chunk = stream.readframes(16000)
        if len(chunk) * 1000 < MIN_SPEECH_MS * stream.getframerate() * stream.getsampwidth():
            return True
        while chunk:
            if chunk.strip(b"\0"):
                return False
            chunk = stream.readframes(16000)
        return True


def recognize(wav, model, prompt):
    check_model(model)
    os.environ.update(HF_HUB_OFFLINE="1", TRANSFORMERS_OFFLINE="1")
    from faster_whisper import WhisperModel
    engine = WhisperModel(str(model), device="cpu", compute_type="int8",
                          cpu_threads=min(6, max(4, os.cpu_count() or 4)), local_files_only=True)
    segments, info = engine.transcribe(
        wav, language="zh", initial_prompt=prompt, beam_size=5, temperature=0,
        condition_on_previous_text=False, vad_filter=True,
    )
    segments = list(segments)
    # Keep the entire utterance, including possible leading negation.
    text = "".join(segment.text for segment in segments)
    voiced = sum(max(0, s.end - s.start) for s in segments if s.no_speech_prob < 0.65)
    return text, round(1000 * min(voiced, info.duration_after_vad))


def transcribe(request):
    source = Path(request["path"])
    digest = request["sha256"]
    verify_audio(source, digest)
    duration = probe_duration(source)
    text, speech_ms = "", 0
    # An unlinked file also disappears if the process is interrupted while decoding.
    with tempfile.TemporaryFile(dir=source.parent) as wav:
        decode(source, wav)
        if not is_silent(wav):
            wav.seek(0)
            text, speech_ms = recognize(wav, Path(request["modelPath"]),
                                        request.get("initial_prompt", DEFAULT_PROMPT))
    verify_audio(source, digest)
    if len(text) > 100000:
        raise ValueError("BEAN_TRANSCRIPT_LIMIT")
    text = correct_hotwords(text) if speech_ms >= MIN_SPEECH_MS else ""
    # Match JavaScript Math.round for positive half-milliseconds.
    return dict(text=text, speechMs=speech_ms, durationMs=math.floor(duration * 1000 + 0.5),
                audioSha256=digest, transcriptSha256=hashlib.sha256(text.encode("utf-8")).hexdigest(),
                engine="local-faster-whisper")


if __name__ == "__main__":
    try:
        os.umask(0o077)
        result = transcribe(parse_request(sys.stdin.buffer.read(MAX_REQUEST + 1)))
        print(json.dumps(result, ensure_ascii=False))
    except Exception as error:
        code = str(error) if isinstance(error, ValueError) and re.fullmatch(
            "BEAN_[A-Z_]+", str(error)) else "BEAN_ASR_FAILED"
        print(json.dumps({"error": code}))
        sys.exit(1)
