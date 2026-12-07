#!/usr/bin/env bash
set -euo pipefail

cd /opt/strata

DATA_DIR="${DATA_DIR:-/data}"
MODEL_DIR="${DATA_DIR}/qwen4-gsq"
PACK_DIR="${DATA_DIR}/packs/qwen4-gsq-iq3xxs"
PORT="${PORT:-8080}"
INTERNAL_PORT="${INTERNAL_PORT:-18451}"
MODEL_REPO="${MODEL_REPO:-alesha-pro/Qwen4-35B-A3B-GSQ-RCO-Uncensored-GGUF}"
NGRAM_QUANT="${NGRAM_QUANT:-IQ4_NL}"
REASONING_EFFORT="${REASONING_EFFORT:-off}"
MAX_CONTEXT="${MAX_CONTEXT:-65536}"

mkdir -p "${MODEL_DIR}" "${DATA_DIR}/packs"

echo "[salad-strata] GPU check:"
nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv,noheader || true

RAW_SHARD="${MODEL_DIR}/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf"
TRUNK_GGUF="${MODEL_DIR}/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-trunk40.gguf"

if [[ "${NGRAM_QUANT}" == "Q8_0" ]]; then
  NGRAM_FILE="${MODEL_DIR}/ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf"
else
  NGRAM_FILE="${MODEL_DIR}/ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf"
fi

# 1. Download runtime assets + weights if not already packed on ephemeral disk
if [[ ! -f "${TRUNK_GGUF}" || ! -d "${PACK_DIR}/tokenizer" ]]; then
  echo "[salad-strata] Downloading GSQ-RCO-IQ3_XXS assets from ${MODEL_REPO}..."
  python3 - <<'PY'
import os
from huggingface_hub import hf_hub_download

repo = os.environ["MODEL_REPO"]
out = os.environ["DATA_DIR"] + "/qwen4-gsq"
ngram_quant = os.environ.get("NGRAM_QUANT", "IQ4_NL")

files = [
    "Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf",
    "qwen4-35b-a3b-cvec-nht.gguf",
    "dflash2-q4_0-sel4.pack",
    "expert-profile-40x256.bin",
    "configs/strata-qwen4-gsq-iq3xxs-1x3090-uncensored.json",
]

if ngram_quant != "Q8_0":
    files.append("ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf")

for f in files:
    print(f"[salad-strata] fetching {repo}/{f}", flush=True)
    hf_hub_download(repo_id=repo, filename=f, local_dir=out)

if ngram_quant == "Q8_0":
    print("[salad-strata] fetching ISTA-DASLab Q8_0 n-gram table (21.76 GB)...", flush=True)
    hf_hub_download(
        repo_id="ISTA-DASLab/Qwen4-35B-A3B-GSQ-RCO-GGUF",
        filename="ngram/Qwen4-35B-A3B-ngram-Q8_0.gguf",
        local_dir=out,
    )
PY

  echo "[salad-strata] Splitting trunk40 GGUF..."
  python3 terminal/tools/qwen4_split_gguf.py \
    --gguf "${RAW_SHARD}" \
    --out "${TRUNK_GGUF}"

  # Free 15.5 GB of ephemeral disk immediately after splitting
  rm -f "${RAW_SHARD}"

  echo "[salad-strata] Packing GSQ-RCO weights for Strata..."
  python3 terminal/tools/iq_pack.py \
    --gguf "${TRUNK_GGUF}" \
    --out "${PACK_DIR}" \
    --compat-bf16
else
  echo "[salad-strata] Found existing packed model in ${DATA_DIR}, skipping download/pack."
fi

# 2. Generate Salad-tuned Strata runtime config (text orchestrator, uncensored cvec ON, reasoning_effort=off)
RUNTIME_CFG="${DATA_DIR}/strata-salad-runtime.json"
python3 - <<PY
import json, os

src = "${MODEL_DIR}/configs/strata-qwen4-gsq-iq3xxs-1x3090-uncensored.json"
with open(src, "r", encoding="utf-8") as f:
    cfg = json.load(f)

data_dir = "${DATA_DIR}"
model_dir = "${MODEL_DIR}"
pack_dir = "${PACK_DIR}"
ngram_file = "${NGRAM_FILE}"
max_ctx = str(os.environ.get("MAX_CONTEXT", "65536"))
effort = os.environ.get("REASONING_EFFORT", "off")

# Rewrite relative paths to absolute paths under DATA_DIR and strip --vision for fast text orchestration
new_args = []
args = cfg.get("args", [])
i = 0
while i < len(args):
    a = args[i]
    if a == "--vision":
        i += 1
        continue
    if a == "--pack" and i + 1 < len(args):
        new_args += [a, pack_dir]; i += 2; continue
    if a == "--native" and i + 1 < len(args):
        new_args += [a, "${TRUNK_GGUF}"]; i += 2; continue
    if a == "--ple-gguf" and i + 1 < len(args):
        new_args += [a, ngram_file]; i += 2; continue
    if a == "--max-context" and i + 1 < len(args):
        new_args += [a, max_ctx]; i += 2; continue
    if a in ("--expert-profile", "--draft-model", "--control-vector-scaled") and i + 1 < len(args):
        val = args[i + 1]
        if val.startswith("qwen4-gsq/"):
            val = model_dir + "/" + val[len("qwen4-gsq/"):]
        new_args += [a, val]; i += 2; continue
    if a == "--mtp-draft-vocab" and i + 1 < len(args):
        new_args += [a, "/opt/strata/terminal/data/draft_vocab.bin"]; i += 2; continue
    new_args.append(a)
    i += 1

cfg["exe"] = "/opt/strata/build/strata"
cfg["args"] = new_args
cfg.pop("vision", None)
cfg["cwd"] = "/opt/strata"
cfg["tokenizer"] = f"{pack_dir}/tokenizer"
cfg["host"] = "127.0.0.1"
cfg["port"] = int("${INTERNAL_PORT}")
cfg["open_browser"] = False
cfg["reasoning_effort"] = effort
cfg["log"] = f"{data_dir}/strata.log"

with open("${RUNTIME_CFG}", "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2)

print("[salad-strata] Wrote runtime config:", "${RUNTIME_CFG}", flush=True)
PY

# 3. Bridge IPv6+IPv4 on PORT (required by SaladCloud Container Gateway) -> Strata on 127.0.0.1:INTERNAL_PORT
echo "[salad-strata] Starting dual-stack IPv6/IPv4 proxy [::]:${PORT} -> 127.0.0.1:${INTERNAL_PORT}"
socat "TCP6-LISTEN:${PORT},ipv6only=0,reuseaddr,fork" "TCP4:127.0.0.1:${INTERNAL_PORT}" &
SOCAT_PID=$!
trap 'kill ${SOCAT_PID} 2>/dev/null || true' EXIT

SERVER_FLAGS=(
  --engine strata
  --config "${RUNTIME_CFG}"
  --host 127.0.0.1
  --port "${INTERNAL_PORT}"
)

if [[ -n "${STRATA_API_KEY:-}" ]]; then
  SERVER_FLAGS+=(--api-key "${STRATA_API_KEY}")
else
  SERVER_FLAGS+=(--no-api-key)
fi

echo "[salad-strata] Launching Strata server (reasoning_effort=${REASONING_EFFORT}, max_context=${MAX_CONTEXT})..."
exec python3 terminal/serve/server.py "${SERVER_FLAGS[@]}"
