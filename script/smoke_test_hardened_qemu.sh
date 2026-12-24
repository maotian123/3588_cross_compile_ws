#!/usr/bin/env bash
# End-to-end aarch64 QEMU ABI/obfuscation/hardening probe suite.
# Runs inside the hardened Docker image (with qemu-aarch64-static + arm64 libtbb
# or full RK3588 sysroot_base).
#
# Usage:
#   smoke_test_hardened_qemu.sh [work_dir]
#   smoke_test_hardened_qemu.sh --package-tar <loc_map_..._rk3588_aarch64.tar.gz> [--sysroot <path>]
#   smoke_test_hardened_qemu.sh --package-root <unpacked_pkg_root> [--sysroot <path>]
set -euo pipefail

if [[ "${1:-}" == "--package-tar" || "${1:-}" == "--package-root" ]]; then
    PKG_MODE="$1"
    PKG_TARGET="${2:-}"
    shift 2 || true
    PKG_SYSROOT="${RK3588_CROSS_COMPILE_SYSROOT:-}"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --sysroot)
                PKG_SYSROOT="${2:-}"
                shift 2
                ;;
            *)
                echo "ERROR: unknown argument: $1" >&2
                exit 2
                ;;
        esac
    done
    if [[ -z "$PKG_TARGET" ]]; then
        echo "ERROR: $PKG_MODE requires a path argument" >&2
        exit 2
    fi
    if [[ -z "$PKG_SYSROOT" ]]; then
        if [[ -d /opt/rk3588/cross_compile_ws/sysroot_base ]]; then
            PKG_SYSROOT=/opt/rk3588/cross_compile_ws/sysroot_base
        else
            PKG_SYSROOT=/opt/rk3588/smoke_sysroot
        fi
    fi
    exec python3 - "$PKG_MODE" "$PKG_TARGET" "$PKG_SYSROOT" <<'PY'
from __future__ import annotations
import base64, glob, hashlib, json, os, shutil, socket, subprocess, sys, tarfile, tempfile, threading, time
from pathlib import Path

mode, target, sysroot = sys.argv[1], sys.argv[2], sys.argv[3]
readelf = shutil.which("aarch64-linux-gnu-readelf") or shutil.which("readelf") or "readelf"
qemu = shutil.which("qemu-aarch64-static") or shutil.which("qemu-aarch64")
if not qemu:
    raise SystemExit("ERROR: qemu-aarch64-static not found in PATH")

def is_elf(path: str) -> bool:
    try:
        with open(path, "rb") as f:
            return f.read(4) == b"\x7fELF"
    except OSError:
        return False

def get_needed(path: str) -> list[str]:
    if not is_elf(path):
        return []
    out = subprocess.check_output([readelf, "-dW", path], text=True)
    return [line.split("[")[1].split("]")[0] for line in out.splitlines() if "(NEEDED)" in line]

def get_syms(path: str) -> tuple[dict[str, str], set[str]]:
    if not is_elf(path):
        return {}, set()
    out = subprocess.check_output([readelf, "--dyn-syms", "-W", path], text=True)
    undef, defin = {}, set()
    for line in out.splitlines():
        p = line.split()
        if len(p) >= 8 and p[0].endswith(":"):
            sym = p[7].split("@")[0]
            if not sym:
                continue
            if p[6] == "UND":
                undef[sym] = p[3]
            else:
                defin.add(sym)
    return undef, defin

def decode_ws_frames(raw: bytes) -> list[str]:
    msgs = []
    idx = 0
    n = len(raw)
    while idx + 2 <= n:
        b0, b1 = raw[idx], raw[idx + 1]
        masked = (b1 & 0x80) != 0
        length = b1 & 0x7F
        idx += 2
        if length == 126:
            if idx + 2 > n:
                break
            length = int.from_bytes(raw[idx:idx + 2], "big")
            idx += 2
        elif length == 127:
            if idx + 8 > n:
                break
            length = int.from_bytes(raw[idx:idx + 8], "big")
            idx += 8
        mask_key = b""
        if masked:
            if idx + 4 > n:
                break
            mask_key = raw[idx:idx + 4]
            idx += 4
        if idx + length > n:
            break
        payload = bytearray(raw[idx:idx + length])
        idx += length
        if masked:
            for i in range(len(payload)):
                payload[i] ^= mask_key[i % 4]
        if (b0 & 0x0F) == 0x1:
            msgs.append(payload.decode("utf-8", errors="replace"))
    return msgs

