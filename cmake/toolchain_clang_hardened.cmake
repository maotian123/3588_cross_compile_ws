# RK3588 aarch64 Ubuntu 20.04 / ROS1 Noetic hardened Clang 18 cross-compile toolchain.
# Pins Clang 18 against the target GCC 9.4.0 libstdc++ ABI (_GLIBCXX_USE_CXX11_ABI=1,
# GLIBCXX <= 3.4.28, GLIBC <= 2.31) and GNU libgomp (never host libc++ or libomp).

set(CMAKE_SYSTEM_NAME Linux)
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(CMAKE_LIBRARY_ARCHITECTURE aarch64-linux-gnu)

get_filename_component(_TOOLCHAIN_CMAKE_DIR "${CMAKE_CURRENT_LIST_FILE}" DIRECTORY)
get_filename_component(_WORKSPACE_DIR "${_TOOLCHAIN_CMAKE_DIR}/.." ABSOLUTE)

if(DEFINED ENV{RK3588_CROSS_COMPILE_SYSROOT} AND NOT "$ENV{RK3588_CROSS_COMPILE_SYSROOT}" STREQUAL "")
    set(CMAKE_SYSROOT "$ENV{RK3588_CROSS_COMPILE_SYSROOT}")
elseif(DEFINED RK3588_CROSS_COMPILE_SYSROOT AND NOT "${RK3588_CROSS_COMPILE_SYSROOT}" STREQUAL "")
    set(CMAKE_SYSROOT "${RK3588_CROSS_COMPILE_SYSROOT}")
else()
    message(FATAL_ERROR "RK3588_CROSS_COMPILE_SYSROOT is not set.")
endif()

find_program(_RK3588_CLANG_C NAMES clang-18)
find_program(_RK3588_CLANG_CXX NAMES clang++-18)
find_program(_RK3588_GCC_CROSS_CXX NAMES aarch64-linux-gnu-g++)
find_program(_RK3588_AR NAMES llvm-ar-18 aarch64-linux-gnu-ar)
find_program(_RK3588_RANLIB NAMES llvm-ranlib-18 aarch64-linux-gnu-ranlib)
find_program(_RK3588_STRIP NAMES aarch64-linux-gnu-strip)

if(NOT _RK3588_CLANG_C OR NOT _RK3588_CLANG_CXX)
    message(FATAL_ERROR "clang-18 / clang++-18 not found in hardened RK3588 toolchain image.")
endif()
if(NOT _RK3588_GCC_CROSS_CXX)
    message(FATAL_ERROR "aarch64-linux-gnu-g++ (GCC 9.4.0 cross runtime/headers) not found.")
endif()

set(CMAKE_C_COMPILER "${_RK3588_CLANG_C}" CACHE FILEPATH "" FORCE)
set(CMAKE_CXX_COMPILER "${_RK3588_CLANG_CXX}" CACHE FILEPATH "" FORCE)
set(RK3588_GCC_CROSS_CXX "${_RK3588_GCC_CROSS_CXX}" CACHE FILEPATH "GCC 9.4.0 cross C++ compiler for native libgomp OpenMP hot-loop TUs" FORCE)
set(CMAKE_C_COMPILER_TARGET aarch64-linux-gnu CACHE STRING "" FORCE)
set(CMAKE_CXX_COMPILER_TARGET aarch64-linux-gnu CACHE STRING "" FORCE)
if(_RK3588_AR)
    set(CMAKE_AR "${_RK3588_AR}" CACHE FILEPATH "" FORCE)
endif()
if(_RK3588_RANLIB)
    set(CMAKE_RANLIB "${_RK3588_RANLIB}" CACHE FILEPATH "" FORCE)
endif()
if(_RK3588_STRIP)
    set(CMAKE_STRIP "${_RK3588_STRIP}" CACHE FILEPATH "" FORCE)
endif()

