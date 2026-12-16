#!/usr/bin/env bash
#
# mayhem/build.sh — build this repo's fuzz harness(es). EDIT per repo.
#
# Runs inside the commit image (mayhem/Dockerfile) as `mayhem` in /mayhem. The base image
# (ghcr.io/savantenvs/base) already exports the build contract — use these, don't redefine:
#   CC, CXX             stock clang / clang++
#   LIB_FUZZING_ENGINE  -fsanitize=fuzzer   (link into each harness that has a LLVMFuzzer entry)
#   SANITIZER_FLAGS     -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer
#                       (ASan + UBSan, both set to HALT — so Mayhem catches memory AND UB defects)
#   DEBUG_FLAGS         -g -gdwarf-3   (DWARF debug info — always on for fuzz/standalone builds,
#                       independent of the sanitizer off-switch; DWARF version must be < 4)
#   RUST_DEBUG_FLAGS    -C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3
#                       (thread through RUSTFLAGS on every cargo-fuzz build)
#   GO_DEBUG_FLAGS      -gcflags=all=-N -l
#                       (thread through go build / go-fuzz-build so the linked ELF keeps symbols)
#   SRC                 /mayhem (the repo source)
#
# Contract: build EVERYTHING here — one runnable binary per fuzz harness, AND the project's test
# suite (so mayhem/test.sh only has to RUN it, never compile). Keep it ADDITIVE (build upstream as
# upstream documents; don't edit upstream files). IMPORTANT: build the PROJECT ITSELF with
# $SANITIZER_FLAGS and $DEBUG_FLAGS (not just the harness) so the fuzzed code is instrumented
# AND carries DWARF < 4 symbols — otherwise ASan/UBSan only see the harness, not the library
# you're trying to find bugs in, and backtraces won't resolve project source lines. Build the TEST
# suite with the project's NORMAL flags (a clean, independent build) so test.sh stays an honest
# functional oracle and won't false-fail on benign UB. Leave the test binary/runner where test.sh
# expects it.
set -euo pipefail

# clang rejects SOURCE_DATE_EPOCH='' (empty) — it must be unset or a valid integer.
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

# Build knobs come from the ENVIRONMENT (overridable), with sane defaults — no if-statements,
# just parameter-expansion fallbacks. Default sanitizers are the base's ASan+UBSan (halting); override
# per build via the Dockerfile's `--build-arg SANITIZER_FLAGS="..."`.
# NB: SANITIZER_FLAGS uses `=` (no colon) on purpose — `=` only fills when the var is UNSET, so an
# explicit EMPTY value (`--build-arg SANITIZER_FLAGS=`) is honored and builds with NO sanitizers
# (useful when you want the program's natural crash / full backtrace, not an ASan report). The other
# knobs use `:=` (default on empty too). MAYHEM_JOBS sets build parallelism (falls back to nproc).
: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
# DEBUG_FLAGS carries DWARF debug info INDEPENDENTLY of the sanitizer off-switch (so an empty
# SANITIZER_FLAGS still yields DWARF symbols). DWARF MUST be < 4 (Mayhem triage can't read >=4); clang-19's
# plain `-g` emits DWARF-5, so `-gdwarf-3` is explicit. Apply $DEBUG_FLAGS to the fuzz/harness/standalone
# builds (NOT the test/oracle build). Rust/Go carry the same intent via their language flags below.
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${RUST_DEBUG_FLAGS:=-C debuginfo=2 -C force-frame-pointers=yes -C llvm-args=-gdwarf-3}"
: "${GO_DEBUG_FLAGS:=-gcflags=all=-N -l}"
: "${CC:=clang}" ; : "${CXX:=clang++}" ; : "${LIB_FUZZING_ENGINE:=-fsanitize=fuzzer}"
: "${MAYHEM_JOBS:=$(nproc)}"
# COVERAGE_FLAGS: empty by default → no effect on the normal oracle build. Set it via the Dockerfile's
# `--build-arg COVERAGE_FLAGS="-fprofile-instr-generate -fcoverage-mapping"` to instrument the TEST
# build for source-coverage measurement (how much of the project the test suite actually exercises —
# a quality signal for the oracle; complements the anti-reward-hack sabotage check). APPEND it to the
# test build's compile+link flags in step 3 (NOT the fuzz build); after `test.sh` runs, merge with
# `llvm-profdata` and report with `llvm-cov`. Empty value is honored (`=`, not `:=`).
: "${COVERAGE_FLAGS=}"
export SANITIZER_FLAGS DEBUG_FLAGS RUST_DEBUG_FLAGS GO_DEBUG_FLAGS CC CXX LIB_FUZZING_ENGINE MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# vvdec: Fraunhofer HHI's H.266/VVC decoder (CMake). Three builds, all out of tree under build/
# (upstream's .gitignore covers /build/, so `git clean -ffdX` removes them):
#   build/fuzz  libvvdec + vvdecapp with $SANITIZER_FLAGS $DEBUG_FLAGS and upstream's own fuzzing switch
#               (VVDEC_FUZZING_BUILD: SanCov on every object + FUZZING_BUILD_MODE_UNSAFE_FOR_PRODUCTION)
#   harnesses   linked by hand against build/fuzz/lib/libvvdec.a, each also as a -standalone reproducer
#   build/test  vvdecapp + vvdec_unit_test with the project's normal Release flags, for mayhem/test.sh
# Common switches: no -Werror (upstream's warning set moves with the compiler), no LTO (needs llvm-ar
# beside the compiler, SPEC §6.2 item 17), and CCACHE_FOUND=OFF so CMake never wraps the compiler in a
# ccache of its own (the grader brings its own, by PATH). No -DCMAKE_<LANG>_COMPILER: CMake takes $CC/$CXX.
COMMON_CMAKE=(-DBUILD_SHARED_LIBS=OFF -DVVDEC_TOPLEVEL_OUTPUT_DIRS=OFF -DVVDEC_ENABLE_WERROR=OFF
              -DVVDEC_ENABLE_LINK_TIME_OPT=OFF -DCCACHE_FOUND=OFF -DVVDEC_ENABLE_BITSTREAM_DOWNLOAD=OFF)