with tempfile.TemporaryDirectory(prefix="rk3588_pkg_qemu_smoke_") as tmpdir:
    tmp = Path(tmpdir)
    if mode == "--package-tar":
        extract_dir = tmp / "unpacked"
        extract_dir.mkdir()
        with tarfile.open(target, "r:*") as tf:
            tf.extractall(extract_dir)
        roots = [p for p in extract_dir.iterdir() if p.is_dir()]
        if len(roots) != 1:
            raise SystemExit(f"ERROR: expected 1 top-level dir in tarball, found {roots}")
        pkg_root = roots[0]
    else:
        pkg_root = Path(target)

    loc_install = pkg_root / "loc_install"
    ws_bin = loc_install / "bin/web_ui_websocket_node"
    helper_bin = loc_install / "bin/web_ui_trigger_service_helper"
    libs_dir = loc_install / "libs"
    for p in (ws_bin, helper_bin, libs_dir):
        if not p.exists():
            raise SystemExit(f"ERROR: missing package path: {p}")

    # 1. Static ELF check: ZERO Poco::AtomicCounter FastMutex fallback symbols
    poco_fallback_syms = {
        "_ZN4Poco15SystemExceptionC1ERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEi",
        "_ZN4Poco8Bugcheck10unexpectedEPKci",
    }
    for b in (ws_bin, helper_bin):
        u, _ = get_syms(str(b))
        uses_atomic = any(s.startswith("_ZN4Poco13AtomicCounter") for s in u)
        bad = sorted(poco_fallback_syms & set(u.keys()))
        if uses_atomic and bad:
            raise SystemExit(
                f"FAIL [POCO_ATOMIC_ABI]: {b.name} references Poco::AtomicCounter AND FastMutex fallback symbols {bad} "
                f"(missing -DPOCO_HAVE_GCC_ATOMICS under Clang 18 aarch64!)"
            )
    print("[OK] Static .dynsym check: ZERO Poco::AtomicCounter FastMutex fallback symbols in web_ui_websocket_node & web_ui_trigger_service_helper")

    # 2. Build minimal ABI-safe ROS/missing-sysroot stubs so binaries execute deterministically without roscore
    sysroot_lib_dirs = [
        str(libs_dir),
        f"{sysroot}/lib",
        f"{sysroot}/lib/aarch64-linux-gnu",
        f"{sysroot}/usr/lib",
        f"{sysroot}/usr/lib/aarch64-linux-gnu",
        f"{sysroot}/usr/local/lib",
    ]
    # Intentionally omit opt/ros/noetic/lib from real lookup so ROS calls use our deterministic no-roscore stub!
    avail_libs = {}
    for d in sysroot_lib_dirs:
        if os.path.isdir(d):
            for fn in os.listdir(d):
                avail_libs.setdefault(fn, os.path.join(d, fn))

    # BFS over DT_NEEDED starting from ws_bin and helper_bin so we inspect only
    # reachable DSOs (fast on full sysroot_base) and catch all transitive NEEDED libs.
    queue = [str(ws_bin), str(helper_bin)]
    visited_paths: set[str] = set()
    reachable_real: list[str] = []
    missing_libs: set[str] = set()
    while queue:
        cur = queue.pop(0)
        real_cur = os.path.realpath(cur)
        if real_cur in visited_paths or not is_elf(real_cur):
            continue
        visited_paths.add(real_cur)
        reachable_real.append(real_cur)
        for lib in get_needed(real_cur):
            if lib in avail_libs:
                queue.append(avail_libs[lib])
            else:
                missing_libs.add(lib)

    avail_def: set[str] = set()
    for p in reachable_real:
        if p in (os.path.realpath(str(ws_bin)), os.path.realpath(str(helper_bin))):
            continue
        _, d = get_syms(p)
        avail_def |= d

    missing_syms: dict[str, str] = {}
    for p in reachable_real:
        u, _ = get_syms(p)
        for s, typ in u.items():
            if s not in avail_def:
                missing_syms[s] = typ

    stub_dir = tmp / "stubs"
    stub_dir.mkdir()
    override_syms = {
        "_ZN3ros2okEv",
        "_ZN3ros13isInitializedEv",
        "_ZN3ros4spinEv",
        "_ZN3ros10NodeHandleC1ERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEERKSt3mapIS6_S6_St4lessIS6_ESaISt4pairIS7_S6_EEE",
        "_ZN3ros10NodeHandleC1ERKS0_",
        "_ZN3ros10NodeHandleD1Ev",
        "_ZN3ros10NodeHandleaSERKS0_",
        "_ZN3ros10NodeHandle9subscribeERNS_16SubscribeOptionsE",
        "_ZN3ros10NodeHandle9advertiseERNS_16AdvertiseOptionsE",
        "_ZN3ros10NodeHandle16advertiseServiceERNS_23AdvertiseServiceOptionsE",
        "_ZN3ros10NodeHandle13serviceClientERNS_20ServiceClientOptionsE",
        "_ZNK3ros10NodeHandle11createTimerENS_8DurationERKN5boost8functionIFvRKNS_10TimerEventEEEEbb",
        "_ZN3ros10SubscriberC1ERKS0_",
        "_ZN3ros10SubscriberD1Ev",
        "_ZN3ros9this_node7getNameB5cxx11Ev",
        "_ZN3ros5names7resolveERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEb",
    }

    c_lines = ["#include <stdint.h>\n"]
    for s, typ in sorted(missing_syms.items()):
        if s in override_syms:
            continue
        if typ == "OBJECT":
            c_lines.append(f"char {s}[4096] __attribute__((aligned(16)));\n")
        else:
            c_lines.append(f"long {s}(void) {{ return 0; }}\n")
    (stub_dir / "base.c").write_text("".join(c_lines))
    (stub_dir / "overrides.cpp").write_text(r'''
#include <cstring>
#include <stdint.h>
#include <string>
#include <unistd.h>
extern "C" {
static std::string g_node_name = "/web_ui_websocket_node";
int _ZN3ros2okEv(void) { return 1; }
int _ZN3ros13isInitializedEv(void) { return 1; }
long _ZN3ros4spinEv(void) { sleep(4); return 0; }
const std::string& _ZN3ros9this_node7getNameB5cxx11Ev(void) { return g_node_name; }
std::string _ZN3ros5names7resolveERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEEb(const std::string& s, bool) { return s; }
void _ZN3ros10NodeHandleC1ERKNSt7__cxx1112basic_stringIcSt11char_traitsIcESaIcEEERKSt3mapIS6_S6_St4lessIS6_ESaISt4pairIS7_S6_EEE(void*, const void*, const void*) {}
void _ZN3ros10NodeHandleC1ERKS0_(void*, const void*) {}
void _ZN3ros10NodeHandleD1Ev(void*) {}
void* _ZN3ros10NodeHandleaSERKS0_(void* self, const void*) { return self; }
void _ZN3ros10NodeHandle9subscribeERNS_16SubscribeOptionsE(void*, void*) { register void* sret asm("x8"); if (sret) memset(sret, 0, 16); }
void _ZN3ros10NodeHandle9advertiseERNS_16AdvertiseOptionsE(void*, void*) { register void* sret asm("x8"); if (sret) memset(sret, 0, 16); }
void _ZN3ros10NodeHandle16advertiseServiceERNS_23AdvertiseServiceOptionsE(void*, void*) { register void* sret asm("x8"); if (sret) memset(sret, 0, 16); }
void _ZN3ros10NodeHandle13serviceClientERNS_20ServiceClientOptionsE(void*, void*) { register void* sret asm("x8"); if (sret) memset(sret, 0, 16); }
void _ZNK3ros10NodeHandle11createTimerENS_8DurationERKN5boost8functionIFvRKNS_10TimerEventEEEEbb(void*, uint64_t, void*, int, int) { register void* sret asm("x8"); if (sret) memset(sret, 0, 16); }
void _ZN3ros10SubscriberC1ERKS0_(void* self, const void*) { memset(self, 0, 16); }
void _ZN3ros10SubscriberD1Ev(void*) {}
}
''')
    subprocess.check_call(["aarch64-linux-gnu-gcc", "-c", "-fPIC", "-O0", str(stub_dir / "base.c"), "-o", str(stub_dir / "base.o")])
    subprocess.check_call(["aarch64-linux-gnu-g++", "-c", "-fPIC", "-O0", str(stub_dir / "overrides.cpp"), "-o", str(stub_dir / "overrides.o")])
    subprocess.check_call([
        "aarch64-linux-gnu-g++", "-shared", "-fPIC", "-Wl,-soname,liball_stubs.so",
        str(stub_dir / "base.o"), str(stub_dir / "overrides.o"), "-o", str(stub_dir / "liball_stubs.so"),
    ])
    (stub_dir / "empty.c").write_text("void __stub_dummy(void) {}\n")
    for lib in sorted(missing_libs):
        subprocess.check_call([
            "aarch64-linux-gnu-gcc", "-shared", "-fPIC", f"-Wl,-soname,{lib}", "-Wl,--no-as-needed",
            str(stub_dir / "empty.c"), "-L", str(stub_dir), "-lall_stubs", "-o", str(stub_dir / lib),
        ])

    ld_path = ":".join([str(libs_dir), str(stub_dir)] + [d for d in sysroot_lib_dirs[1:] if os.path.isdir(d)])
    home_dir = tmp / "home"
    home_dir.mkdir()
    lock_dir = tmp / "locks"
    lock_dir.mkdir()

    # 3. Smoke test 1: web_ui_trigger_service_helper --help MUST exit 0 in <5s (zero deadlock)
    t0 = time.monotonic()
    p_helper = subprocess.run(
        [qemu, "-L", sysroot, "-E", f"LD_LIBRARY_PATH={ld_path}", "-E", f"HOME={home_dir}", str(helper_bin), "--help"],
        capture_output=True, text=True, timeout=5,
    )
    dt_helper = time.monotonic() - t0
    if p_helper.returncode != 0:
        raise SystemExit(f"FAIL [TRIGGER_HELPER]: rc={p_helper.returncode} stderr={p_helper.stderr}")
    helper_json = json.loads(p_helper.stdout.strip())
    if helper_json.get("service_name") != "--help":
        raise SystemExit(f"FAIL [TRIGGER_HELPER]: unexpected JSON payload: {helper_json}")
    print(f"[OK] QEMU web_ui_trigger_service_helper --help exited 0 in {dt_helper:.2f}s (valid JSON, zero deadlock)")

    # 4. Smoke test 2: web_ui_websocket_node against local mock HTTP/WebSocket relay server
    srv_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv_sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv_sock.bind(("127.0.0.1", 0))
    relay_port = srv_sock.getsockname()[1]
    srv_sock.listen(16)
    srv_sock.settimeout(0.2)

    ws_probe_sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    ws_probe_sock.bind(("127.0.0.1", 0))
    ws_listen_port = ws_probe_sock.getsockname()[1]
    ws_probe_sock.close()

    stop_evt = threading.Event()
    ws_upgraded = threading.Event()
    frames_ready = threading.Event()
    relay_frames: list[str] = []
    http_requests: list[str] = []

    def handle_client(conn: socket.socket) -> None:
        try:
            conn.settimeout(2.0)
            data = conn.recv(8192)
            text = data.decode("utf-8", errors="replace")
            first_line = text.splitlines()[0] if text else ""
            if "upgrade: websocket" in text.lower():
                key = ""
                for line in text.splitlines():
                    if line.lower().startswith("sec-websocket-key:"):
                        key = line.split(":", 1)[1].strip()
                accept = base64.b64encode(
                    hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()
                ).decode()
                conn.sendall((
                    "HTTP/1.1 101 Switching Protocols\r\n"
                    "Upgrade: websocket\r\n"
                    "Connection: Upgrade\r\n"
                    f"Sec-WebSocket-Accept: {accept}\r\n\r\n"
                ).encode())
                ws_upgraded.set()
                buf = b""
                deadline = time.monotonic() + 4.0
                while time.monotonic() < deadline and not stop_evt.is_set():
                    try:
                        chunk = conn.recv(8192)
                        if not chunk:
                            break
                        buf += chunk
                        decoded = decode_ws_frames(buf)
                        if decoded:
                            relay_frames[:] = decoded
                            events_seen = set()
                            for m in decoded:
                                try:
                                    obj = json.loads(m)
                                    if isinstance(obj, dict) and obj.get("event"):
                                        events_seen.add(obj["event"])
                                except Exception:
                                    pass
                            if "hello" in events_seen and "status" in events_seen:
                                frames_ready.set()
                                break
                    except socket.timeout:
                        continue
            else:
                http_requests.append(first_line)
                body = '{"ok":true}'
                conn.sendall((
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                    f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n{body}"
                ).encode())
        except Exception:
            pass
        finally:
            try:
                conn.close()
            except Exception:
                pass

    def accept_loop() -> None:
        while not stop_evt.is_set():
            try:
                conn, _ = srv_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=handle_client, args=(conn,), daemon=True).start()

    srv_thread = threading.Thread(target=accept_loop, daemon=True)
    srv_thread.start()

    ws_cfg_src = (loc_install / "config/websocket/websocket.yaml").read_text(encoding="utf-8")
    ws_cfg_lines = []
    for line in ws_cfg_src.splitlines():
        if line.strip().startswith("server_url:"):
            ws_cfg_lines.append(f"    server_url: http://127.0.0.1:{relay_port}/")
        elif line.strip().startswith("port:"):
            ws_cfg_lines.append(f"  port: {ws_listen_port}")
        elif line.strip().startswith("autostart:"):
            ws_cfg_lines.append("    autostart: false")
        else:
            ws_cfg_lines.append(line)
    ws_cfg_test = tmp / "websocket_smoke.yaml"
    ws_cfg_test.write_text("\n".join(ws_cfg_lines) + "\n", encoding="utf-8")

    try:
        p_ws = subprocess.run(
            [
                qemu, "-L", sysroot,
                "-E", f"LD_LIBRARY_PATH={ld_path}",
                "-E", f"HOME={home_dir}",
                "-E", f"LOC_MAP_WEBSOCKET_LOCK_DIR={lock_dir}",
                "-E", "GLOG_alsologtostderr=1",
                str(ws_bin),
                str(loc_install / "config/mapping/mid360S.yaml"),
                str(loc_install / "config/matching/mid360S.yaml"),
                str(loc_install / "config/pgo/pgo_mid360.yaml"),
                str(ws_cfg_test),
            ],
            capture_output=True, text=True, timeout=10,
        )
    finally:
        stop_evt.set()
        srv_sock.close()

    if "cannot lock mutex" in p_ws.stderr:
        raise SystemExit(f"FAIL [WEBSOCKET_NODE]: Poco mutex corruption detected:\n{p_ws.stderr}")
    if p_ws.returncode != 0:
        raise SystemExit(f"FAIL [WEBSOCKET_NODE]: exited with rc={p_ws.returncode}\nSTDERR:\n{p_ws.stderr}")
    if not ws_upgraded.is_set():
        raise SystemExit(f"FAIL [WEBSOCKET_NODE]: never completed WebSocket 101 upgrade to mock relay\nSTDERR:\n{p_ws.stderr}")
    if not frames_ready.is_set():
        raise SystemExit(f"FAIL [WEBSOCKET_NODE]: did not deliver hello + status frames (got {len(relay_frames)} frames)\nSTDERR:\n{p_ws.stderr}")

    print(f"[OK] QEMU web_ui_websocket_node completed HTTP 101 WS upgrade and delivered {len(relay_frames)} relay frames (hello + status, http_reqs={len(http_requests)}, zero deadlock)")
    print("=== PACKAGE QEMU AARCH64 RUNTIME SMOKE PASSED ===")
