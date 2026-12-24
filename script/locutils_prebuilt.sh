#!/bin/bash
# Manage the prebuilt LocUtils install cached inside the RK3588 Docker image.
# Supports both standard GCC shared builds (libLocUtils.so) and hardened Clang
# static builds (libLocUtils.a) with profile-scoped cache keys.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKSPACE_DIR="$(dirname "$SCRIPT_DIR")"
DEFAULT_SRC_DIR="$WORKSPACE_DIR/src/loc_map"
DEFAULT_INSTALL_DIR="$WORKSPACE_DIR/install"
PREBUILT_DIR="${RK3588_PREBUILT_LOCUTILS_DIR:-$WORKSPACE_DIR/prebuilt_locutils}"
MANIFEST_FILE="$PREBUILT_DIR/manifest.env"
HARDENED_RELEASE="${RK3588_HARDENED_RELEASE:-0}"
OBF_MANIFEST="${RK3588_OBF_MANIFEST:-/opt/rk3588/obf/manifest.env}"

print_info() { echo "[prebuilt-locutils] $*"; }
print_warn() { echo "[prebuilt-locutils] WARN: $*" >&2; }

usage() {
    cat <<EOF
Usage:
  $0 hash [loc_map_dir]
  $0 cache-key [loc_map_dir]
  $0 restore [loc_map_dir] [install_dir]
  $0 save <locutils_tree_hash> [source_ref] [install_dir]
  $0 status
EOF
}

is_hardened_enabled() {
    case "$HARDENED_RELEASE" in
        1|true|TRUE|yes|YES|on|ON) return 0 ;;
        *) return 1 ;;
    esac
}

current_compiler_profile() {
    if is_hardened_enabled; then
        echo "${RK3588_COMPILER_PROFILE:-clang18-hardened}"
    else
        echo "${RK3588_COMPILER_PROFILE:-gcc9-shared}"
    fi
}

current_static_mode() {
    if is_hardened_enabled; then
        echo "static"
    else
        echo "shared"
    fi
}

current_obfuscator_sha() {
    if ! is_hardened_enabled; then
        echo "none"
        return 0
    fi
    if [ -n "${RK3588_OBFUSCATOR_SHA:-}" ]; then
        echo "$RK3588_OBFUSCATOR_SHA"
        return 0
    fi
    if [ -f "$OBF_MANIFEST" ]; then
        (
            # shellcheck disable=SC1090
            source "$OBF_MANIFEST"
            printf '%s\n' "${OBFUSCATOR_PLUGIN_SHA256:-}"
        )
        return 0
    fi
    echo ""
}

current_obfuscator_seed() {
    if ! is_hardened_enabled; then
        echo "none"
        return 0
    fi
    echo "${RK3588_OBF_SEED:-random}"
}

content_hash_locutils() {
    local loc_map_dir="$1"
    local locutils_dir="$loc_map_dir/LocUtils"

    if [ ! -d "$locutils_dir" ]; then
        print_warn "LocUtils source not found: $locutils_dir"
        return 1
    fi

    (
        cd "$locutils_dir"
        find . \
            \( -path './.git' -o -path './.cache' -o -path './build' -o -path './build-*' \
               -o -path './install' -o -path './libs' -o -path './__pycache__' \) -prune \
            -o -type f -print0 \
            | LC_ALL=C sort -z \
            | xargs -0 sha256sum \
            | sha256sum \
            | awk '{print "sha256:" $1}'
    )
}

hash_locutils() {
    local loc_map_dir="${1:-$DEFAULT_SRC_DIR}"

    if git -C "$loc_map_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git -C "$loc_map_dir" config --global --add safe.directory "$loc_map_dir" >/dev/null 2>&1 || true
        if git -C "$loc_map_dir" rev-parse --verify HEAD:LocUtils >/dev/null 2>&1; then
            if git -C "$loc_map_dir" diff --quiet -- LocUtils \
               && git -C "$loc_map_dir" diff --cached --quiet -- LocUtils \
               && [ -z "$(git -C "$loc_map_dir" ls-files -o --exclude-standard LocUtils)" ]; then
                git -C "$loc_map_dir" rev-parse HEAD:LocUtils
                return 0
            fi
        fi
    fi

    content_hash_locutils "$loc_map_dir"
}

