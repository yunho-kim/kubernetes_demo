#!/usr/bin/env bash
# prepare.sh — set up the AutoSD APR adapter.
#
#   framework/tools/autosd/.venv/         CPython (PYTHON_VERSION in versions.env) + litellm and the
#                                         tree-sitter C/Go parsers, exactly requirements.lock
#   framework/tools/autosd/upstream/asd/  AutoSD (the authors' litellm port of its demo), extracted
#                                         from asd_litellm.zip — NOT public and NOT in this
#                                         repository: put the zip the authors sent at
#                                         framework/tools/autosd/upstream/asd_litellm.zip or pass
#                                         AUTOSD_ZIP=/path/to/asd_litellm.zip. Its files are checked
#                                         against the sha256 sums in versions.env.
#   framework/tools/autosd/bin/dlv        Delve (DLV_VERSION), a static binary built once in the
#                                         DLV_GO_IMAGE container, for the Go (Kubernetes) bugs'
#                                         debugger experiments (documented Docker exception: a
#                                         build container, like darjeeling's Kaskara image)
#
# At run time: an LLM endpoint (OPENAI_BASE_URL for an OpenAI-compatible server, or any litellm
# model name in ASD_MODEL / --model) and docker + the bug's buggy image (cvebench compile).
#
# Requirements: uv (or network to fetch the pinned one), docker, network.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/versions.env"
source "$HERE/../../lib/pyenv.sh"
UP="$HERE/upstream"
ZIP="${AUTOSD_ZIP:-$UP/asd_litellm.zip}"

# ---- upstream (from the zip the authors sent)
check() {   # <file> <sha256>
  [[ "$(sha256sum "$1" | cut -d' ' -f1)" == "$2" ]] || { echo "[x] $1: not the AutoSD file the adapter was written against (sha256 differs)" >&2; exit 1; }
}
if [[ ! -f "$UP/asd/demo.py" ]]; then
  [[ -f "$ZIP" ]] || { echo "[x] AutoSD source not found: put asd_litellm.zip (from the AutoSD authors) at $UP/asd_litellm.zip or set AUTOSD_ZIP" >&2; exit 1; }
  check "$ZIP" "$AUTOSD_ZIP_SHA256"
  echo "[+] extracting AutoSD from $ZIP"
  mkdir -p "$UP"
  python3 -I - "$ZIP" "$UP" <<'EOF'
import os, sys, zipfile
z = zipfile.ZipFile(sys.argv[1])
os.makedirs(os.path.join(sys.argv[2], "asd"), exist_ok=True)
for n in z.namelist():
    if n.startswith("asd_litellm/asd/") and not n.endswith("/"):
        assert ".." not in n.split("/"), n
        out = os.path.join(sys.argv[2], "asd", os.path.basename(n))
        with open(out, "wb") as fh:
            fh.write(z.read(n))
EOF
fi
check "$UP/asd/demo.py" "$AUTOSD_DEMO_SHA256"
check "$UP/asd/evaluator.py" "$AUTOSD_EVALUATOR_SHA256"
check "$UP/asd/zero_shot_detailed.txt" "$AUTOSD_TEMPLATE_SHA256"

# ---- venv
pyenv_ensure "$HERE"

# ---- Delve for the Go bugs
mkdir -p "$HERE/bin"
if [[ ! -x "$HERE/bin/dlv" ]] || ! "$HERE/bin/dlv" version 2>/dev/null | grep -q "Version: ${DLV_VERSION#v}"; then
  command -v docker >/dev/null || { echo "[x] docker not found" >&2; exit 1; }
  echo "[+] building dlv $DLV_VERSION (static) in $DLV_GO_IMAGE"
  docker run --rm -u "$(id -u):$(id -g)" -e HOME=/tmp -e GOPATH=/tmp/gopath -e GOCACHE=/tmp/gocache \
    -e CGO_ENABLED=0 -e GOBIN=/out -e GOTOOLCHAIN=local -v "$HERE/bin:/out" "$DLV_GO_IMAGE" \
    go install "$DLV_MODULE@$DLV_VERSION"
  "$HERE/bin/dlv" version | head -2
fi

# ---- upstream imports (no API call: litellm and the prompt builder only)
(cd "$UP/asd" && ASD_MODEL=selftest "$HERE/.venv/bin/python" -c \
  'import demo; assert hasattr(demo, "PromptBuilder") and hasattr(demo, "safe_query_model"); print("[+] upstream AutoSD imports")')
echo "[+] autosd ready: $HERE/.venv  (set OPENAI_BASE_URL [/ ASD_MODEL] before 'cvebench apr -t autosd')"