PY
fi

SYSROOT="${RK3588_CROSS_COMPILE_SYSROOT:-/opt/rk3588/smoke_sysroot}"
TOOLCHAIN="${RK3588_HARDENED_TOOLCHAIN:-/opt/rk3588/cross_compile_ws/cmake/toolchain_clang_hardened.cmake}"
OBF_PLUGIN="${RK3588_OBF_PLUGIN:-/opt/rk3588/obf/libLLVMObfuscator.so}"
HARDEN_SCRIPT="${RK3588_HARDEN_ELF_SCRIPT:-/opt/rk3588/cross_compile_ws/script/harden_elf_binary.py}"
WORK_DIR="${1:-/tmp/rk3588_hardened_smoke_run}"
EXPORT_BIN_DIR="${RK3588_SMOKE_EXPORT_DIR:-}"

rm -rf "$WORK_DIR"
mkdir -p "$WORK_DIR/src" "$WORK_DIR/gcc_dso" "$WORK_DIR/build" "$WORK_DIR/stage/bin" "$WORK_DIR/stage/libs"

echo "=== [1/5] Build GCC 9.4.0 aarch64 DSO (libgcc_dso.so) ==="
cat > "$WORK_DIR/gcc_dso/gcc_dso.hpp" <<'EOF'
#pragma once
#include <stdexcept>
#include <string>

