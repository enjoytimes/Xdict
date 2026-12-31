"""Kokoro's voices, read on the Mac when Edge can't (KokoroSpeech.swift). Dict runs the copy in its app, pointing it at
the folder scripts/install-kokoro.sh filled (the first argument; this file's own folder without one), and keeps it
while it is being used.

One request per line on stdin, {"id": 1, "text": "...", "speed": 1.0, "voice": "af_bella"}; one answer per line on
stdout, {"id": 1, "wav": "<base64>"} or {"id": 1, "error": "..."}. {"ready": true} once the model is loaded. Ends
with its input.
"""
import base64
import io
import json
import os
import sys

HERE = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))
# Bella, as in the sample the reader first chose (试听 7); the speed is the reader's, 1 being that sample's.
DEFAULT_VOICE = "af_bella"


def accent(voice):
    """Kokoro's British voices (bf_, bm_) read British English; the rest American."""
    return "en-gb" if voice.startswith("b") else "en-us"


def main():
    import espeakng_loader
    import soundfile
    from kokoro_onnx import Kokoro
    from kokoro_onnx.config import EspeakConfig

    # espeak's own data path inside the virtual environment is too long for it; install-kokoro.sh copies it here.
    espeak = EspeakConfig(lib_path=espeakng_loader.get_library_path(), data_path=os.path.join(HERE, "espeak-ng-data"))
    kokoro = Kokoro(os.path.join(HERE, "kokoro-v1.0.onnx"), os.path.join(HERE, "voices-v1.0.bin"), espeak_config=espeak)
    print(json.dumps({"ready": True}), flush=True)
    for line in sys.stdin:
        request = None
        try:
            request = json.loads(line)
            speed = min(max(float(request.get("speed", 1.0)), 0.5), 2.0)
            voice = str(request.get("voice") or DEFAULT_VOICE)
            samples, rate = kokoro.create(str(request["text"]), voice=voice, speed=speed, lang=accent(voice))
            wav = io.BytesIO()
            soundfile.write(wav, samples, rate, format="WAV", subtype="PCM_16")
            reply = {"id": request.get("id"), "wav": base64.b64encode(wav.getvalue()).decode()}
        except Exception as error:  # one bad sentence must not end the voice
            reply = {"id": request.get("id") if isinstance(request, dict) else None, "error": str(error)[:300]}
        print(json.dumps(reply), flush=True)


if __name__ == "__main__":
    main()