# Strictly pin cross GCC 9.4.0 (target RK3588 Ubuntu 20.04 ABI) via -dumpfullversion
# and fail closed if version != 9.4.0 or any cross libgcc/libstdc++ directory is missing.
execute_process(
    COMMAND "${_RK3588_GCC_CROSS_CXX}" -dumpfullversion
    OUTPUT_VARIABLE _RK3588_GCC_FULL_VER
    OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _RK3588_GCC_FULL_VER_RC
)
if(NOT _RK3588_GCC_FULL_VER_RC EQUAL 0 OR NOT "${_RK3588_GCC_FULL_VER}" STREQUAL "9.4.0")
    message(FATAL_ERROR "Expected exact aarch64-linux-gnu-g++ 9.4.0 (target RK3588 ABI), got '${_RK3588_GCC_FULL_VER}'.")
endif()

execute_process(
    COMMAND "${_RK3588_GCC_CROSS_CXX}" -dumpversion
    OUTPUT_VARIABLE _RK3588_GCC_VER
    OUTPUT_STRIP_TRAILING_WHITESPACE
    RESULT_VARIABLE _RK3588_GCC_VER_RC
)
if(NOT _RK3588_GCC_VER_RC EQUAL 0 OR NOT "${_RK3588_GCC_VER}" MATCHES "^9(\\.|$)")
    message(FATAL_ERROR "Expected aarch64-linux-gnu-g++ major version 9, got '${_RK3588_GCC_VER}'.")
endif()

set(_RK3588_GCC_CROSS_LIB_DIR "/usr/lib/gcc-cross/aarch64-linux-gnu/${_RK3588_GCC_VER}")
set(_RK3588_GCC_CROSS_INC_DIR "${_RK3588_GCC_CROSS_LIB_DIR}/include")
set(_RK3588_LIBSTDCXX_INC_DIR "/usr/aarch64-linux-gnu/include/c++/${_RK3588_GCC_VER}")
set(_RK3588_LIBSTDCXX_ARCH_INC_DIR "${_RK3588_LIBSTDCXX_INC_DIR}/aarch64-linux-gnu")

foreach(_req_dir "${_RK3588_GCC_CROSS_LIB_DIR}" "${_RK3588_GCC_CROSS_INC_DIR}" "${_RK3588_LIBSTDCXX_INC_DIR}" "${_RK3588_LIBSTDCXX_ARCH_INC_DIR}")
    if(NOT EXISTS "${_req_dir}")
        message(FATAL_ERROR "Required GCC 9.x cross directory missing (refusing host fallback): ${_req_dir}")
    endif()
endforeach()

set(CMAKE_FIND_ROOT_PATH
    "${_WORKSPACE_DIR}/install"
    "${CMAKE_SYSROOT}"
    "${CMAKE_SYSROOT}/opt/ros/noetic"
    "${CMAKE_SYSROOT}/usr"
    "${CMAKE_SYSROOT}/usr/local"
)

set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)

set(_SYSROOT_LIB "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu")
set(_SYSROOT_BASE_LIB "${CMAKE_SYSROOT}/lib/aarch64-linux-gnu")
set(_USR_LIB "${CMAKE_SYSROOT}/usr/lib")
set(_LOCAL_LIB "${CMAKE_SYSROOT}/usr/local/lib")
set(_ROS_LIB "${CMAKE_SYSROOT}/opt/ros/noetic/lib")
set(_INSTALL_LIB "${_WORKSPACE_DIR}/install/lib")

list(APPEND CMAKE_LIBRARY_PATH
    "${_INSTALL_LIB}"
    "${_SYSROOT_LIB}"
    "${_SYSROOT_BASE_LIB}"
    "${_USR_LIB}"
    "${_LOCAL_LIB}"
    "${_ROS_LIB}"
)

# Force Clang to use GCC 9.4.0 libstdc++ headers & ABI, and never host libc++ or x86_64 dirs.
set(_RK3588_CXX_STDLIB_INC "")
if(EXISTS "${_RK3588_LIBSTDCXX_INC_DIR}")
    string(APPEND _RK3588_CXX_STDLIB_INC " -isystem ${_RK3588_LIBSTDCXX_INC_DIR}")