struct ExternalGccError : public std::runtime_error {
    explicit ExternalGccError(const std::string& msg) : std::runtime_error(msg) {}
};

struct ExternalBase {
    virtual ~ExternalBase();
    virtual int tag() const;
};

struct ExternalDerived : public ExternalBase {
    int tag() const override;
};

void gcc_throw_custom();
int gcc_catch_from_callback(void (*fn)());
ExternalBase* gcc_make_derived();

// Mirror Ubuntu 20.04 libPocoFoundation.so.62 AtomicCounter (GCC-9 4-byte int ABI).
struct GccPocoAtomicCounter {
    int counter;
    explicit GccPocoAtomicCounter(int init);
    ~GccPocoAtomicCounter();
};
GccPocoAtomicCounter* gcc_make_poco_atomic_counter(int init);
void gcc_destroy_poco_atomic_counter(GccPocoAtomicCounter* p);
EOF

cat > "$WORK_DIR/gcc_dso/gcc_dso.cpp" <<'EOF'
#include "gcc_dso.hpp"

ExternalBase::~ExternalBase() = default;
int ExternalBase::tag() const { return 1; }
int ExternalDerived::tag() const { return 99; }

void gcc_throw_custom() {
    throw ExternalGccError("GCC_DSO_CUSTOM_EXCEPTION_OK");
}

int gcc_catch_from_callback(void (*fn)()) {
    try {
        fn();
        return -1;
    } catch (const std::runtime_error& e) {
        return std::string(e.what()) == "CLANG_OBF_STD_RUNTIME_ERROR_OK" ? 42 : -2;
    }
}

ExternalBase* gcc_make_derived() {
    return new ExternalDerived();
}

GccPocoAtomicCounter::GccPocoAtomicCounter(int init) : counter(init) {}
GccPocoAtomicCounter::~GccPocoAtomicCounter() = default;
GccPocoAtomicCounter* gcc_make_poco_atomic_counter(int init) {
    return new GccPocoAtomicCounter(init);
}
void gcc_destroy_poco_atomic_counter(GccPocoAtomicCounter* p) {
    delete p;
}
EOF

aarch64-linux-gnu-g++ -std=c++17 -O2 -D_GLIBCXX_USE_CXX11_ABI=1 -fPIC -shared \
    --sysroot="$SYSROOT" \
    "$WORK_DIR/gcc_dso/gcc_dso.cpp" \
    -Wl,-soname,libgcc_dso.so \
    -o "$WORK_DIR/stage/libs/libgcc_dso.so"

echo "=== [2/5] Prepare Tier-A (str-only + GCC-9 OpenMP) and Tier-B (obfuscated) OBJECT-lib CMake project ==="
cat > "$WORK_DIR/src/tier_a_hot.cpp" <<'EOF'
#include <algorithm>
#include <arm_neon.h>
#include <cstdint>
#include <execution>
#include <numeric>
#include <vector>

namespace hot_kernel {

int64_t run_openmp_gomp_kernel(int n);

// Verify Boost 1.71 mpl/integral_wrapper.hpp compatibility under Clang 18 (-Wno-enum-constexpr-conversion).
enum BoostMplCompatEnum { kCompatMin = 0, kCompatMax = 3 };
constexpr BoostMplCompatEnum kCompatNeg = static_cast<BoostMplCompatEnum>(-1);
constexpr BoostMplCompatEnum kCompatOver = static_cast<BoostMplCompatEnum>(4);
static_assert(kCompatNeg != kCompatOver, "Boost 1.71 enum constexpr compat check");

// Verify Clang 18 resolves its own builtin <arm_neon.h> (not GCC 9's arm_neon.h).
__attribute__((noinline))
float run_arm_neon_vaddq_probe() {
    const float a_arr[4] = {1.5f, 2.5f, 3.5f, 4.5f};
    const float b_arr[4] = {0.5f, 1.5f, 2.5f, 3.5f};
    float32x4_t va = vld1q_f32(a_arr);
    float32x4_t vb = vld1q_f32(b_arr);
    float32x4_t vc = vaddq_f32(va, vb);
    float out[4] = {0.0f, 0.0f, 0.0f, 0.0f};
    vst1q_f32(out, vc);
    return out[0] + out[1] + out[2] + out[3];
}

// Tier-A hot-loop function: must have ZERO flattening/substitution,
// while still protecting string literals via priority-101 -obf-str.
__attribute__((noinline))
const char* tier_a_canary() {
    return "CANARY_TIER_A_STR_ONLY_1511";
}

int64_t run_pstl_and_openmp_kernel(int n) {
    std::vector<int> input(n);
    std::iota(input.begin(), input.end(), 1);
    std::vector<int> output(n, 0);

    // C++17 parallel STL backed by TBB (compiled with Clang 18)
    std::transform(std::execution::par_unseq, input.begin(), input.end(), output.begin(),
                   [](int v) { return v * 3 + 1; });

    int64_t pstl_sum = 0;
    for (int v : output) {
        pstl_sum += v;
    }

    // OpenMP kernel compiled with GCC 9.4.0 emitting native GOMP_parallel -> libgomp.so.1
    const int64_t omp_sum = run_openmp_gomp_kernel(n);
    return pstl_sum + omp_sum;
}

}  // namespace hot_kernel
EOF

cat > "$WORK_DIR/src/tier_a_omp_gcc.cpp" <<'EOF'
#include <cstdint>
#include <omp.h>

namespace hot_kernel {

int64_t run_openmp_gomp_kernel(int n) {
    int64_t omp_sum = 0;
#pragma omp parallel for reduction(+ : omp_sum) num_threads(2)
    for (int i = 0; i < n; ++i) {
        omp_sum += (i * 2) + (omp_get_thread_num() >= 0 ? 0 : 1);
    }
    return omp_sum;
}

}  // namespace hot_kernel
EOF

