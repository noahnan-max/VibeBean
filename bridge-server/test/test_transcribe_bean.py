import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
SPEC = importlib.util.spec_from_file_location("bean", HERE.parent / "python" / "transcribe_bean.py")
bean = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(bean)


def digest(data):
    return hashlib.sha256(data).hexdigest()


class WorkerTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix=".asr-test-", dir=HERE)
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.source = self.root / "input.ogg"
        self.audio = b"OggS-local-only"
        self.source.write_bytes(self.audio)
        self.source.chmod(0o600)
        self.request = dict(path=str(self.source), sha256=digest(self.audio), modelPath=str(self.root))

    def test_exact_input_shape_and_bounds(self):
        self.assertEqual(bean.parse_request(json.dumps(self.request).encode()), self.request)
        invalid = [None, [], {}, dict(self.request, path="relative.ogg"),
                   dict(self.request, sha256="no-digest"), dict(self.request, modelPath="relative"),
                   dict(self.request, callback="remote"), dict(self.request, initial_prompt="x" * 2049),
                   dict(self.request, initial_prompt=5), dict(self.request, path=None)]
        for value in invalid:
            with self.subTest(value=type(value)), self.assertRaisesRegex(ValueError, "BEAN_INVALID_INPUT"):
                bean.parse_request(json.dumps(value).encode())
        with self.assertRaisesRegex(ValueError, "BEAN_INVALID_INPUT"):
            bean.parse_request(b" " * (bean.MAX_REQUEST + 1))

    def test_audio_must_be_private_regular_ogg_under_size_limit(self):
        bean.verify_audio(self.source, digest(self.audio))
        link = self.root / "link.ogg"
        link.symlink_to(self.source)
        with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_FILE_REJECTED"):
            bean.verify_audio(link, digest(self.audio))
        self.source.chmod(0o644)
        with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_FILE_REJECTED"):
            bean.verify_audio(self.source, digest(self.audio))
        self.source.chmod(0o600)
        for data in (b"", b"not Ogg"):
            self.source.write_bytes(data)
            with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_FILE_REJECTED"):
                bean.verify_audio(self.source, digest(data))
        with self.source.open("wb") as stream:
            stream.write(b"OggS")
            stream.truncate(bean.MAX_AUDIO_BYTES + 1)
        with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_FILE_REJECTED"):
            bean.verify_audio(self.source, digest(self.audio))

    def test_wrong_input_sha_fails_before_decoding(self):
        with patch.object(bean, "probe_duration") as probe:
            with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_CHANGED"):
                bean.transcribe(dict(self.request, sha256=digest(b"different")))
            probe.assert_not_called()

    def run_stub(self, recognize, request=None):
        with patch.object(bean, "probe_duration", return_value=0.9565), \
                patch.object(bean, "decode"), patch.object(bean, "is_silent", return_value=False), \
                patch.object(bean, "recognize", side_effect=recognize):
            return bean.transcribe(request or self.request)

    def test_change_during_transcription_is_rejected(self):
        def change(*_args):
            self.source.write_bytes(b"OggS-after")
            return "同意", 700
        with self.assertRaisesRegex(ValueError, "BEAN_AUDIO_CHANGED"):
            self.run_stub(change)

    def test_default_and_custom_hotwords_and_digest_of_corrected_output(self):
        prompts = []

        def recognize(_wav, _model, prompt):
            prompts.append(prompt)
            return " 弗兰克，不要付款 200 元 ", 800
        first = self.run_stub(recognize)
        self.run_stub(recognize, dict(self.request, initial_prompt="行业词"))
        self.assertEqual(prompts, ["Frank, VibeBean, GTM, Roadmap, OKR, SKU", "行业词"])
        self.assertEqual(first["text"], "Frank，不要付款 200 元")
        self.assertEqual(first["transcriptSha256"], digest(first["text"].encode()))
        self.assertEqual(first["audioSha256"], self.request["sha256"])
        self.assertEqual(first["durationMs"], 957)
        self.assertEqual(bean.correct_hotwords("弗兰克林，先别发给客户"), "弗兰克林，先别发给客户")

    def test_short_speech_is_ignored(self):
        result = self.run_stub(lambda *_args: ("同意", 299))
        self.assertEqual(result["text"], "")
        self.assertEqual(result["transcriptSha256"], digest(b""))

    def test_model_required_locally_and_no_online_fallback(self):
        with self.assertRaisesRegex(ValueError, "BEAN_LOCAL_MODEL_UNAVAILABLE"):
            bean.check_model(self.root)
        seen = {}

        class Model:
            def __init__(self, path, **options):
                seen["model"] = (path, options)

            def transcribe(self, _path, **kwargs):
                seen["options"] = kwargs
                return [SimpleNamespace(text="不要", start=0, end=0.2, no_speech_prob=0.8),
                        SimpleNamespace(text="付款", start=0.2, end=1, no_speech_prob=0.1)], \
                    SimpleNamespace(duration_after_vad=0.6)

        with patch.dict(sys.modules, {"faster_whisper": SimpleNamespace(WhisperModel=Model)}), \
                patch.object(bean, "check_model"), patch.dict(bean.os.environ):
            for cores, threads in [(None, 4), (2, 4), (5, 5), (12, 6)]:
                with self.subTest(cores=cores), patch.object(bean.os, "cpu_count", return_value=cores):
                    text, speech = bean.recognize(self.source, self.root, "Frank")
                    self.assertEqual(seen["model"][1]["cpu_threads"], threads)
                    self.assertEqual(seen["options"]["language"], "zh")
            self.assertEqual(bean.os.environ["HF_HUB_OFFLINE"], "1")
        self.assertEqual((text, speech), ("不要付款", 600))
        self.assertTrue(seen["model"][1]["local_files_only"])
        self.assertTrue(seen["options"]["vad_filter"])
        self.assertEqual(seen["options"]["initial_prompt"], "Frank")
        self.assertFalse(seen["options"]["condition_on_previous_text"])

    def test_json_vocabulary_is_supported_but_a_vocabulary_and_all_model_files_are_required(self):
        model = self.root / "large-v3-turbo"
        model.mkdir()
        files = ("model.bin", "config.json", "tokenizer.json", "vocabulary.json")
        for name in files:
            (model / name).write_bytes(b"ok")
        bean.check_model(model)
        for name in files:
            with self.subTest(missing=name):
                (model / name).unlink()
                with self.assertRaisesRegex(ValueError, "BEAN_LOCAL_MODEL_UNAVAILABLE"):
                    bean.check_model(model)
                (model / name).write_bytes(b"ok")

    def test_check_model_accepts_hf_snapshot_blob_symlinks_and_rejects_escape(self):
        repo = self.root / "models--Systran--faster-whisper-base"
        blobs = repo / "blobs"
        snap = repo / "snapshots" / "rev1"
        blobs.mkdir(parents=True)
        snap.mkdir(parents=True)
        for name in ("model.bin", "config.json", "tokenizer.json", "vocabulary.txt"):
            blob = blobs / f"blob-{name}"
            blob.write_bytes(b"ok")
            (snap / name).symlink_to(Path("../../blobs") / blob.name)
        bean.check_model(snap)
        outside = self.root / "outside.bin"
        outside.write_bytes(b"escape")
        vocabulary = snap / "vocabulary.json"
        vocabulary.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "BEAN_LOCAL_MODEL_UNAVAILABLE"):
            bean.check_model(snap)
        vocabulary.unlink()
        (snap / "vocabulary.txt").unlink()
        (blobs / "json-vocab").write_bytes(b"{}")
        vocabulary.symlink_to("../../blobs/json-vocab")
        bean.check_model(snap)
        (snap / "model.bin").unlink()
        (snap / "model.bin").symlink_to(outside)
        with self.assertRaisesRegex(ValueError, "BEAN_LOCAL_MODEL_UNAVAILABLE"):
            bean.check_model(snap)


if __name__ == "__main__":
    unittest.main()
