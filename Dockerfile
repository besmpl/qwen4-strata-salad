ARG CUDA_DEVEL=nvidia/cuda:12.8.2-devel-ubuntu24.04
ARG CUDA_RUNTIME=nvidia/cuda:12.8.2-runtime-ubuntu24.04

# ---- Stage 1: Build alesha-pro/Strata for RTX 3090 (Ampere sm_86, portable x86-64 AVX2) ----
FROM ${CUDA_DEVEL} AS builder

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PATH=/venv/bin:$PATH

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential ca-certificates git libgomp1 libatomic1 \
      python3 python3-pip python3-venv \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN git clone --depth 1 --branch main https://github.com/alesha-pro/Strata.git .

RUN python3 -m venv /venv \
    && /venv/bin/pip install --no-cache-dir -r terminal/requirements-build.txt

ARG CUDA_ARCHITECTURES="86-real;86-virtual"
RUN /venv/bin/cmake -S engine -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DSTRATA_ENABLE_CUDA=ON \
      -DSTRATA_BUILD_TESTS=OFF \
      -DSTRATA_BUILD_HY4=OFF \
      -DSTRATA_BUILD_INKLING=OFF \
      -DSTRATA_BUILD_LING32=OFF \
      -DSTRATA_PORTABLE=ON \
      -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCHITECTURES}" \
      -DSTRATA_GEOMETRY=q4_lite \
      -DSTRATA_WINDOW_MAX_T=64 \
    && /venv/bin/cmake --build build --target strata -j"$(nproc)" \
    && ls -lh build/strata \
    && ldd build/strata

# ---- Stage 2: Slim CUDA runtime image for SaladCloud ----
FROM ${CUDA_RUNTIME} AS runtime

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    HF_HUB_ENABLE_HF_TRANSFER=1 \
    PATH=/venv/bin:$PATH

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl libgomp1 libatomic1 python3 python3-pip python3-venv socat \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/strata

COPY --from=builder /src/build/strata /opt/strata/build/strata
COPY --from=builder /src/terminal /opt/strata/terminal

# Copy any shared libs built alongside strata (e.g. libstrata_kq.so if present)
RUN --mount=from=builder,source=/src/build,target=/tmp/b \
    find /tmp/b -maxdepth 1 -name '*.so*' -exec cp -a {} /opt/strata/build/ \; || true

RUN python3 -m venv /venv \
    && /venv/bin/pip install --no-cache-dir \
         -r /opt/strata/terminal/requirements.txt \
         "huggingface_hub[hf_transfer]"

COPY entrypoint.sh /opt/strata/entrypoint.sh
RUN chmod +x /opt/strata/entrypoint.sh

ENV PORT=8080 \
    INTERNAL_PORT=18451 \
    DATA_DIR=/data \
    LD_LIBRARY_PATH="/opt/strata/build:/usr/local/cuda/lib64" \
    MODEL_REPO="alesha-pro/Qwen4-35B-A3B-GSQ-RCO-Uncensored-GGUF" \
    NGRAM_QUANT="IQ4_NL" \
    REASONING_EFFORT="off" \
    MAX_CONTEXT="65536" \
    STRATA_ALLOWED_HOSTS="*" \
    CUDA_DEVICE_ORDER="PCI_BUS_ID" \
    CUDA_VISIBLE_DEVICES="0" \
    STRATA_NO_ARENA_THP="1" \
    STRATA_GDN_SPLIT="16" \
    STRATA_MOE_SH9="0"

EXPOSE 8080

ENTRYPOINT ["/opt/strata/entrypoint.sh"]