cat > "$WORK_DIR/src/tier_b_business.cpp" <<'EOF'
#include "gcc_dso.hpp"

#include <cstring>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <typeinfo>

// Global-namespace internal classes (like RuntimeWsRequestHandler / MappingGlobalConfig)
// to verify fail-closed RTTI anonymization catches non-namespaced project types too.
struct RuntimeWsRequestHandler {
    virtual ~RuntimeWsRequestHandler() = default;
    virtual int code() const { return 101; }
};

struct MappingGlobalConfig : public RuntimeWsRequestHandler {
    int code() const override { return 202; }
};

namespace LocUtils {

struct TestInternalBase {
    virtual ~TestInternalBase() = default;
    virtual int id() const = 0;
};

struct TestInternalDerived : public TestInternalBase {
    int id() const override { return 77; }
};

// Regression test for LLVM ConstantStruct uniquing (P0-2 / Azhe P1-5):
// Exact-length char arrays (no trailing zero padding) so ConstantDataArray::isCString()
// is TRUE for every field, across TWO distinct static const struct globals sharing
// identical ConstantStruct initializers! Read via separate-TU noinline accessor so
// Clang cannot constant-fold comparisons.
struct SharedBanner {
    int tag;
    char primary[sizeof("CANARY_SHARED_STRUCT_DUAL_1511")];
    char secondary[sizeof("CANARY_SHARED_STRUCT_PAIR_2026")];
};

static const SharedBanner kSharedStructA = {
    1,
    "CANARY_SHARED_STRUCT_DUAL_1511",
    "CANARY_SHARED_STRUCT_PAIR_2026",
};

static const SharedBanner kSharedStructB = {
    1,
    "CANARY_SHARED_STRUCT_DUAL_1511",
    "CANARY_SHARED_STRUCT_PAIR_2026",
};

__attribute__((noinline))
const char* get_shared_struct_field(int which_gv, int which_field) {
    const SharedBanner* sb = (which_gv == 0) ? &kSharedStructA : &kSharedStructB;
    return (which_field == 0) ? sb->primary : sb->secondary;
}

namespace {
// Default-priority (65535) static initializer reading an encrypted literal.
// Proves StringObfuscatorPass ctor priority 101 runs BEFORE C++ static init!
const std::string g_static_init_captured = "CANARY_STATIC_INIT_SECRET_TOKEN_98765";
}  // namespace

// EH-free branching function so LLVM flattening & substitution transform it.
__attribute__((noinline))
int tier_b_state_machine(int x) noexcept {
    int acc = 7;
    if (x < 0) {
        acc = (acc ^ 0x5a) + (-x);
    } else if (x == 0) {
        acc = (acc + 13) & 0xff;
    } else {
        for (int i = 0; i < x; ++i) {
            acc = ((acc + i) ^ (i * 3)) - (i & 1);
        }
    }
    return acc;
}

bool probe_gcc_to_clang_exception() {
    try {
        gcc_throw_custom();
        return false;
    } catch (const ExternalGccError& e) {
        return std::string(e.what()) == "GCC_DSO_CUSTOM_EXCEPTION_OK";
    }
}

bool probe_clang_to_gcc_exception() {
    auto thrower = []() {
        throw std::runtime_error("CLANG_OBF_STD_RUNTIME_ERROR_OK");
    };
    return gcc_catch_from_callback(+thrower) == 42;
}

bool probe_internal_dyncast() {
    std::unique_ptr<TestInternalBase> ptr = std::make_unique<TestInternalDerived>();
    auto* derived = dynamic_cast<TestInternalDerived*>(ptr.get());
    std::unique_ptr<RuntimeWsRequestHandler> h = std::make_unique<MappingGlobalConfig>();
    auto* cfg = dynamic_cast<MappingGlobalConfig*>(h.get());
    return derived != nullptr && derived->id() == 77 && cfg != nullptr && cfg->code() == 202;
}

bool probe_external_dyncast_and_typeid() {
    std::unique_ptr<ExternalBase> base(gcc_make_derived());
    auto* derived = dynamic_cast<ExternalDerived*>(base.get());
    std::string tname = typeid(*base).name();
    return derived != nullptr && derived->tag() == 99 &&
           tname.find("ExternalDerived") != std::string::npos;
}

const std::string& get_static_init_captured() {
    return g_static_init_captured;
}

const char* get_runtime_canary() {
    return "CANARY_RUNTIME_OBF_TOKEN_XYZ_1511";
}

// Mirror Ubuntu 20.04 /usr/include/Poco/AtomicCounter.h:36-42 preprocessor check.
// Without -DPOCO_HAVE_GCC_ATOMICS from toolchain_clang_hardened.cmake, Clang 18
// (__GNUC__=4, __GNUC_MINOR__=2 on aarch64) skips both #elif guards and falls
// back to a 56-byte FastMutex struct, corrupting GCC-9's 4-byte AtomicCounter.
#if ((__GNUC__ == 4) && (__GNUC_MINOR__ >= 2) || __GNUC__ > 4) && (defined(__x86_64__) || defined(__i386__))
  #if !defined(POCO_HAVE_GCC_ATOMICS) && !defined(POCO_NO_GCC_ATOMICS)
    #define POCO_HAVE_GCC_ATOMICS
  #endif
#elif ((__GNUC__ == 4) && (__GNUC_MINOR__ >= 3) || __GNUC__ > 4)
  #if !defined(POCO_HAVE_GCC_ATOMICS) && !defined(POCO_NO_GCC_ATOMICS)
    #define POCO_HAVE_GCC_ATOMICS
  #endif
#endif

#ifndef POCO_HAVE_GCC_ATOMICS
#error "POCO_HAVE_GCC_ATOMICS must be defined by toolchain_clang_hardened.cmake on aarch64!"
#endif

bool probe_poco_atomic_counter_abi() {
    GccPocoAtomicCounter* c = gcc_make_poco_atomic_counter(1);
    static_assert(sizeof(*c) == sizeof(int), "AtomicCounter ABI must be 4-byte int");
    const int after_inc = __sync_add_and_fetch(&c->counter, 1);
    const int after_dec = __sync_sub_and_fetch(&c->counter, 2);
    gcc_destroy_poco_atomic_counter(c);
    return after_inc == 2 && after_dec == 0;
}

}  // namespace LocUtils
EOF

cat > "$WORK_DIR/src/main.cpp" <<'EOF'
#include <cstdint>
#include <cstring>
#include <iostream>
#include <string>

namespace hot_kernel {
const char* tier_a_canary();
float run_arm_neon_vaddq_probe();
int64_t run_pstl_and_openmp_kernel(int n);
}

