#!/usr/bin/env bash
set -euo pipefail

SALAD_ORG="${SALAD_ORG:-insadembox}"
SALAD_PROJECT="${SALAD_PROJECT:-default}"
CONTAINER_NAME="${CONTAINER_NAME:-qwen4-gsq-strata}"
IMAGE="${IMAGE:-ghcr.io/besmpl/qwen4-strata-salad:latest}"
REPLICAS="${REPLICAS:-1}"
CPU="${CPU:-4}"
MEMORY_MB="${MEMORY_MB:-32768}"
STORAGE_BYTES="${STORAGE_BYTES:-85899345920}" # 80 GiB ephemeral disk
NGRAM_QUANT="${NGRAM_QUANT:-IQ4_NL}"          # IQ4_NL (11.5 GB) or Q8_0 (21.8 GB; bump MEMORY_MB=49152)
MAX_CONTEXT="${MAX_CONTEXT:-65536}"
REASONING_EFFORT="${REASONING_EFFORT:-off}"
GATEWAY_AUTH="${GATEWAY_AUTH:-true}"

if [[ -z "${SALAD_API_KEY:-}" ]]; then
  echo "Error: SALAD_API_KEY is not set." >&2
  exit 1
fi

API_BASE="https://api.salad.com/api/public/organizations/${SALAD_ORG}"

echo "[deploy] Fetching RTX 3090 GPU class ID for org '${SALAD_ORG}'..."
GPU_JSON="$(curl -fsS -H "Salad-Api-Key: ${SALAD_API_KEY}" "${API_BASE}/gpu-classes")"
GPU_3090_ID="$(printf '%s' "${GPU_JSON}" | python3 -c '
import sys, json
data = json.load(sys.stdin)
items = data.get("items", data) if isinstance(data, dict) else data
for x in items:
    name = str(x.get("name", ""))
    if "3090" in name and "Ti" not in name:
        print(x["id"])
        break
else:
    for x in items:
        if "3090" in str(x.get("name", "")):
            print(x["id"])
            break
')"

if [[ -z "${GPU_3090_ID}" ]]; then
  echo "Error: Could not find RTX 3090 GPU class in Salad org '${SALAD_ORG}'." >&2
  exit 1
fi
echo "[deploy] Found RTX 3090 GPU class: ${GPU_3090_ID}"

PAYLOAD="$(python3 - <<PY
import json, os

env = {
    "PORT": "8080",
    "NGRAM_QUANT": "${NGRAM_QUANT}",
    "MAX_CONTEXT": "${MAX_CONTEXT}",
    "REASONING_EFFORT": "${REASONING_EFFORT}",
}
if os.environ.get("STRATA_API_KEY"):
    env["STRATA_API_KEY"] = os.environ["STRATA_API_KEY"]

payload = {
    "name": "${CONTAINER_NAME}",
    "display_name": "Qwen4-35B-A3B GSQ-RCO Uncensored (Strata)",
    "container": {
        "image": "${IMAGE}",
        "resources": {
            "cpu": int("${CPU}"),
            "memory": int("${MEMORY_MB}"),
            "storage_amount": int("${STORAGE_BYTES}"),
            "gpu_classes": ["${GPU_3090_ID}"],
        },
        "priority": "high",
        "environment_variables": env,
    },
    "autostart_policy": True,
    "restart_policy": "always",
    "replicas": int("${REPLICAS}"),
    "networking": {
        "protocol": "http",
        "port": 8080,
        "auth": "${GATEWAY_AUTH}".lower() == "true",
        "load_balancer": "least_number_of_connections",
        "single_connection_limit": False,
        "client_request_timeout": 100000,
        "server_response_timeout": 100000,
    },
    "startup_probe": {
        "http": {
            "path": "/health",
            "port": 8080,
            "scheme": "http",
            "headers": [],
        },
        "initial_delay_seconds": 90,
        "period_seconds": 15,
        "timeout_seconds": 5,
        "success_threshold": 1,
        "failure_threshold": 40,  # up to ~11.5 min for cold download + pack + VRAM load
    },
    "readiness_probe": {
        "http": {
            "path": "/health",
            "port": 8080,
            "scheme": "http",
            "headers": [],
        },
        "initial_delay_seconds": 5,
        "period_seconds": 15,
        "timeout_seconds": 5,
        "success_threshold": 1,
        "failure_threshold": 3,
    },
}
print(json.dumps(payload))
PY
)"

CONTAINERS_URL="${API_BASE}/projects/${SALAD_PROJECT}/containers"
STATUS_CODE="$(curl -sS -o /tmp/salad_get.json -w "%{http_code}" \
  -H "Salad-Api-Key: ${SALAD_API_KEY}" \
  "${CONTAINERS_URL}/${CONTAINER_NAME}")"

if [[ "${STATUS_CODE}" == "200" ]]; then
  echo "[deploy] Container group '${CONTAINER_NAME}' exists — deleting and recreating with updated spec..."
  curl -fsS -X DELETE -H "Salad-Api-Key: ${SALAD_API_KEY}" "${CONTAINERS_URL}/${CONTAINER_NAME}" >/dev/null
  sleep 2
fi

echo "[deploy] Creating container group '${CONTAINER_NAME}' in ${SALAD_ORG}/${SALAD_PROJECT}..."
RESP="$(curl -sS -w "\n%{http_code}" -X POST \
  -H "Salad-Api-Key: ${SALAD_API_KEY}" \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  "${CONTAINERS_URL}")"

HTTP_CODE="$(printf '%s' "${RESP}" | tail -n 1)"
BODY="$(printf '%s' "${RESP}" | sed '$d')"

if [[ "${HTTP_CODE}" != "200" && "${HTTP_CODE}" != "201" ]]; then
  echo "[deploy] Failed (HTTP ${HTTP_CODE}):" >&2
  echo "${BODY}" >&2
  exit 1
fi

printf '%s' "${BODY}" | python3 -c '
import sys, json
d = json.load(sys.stdin)
dns = d.get("networking", {}).get("dns", "<pending>")
print("[deploy] SUCCESS!")
print("  Name:   ", d.get("name"))
print("  Status: ", d.get("current_state", {}).get("status"))
print("  URL:     https://" + dns)
print("  OpenAI:  https://" + dns + "/v1/chat/completions")
print("  Health:  https://" + dns + "/health")
'