cache_key_locutils() {
    local loc_map_dir="${1:-$DEFAULT_SRC_DIR}"
    local src_hash compiler_profile static_mode obf_sha obf_seed
    src_hash="$(hash_locutils "$loc_map_dir")"
    compiler_profile="$(current_compiler_profile)"
    static_mode="$(current_static_mode)"
    obf_sha="$(current_obfuscator_sha)"
    obf_seed="$(current_obfuscator_seed)"
    if is_hardened_enabled && { [ -z "$obf_sha" ] || [ "$obf_sha" = "unknown" ] || [ "$obf_sha" = "none" ]; }; then
        print_warn "hardened mode requires a valid obfuscator plugin SHA"
        return 2
    fi
    printf '%s|%s|%s|%s|%s\n' "$src_hash" "$compiler_profile" "$static_mode" "$obf_sha" "$obf_seed"
}

quote_manifest_value() {
    local value="$1"
    value="${value//\'/\'\"\'\"\'}"
    printf "'%s'" "$value"
}

validate_install_dir() {
    local install_dir="$1"
    local static_mode="${2:-$(current_static_mode)}"
    local missing=0
    local lib_path="$install_dir/lib/libLocUtils.so"
    if [ "$static_mode" = "static" ]; then
        lib_path="$install_dir/lib/libLocUtils.a"
    fi

    local required_paths=(
        "$install_dir/share/LocUtils/locutils-config.cmake"
        "$lib_path"
        "$install_dir/include/LocUtils/srv/ros1/updateWaypoints.h"
    )

    for path in "${required_paths[@]}"; do
        if [ ! -e "$path" ]; then
            print_warn "missing required LocUtils install file: $path"
            missing=1
        fi
    done

    return "$missing"
}

save_prebuilt() {
    local locutils_tree_hash="$1"
    local source_ref="${2:-unknown}"
    local install_dir="${3:-$DEFAULT_INSTALL_DIR}"
    local compiler_profile static_mode obf_sha obf_seed cache_key

    compiler_profile="$(current_compiler_profile)"
    static_mode="$(current_static_mode)"
    obf_sha="$(current_obfuscator_sha)"
    obf_seed="$(current_obfuscator_seed)"
    if is_hardened_enabled && { [ -z "$obf_sha" ] || [ "$obf_sha" = "unknown" ] || [ "$obf_sha" = "none" ]; }; then
        print_warn "refusing to save hardened prebuilt cache without verified obfuscator SHA"
        return 2
    fi
    if is_hardened_enabled && [ "$obf_seed" = "random" ]; then
        print_warn "refusing to save hardened prebuilt cache when RK3588_OBF_SEED is unset/non-deterministic"
        return 2
    fi
    cache_key="${locutils_tree_hash}|${compiler_profile}|${static_mode}|${obf_sha}|${obf_seed}"

    validate_install_dir "$install_dir" "$static_mode"

    rm -rf "$PREBUILT_DIR/install"
    mkdir -p "$PREBUILT_DIR"
    rsync -a --delete "$install_dir/" "$PREBUILT_DIR/install/"

    {
        printf 'LOCUTILS_TREE_HASH=%s\n' "$(quote_manifest_value "$locutils_tree_hash")"
        printf 'LOCUTILS_COMPILER_PROFILE=%s\n' "$(quote_manifest_value "$compiler_profile")"
        printf 'LOCUTILS_STATIC_MODE=%s\n' "$(quote_manifest_value "$static_mode")"
        printf 'LOCUTILS_OBFUSCATOR_SHA=%s\n' "$(quote_manifest_value "$obf_sha")"
        printf 'LOCUTILS_OBF_SEED=%s\n' "$(quote_manifest_value "$obf_seed")"
        printf 'LOCUTILS_CACHE_KEY=%s\n' "$(quote_manifest_value "$cache_key")"
        printf 'LOCUTILS_SOURCE_REF=%s\n' "$(quote_manifest_value "$source_ref")"
        printf 'LOCUTILS_PREBUILT_AT=%s\n' "$(quote_manifest_value "$(date -u +'%Y-%m-%dT%H:%M:%SZ')")"
    } > "$MANIFEST_FILE"

    print_info "saved LocUtils prebuilt install: cache_key=$cache_key source_ref=$source_ref"
}