namespace LocUtils {
int tier_b_state_machine(int x) noexcept;
bool probe_gcc_to_clang_exception();
bool probe_clang_to_gcc_exception();
bool probe_internal_dyncast();
bool probe_external_dyncast_and_typeid();
const char* get_shared_struct_field(int which_gv, int which_field);
const std::string& get_static_init_captured();
const char* get_runtime_canary();
bool probe_poco_atomic_counter_abi();
}

// Cross-TU noinline verifier so Clang cannot constant-fold kSharedStructA / kSharedStructB.
__attribute__((noinline))
static bool verify_shared_struct_cross_tu() {
    const char* a0 = LocUtils::get_shared_struct_field(0, 0);
    const char* a1 = LocUtils::get_shared_struct_field(0, 1);
    const char* b0 = LocUtils::get_shared_struct_field(1, 0);
    const char* b1 = LocUtils::get_shared_struct_field(1, 1);
    return a0 != b0 && a1 != b1 &&
           std::strcmp(a0, "CANARY_SHARED_STRUCT_DUAL_1511") == 0 &&
           std::strcmp(b0, "CANARY_SHARED_STRUCT_DUAL_1511") == 0 &&
           std::strcmp(a1, "CANARY_SHARED_STRUCT_PAIR_2026") == 0 &&
           std::strcmp(b1, "CANARY_SHARED_STRUCT_PAIR_2026") == 0;
}

int main() {
    const bool a1 = LocUtils::probe_gcc_to_clang_exception();
    const bool a2 = LocUtils::probe_clang_to_gcc_exception();
    const bool b1 = LocUtils::probe_internal_dyncast();
    const bool b2 = LocUtils::probe_external_dyncast_and_typeid();
    const std::string& c_str = LocUtils::get_static_init_captured();
    const int64_t d_val = hot_kernel::run_pstl_and_openmp_kernel(256);
    // Expected: sum_{k=1..256} (3k+1) + sum_{i=0..255} (2i) = 98944 + 65280 = 164224
    const bool d_ok = (d_val == 164224);
    const int sm = LocUtils::tier_b_state_machine(5);
    const char* canary = LocUtils::get_runtime_canary();
    const char* tier_a_tok = hot_kernel::tier_a_canary();
    const bool f_ok = verify_shared_struct_cross_tu();
    const float neon_sum = hot_kernel::run_arm_neon_vaddq_probe();
    const bool h_ok = (neon_sum == 20.0f);
    const bool i_ok = LocUtils::probe_poco_atomic_counter_abi();

    std::cout << "PROBE_A_GCC_TO_CLANG_EXC=" << (a1 ? "PASS" : "FAIL") << "\n";
    std::cout << "PROBE_A_CLANG_TO_GCC_EXC=" << (a2 ? "PASS" : "FAIL") << "\n";
    std::cout << "PROBE_B_INTERNAL_DYNCAST=" << (b1 ? "PASS" : "FAIL") << "\n";
    std::cout << "PROBE_B_EXTERNAL_DYNCAST=" << (b2 ? "PASS" : "FAIL") << "\n";
    std::cout << "PROBE_C_STATIC_INIT_101=" << c_str << "\n";
    std::cout << "PROBE_D_TBB_PSTL_AND_GOMP=" << (d_ok ? "PASS" : "FAIL") << " (" << d_val << ")\n";
    std::cout << "PROBE_E_OBF_SM=" << sm << " CANARY=" << canary << "\n";
    std::cout << "PROBE_F_SHARED_STRUCT_DUAL=" << (f_ok ? "PASS" : "FAIL") << "\n";
    std::cout << "PROBE_G_TIER_A_STR=" << tier_a_tok << "\n";
    std::cout << "PROBE_H_ARM_NEON=" << (h_ok ? "PASS" : "FAIL") << " (" << neon_sum << ")\n";
    std::cout << "PROBE_I_POCO_ATOMIC_ABI=" << (i_ok ? "PASS" : "FAIL") << "\n";

    const bool ok = a1 && a2 && b1 && b2 && d_ok && f_ok && h_ok && i_ok &&
                    sm == 11 &&
                    c_str == "CANARY_STATIC_INIT_SECRET_TOKEN_98765" &&
                    std::strcmp(canary, "CANARY_RUNTIME_OBF_TOKEN_XYZ_1511") == 0 &&
                    std::strcmp(tier_a_tok, "CANARY_TIER_A_STR_ONLY_1511") == 0;
    return ok ? 0 : 1;
}
EOF

