#!/usr/bin/env bash
# Post-rebase audit for the offline sm_120 build & serve layer.
#
# Re-run after every upstream tag rebase to verify:
#   1. All offline/*.sh pass `bash -n` and use LF line endings.
#   2. offline/build-sm120.sh CMake flags still match upstream tools/packaging/build_cuda_linux.sh
#      for both `engine/` and `terminal/tools/vision/`.
#   3. terminal/serve/server.py (and server_parts/*.py) have not introduced new outbound
#      network, auto-update, or telemetry hooks, and `--offline` guards remain intact.
#   4. terminal/serve/web/ has not introduced external CDN script/stylesheet/fetch calls.
#   5. offline/config.example.json is strict valid JSON and passes strata_control.offline checks.
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
PYTHON_BIN="${PYTHON_BIN:-}"
if [[ -z "$PYTHON_BIN" ]]; then
  for cand in python3 python; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c "import sys" >/dev/null 2>&1; then
      PYTHON_BIN="$cand"
      break
    fi
  done
  if [[ -z "$PYTHON_BIN" ]]; then
    echo "error: working python3/python not found on PATH" >&2
    exit 1
  fi
fi

PY_REPO_ROOT="$REPO_ROOT"
if command -v cygpath >/dev/null 2>&1 && "$PYTHON_BIN" -c "import os, sys; sys.exit(0 if os.name == 'nt' else 1)" 2>/dev/null; then
  PY_REPO_ROOT="$(cygpath -w "$REPO_ROOT")"
fi

echo "[audit] repo: $REPO_ROOT"

