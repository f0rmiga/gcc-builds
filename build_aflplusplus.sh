#!/bin/bash

# Copyright (c) Thulio Ferraz Assis 2026
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.


# Builds AFL++ from the root of its sources: afl-cc and the GCC plugins for HOST_ARCH, the runtime,
# the driver and afl-fuzz for ARCH.

set -o errexit -o nounset -o pipefail

readonly install_dir="/var/install/aflplusplus"
readonly host_arch="${HOST_ARCH:-x86_64}"

case "${ARCH}" in
    aarch64) readonly target="aarch64-linux" ;;
    armv7)   readonly target="arm-linux-gnueabihf" ;;
    x86_64)  readonly target="x86_64-linux" ;;
    *)       >&2 echo "ERROR: Unsupported ARCH '${ARCH}'. Supported: x86_64, armv7, aarch64"; exit 1 ;;
esac

readonly target_prefix="/opt/gcc/same_version_cross/bin/${target}-"
readonly host_prefix="/opt/gcc/${host_arch}/bin/${host_arch}-linux-"

plugin_dirs=(/var/install/gcc/lib/gcc/"${target}"/*/plugin)
if [[ "${#plugin_dirs[@]}" -ne 1 || ! -f "${plugin_dirs[0]}/include/gcc-plugin.h" ]]; then
    >&2 echo "ERROR: expected exactly one GCC plugin directory, got: ${plugin_dirs[*]}"
    exit 1
fi
readonly plugin_dir="${plugin_dirs[0]}"

# gcc-plugin.h includes gmp.h, which GCC does not install.
readonly gmp_include_dir="/var/install/gmp/include"
if [[ ! -f "${gmp_include_dir}/gmp.h" ]]; then
    >&2 echo "ERROR: missing ${gmp_include_dir}/gmp.h"
    exit 1
fi

readonly jobs="$(nproc)"

# The makefiles silently fall back to USEMMAP when their System V shared memory probe fails.
run_make() {
    local log
    log="$(mktemp)"
    make "$@" 2>&1 | tee "${log}"
    if grep --quiet -- "-DUSEMMAP" "${log}"; then
        >&2 echo "ERROR: AFL++ fell back to USEMMAP, the System V shared memory probe failed."
        exit 1
    fi
}

readonly common_make_args=(
    PREFIX=/usr
    # Keeps the Python and the LLVM of the build image out.
    NO_PYTHON=1
    LLVM_CONFIG=false
)

# librt depends on libpthread in the glibc of the sysroot.
readonly pthread_ldflags="-pthread"

target_make_args=("${common_make_args[@]}")
if [[ "${ARCH}" != "x86_64" ]]; then
    target_make_args+=(AFL_NO_X86=1)
fi
readonly target_make_args

# Target side

run_make --jobs "${jobs}" \
    "${target_make_args[@]}" \
    CC="${target_prefix}gcc" \
    LDFLAGS="${pthread_ldflags}" \
    afl-fuzz afl-showmap afl-tmin afl-gotcpu afl-analyze afl-cmin

run_make --file GNUmakefile.gcc_plugin \
    "${target_make_args[@]}" \
    CC="${target_prefix}gcc" \
    ./afl-compiler-rt.o ./afl-compiler-rt-32.o ./afl-compiler-rt-64.o

run_make --directory utils/aflpp_driver \
    "${target_make_args[@]}" \
    CC="${target_prefix}gcc" \
    AR="${target_prefix}ar" \
    libAFLDriver.a

# Host side

# cc1 and cc1plus link libstdc++ statically, so the plugins carry their own copy.
readonly plugin_cxxflags=(
    -O3
    -funroll-loops
    "-I${gmp_include_dir}"
    -static-libstdc++
    -static-libgcc
    -Wl,--strip-all
)

run_make --jobs "${jobs}" --file GNUmakefile.gcc_plugin \
    "${common_make_args[@]}" \
    CC="${target_prefix}gcc" \
    CXX="${host_prefix}g++" \
    PLUGIN_BASE="${plugin_dir}" \
    CXXFLAGS="${plugin_cxxflags[*]}" \
    LDFLAGS= \
    ./afl-gcc-pass.so ./afl-gcc-cmplog-pass.so ./afl-gcc-cmptrs-pass.so

host_ldflags="${pthread_ldflags}"
if [[ "${host_arch}" != "x86_64" ]]; then
    host_ldflags+=" -static-libgcc"
fi
readonly host_ldflags

# Without LLVM, CLANG_CFL is a dangling -I.
run_make --file GNUmakefile.llvm \
    "${common_make_args[@]}" \
    CC="${host_prefix}gcc" \
    CLANG_CFL= \
    LDFLAGS="${host_ldflags}" \
    ./afl-cc

# Install

readonly host_bin_dir="${install_dir}/bin"
readonly helper_dir="${install_dir}/lib/afl"
readonly license_dir="${install_dir}/share/doc/afl"
readonly target_bin_dir="${install_dir}/sysroot/usr/bin"
readonly target_include_dir="${install_dir}/sysroot/usr/include/afl"
readonly target_share_dir="${install_dir}/sysroot/usr/share/afl"

mkdir --parents \
    "${host_bin_dir}" \
    "${helper_dir}" \
    "${license_dir}" \
    "${target_bin_dir}" \
    "${target_include_dir}" \
    "${target_share_dir}"

# For the files that only some AFL++ versions have.
install_existing() {
    local -r mode="$1"
    local -r destination="$2"
    shift 2
    local file
    for file in "$@"; do
        if [[ -f "${file}" ]]; then
            install --mode "${mode}" "${file}" "${destination}"
        fi
    done
}

install --mode 755 afl-cc "${host_bin_dir}"
for name in afl-c++ afl-gcc-fast afl-g++-fast; do
    ln --symbolic --force afl-cc "${host_bin_dir}/${name}"
done
install --mode 755 \
    afl-gcc-pass.so \
    afl-gcc-cmplog-pass.so \
    afl-gcc-cmptrs-pass.so \
    "${helper_dir}"

"${target_prefix}strip" --strip-debug libAFLDriver.a
install --mode 644 afl-compiler-rt.o libAFLDriver.a dynamic_list.txt "${helper_dir}"
install_existing 644 "${helper_dir}" afl-compiler-rt-32.o afl-compiler-rt-64.o

readonly target_programs=(afl-fuzz afl-showmap afl-tmin afl-gotcpu afl-analyze afl-cmin)
for program in "${target_programs[@]}"; do
    # afl-cmin is a script before AFL++ 5.0.
    if [[ "$(head --bytes 4 "${program}")" == $'\x7fELF' ]]; then
        "${target_prefix}strip" --strip-all "${program}"
    fi
done
install --mode 755 "${target_programs[@]}" "${target_bin_dir}"
install --mode 755 \
    afl-addseeds \
    afl-cmin.awk \
    afl-cmin.bash \
    afl-cmin.py \
    afl-persistent-config \
    afl-plot \
    afl-system-config \
    afl-whatsup \
    "${target_bin_dir}"
install_existing 755 "${target_bin_dir}" afl-health
if [[ -e afl-merge ]]; then
    ln --symbolic --force afl-cmin "${target_bin_dir}/afl-merge"
fi

install --mode 644 include/*.h "${target_include_dir}"
cp --recursive dictionaries "${target_share_dir}"

install --mode 644 LICENSE instrumentation/gcc_plugin.COPYING3 "${license_dir}"
install_existing 644 "${license_dir}" LICENSE.Apache-2.0 LICENSE.COMMERCIAL LICENSING.md
