# Offline Blackwell (`sm_120`) Build & Serve Layer

This `custom/offline-5090` branch adds a self-contained, zero-network build and serving workflow on top of `Niko1221/Strata` **without modifying any upstream files**.

## Design Goals

- **Zero upstream file edits:** Leaving `engine/` and `terminal/` untouched makes rebasing onto new upstream release tags (`v0.2.35+`) fast and conflict-free.
- **Zero phone-home / zero runtime downloads:** Bypasses `app/`, `setup.sh`, `terminal/setup.py`, and `terminal/strata_control/` (auto-updater, GitHub binary downloads, HuggingFace model fetches).
- **100% offline source builds:** Upstream release builds of `engine/` (`STRATA_BUILD_TESTS=OFF`) link no `ggml` and perform no `FetchContent` downloads, and `terminal/tools/vision/` (`strata-vision`) compiles Strata's self-contained CUDA vision tower (`strata_vit_own`) offline.
- **Offline serving:** `offline/serve-offline.sh` runs `terminal/serve/server.py` directly with `--engine strata --offline` (disabling remote image URL fetches and MCP subprocesses) plus `HF_HUB_OFFLINE=1`.

## Prerequisites (Linux x86_64 + RTX 5090)

- CUDA 13.x toolkit (`nvcc` on `PATH`) and NVIDIA driver `>= 580.65`
- `cmake >= 3.24`, `ninja`, C++20 compiler (`g++`)
- Python 3 (for `terminal/serve/server.py` — install minimal runtime deps from `terminal/requirements.txt` into a local venv)

## Build (`strata` + GPU `strata-vision`)

```bash
offline/build-sm120.sh
```

Outputs land in `dist/sm120/`:
- `dist/sm120/strata` — main CUDA 13 `sm_120` inference engine
- `dist/sm120/strata-vision` — CUDA 13 `sm_120` GPU vision encoder
- `dist/sm120/BUILD-INFO.json` — engine version, git rev, CUDA version, and arch stamp

Optional environment overrides:
- `CUDA_ARCHS=120` (default `120`; semicolon-separated list for multi-arch builds)
- `PORTABLE=1` (build AVX2 portable binaries instead of native host CPU flags)
- `BUILD_VISION=0` (skip building `strata-vision`)
- `OUT_DIR=/opt/strata/bin` (custom output directory)
- `STRATA_CMAKE_EXTRA="..."` (extra CMake flags passed to `engine/`)

## Serve Offline

Point your JSON engine config (`exe` -> `dist/sm120/strata`, `vision.exe` -> `dist/sm120/strata-vision`, local model/pack paths) at `offline/serve-offline.sh`:

```bash
offline/serve-offline.sh \
  --config /opt/strata/config.json \
  --host 127.0.0.1 \
  --port 8080
```

## Syncing & Rebasing onto Newer Upstream Releases

Keep `main` as an unmodified mirror of `upstream/main` and rebase `custom/offline-5090` onto the latest upstream tag:

```bash
git fetch upstream --tags
git checkout main
git merge --ff-only upstream/main
git push origin main

git checkout custom/offline-5090
git rebase v0.2.XX   # or upstream/main
git push --force-with-lease origin custom/offline-5090
```