# 1. Shell syntax check (`bash -n`) on all offline/*.sh
sh_count=0
for f in "$REPO_ROOT"/offline/*.sh; do
  [[ -e "$f" ]] || continue
  bash -n "$f"
  sh_count=$((sh_count + 1))
done
if [[ "$sh_count" -eq 0 ]]; then
  echo "[FAIL] no offline/*.sh scripts found" >&2
  exit 1
fi
echo "[PASS] bash -n syntax check ($sh_count scripts)"

# 2-5. Deep structural audit in Python
"$PYTHON_BIN" - "$PY_REPO_ROOT" <<'PY'
from __future__ import annotations

import ast
import json
import pathlib
import re
import sys

repo = pathlib.Path(sys.argv[1]).resolve()
failures: list[str] = []


def ok(msg: str) -> None:
    print(f"[PASS] {msg}")


def fail(msg: str) -> None:
    print(f"[FAIL] {msg}", file=sys.stderr)
    failures.append(msg)


# ---------------------------------------------------------------------------
# 1b. LF line endings on offline/* files
# ---------------------------------------------------------------------------
crlf_files = []
for p in sorted((repo / "offline").iterdir()):
    if p.is_file() and b"\r\n" in p.read_bytes():
        crlf_files.append(p.name)
if crlf_files:
    fail(f"CRLF line endings found in offline/: {', '.join(crlf_files)}")
else:
    ok("LF line endings on all offline/ files")


# ---------------------------------------------------------------------------
# 2. CMake flag parity: offline/build-sm120.sh vs tools/packaging/build_cuda_linux.sh
# ---------------------------------------------------------------------------
def join_continuations(text: str) -> list[str]:
    """Join backslash-continued shell lines into logical commands."""
    out: list[str] = []
    buf = ""
    for raw in text.splitlines():
        stripped = raw.strip()
        if not buf and (not stripped or stripped.startswith("#")):
            continue
        if raw.rstrip().endswith("\\"):
            buf += " " + raw.rstrip()[:-1].strip()
        else:
            buf += " " + stripped
            out.append(buf.strip())
            buf = ""
    if buf:
        out.append(buf.strip())
    return out


def extract_cmake_defs(script_path: pathlib.Path, source_marker: str) -> dict[str, str]:
    cmds = join_continuations(script_path.read_text(encoding="utf-8"))
    matches = [
        c for c in cmds
        if c.startswith("cmake ") and " -S " in c and source_marker in c
    ]
    if len(matches) != 1:
        fail(f"{script_path.relative_to(repo)}: expected 1 cmake configure for {source_marker!r}, found {len(matches)}")
        return {}
    cmd = matches[0]
    defs: dict[str, str] = {}
    for m in re.finditer(r'-D([A-Za-z0-9_]+)=("[^"]*"|\'[^\']*\'|[^\s]+)', cmd):
        defs[m.group(1)] = m.group(2).strip('"\'')
    return defs


upstream_build = repo / "tools/packaging/build_cuda_linux.sh"
offline_build = repo / "offline/build-sm120.sh"

up_text = upstream_build.read_text(encoding="utf-8")
if not re.search(r"^\s*cuda13\).*sm60=OFF", up_text, re.M):
    fail("tools/packaging/build_cuda_linux.sh: cuda13 case no longer sets sm60=OFF")

# Engine CMake flags
up_eng = extract_cmake_defs(upstream_build, "-S engine ")
off_eng = extract_cmake_defs(offline_build, '/engine"')

# Intentional per-key overrides allowed for offline sm_120 single-arch native builds:
ENGINE_INTENTIONAL = {
    "STRATA_EXPERIMENTAL_SM60": ("$sm60", "OFF"),
    "STRATA_PORTABLE": ("ON", "$PORTABLE_FLAG"),
    "CMAKE_CUDA_ARCHITECTURES": ("${real};${last}-virtual", "$CMAKE_ARCH_ARG"),
}

if up_eng and off_eng:
    eng_ok = True
    for key in sorted(set(up_eng) | set(off_eng)):
        uv = up_eng.get(key)
        ov = off_eng.get(key)
        if uv is None:
            fail(f"engine CMake flag in offline/build-sm120.sh missing from upstream build_cuda_linux.sh: -D{key}={ov}")
            eng_ok = False
        elif ov is None:
            fail(f"upstream engine CMake flag missing from offline/build-sm120.sh: -D{key}={uv}")
            eng_ok = False
        elif uv != ov:
            if ENGINE_INTENTIONAL.get(key) != (uv, ov):
                fail(f"engine CMake flag mismatch for -D{key}: upstream={uv!r} vs offline={ov!r}")
                eng_ok = False
    if eng_ok:
        ok(f"engine CMake flags match upstream ({len(off_eng)} flags checked)")

# Vision CMake flags
up_vis = extract_cmake_defs(upstream_build, "-S terminal/tools/vision ")
off_vis = extract_cmake_defs(offline_build, '/terminal/tools/vision"')

VISION_INTENTIONAL = {
    "STRATA_PORTABLE": ("ON", "$PORTABLE_FLAG"),
    "CMAKE_CUDA_ARCHITECTURES": ("${real};${last}-virtual", "$CMAKE_ARCH_ARG"),
}

if up_vis and off_vis:
    vis_ok = True
    for key in sorted(set(up_vis) | set(off_vis)):
        uv = up_vis.get(key)
        ov = off_vis.get(key)
        if uv is None:
            fail(f"vision CMake flag in offline/build-sm120.sh missing from upstream build_cuda_linux.sh: -D{key}={ov}")
            vis_ok = False
        elif ov is None:
            fail(f"upstream vision CMake flag missing from offline/build-sm120.sh: -D{key}={uv}")
            vis_ok = False
        elif uv != ov:
            if VISION_INTENTIONAL.get(key) != (uv, ov):
                fail(f"vision CMake flag mismatch for -D{key}: upstream={uv!r} vs offline={ov!r}")
                vis_ok = False
    if vis_ok:
        ok(f"vision CMake flags match upstream ({len(off_vis)} flags checked)")


# ---------------------------------------------------------------------------
# 3. Outbound network / update / telemetry audit on terminal/serve/server.py
#    and terminal/serve/server_parts/*.py
# ---------------------------------------------------------------------------
FORBIDDEN_IMPORT_PREFIXES = (
    "requests",
    "httpx",
    "aiohttp",
    "urllib3",
    "websockets",
    "websocket",
    "ftplib",
    "smtplib",
    "xmlrpc",
    "huggingface_hub",
    "sentry_sdk",
    "posthog",
    "opentelemetry",
)
FORBIDDEN_CONTROL_SUBMODULES = (
    "update",
    "updater",
    "download",
    "downloader",
    "feed",
    "release_feed",
    "hub",
    "telemetry_upload",
    "phone_home",
)

# Exact reviewed allowlist of outbound-capable calls in serve/server.py:
#   (rel_path, enclosing_qualname, call_name)
ALLOWED_NETWORK_CALLS = {
    ("terminal/serve/server.py", "Vision.download", "urllib.request.urlopen"),
    ("terminal/serve/server.py", "Vision.download", "urllib.request.Request"),
    ("terminal/serve/server.py", "lan_addresses", "socket.socket"),
    ("terminal/serve/server.py", "lan_addresses", "s.connect"),
}


def dotted_name(node: ast.AST) -> str:
    parts: list[str] = []
    cur = node
    while isinstance(cur, ast.Attribute):
        parts.append(cur.attr)
        cur = cur.value
    if isinstance(cur, ast.Name):
        parts.append(cur.id)
    return ".".join(reversed(parts))


class NetworkVisitor(ast.NodeVisitor):
    def __init__(self, rel_path: str) -> None:
        self.rel_path = rel_path
        self.scope: list[str] = []
        self.unexpected_imports: list[str] = []
        self.unexpected_calls: list[str] = []
        self.unexpected_urls: list[str] = []
        self.saw_vision_urlopen = False
        self.saw_lan_udp_probe = False

    def _qual(self) -> str:
        return ".".join(self.scope) if self.scope else "<module>"

    def visit_ClassDef(self, node: ast.ClassDef) -> None:
        self.scope.append(node.name)
        self.generic_visit(node)
        self.scope.pop()

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        self.scope.append(node.name)
        self.generic_visit(node)
        self.scope.pop()

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_Import(self, node: ast.Import) -> None:
        for alias in node.names:
            name = alias.name
            if any(name == p or name.startswith(p + ".") for p in FORBIDDEN_IMPORT_PREFIXES):
                self.unexpected_imports.append(f"{self.rel_path}:{node.lineno} import {name}")

    def visit_ImportFrom(self, node: ast.ImportFrom) -> None:
        mod = node.module or ""
        if any(mod == p or mod.startswith(p + ".") for p in FORBIDDEN_IMPORT_PREFIXES):
            self.unexpected_imports.append(f"{self.rel_path}:{node.lineno} from {mod} import ...")
        if mod == "strata_control" or mod.startswith("strata_control."):
            sub = mod.split(".", 1)[1] if "." in mod else ""
            names = [a.name for a in node.names]
            for candidate in ([sub] if sub else []) + names:
                if any(candidate == bad or candidate.startswith(bad + "_") for bad in FORBIDDEN_CONTROL_SUBMODULES):
                    self.unexpected_imports.append(
                        f"{self.rel_path}:{node.lineno} from {mod} import {candidate}"
                    )

    def visit_Call(self, node: ast.Call) -> None:
        name = dotted_name(node.func)
        suspicious = (
            name.startswith("urllib.request.")
            or name.endswith(".urlopen")
            or name in ("urlopen", "urlretrieve", "HTTPConnection", "HTTPSConnection")
            or name.startswith("http.client.")
            or name in ("socket.create_connection", "create_connection")
            or name.endswith(".connect")
            or name.endswith(".connect_ex")
            or name == "socket.socket"
        )
        if suspicious:
            key = (self.rel_path, self._qual(), name)
            if key not in ALLOWED_NETWORK_CALLS:
                self.unexpected_calls.append(f"{self.rel_path}:{node.lineno} ({self._qual()}): {name}()")
            else:
                if key == ("terminal/serve/server.py", "Vision.download", "urllib.request.urlopen"):
                    self.saw_vision_urlopen = True
                elif key == ("terminal/serve/server.py", "lan_addresses", "s.connect"):
                    # Verify UDP route probe stays on RFC1918 10.255.255.255 (never a public IP)
                    if (
                        len(node.args) == 1
                        and isinstance(node.args[0], ast.Tuple)
                        and len(node.args[0].elts) == 2
                        and isinstance(node.args[0].elts[0], ast.Constant)
                        and node.args[0].elts[0].value == "10.255.255.255"
                    ):
                        self.saw_lan_udp_probe = True
                    else:
                        self.unexpected_calls.append(
                            f"{self.rel_path}:{node.lineno} (lan_addresses): unexpected s.connect target"
                        )
        self.generic_visit(node)


# Scan server.py and server_parts/*.py
serve_files = [repo / "terminal/serve/server.py"] + sorted((repo / "terminal/serve/server_parts").glob("*.py"))
net_ok = True
saw_vision_urlopen = False
saw_lan_udp_probe = False

# Non-docstring hardcoded external URLs allowed only for passive issue/example strings
ALLOWED_URL_PATTERNS = (
    r"^https?://(127\.0\.0\.1|localhost|\[::1\])",
    r"^https?://(chat|a)?\.?example\.com",
    r"^https?://github\.com/Niko1221/Strata(/issues)?",
)

for f in serve_files:
    rel = f.relative_to(repo).as_posix()
    src = f.read_text(encoding="utf-8")
    tree = ast.parse(src, filename=rel)
    v = NetworkVisitor(rel)
    v.visit(tree)
    saw_vision_urlopen = saw_vision_urlopen or v.saw_vision_urlopen
    saw_lan_udp_probe = saw_lan_udp_probe or v.saw_lan_udp_probe
    for item in v.unexpected_imports:
        fail(f"new network/update/telemetry import: {item}")
        net_ok = False
    for item in v.unexpected_calls:
        fail(f"new outbound network call: {item}")
        net_ok = False

    # Check string literals (excluding docstrings) for unexpected external URLs
    doc_nodes: set[int] = set()
    for n in ast.walk(tree):
        if isinstance(n, (ast.Module, ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
            if n.body and isinstance(n.body[0], ast.Expr) and isinstance(n.body[0].value, ast.Constant):
                doc_nodes.add(id(n.body[0].value))
    for n in ast.walk(tree):
        if isinstance(n, ast.Constant) and isinstance(n.value, str) and id(n) not in doc_nodes:
            for url in re.findall(r"https?://[^\s'\"<>]+", n.value):
                # Skip scheme-prefix checks like "http://" / "https://"
                if url in ("http://", "https://"):
                    continue
                if not any(re.match(pat, url) for pat in ALLOWED_URL_PATTERNS):
                    fail(f"unexpected external URL literal in {rel}:{n.lineno}: {url}")
                    net_ok = False

if net_ok:
    ok(f"no new outbound network/update/telemetry hooks in server.py + server_parts ({len(serve_files)} files)")

# Verify `--offline` enforcement remains wired in terminal/serve/server.py
server_src = (repo / "terminal/serve/server.py").read_text(encoding="utf-8")
offline_checks = [
    ('ap.add_argument("--offline"', "--offline CLI flag"),
    ("offline_policy.ensure_strictly_offline(cfg)", "strict offline profile preflight"),
    ("svc.offline = a.offline", "Service.offline wiring"),
    ('if self.offline and src.startswith(("http://", "https://")):', "tool-image offline URL guard"),
    ('if self.offline and any(src.startswith(("http://", "https://")) for src in images):', "request-image offline URL guard"),
    ("child_env(cfg, offline=a.offline)", "offline child environment propagation"),
]
missing_guards = [label for needle, label in offline_checks if needle not in server_src]
if missing_guards:
    fail(f"terminal/serve/server.py missing --offline guard(s): {', '.join(missing_guards)}")
else:
    ok("terminal/serve/server.py --offline guards intact")


# ---------------------------------------------------------------------------
# 4. Web UI zero-CDN check (terminal/serve/web/)
# ---------------------------------------------------------------------------
web_dir = repo / "terminal/serve/web"
cdn_hits: list[str] = []
if web_dir.is_dir():
    for p in sorted(web_dir.rglob("*")):
        if p.is_file() and p.suffix in (".html", ".js", ".css") and "vendor" not in p.parts:
            txt = p.read_text(encoding="utf-8", errors="replace")
            for i, line in enumerate(txt.splitlines(), 1):
                if re.search(r'(?:src|href)\s*=\s*["\']https?://', line, re.I):
                    # Passive anchor links to GitHub repo are fine; <script>/<link> CDN loads are not
                    if re.search(r"<(?:script|link|img|iframe)\b", line, re.I):
                        cdn_hits.append(f"{p.relative_to(repo).as_posix()}:{i}: {line.strip()[:120]}")
                if re.search(r"\bfetch\s*\(\s*['\"]https?://", line, re.I):
                    cdn_hits.append(f"{p.relative_to(repo).as_posix()}:{i}: {line.strip()[:120]}")
if cdn_hits:
    for hit in cdn_hits:
        fail(f"external web asset/fetch in terminal/serve/web: {hit}")
else:
    ok("terminal/serve/web/ has no external CDN assets or remote fetches")


# ---------------------------------------------------------------------------
# 5. Validate offline/config.example.json against strict JSON & offline policy
# ---------------------------------------------------------------------------
cfg_example_path = repo / "offline/config.example.json"
if not cfg_example_path.is_file():
    fail("offline/config.example.json is missing")
else:
    try:
        data = json.loads(cfg_example_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as e:
        fail(f"offline/config.example.json invalid JSON: {e}")
        data = None
    if isinstance(data, dict):
        profiles = data.get("profiles")
        if not isinstance(profiles, dict) or not {"qwen4_ultra_strata_main", "flash_next_gguf"}.issubset(profiles):
            fail("offline/config.example.json must define profiles.qwen4_ultra_strata_main and profiles.flash_next_gguf")
        else:
            sys.path.insert(0, str(repo / "terminal"))
            from strata_control import offline as offline_policy

            cfg_ok = True
            for name, prof in profiles.items():
                for req_key in ("exe", "args", "tokenizer", "model_name", "arch", "vision"):
                    if req_key not in prof:
                        fail(f"offline/config.example.json profiles.{name} missing required key {req_key!r}")
                        cfg_ok = False
                blocked = offline_policy.ensure_strictly_offline(prof)
                if blocked:
                    fail(f"offline/config.example.json profiles.{name} failed ensure_strictly_offline: {blocked}")
                    cfg_ok = False
                args = prof.get("args") or []
                if "--ple-io" not in args or args[args.index("--ple-io") + 1] != "ram":
                    fail(f"offline/config.example.json profiles.{name} expected '--ple-io', 'ram' in args")
                    cfg_ok = False
                vexe = (prof.get("vision") or {}).get("exe", "")
                if not str(vexe).endswith("strata-vision"):
                    fail(f"offline/config.example.json profiles.{name} vision.exe does not point to strata-vision")
                    cfg_ok = False
            if cfg_ok:
                ok(f"offline/config.example.json valid and passes ensure_strictly_offline ({len(profiles)} profiles)")

if failures:
    print(f"\n[audit] FAILED ({len(failures)} issue(s))", file=sys.stderr)
    sys.exit(1)
print("\n[audit] ALL CHECKS PASSED")
PY