endif()
if(EXISTS "${_RK3588_LIBSTDCXX_ARCH_INC_DIR}")
    string(APPEND _RK3588_CXX_STDLIB_INC " -isystem ${_RK3588_LIBSTDCXX_ARCH_INC_DIR}")
endif()
if(EXISTS "${_RK3588_LIBSTDCXX_INC_DIR}/backward")
    string(APPEND _RK3588_CXX_STDLIB_INC " -isystem ${_RK3588_LIBSTDCXX_INC_DIR}/backward")
endif()

# Never expose GCC compiler-internal headers via -isystem before Clang 18's builtin
# resource dir (otherwise GCC's <arm_neon.h>/<stddef.h>/<stdarg.h> shadow Clang 18's
# builtins and fail on __Float16x4_t). Use -idirafter only so Clang builtins and
# sysroot headers always win while GCC's <omp.h> remains discoverable for find_package(OpenMP).
#
# Define -DPOCO_HAVE_GCC_ATOMICS so Ubuntu 20.04 Poco 1.9.2 <Poco/AtomicCounter.h>
# matches GCC 9's 4-byte lock-free int ABI in libPocoFoundation.so.62: Clang 18
# reports __GNUC__=4, __GNUC_MINOR__=2 on aarch64 (not x86_64/i386), which fails
# both #elif guards in AtomicCounter.h:36-42 and silently falls back to a 56-byte
# FastMutex struct, causing mutex deadlock/corruption across DSO boundaries.
set(_RK3588_COMMON_FLAGS
    "--target=aarch64-linux-gnu --sysroot=${CMAKE_SYSROOT} --gcc-toolchain=/usr -fno-lto -D_GNU_SOURCE -DPOCO_HAVE_GCC_ATOMICS -idirafter ${_RK3588_GCC_CROSS_INC_DIR}"
)

set(CMAKE_C_FLAGS
    "${CMAKE_C_FLAGS} ${_RK3588_COMMON_FLAGS}"
    CACHE STRING "" FORCE
)
set(CMAKE_CXX_FLAGS_INIT
    "-Wno-enum-constexpr-conversion -Wno-c++11-narrowing"
)
set(CMAKE_CXX_FLAGS
    "${CMAKE_CXX_FLAGS} ${_RK3588_COMMON_FLAGS} -stdlib=libstdc++ -D_GLIBCXX_USE_CXX11_ABI=1 -DBOOST_THREAD_POSIX -Wno-enum-constexpr-conversion -Wno-c++11-narrowing ${_RK3588_CXX_STDLIB_INC}"
    CACHE STRING "" FORCE
)

# Reject host x86_64 and libc++ leakage at configure time.
foreach(_flag_var CMAKE_C_FLAGS CMAKE_CXX_FLAGS CMAKE_EXE_LINKER_FLAGS CMAKE_SHARED_LINKER_FLAGS)
    if("${${_flag_var}}" MATCHES "x86_64-linux-gnu|-stdlib=libc\\+\\+|-lc\\+\\+|-lomp\\b")
        message(FATAL_ERROR "Forbidden host/libc++/libomp reference detected in ${_flag_var}: ${${_flag_var}}")
    endif()
endforeach()

# Use GNU aarch64-linux-gnu-ld with full sysroot -rpath-link (strictly link-time
# search; never emits DT_RPATH or alters DT_RUNPATH=$ORIGIN/../libs), explicit
# --enable-new-dtags, -fno-lto (safe mixed GCC-9 OpenMP + Clang-18 linking), and
# --allow-shlib-undefined (matching cmake/toolchain.cmake because sysroot_base omits
# transitive runtime-only board DSOs such as libapr-1.so.0 needed by liblog4cxx.so;
# all direct symbols in our objects and static archives still fail closed on link).
set(_RK3588_EXTRA_RPATH_LINK "")
foreach(_sub_dir
        "${_SYSROOT_LIB}/blas"
        "${_SYSROOT_LIB}/lapack"
        "${_SYSROOT_LIB}/hdf5/serial"
        "${_SYSROOT_LIB}/openmpi/lib"
        "${_SYSROOT_LIB}/mesa"
        "${CMAKE_SYSROOT}/lib")
    if(EXISTS "${_sub_dir}")
        string(APPEND _RK3588_EXTRA_RPATH_LINK ",-rpath-link,${_sub_dir}")
    endif()
