#!/usr/bin/env bash
# Print the facts about this Linux machine that a Zig cache key for a native
# target can depend on: the kernel, the C toolchain Zig asks about the native
# libc, the search paths it reports, and the environment variables Zig or
# clang read. The cache-miss probe in the `minici-build` and `minici-shard`
# actions prints this on the build job and on every shard so the two can be
# compared when a shard misses a step `build-ci` built.
set -uo pipefail

section() { printf '\n== %s\n' "$1"; }

section uname
uname -a
cat /proc/version

section cpu
grep -m1 'model name' /proc/cpuinfo
nproc

section cc
command -v cc
cc --version 2>&1 | head -n 1
cc -print-file-name=crt1.o 2>&1
cc -print-file-name=libc.so 2>&1
echo | cc -E -Wp,-v - 2>&1 | sed -n '/#include <...>/,/End of search/p'

section glibc
ldd --version 2>&1 | head -n 1

section git
cat "${GITHUB_WORKSPACE:-.}/.git/HEAD"
git -C "${GITHUB_WORKSPACE:-.}" rev-parse HEAD

section zig
zig env

section environment
for name in CC CXX CFLAGS CPPFLAGS LDFLAGS CPATH C_INCLUDE_PATH LIBRARY_PATH LD_LIBRARY_PATH PKG_CONFIG_PATH NIX_CFLAGS_COMPILE NIX_LDFLAGS ZIG_GLOBAL_CACHE_DIR ZIG_LOCAL_CACHE_DIR HOME TMPDIR; do
    printf '%s=%s\n' "$name" "${!name-<unset>}"
done
