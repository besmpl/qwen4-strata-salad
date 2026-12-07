# Qwen4-35B-A3B GSQ-RCO-IQ3_XXS Uncensored (Strata) on SaladCloud

Deploys **`alesha-pro/Qwen4-35B-A3B-GSQ-RCO-Uncensored-GGUF`** (`GSQ-RCO-IQ3_XXS` + DFlash 2 + runtime `cvec-nht` uncensoring, zero weight edits) using **`alesha-pro/Strata`** compiled for **RTX 3090 (`sm_86`)** on **SaladCloud**.

## Orchestrator Defaults
- `REASONING_EFFORT=off` (fast non-thinking routing; override per request with `"reasoning_effort": "low"` / `"high"`)
- `MAX_CONTEXT=65536` (`int8` KV; up to `262144` fits on 24 GB VRAM)
- `NGRAM_QUANT=IQ4_NL` (11.52 GB in RAM; set `NGRAM_QUANT=Q8_0` + `MEMORY_MB=49152` for the 21.76 GB `Q8_0` Engram)
- Uncensored by default via runtime Gram-Schmidt control vector projection (`qwen4-35b-a3b-cvec-nht.gguf`)
- IPv6+IPv4 dual-stack listener on `:8080` for SaladCloud Container Gateway + `GET /health`

## Deploy to SaladCloud
```bash
export SALAD_API_KEY="salad_cloud_user_..."
chmod +x deploy-salad.sh
./deploy-salad.sh
```

## Query Example
```bash
curl https://<your-salad-dns>/v1/chat/completions \
  -H "Salad-Api-Key: $SALAD_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "qwen4-35b-a3b-gsq-rco-uncensored",
    "messages": [{"role": "user", "content": "Decide next step from context..."}],
    "reasoning_effort": "off",
    "temperature": 0.7,
    "top_p": 0.8
  }'
```