endforeach()

set(_RK3588_BASE_LINK_FLAGS
    "--target=aarch64-linux-gnu --sysroot=${CMAKE_SYSROOT} --gcc-toolchain=/usr -fno-lto -stdlib=libstdc++ -B/usr/aarch64-linux-gnu/bin -L${_RK3588_GCC_CROSS_LIB_DIR} -L${_SYSROOT_LIB} -L${_SYSROOT_BASE_LIB} -L${_USR_LIB} -L${_LOCAL_LIB} -L${_ROS_LIB} -L${_INSTALL_LIB} -Wl,--enable-new-dtags,--allow-shlib-undefined,-rpath-link,${_INSTALL_LIB},-rpath-link,${_SYSROOT_LIB},-rpath-link,${_SYSROOT_BASE_LIB},-rpath-link,${_USR_LIB},-rpath-link,${_LOCAL_LIB},-rpath-link,${_ROS_LIB}${_RK3588_EXTRA_RPATH_LINK}"
)
set(CMAKE_EXE_LINKER_FLAGS_INIT "${_RK3588_BASE_LINK_FLAGS}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "${_RK3588_BASE_LINK_FLAGS}")
set(CMAKE_EXE_LINKER_FLAGS "${CMAKE_EXE_LINKER_FLAGS} ${_RK3588_BASE_LINK_FLAGS}" CACHE STRING "" FORCE)
set(CMAKE_SHARED_LINKER_FLAGS "${CMAKE_SHARED_LINKER_FLAGS} ${_RK3588_BASE_LINK_FLAGS}" CACHE STRING "" FORCE)

# Pin OpenMP to GNU libgomp so Clang never links host/LLVM libomp.so.5.
set(OpenMP_C_FLAGS "-fopenmp=libgomp" CACHE STRING "" FORCE)
set(OpenMP_CXX_FLAGS "-fopenmp=libgomp" CACHE STRING "" FORCE)
set(OpenMP_C_LIB_NAMES "gomp" CACHE STRING "" FORCE)
set(OpenMP_CXX_LIB_NAMES "gomp" CACHE STRING "" FORCE)
set(_RK3588_LIBGOMP "")
foreach(_gomp_dir "${_SYSROOT_LIB}" "${_SYSROOT_BASE_LIB}" "${_RK3588_GCC_CROSS_LIB_DIR}" "/usr/aarch64-linux-gnu/lib")
    foreach(_gomp_name "libgomp.so" "libgomp.so.1")
        if(EXISTS "${_gomp_dir}/${_gomp_name}")
            set(_RK3588_LIBGOMP "${_gomp_dir}/${_gomp_name}")
            break()
        endif()
    endforeach()
    if(_RK3588_LIBGOMP)
        break()
    endif()
endforeach()
if(_RK3588_LIBGOMP)
    set(OpenMP_gomp_LIBRARY "${_RK3588_LIBGOMP}" CACHE FILEPATH "" FORCE)
endif()

set(ENV{PKG_CONFIG_SYSROOT_DIR} "${CMAKE_SYSROOT}")
set(ENV{PKG_CONFIG_LIBDIR}
    "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/pkgconfig:${CMAKE_SYSROOT}/usr/lib/pkgconfig:${CMAKE_SYSROOT}/usr/share/pkgconfig:${CMAKE_SYSROOT}/usr/local/lib/pkgconfig:${CMAKE_SYSROOT}/opt/ros/noetic/lib/pkgconfig"
)
set(ENV{PKG_CONFIG_PATH} "$ENV{PKG_CONFIG_LIBDIR}")

set(BOOST_ROOT "${CMAKE_SYSROOT}/usr" CACHE PATH "" FORCE)
set(Boost_INCLUDE_DIR "${CMAKE_SYSROOT}/usr/include" CACHE PATH "" FORCE)
set(Boost_LIBRARY_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu" CACHE PATH "" FORCE)
set(Boost_NO_SYSTEM_PATHS ON CACHE BOOL "" FORCE)
set(Boost_NO_BOOST_CMAKE ON CACHE BOOL "" FORCE)

if(EXISTS "${CMAKE_SYSROOT}/usr/include/eigen3")
    set(EIGEN3_INCLUDE_DIR "${CMAKE_SYSROOT}/usr/include/eigen3" CACHE PATH "" FORCE)
    set(Eigen3_DIR "${CMAKE_SYSROOT}/usr/share/eigen3/cmake" CACHE PATH "" FORCE)
    include_directories(SYSTEM "${EIGEN3_INCLUDE_DIR}")
endif()

set(PCL_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/pcl" CACHE PATH "" FORCE)
set(OpenCV_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/opencv4" CACHE PATH "" FORCE)
set(GeographicLib_DIR "${CMAKE_SYSROOT}/usr/share/cmake/geographiclib" CACHE PATH "" FORCE)
set(yaml-cpp_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/yaml-cpp" CACHE PATH "" FORCE)
set(Sophus_DIR "${CMAKE_SYSROOT}/usr/local/share/sophus/cmake" CACHE PATH "" FORCE)

set(Qt5_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/Qt5" CACHE PATH "" FORCE)
set(Qt5Widgets_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/Qt5Widgets" CACHE PATH "" FORCE)
set(Qt5OpenGL_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/Qt5OpenGL" CACHE PATH "" FORCE)
set(Qt5Charts_DIR "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/cmake/Qt5Charts" CACHE PATH "" FORCE)
set(QT_QMAKE_EXECUTABLE "/usr/bin/qmake" CACHE FILEPATH "" FORCE)

set(Python3_EXECUTABLE /usr/bin/python3 CACHE FILEPATH "" FORCE)
set(Python3_INCLUDE_DIR "${CMAKE_SYSROOT}/usr/include/python3.8" CACHE PATH "" FORCE)
set(Python3_LIBRARY "${CMAKE_SYSROOT}/usr/lib/aarch64-linux-gnu/libpython3.8.so" CACHE FILEPATH "" FORCE)
set(PYTHON_SOABI "cpython-38-aarch64-linux-gnu" CACHE STRING "" FORCE)
set(PYBIND11_PYTHON_VERSION 3.8 CACHE STRING "" FORCE)
set(PYBIND11_FINDPYTHON ON CACHE BOOL "" FORCE)

set(SM_RUN_RESULT 0 CACHE STRING "" FORCE)
set(SM_RUN_RESULT__TRYRUN_OUTPUT "PTHREAD_RWLOCK_PREFER_READER_NP" CACHE STRING "" FORCE)
set(USE_THIRDPARTY_SHARED_MUTEX OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)

# Expose obfuscator plugin and post-build ELF hardener paths to downstream CMake.
if(DEFINED ENV{RK3588_OBF_PLUGIN} AND EXISTS "$ENV{RK3588_OBF_PLUGIN}")
    set(RK3588_OBF_PLUGIN "$ENV{RK3588_OBF_PLUGIN}" CACHE FILEPATH "LLVM obfuscator plugin" FORCE)
elseif(EXISTS "/opt/rk3588/obf/libLLVMObfuscator.so")
    set(RK3588_OBF_PLUGIN "/opt/rk3588/obf/libLLVMObfuscator.so" CACHE FILEPATH "LLVM obfuscator plugin" FORCE)
endif()

if(DEFINED ENV{RK3588_HARDEN_ELF_SCRIPT} AND EXISTS "$ENV{RK3588_HARDEN_ELF_SCRIPT}")
    set(RK3588_HARDEN_ELF_SCRIPT "$ENV{RK3588_HARDEN_ELF_SCRIPT}" CACHE FILEPATH "Post-build ELF hardener" FORCE)
elseif(EXISTS "${_WORKSPACE_DIR}/script/harden_elf_binary.py")
    set(RK3588_HARDEN_ELF_SCRIPT "${_WORKSPACE_DIR}/script/harden_elf_binary.py" CACHE FILEPATH "Post-build ELF hardener" FORCE)
endif()