mkdir -p build/fuzz build/test build/obj

# LeakSanitizer off for every sanitized binary (vvdecapp included).
$CXX $SANITIZER_FLAGS $DEBUG_FLAGS -c mayhem/lsan_off.cc -o build/obj/lsan_off.o
LSAN_OFF="$SRC/build/obj/lsan_off.o"

# 1) Sanitized + coverage-instrumented library and CLI. RelWithDebInfo is upstream's documented fuzz
#    configuration (tests/fuzzing/README_Fuzzing.md); its flags are restated so the debug info is DWARF 3
#    and asserts stay on: no -DNDEBUG, so vvdec's TypeDef.h defines _DEBUG and CHECKD is live (it only
#    warns under FUZZING_BUILD_MODE_UNSAFE_FOR_PRODUCTION).
cmake -S . -B build/fuzz "${COMMON_CMAKE[@]}" \
  -DCMAKE_BUILD_TYPE=RelWithDebInfo -DVVDEC_FUZZING_BUILD=ON -DVVDEC_USE_ADDRESS_SANITIZER=OFF \
  -DCMAKE_C_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS" -DCMAKE_CXX_FLAGS="$SANITIZER_FLAGS $DEBUG_FLAGS" \
  -DCMAKE_C_FLAGS_RELWITHDEBINFO="-O2" -DCMAKE_CXX_FLAGS_RELWITHDEBINFO="-O2" \
  -DCMAKE_EXE_LINKER_FLAGS="$SANITIZER_FLAGS $LSAN_OFF"
cmake --build build/fuzz -j"$MAYHEM_JOBS" --target vvdec vvdecapp
install -m 0755 build/fuzz/bin/vvdecapp "$SRC/vvdecapp"

# 2) Harnesses: upstream's tests/fuzzing/vvdec_fuzzer.cpp, and ours (one source, two configurations).
VVINC=(-I"$SRC/build/fuzz" -I"$SRC/include")
VVLIB="$SRC/build/fuzz/lib/libvvdec.a"
$CC $SANITIZER_FLAGS $DEBUG_FLAGS -c "$STANDALONE_FUZZ_MAIN" -o build/obj/standalone_main.o
link_harness() {   # <name> <source> [extra flags...]
  local name="$1" src="$2"; shift 2
  $CXX -std=c++17 -O1 $SANITIZER_FLAGS $DEBUG_FLAGS "$@" "${VVINC[@]}" -c "$src" -o "build/obj/$name.o"
  $CXX $SANITIZER_FLAGS $DEBUG_FLAGS $LIB_FUZZING_ENGINE "build/obj/$name.o" "$LSAN_OFF" "$VVLIB" -lpthread -o "$SRC/$name"
  $CXX $SANITIZER_FLAGS $DEBUG_FLAGS build/obj/standalone_main.o "build/obj/$name.o" "$LSAN_OFF" "$VVLIB" -lpthread \
    -o "$SRC/$name-standalone"
}
link_harness vvdec_fuzzer         tests/fuzzing/vvdec_fuzzer.cpp
link_harness vvdec_nal_fuzzer     mayhem/harnesses/vvdec_nal_fuzzer.cpp
link_harness vvdec_errcont_fuzzer mayhem/harnesses/vvdec_nal_fuzzer.cpp -DVVDEC_FUZZ_ERRCONT

# 3) Test build with the project's normal flags (Release), for mayhem/test.sh: vvdecapp decodes the
#    committed JVET conformance streams (md5-checked), vvdec_unit_test checks the SIMD kernels.
cmake -S . -B build/test "${COMMON_CMAKE[@]}" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" -DCMAKE_EXE_LINKER_FLAGS="$COVERAGE_FLAGS"
cmake --build build/test -j"$MAYHEM_JOBS" --target vvdecapp vvdec_unit_test
