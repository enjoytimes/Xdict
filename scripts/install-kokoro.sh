#!/bin/zsh
# Installs Kokoro's voices for Dict's speaker on this Mac, into ~/Library/Application Support/Dict/Kokoro (about
# 600 MB, Python included, nothing outside that folder). Dict runs it from 设置 › 朗读 › 下载: build.sh puts it, with
# kokoro-server.py, in Dict.app/Contents/Resources. It needs nothing installed first: uv, which builds the Python
# environment, is the pinned release below (checked) unless one is on the PATH. Dict follows its "step" and
# "download" lines. Run again to update; --remove takes it away.
set -euo pipefail
cd "$(dirname "$0")"
# Dict says where (KOKORO_DIR, its own KokoroSpeech folder); by hand it is the usual place.
DEST="${KOKORO_DIR:-$HOME/Library/Application Support/Dict/Kokoro}"
if [[ "${1:-}" == "--remove" ]]; then
  rm -rf "$DEST"
  echo "Removed $DEST"
  exit 0
fi
# ONNX Runtime has no Intel Mac build at this version (sysctl, not uname: a Rosetta shell says x86_64).
if [[ "$(/usr/sbin/sysctl -in hw.optional.arm64)" != "1" ]]; then
  echo "error: Kokoro needs a Mac with Apple silicon" >&2
  exit 1
fi
STEPS=5
step() { echo "step $1/$STEPS: $2"; }
# curl's bar only for a person watching; Dict watches the file grow instead.
[[ -t 2 ]] && PROGRESS=--progress-bar || PROGRESS=--silent
# Downloads $2 to $3, unless it is there already, checked against the SHA-256 $1; $4 is its size, for Dict.
fetch() {
  local sum=$1 url=$2 file=$3 size=$4
  if [[ "$(shasum -a 256 "$file" 2>/dev/null | cut -d' ' -f1)" != "$sum" ]]; then
    echo "download $size $file.part"
    curl -fL $PROGRESS --show-error -o "$file.part" "$url"
    [[ "$(shasum -a 256 "$file.part" | cut -d' ' -f1)" == "$sum" ]] || { echo "error: ${file:t} is not the expected file" >&2; exit 1; }
    mv "$file.part" "$file"
  fi
}
mkdir -p "$DEST"
# uv and its cache, gone once installed.
WORK="$DEST/.install"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK"

step 1 "uv"
UV="$(command -v uv || true)"
if [[ -z "$UV" ]]; then
  UV_VERSION=0.11.28
  fetch 33540eb7c883ab857eff79bd5ac2aa31fe27b595abecb4a9c003a2c998447232 \
    "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-aarch64-apple-darwin.tar.gz" "$WORK/uv.tar.gz" 22568053
  tar -xzf "$WORK/uv.tar.gz" -C "$WORK"
  UV="$WORK/uv-aarch64-apple-darwin/uv"
fi
export UV_CACHE_DIR="${UV_CACHE_DIR:-$WORK/cache}"
# Python is uv's own, kept here: removing the folder removes it, and a Python installed elsewhere can't be taken away
# from under the voice.
export UV_PYTHON_INSTALL_DIR="${UV_PYTHON_INSTALL_DIR:-$DEST/python}"

step 2 "Python environment"
"$UV" venv --quiet --allow-existing --managed-python --python 3.12 "$DEST/venv"
# One phonemizer: kokoro-onnx asks for phonemizer itself; the fork an earlier install added wrote the same files.
"$UV" pip uninstall --quiet --python "$DEST/venv/bin/python" phonemizer-fork 2>/dev/null || true
"$UV" pip install --quiet --python "$DEST/venv/bin/python" --reinstall-package phonemizer kokoro-onnx==0.6.1 phonemizer==3.4.0 \
  espeakng-loader==0.2.4 soundfile==0.14.0 onnxruntime==1.31.0 numpy==2.5.4
# espeak won't take its data from a path as long as the one inside the virtual environment.
rsync -a --delete "$("$DEST/venv/bin/python" -c 'import espeakng_loader; print(espeakng_loader.get_data_path())')/" "$DEST/espeak-ng-data/"

MODELS=https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0
step 3 "model"
fetch 7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5 "$MODELS/kokoro-v1.0.onnx" "$DEST/kokoro-v1.0.onnx" 325532387
step 4 "voices"
fetch bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d "$MODELS/voices-v1.0.bin" "$DEST/voices-v1.0.bin" 28214398

step 5 "test"
# server.py goes in last: with it the folder counts as installed (KokoroSpeech.isInstalled), so only once a sentence
# has been read.
if echo '{"id": 1, "text": "Ready."}' | "$DEST/venv/bin/python" kokoro-server.py "$DEST" 2>/dev/null | grep -q '"wav"'; then
  cp kokoro-server.py "$DEST/server.py"
  echo "Installed Kokoro to $DEST"
else
  echo "error: Kokoro was installed but could not read a test sentence" >&2
  exit 1
fi