cat > "$WORK_DIR/src/CMakeLists.txt" <<EOF
cmake_minimum_required(VERSION 3.16)
project(rk3588_hardened_smoke LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

find_package(OpenMP REQUIRED)

set(COMMON_HARDENED_FLAGS
    -O3 -g0 -DNDEBUG -fno-lto
    -fomit-frame-pointer -ffunction-sections -fdata-sections
    -fno-ident -fno-merge-all-constants
    -fvisibility=hidden -fvisibility-inlines-hidden
    "-ffile-prefix-map=\${CMAKE_SOURCE_DIR}=."
    "-fmacro-prefix-map=\${CMAKE_SOURCE_DIR}=."
)

# Tier-A OpenMP object compiled with GCC 9.4.0 for native GOMP_parallel -> libgomp.so.1
set(TIER_A_OMP_OBJ "\${CMAKE_CURRENT_BINARY_DIR}/tier_a_omp_gcc.o")
add_custom_command(
    OUTPUT "\${TIER_A_OMP_OBJ}"
    COMMAND "\${RK3588_GCC_CROSS_CXX}"
            --sysroot=\${CMAKE_SYSROOT}
            -std=c++17 -O3 -g0 -DNDEBUG -fno-lto -fPIC -fopenmp
            -fomit-frame-pointer -ffunction-sections -fdata-sections
            -fno-ident -fvisibility=hidden -fvisibility-inlines-hidden
            "-ffile-prefix-map=\${CMAKE_SOURCE_DIR}=."
            "-fmacro-prefix-map=\${CMAKE_SOURCE_DIR}=."
            -D_GLIBCXX_USE_CXX11_ABI=1
            -c "\${CMAKE_CURRENT_SOURCE_DIR}/tier_a_omp_gcc.cpp"
            -o "\${TIER_A_OMP_OBJ}"
    DEPENDS "\${CMAKE_CURRENT_SOURCE_DIR}/tier_a_omp_gcc.cpp"
    VERBATIM
)
add_custom_target(tier_a_omp_objs DEPENDS "\${TIER_A_OMP_OBJ}")

# Explicit OBJECT library partitioning (CMake 3.16 expands SHELL: on target_compile_options,
# NOT on set_source_files_properties COMPILE_OPTIONS!).
# Tier-A Clang OBJECT lib: -mllvm -obf-str ONLY (ZERO -obf-sub / -obf-fla / -obf-bcf).
add_library(tier_a_clang_obj OBJECT tier_a_hot.cpp)
set_target_properties(tier_a_clang_obj PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_compile_options(tier_a_clang_obj PRIVATE
    \${COMMON_HARDENED_FLAGS}
    "SHELL:-Xclang -load -Xclang ${OBF_PLUGIN}"
    "-fpass-plugin=${OBF_PLUGIN}"
    "SHELL:-mllvm -obf-str"
    "SHELL:-mllvm -obf-log"
    "SHELL:-mllvm -obf-seed=0123456789abcdef0123456789abcdef"
)

# Tier-B business OBJECT lib: str + sub + fla active!
add_library(tier_b_business_obj OBJECT tier_b_business.cpp)
set_target_properties(tier_b_business_obj PROPERTIES POSITION_INDEPENDENT_CODE ON)
target_include_directories(tier_b_business_obj PRIVATE "${WORK_DIR}/gcc_dso")
target_compile_options(tier_b_business_obj PRIVATE
    \${COMMON_HARDENED_FLAGS}
    "SHELL:-Xclang -load -Xclang ${OBF_PLUGIN}"
    "-fpass-plugin=${OBF_PLUGIN}"
    "SHELL:-mllvm -obf-str"
    "SHELL:-mllvm -obf-sub"
    "SHELL:-mllvm -obf-fla"
    "SHELL:-mllvm -obf-log"
    "SHELL:-mllvm -obf-seed=0123456789abcdef0123456789abcdef"
)

add_library(combined_static STATIC
    \$<TARGET_OBJECTS:tier_a_clang_obj>
    \$<TARGET_OBJECTS:tier_b_business_obj>
    "\${TIER_A_OMP_OBJ}"
)
add_dependencies(combined_static tier_a_omp_objs)
target_link_libraries(combined_static PUBLIC \${OpenMP_CXX_LIBRARIES} tbb pthread)

set(HIDE_ALL_VER "\${CMAKE_BINARY_DIR}/hide_all.ver")
file(WRITE "\${HIDE_ALL_VER}" "{\n  local: *;\n};\n")

add_executable(hardened_probe_bin main.cpp)
target_compile_options(hardened_probe_bin PRIVATE
    \${COMMON_HARDENED_FLAGS}
    "SHELL:-Xclang -load -Xclang ${OBF_PLUGIN}"
    "-fpass-plugin=${OBF_PLUGIN}"
    "SHELL:-mllvm -obf-str"
    "SHELL:-mllvm -obf-log"
    "SHELL:-mllvm -obf-seed=0123456789abcdef0123456789abcdef"
)
target_link_libraries(hardened_probe_bin PRIVATE
    combined_static
    "${WORK_DIR}/stage/libs/libgcc_dso.so"
)
target_link_options(hardened_probe_bin PRIVATE
    -fno-lto
    -Wl,--enable-new-dtags
    -Wl,--gc-sections
    -Wl,--exclude-libs,ALL
    -Wl,--as-needed
    -Wl,--build-id=none
    "-Wl,--version-script=\${HIDE_ALL_VER}"
)
set_target_properties(hardened_probe_bin PROPERTIES
    BUILD_WITH_INSTALL_RPATH TRUE
    INSTALL_RPATH "\\\$ORIGIN/../libs"
    INSTALL_RPATH_USE_LINK_PATH FALSE
)
add_custom_command(TARGET hardened_probe_bin POST_BUILD
    COMMAND python3 "${HARDEN_SCRIPT}" "\$<TARGET_FILE:hardened_probe_bin>"
            --strip-tool aarch64-linux-gnu-strip
            --anonymize-rtti
            --allow-external-rtti-prefix 12ExternalBase
            --allow-external-rtti-prefix 15ExternalDerived
            --allow-external-rtti-prefix 16ExternalGccError
    VERBATIM
)

# Also build an unstripped/non-hardened twin for RED fixture testing if requested.
add_executable(unstripped_probe_bin main.cpp)
target_compile_options(unstripped_probe_bin PRIVATE -O2 -g)
target_link_libraries(unstripped_probe_bin PRIVATE
    combined_static
    "${WORK_DIR}/stage/libs/libgcc_dso.so"
)
EOF

echo "=== [3/5] Configure and build with toolchain_clang_hardened.cmake ==="
RK3588_CROSS_COMPILE_SYSROOT="$SYSROOT" \
cmake -S "$WORK_DIR/src" -B "$WORK_DIR/build" \
    -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" \
    -DCMAKE_BUILD_TYPE=Release

cmake --build "$WORK_DIR/build" -j2 2>&1 | tee "$WORK_DIR/build_pass.log"
cp -a "$WORK_DIR/build/hardened_probe_bin" "$WORK_DIR/stage/bin/hardened_probe_bin"

if [ -n "$EXPORT_BIN_DIR" ]; then
    mkdir -p "$EXPORT_BIN_DIR"
    cp -a "$WORK_DIR/build/hardened_probe_bin" "$EXPORT_BIN_DIR/hardened_probe_bin"
    cp -a "$WORK_DIR/build/unstripped_probe_bin" "$EXPORT_BIN_DIR/unstripped_probe_bin"
    cp -a "$WORK_DIR/stage/libs/libgcc_dso.so" "$EXPORT_BIN_DIR/libgcc_dso.so"
    cp -a "$WORK_DIR/build/compile_commands.json" "$EXPORT_BIN_DIR/compile_commands.json"
    cp -a "$WORK_DIR/build_pass.log" "$EXPORT_BIN_DIR/build_pass.log"
fi

echo "=== [4/5] Verify compile_commands.json, pass logs, ELF hygiene, and 0-plaintext canaries ==="
python3 - "$WORK_DIR" <<'PY'
import json, re, subprocess, sys
from pathlib import Path

work = Path(sys.argv[1])
cc = json.loads((work / "build/compile_commands.json").read_text())
by_file = {Path(item["file"]).name: item["command"] for item in cc}

tier_a_cmd = by_file["tier_a_hot.cpp"]
tier_b_cmd = by_file["tier_b_business.cpp"]
assert "SHELL:" not in tier_a_cmd and "SHELL:" not in tier_b_cmd, f"Unexpanded SHELL: prefix leaked!\nA: {tier_a_cmd}\nB: {tier_b_cmd}"
assert "-fpass-plugin=" in tier_a_cmd and "-obf-str" in tier_a_cmd, f"Tier-A hot TU missing -obf-str: {tier_a_cmd}"
for forbidden_flag in ("-obf-sub", "-obf-fla", "-obf-bcf"):
    assert forbidden_flag not in tier_a_cmd, f"Tier-A hot TU leaked CFG obfuscation flag {forbidden_flag}: {tier_a_cmd}"
assert "-fpass-plugin=" in tier_b_cmd and "-obf-str" in tier_b_cmd and "-obf-fla" in tier_b_cmd and "-obf-sub" in tier_b_cmd, f"Tier-B missing obfuscation flags: {tier_b_cmd}"
assert "-DPOCO_HAVE_GCC_ATOMICS" in tier_a_cmd and "-DPOCO_HAVE_GCC_ATOMICS" in tier_b_cmd, f"Missing -DPOCO_HAVE_GCC_ATOMICS in compile_commands.json!\nA: {tier_a_cmd}\nB: {tier_b_cmd}"
print("[OK] compile_commands.json: CMake 3.16 SHELL: cleanly expanded; -DPOCO_HAVE_GCC_ATOMICS propagated; Tier-A has -obf-str ONLY (0 sub/fla/bcf); Tier-B has str+sub+fla")

pass_log = (work / "build_pass.log").read_text()
tier_a_lines = [l for l in pass_log.splitlines() if "tier_a_hot.cpp" in l and "[obf-pass]" in l]
assert any("enabled=str," in l and "sub" not in l and "fla" not in l for l in tier_a_lines), f"Tier-A pass log mismatch: {tier_a_lines}"
assert not any("pass=flattening" in l or "pass=substitution" in l for l in tier_a_lines), f"Tier-A ran CFG obfuscation: {tier_a_lines}"
m_tb = re.search(r"module=.*tier_b_business\.cpp pass=string-encryption encrypted=(\d+) ctor_priority=101", pass_log)
assert m_tb is not None, f"Missing tier_b_business.cpp string-encryption pass log:\n{pass_log}"
# 4 exact-length ConstantStruct fields (2 in kSharedStructA + 2 in kSharedStructB) + 4 regular strings = 8+!
assert int(m_tb.group(1)) >= 8, f"Expected >=8 encrypted strings in tier_b_business.cpp (including all 4 dual ConstantStruct fields), got {m_tb.group(1)}"
assert "pass=flattening" in pass_log, "Missing flattening pass log"
assert "pass=substitution" in pass_log, "Missing substitution pass log"
assert "_ZN8LocUtils20tier_b_state_machineEi pass=flattening" in pass_log, "LocUtils::tier_b_state_machine must be flattened"
assert "_ZN8LocUtils20tier_b_state_machineEi pass=substitution" in pass_log, "LocUtils::tier_b_state_machine must be substituted"
for line in pass_log.splitlines():
    if "[obf-pass] func=" in line:
        for tp in ("func=_ZNSt", "func=_ZNKSt", "func=_ZSt", "func=_ZN5Eigen", "func=_ZNK5Eigen"):
            assert tp not in line, f"Third-party template function should have been skipped from CFG obf: {line}"
print(f"[OK] build_pass.log: Tier-A ran str(priority=101) ONLY; Tier-B ran str(encrypted={m_tb.group(1)}, all 4 ConstantStruct fields included)+sub+fla on internal funcs (0 third-party STL/Eigen CFG obf)")

bin_path = work / "stage/bin/hardened_probe_bin"
dyn = subprocess.check_output(["readelf", "-d", str(bin_path)], text=True)
assert "libgomp.so.1" in dyn, f"Missing libgomp.so.1 in DT_NEEDED:\n{dyn}"
assert "libtbb.so.2" in dyn, f"Missing libtbb.so.2 in DT_NEEDED:\n{dyn}"
assert "libomp.so" not in dyn, f"Forbidden libomp.so found in DT_NEEDED:\n{dyn}"
assert "(RUNPATH)" in dyn and "[$ORIGIN/../libs]" in dyn, f"Bad RUNPATH:\n{dyn}"
assert "(RPATH)" not in dyn, f"Forbidden RPATH:\n{dyn}"
print("[OK] DT_NEEDED has libgomp.so.1 + libtbb.so.2, ZERO libomp.so; exact RUNPATH=$ORIGIN/../libs")

sec = subprocess.check_output(["readelf", "-SW", str(bin_path)], text=True)
for forbidden in (".symtab", ".strtab", ".comment", ".note.gnu.build-id"):
    assert f" {forbidden} " not in sec, f"Forbidden section {forbidden} remained!"
print("[OK] ZERO .symtab, .strtab, .comment, .note.gnu.build-id")

raw = bin_path.read_bytes()
for secret in (
    b"CANARY_STATIC_INIT_SECRET_TOKEN_98765",
    b"CANARY_RUNTIME_OBF_TOKEN_XYZ_1511",
    b"CANARY_SHARED_STRUCT_DUAL_1511",
    b"CANARY_SHARED_STRUCT_PAIR_2026",
    b"CANARY_TIER_A_STR_ONLY_1511",
    b"CLANG_OBF_STD_RUNTIME_ERROR_OK",
    b"TestInternalDerived",
    b"TestInternalBase",
    b"RuntimeWsRequestHandler",
    b"MappingGlobalConfig",
    b"8LocUtils",
):
    assert secret not in raw, f"Plaintext token leaked in binary: {secret!r}"
print("[OK] ZERO plaintext canary strings (Tier-A + Tier-B + dual ConstantStruct) & fail-closed internal RTTI on disk")
PY

echo "=== [5/5] Execute hardened aarch64 binary under qemu-aarch64-static ==="
QEMU_OUT="$(qemu-aarch64-static -L "$SYSROOT" "$WORK_DIR/stage/bin/hardened_probe_bin")"
echo "$QEMU_OUT"

grep -qx "PROBE_A_GCC_TO_CLANG_EXC=PASS" <<< "$QEMU_OUT"
grep -qx "PROBE_A_CLANG_TO_GCC_EXC=PASS" <<< "$QEMU_OUT"
grep -qx "PROBE_B_INTERNAL_DYNCAST=PASS" <<< "$QEMU_OUT"
grep -qx "PROBE_B_EXTERNAL_DYNCAST=PASS" <<< "$QEMU_OUT"
grep -qx "PROBE_C_STATIC_INIT_101=CANARY_STATIC_INIT_SECRET_TOKEN_98765" <<< "$QEMU_OUT"
grep -qx "PROBE_D_TBB_PSTL_AND_GOMP=PASS (164224)" <<< "$QEMU_OUT"
grep -qx "PROBE_E_OBF_SM=11 CANARY=CANARY_RUNTIME_OBF_TOKEN_XYZ_1511" <<< "$QEMU_OUT"
grep -qx "PROBE_F_SHARED_STRUCT_DUAL=PASS" <<< "$QEMU_OUT"
grep -qx "PROBE_G_TIER_A_STR=CANARY_TIER_A_STR_ONLY_1511" <<< "$QEMU_OUT"
grep -qx "PROBE_H_ARM_NEON=PASS (20)" <<< "$QEMU_OUT"
grep -qx "PROBE_I_POCO_ATOMIC_ABI=PASS" <<< "$QEMU_OUT"

echo "=== ALL 9 QEMU AARCH64 PROBES PASSED ==="
