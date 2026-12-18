# Offline Blackwell (`sm_120`) Build & Serve Layer

This `custom/offline-5090` branch adds a self-contained, zero-network build and serving workflow on top of `Niko1221/Strata` **without modifying any upstream files**.

## Design Goals

- **Zero upstream file edits:** Leaving `engine/` and `terminal/` untouched makes rebasing onto new upstream release tags (`v0.2.35+`) fast and conflict-free.
- **Zero phone-home / zero runtime downloads:** Bypasses `app/`, `setup.sh`, `terminal/setup.py`, and `terminal/strata_control/` (auto-updater, GitHub binary downloads, HuggingFace model fetches).
- **100% offline source builds:** Upstream release builds of `engine/` (`STRATA_BUILD_TESTS=OFF`) link no `ggml` and perform no `FetchContent` downloads, and `terminal/tools/vision/` (`strata-vision`) compiles Strata's self-contained CUDA vision tower (`strata_vit_own`) offline.
- **Offline serving:** `offline/serve-offline.sh` runs `terminal/serve/server.py` directly with `--engine strata --offline` (disabling remote image URL fetches, MCP subprocesses, and `before_load` commands) plus full offline environment variables (`HF_HUB_OFFLINE=1`, `TRANSFORMERS_OFFLINE=1`, `STRATA_OFFLINE=1`, `STRATA_NO_PRESET=1`, etc.).

## Prerequisites (Linux x86_64 + RTX 5090)

- CUDA 13.x toolkit (`nvcc` on `PATH`) and NVIDIA driver `>= 580.65`
- `cmake >= 3.24`, `ninja`, C++20 compiler (`g++`)
- Python 3 (for `terminal/serve/server.py` — install minimal runtime deps from `terminal/requirements.txt` into a local venv; `zstandard` is needed for offline `.strata` conversion)

## Build (`strata` + GPU `strata-vision`)

```bash
offline/build-sm120.sh
```

Outputs land in `dist/sm120/`:
- `dist/sm120/strata` — main CUDA 13 `sm_120` inference engine
- `dist/sm120/strata-vision` — CUDA 13 `sm_120` GPU vision encoder
- `dist/sm120/BUILD.json` — upstream-compatible build metadata (`version`, `archs`, `vision_archs`, `cuda`, `kqp_fix`, optional `verify_max_t`)
- `dist/sm120/BUILD-INFO.json` — human-readable build stamp including git rev and UTC timestamp

Optional environment overrides:
- `CUDA_ARCHS=120` (default `120`; semicolon- or comma-separated list for multi-arch builds)
- `PORTABLE=1` (build AVX2 portable binaries instead of native host CPU flags)
- `BUILD_VISION=0` (skip building `strata-vision`)
- `OUT_DIR=/opt/strata/bin` (custom output directory)
- `STRATA_CMAKE_EXTRA="..."` (extra CMake flags passed to `engine/`, e.g. `-DSTRATA_WINDOW_MAX_T=128`)

## Configure & Serve Offline

See `offline/config.example.json` for complete, strict-JSON config profiles covering both:
1. **Qwen4 `.strata` Ultra packs on the single main `strata` engine (`profiles.qwen4_ultra_strata_main`)** — as of upstream `v0.2.32`/`v0.2.34`, CUDA builds ship only `strata` (no `strata-q4-lite`). Prepare a local `.strata` pack once offline using upstream's converters (`Q4S_ROT=0 python3 terminal/tools/qwen4_strata_to_gguf.py`, `iq_pack.py --compat-bf16`, `qwen4_strata_pack_fix.py --q4s`, plus optional `qwen4_mtp_strata_rt.py` and `qwen4_vision_strata_to_gguf.py`).
2. **Flash-Next GGUFs (`profiles.flash_next_gguf`)** — prepare once offline with `python3 terminal/tools/iq_pack.py --gguf <shard1.gguf> --out <pack>` to generate `native_experts.txt` and `tokenizer/vocab.json`.

Extract one profile into `/etc/strata/config.json`, adjust paths, and run:

```bash
offline/serve-offline.sh \
  --config /etc/strata/config.json \
  --host 127.0.0.1 \
  --port 8080
```

Important `server.py` notes:
- **`--port` must be passed on the CLI:** `terminal/serve/server.py` ignores `"port"` inside the JSON config (defaulting to `8095`).
- **`--ple-io ram` requires unlocked memlock:** On Linux under systemd, set `LimitMEMLOCK=infinity` (included in `offline/strata-offline.service.example`).
- **Vision elastic default:** On single-GPU Flash-Next configs without `--kv-grow` or `--batch`, `server.py` starts `strata-vision` on demand (`elastic: true`) unless `"elastic": false` is set under `"vision"`.

For production Linux deployments, copy and customize `offline/strata-offline.service.example` to `/etc/systemd/system/strata-offline.service`.

## Post-Rebase Offline Audit

After every upstream rebase, run:

```bash
offline/audit-offline.sh
```

This checks:
1. `bash -n` syntax and LF line endings on all `offline/*.sh` scripts.
2. Exact CMake flag parity between `offline/build-sm120.sh` and upstream `tools/packaging/build_cuda_linux.sh` (both `engine/` and `terminal/tools/vision/`).
3. Outbound network, update, telemetry, and CDN hooks in `terminal/serve/server.py`, `terminal/serve/server_parts/*.py`, and `terminal/serve/web/`, plus `--offline` enforcement integrity.
4. Strict JSON validity and `strata_control.offline.ensure_strictly_offline()` compliance of every profile in `offline/config.example.json`.

## Syncing & Rebasing onto Newer Upstream Releases

Keep `main` as an unmodified mirror of `upstream/main` and rebase `custom/offline-5090` onto the latest upstream tag:

```bash
git fetch upstream --tags
git checkout main
git merge --ff-only upstream/main
git push origin main

git checkout custom/offline-5090
git rebase v0.2.XX   # or upstream/main
offline/audit-offline.sh
git push --force-with-lease origin custom/offline-5090
```