restore_prebuilt() {
    local loc_map_dir="${1:-$DEFAULT_SRC_DIR}"
    local install_dir="${2:-$DEFAULT_INSTALL_DIR}"

    if [ ! -f "$MANIFEST_FILE" ]; then
        print_warn "manifest not found: $MANIFEST_FILE"
        return 2
    fi

    # shellcheck disable=SC1090
    source "$MANIFEST_FILE"

    local expected_hash="${LOCUTILS_TREE_HASH:-}"
    if [ -z "$expected_hash" ]; then
        print_warn "manifest missing LOCUTILS_TREE_HASH"
        return 2
    fi

    local expected_profile="${LOCUTILS_COMPILER_PROFILE:-gcc9-shared}"
    local expected_static="${LOCUTILS_STATIC_MODE:-shared}"
    local expected_obf="${LOCUTILS_OBFUSCATOR_SHA:-none}"
    local expected_seed="${LOCUTILS_OBF_SEED:-none}"

    local current_hash current_profile current_static current_obf current_seed
    current_hash="$(hash_locutils "$loc_map_dir")"
    current_profile="$(current_compiler_profile)"
    current_static="$(current_static_mode)"
    current_obf="$(current_obfuscator_sha)"
    current_seed="$(current_obfuscator_seed)"

    if is_hardened_enabled; then
        if [ -z "$current_obf" ] || [ "$current_obf" = "unknown" ] || [ "$current_obf" = "none" ] \
           || [ -z "$expected_obf" ] || [ "$expected_obf" = "unknown" ] || [ "$expected_obf" = "none" ]; then
            print_warn "refusing hardened restore with missing/unknown obfuscator SHA"
            return 2
        fi
        if [ "$current_seed" = "random" ] || [ "$expected_seed" = "random" ]; then
            print_warn "refusing hardened restore when RK3588_OBF_SEED is non-deterministic/unset"
            return 2
        fi
    fi

    if [ "$current_hash" != "$expected_hash" ]; then
        print_warn "hash mismatch: current=$current_hash prebuilt=$expected_hash"
        return 2
    fi
    if [ "$current_profile" != "$expected_profile" ] \
       || [ "$current_static" != "$expected_static" ] \
       || [ "$current_obf" != "$expected_obf" ] \
       || [ "$current_seed" != "$expected_seed" ]; then
        print_warn "profile mismatch: current=($current_profile,$current_static,$current_obf,$current_seed) prebuilt=($expected_profile,$expected_static,$expected_obf,$expected_seed)"
        return 2
    fi

    validate_install_dir "$PREBUILT_DIR/install" "$current_static"

    mkdir -p "$install_dir"
    rsync -a --delete "$PREBUILT_DIR/install/" "$install_dir/"
    print_info "restored matching prebuilt LocUtils install: hash=$current_hash profile=$current_profile"
}

status_prebuilt() {
    if [ -f "$MANIFEST_FILE" ]; then
        cat "$MANIFEST_FILE"
    else
        print_warn "manifest not found: $MANIFEST_FILE"
        return 2
    fi
}

cmd="${1:-}"
case "$cmd" in
    hash)
        shift
        hash_locutils "${1:-$DEFAULT_SRC_DIR}"
        ;;
    cache-key)
        shift
        cache_key_locutils "${1:-$DEFAULT_SRC_DIR}"
        ;;
    restore)
        shift
        restore_prebuilt "${1:-$DEFAULT_SRC_DIR}" "${2:-$DEFAULT_INSTALL_DIR}"
        ;;
    save)
        shift
        if [ $# -lt 1 ]; then
            usage >&2
            exit 2
        fi
        save_prebuilt "$1" "${2:-unknown}" "${3:-$DEFAULT_INSTALL_DIR}"
        ;;
    status)
        status_prebuilt
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
