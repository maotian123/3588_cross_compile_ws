#!/usr/bin/env python3
"""Verify the RK3588 image supports the prebuilt LocUtils fast path."""

from __future__ import annotations

import os
import subprocess
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]


def require(condition: bool, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def read(path: str) -> str:
    return (REPO_ROOT / path).read_text(encoding="utf-8")


def main() -> None:
    locutils_prebuilt = REPO_ROOT / "script/locutils_prebuilt.sh"
    image_builder = REPO_ROOT / "script/build_prebuilt_locutils_image.sh"
    compile_sh = read("script/compile.sh")
    docker_build_sh = read("script/docker_build.sh")
    dockerfile = read("docker/Dockerfile.rk3588_cross_compile")

    require(locutils_prebuilt.exists(), "script/locutils_prebuilt.sh must exist")
    require(image_builder.exists(), "script/build_prebuilt_locutils_image.sh must exist")

    locutils_text = locutils_prebuilt.read_text(encoding="utf-8")
    image_builder_text = image_builder.read_text(encoding="utf-8")

    require("hash)" in locutils_text, "locutils_prebuilt.sh must expose a hash command")
    require("restore)" in locutils_text, "locutils_prebuilt.sh must expose a restore command")
    require("save)" in locutils_text, "locutils_prebuilt.sh must expose a save command")
    require("git -C" in locutils_text, "LocUtils hash must prefer git tree hashing")
    require("locutils-config.cmake" in locutils_text, "restore must validate LocUtils CMake config")
    require("libLocUtils.so" in locutils_text, "restore must validate libLocUtils.so")
    require("libLocUtils.a" in locutils_text, "restore must validate libLocUtils.a for hardened static mode")
    require("LOCUTILS_COMPILER_PROFILE" in locutils_text, "manifest must record compiler profile")
    require("LOCUTILS_STATIC_MODE" in locutils_text, "manifest must record static/shared mode")
    require("LOCUTILS_OBFUSCATOR_SHA" in locutils_text, "manifest must record obfuscator plugin sha")
    require("LOCUTILS_OBF_SEED" in locutils_text, "manifest must record obfuscator seed")
    require("diff --cached" in locutils_text, "git tree hash must detect staged changes")
    require("cache-key)" in locutils_text, "locutils_prebuilt.sh must expose a cache-key command")
    require("updateWaypoints.h" in locutils_text, "restore must validate generated service headers")

    require(
        "RK3588_USE_PREBUILT_LOCUTILS" in compile_sh,
        "compile.sh must gate the fast path with RK3588_USE_PREBUILT_LOCUTILS",
    )
    require(
        "restore_prebuilt_locutils_if_enabled" in compile_sh,
        "compile.sh must attempt restore before building LocUtils",
    )
    require(
        "LocUtils)" in compile_sh
        and compile_sh.index("restore_prebuilt_locutils_if_enabled") < compile_sh.index("configure_and_build"),
        "compile.sh must define restore before the build loop",
    )

    require("docker commit" in image_builder_text, "image builder must commit the prebuilt install into the image")
    require("locutils_prebuilt.sh save" in image_builder_text, "image builder must save LocUtils manifest")
    require("PREBUILT_LOCUTILS_TREE" in image_builder_text, "image builder must pass the source hash into the image")
    require("mktemp -d" in image_builder_text, "image builder must use a temporary build source")
    require("rsync -a" in image_builder_text, "image builder must copy loc_map to the temporary build source")
    require(
        '-v "$LOC_MAP_BUILD_SRC:/tmp/loc_map_src"' in image_builder_text,
        "image builder must mount the temporary loc_map source read-write",
    )
    require(
        "$LOC_MAP_REAL:/tmp/loc_map_src" not in image_builder_text,
        "image builder must not mount the real loc_map source read-write",
    )
    require(
        ':/tmp/loc_map_src:ro' not in image_builder_text,
        "image builder must not mount loc_map read-only",
    )

    require(
        "RK3588_PREBUILT_LOCUTILS_DIR" in dockerfile,
        "Dockerfile must define the prebuilt LocUtils location",
    )
    require(
        'RK3588_USE_PREBUILT_LOCUTILS="${RK3588_USE_PREBUILT_LOCUTILS:-0}"' in docker_build_sh,
        "docker_build.sh must forward RK3588_USE_PREBUILT_LOCUTILS into the container",
    )

    for rel in [
        "script/locutils_prebuilt.sh",
        "script/build_prebuilt_locutils_image.sh",
        "script/compile.sh",
    ]:
        subprocess.run(["bash", "-n", str(REPO_ROOT / rel)], check=True)

    hardened_dockerfile = REPO_ROOT / "docker/Dockerfile.rk3588_hardened"
    hardened_toolchain = REPO_ROOT / "cmake/toolchain_clang_hardened.cmake"
    harden_script = REPO_ROOT / "script/harden_elf_binary.py"
    require(hardened_dockerfile.exists(), "docker/Dockerfile.rk3588_hardened must exist")
    require(hardened_toolchain.exists(), "cmake/toolchain_clang_hardened.cmake must exist")
    require(harden_script.exists(), "script/harden_elf_binary.py must exist")
    toolchain_text = hardened_toolchain.read_text(encoding="utf-8")
    require("-dumpfullversion" in toolchain_text and '"9.4.0"' in toolchain_text,
            "toolchain_clang_hardened.cmake must strictly pin exact GCC 9.4.0 via -dumpfullversion")
    require("-isystem ${_RK3588_GCC_CROSS_INC_DIR}" not in toolchain_text and "-idirafter ${_RK3588_GCC_CROSS_INC_DIR}" in toolchain_text,
            "toolchain_clang_hardened.cmake must use -idirafter (never -isystem) for GCC cross include dir so Clang 18 builtin arm_neon.h wins")
    require("-Wno-enum-constexpr-conversion" in toolchain_text,
            "toolchain_clang_hardened.cmake must enable -Wno-enum-constexpr-conversion for Ubuntu 20.04 Boost 1.71 compatibility")
    subprocess.run(["python3", "-m", "py_compile", str(harden_script)], check=True)

    # Unit-test fail-closed nested RTTI classification in harden_elf_binary.py.
    import importlib.util
    spec = importlib.util.spec_from_file_location("harden_elf_binary", str(harden_script))
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)

    must_anonymize = [
        ("_ZTS23RuntimeWsRequestHandler", "23RuntimeWsRequestHandler"),
        ("_ZTS19MappingGlobalConfig", "19MappingGlobalConfig"),
        ("_ZTSN10loc_detail8InternalE", "N10loc_detail8InternalE"),
        ("_ZTS22ExtrinsicHandEyeFactor", "22ExtrinsicHandEyeFactor"),
        ("_ZTS16CabTripLocalizer", "16CabTripLocalizer"),
        ("_ZTS19FullNanoGicpBackend", "19FullNanoGicpBackend"),
        ("_ZTSSt23_Sp_counted_ptr_inplaceI23RuntimeWsRequestHandlerSaIS0_ELN9__gnu_cxx12_Lock_policyE2EE",
         "St23_Sp_counted_ptr_inplaceI23RuntimeWsRequestHandlerSaIS0_ELN9__gnu_cxx12_Lock_policyE2EE"),
        ("_ZTSN8LocUtils15NdtRegistrationE", "N8LocUtils15NdtRegistrationE"),
        ("_ZTSN12_GLOBAL__N_15StateE", "N12_GLOBAL__N_15StateE"),
        # Nested external-wrapped internal shapes (Azhe P1-4 + Xiaojie P1-1)
        ("_ZTSSt15_Sp_counted_ptrIPN8LocUtils15NdtRegistrationELN9__gnu_cxx12_Lock_policyE2EE",
         "St15_Sp_counted_ptrIPN8LocUtils15NdtRegistrationELN9__gnu_cxx12_Lock_policyE2EE"),
        ("_ZTSN5boost6detail17sp_counted_impl_pI22ExtrinsicHandEyeFactorEE",
         "N5boost6detail17sp_counted_impl_pI22ExtrinsicHandEyeFactorEE"),
        ("_ZTSN5boost6detail8function26void_function_obj_invoker1INS_3_bi6bind_tIvNS_4_mfi3mf1IvN8LocUtils15CloudSubscriberEiEENS3_5list2INS3_5valueIPS8_EENS_3argILi1EEEEEEEiEE",
         "N5boost6detail8function26void_function_obj_invoker1INS_3_bi6bind_tIvNS_4_mfi3mf1IvN8LocUtils15CloudSubscriberEiEENS3_5list2INS3_5valueIPS8_EENS_3argILi1EEEEEEEiEE"),
        ("_ZTSN5boost3_bi6bind_tIvNS_4_mfi3mf0Iv15LioMatchingFlowEENS0_5list1INS0_5valueIPS4_EEEEEE",
         "N5boost3_bi6bind_tIvNS_4_mfi3mf0Iv15LioMatchingFlowEENS0_5list1INS0_5valueIPS4_EEEEEE"),
        ("_ZTSN3ros27SubscriptionCallbackHelperTIRKN5boost10shared_ptrIKN8LocUtils10LidarFrameEEEvEE",
         "N3ros27SubscriptionCallbackHelperTIRKN5boost10shared_ptrIKN8LocUtils10LidarFrameEEEvEE"),
        ("_ZTSN3pcl10PointCloudIN8LocUtils13FullPointTypeEEE",
         "N3pcl10PointCloudIN8LocUtils13FullPointTypeEEE"),
        ("_ZTSSt10shared_ptrI23RuntimeWsRequestHandlerE",
         "St10shared_ptrI23RuntimeWsRequestHandlerE"),
    ]
    for sym, zts in must_anonymize:
        require(mod.is_internal_rtti(sym, zts), f"must anonymize internal RTTI: {zts}")

    must_preserve = [
        ("_ZTSSt13runtime_error", "St13runtime_error"),
        ("_ZTSSt9exception", "St9exception"),
        ("_ZTSN4YAML9ExceptionE", "N4YAML9ExceptionE"),
        ("_ZTSN4Poco9ExceptionE", "N4Poco9ExceptionE"),
        ("_ZTSN5boost6system12system_errorE", "N5boost6system12system_errorE"),
        ("_ZTSN3ros9ExceptionE", "N3ros9ExceptionE"),
        ("_ZTSN5gtsam21ValuesKeyDoesNotExistE", "N5gtsam21ValuesKeyDoesNotExistE"),
        ("_ZTSN3pcl10PointCloudINS_9PointXYZIEEE", "N3pcl10PointCloudINS_9PointXYZIEEE"),
        ("_ZTSN3pcl10PointCloudINS_8PointXYZEEE", "N3pcl10PointCloudINS_8PointXYZEEE"),
        ("_ZTSN8std_srvs7TriggerE", "N8std_srvs7TriggerE"),
        ("_ZTSN15message_filters10SubscriberIN11sensor_msgs12PointCloud2_ISaIvEEEEE",
         "N15message_filters10SubscriberIN11sensor_msgs12PointCloud2_ISaIvEEEEE"),
        ("_ZTSPKc", "PKc"),
    ]
    for sym, zts in must_preserve:
        require(not mod.is_internal_rtti(sym, zts), f"must preserve external RTTI: {zts}")

    print("[verify] prebuilt LocUtils fast path, hardened toolchain & fail-closed nested RTTI wiring ok")


if __name__ == "__main__":
    main()
