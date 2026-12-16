#!/usr/bin/env bash
#
# mayhem/test.sh — RUN this repo's OWN functional test suite (already built by mayhem/build.sh).
# exit 0 = pass. EDIT per repo. PATCH-grade oracle: after an agent patches the source, the grader
# rebuilds (build.sh) then runs this. DELETE this file if the repo has no meaningful tests.
#
# IMPORTANT:
#  * Must assert BEHAVIOR/OUTPUT, not just exit status. The oracle has to check asserted values /
#    golden-output diffs / known-answer results — so a PATCH that "fixes" a bug by making the program
#    exit(0) (or any no-op) FAILS here. Running inputs and checking only "exit 0 / didn't crash" is
#    NOT a functional test (it's trivially reward-hackable) — use the project's real assertion suite.
#  * Do NOT build here — mayhem/build.sh already compiled the test suite (with the project's normal
#    flags). This script only RUNS the pre-built tests and reports counts. If the test runner is
#    missing, that's a build.sh bug — fail loudly rather than silently rebuilding.
#  * REQUIRED OUTPUT — a CTRF (https://ctrf.io) summary so Mayhem/the PATCH grader reads the counts:
#      - writes a CTRF JSON report to ${CTRF_REPORT:-$SRC/ctrf-report.json}, and
#      - prints a one-line `CTRF {...}` marker to stdout (same JSON, compact).
#    Only `results.summary` (with tests/passed/failed/pending/skipped/other) is required.
#    Use the emit_ctrf helper below; it computes tests = passed+failed+skipped and sets the exit
#    code (0 iff failed==0). Map your framework's output to passed/failed/skipped.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"   # build parallelism; env-overridable, falls back to nproc (use -j"$MAYHEM_JOBS")
cd "$SRC"

# emit_ctrf <tool> <passed> <failed> [skipped] [pending] [other]
# Writes a CTRF report (file + stdout `CTRF {...}` marker) and returns non-zero iff failed>0.
emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

# vvdec's own suite is ctest over JVET conformance streams (`vvdecapp -b <stream> -md5 <yuv md5>`, see the
# top-level CMakeLists.txt) plus vvdec_unit_test (SIMD kernels against the C reference). The streams are
# downloaded only with VVDEC_ENABLE_BITSTREAM_DOWNLOAD, so four of them are committed in mayhem/testdata/
# with the reference md5 of their decoded YUV from the JVET zip. Each case decodes a stream with the
# Release build and compares the md5 of the written YUV, computed here by coreutils, to that reference:
# a decoder that writes nothing or the wrong samples fails.
TB="$SRC/build/test/bin"
APP="$TB/vvdecapp"
UNIT="$TB/vvdec_unit_test"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/vvdec-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
passed=0; failed=0

for bit in "$SRC"/mayhem/testdata/*.bit; do
  name="$(basename "$bit" .bit)"
  want="$(tr -d ' \n' < "$SRC/mayhem/testdata/$name.yuv.md5")"
  got=""
  if [ -x "$APP" ] && "$APP" -b "$bit" -o "$TMP/$name.yuv" -t 1 -v 0 >"$TMP/$name.log" 2>&1 && [ -s "$TMP/$name.yuv" ]; then
    got="$(md5sum "$TMP/$name.yuv" | cut -d' ' -f1)"
  fi
  if [ -n "$want" ] && [ "$got" = "$want" ]; then
    echo "PASS conformance $name ($got)"; passed=$((passed+1))
  else
    echo "FAIL conformance $name: md5 '$got' != '$want'"; cat "$TMP/$name.log" 2>/dev/null | tail -5; failed=$((failed+1))
  fi
  rm -f "$TMP/$name.yuv"
done

# vvdec_unit_test compares each SIMD kernel to its C reference and ends with "success: all tests passed!".
if [ -x "$UNIT" ] && "$UNIT" >"$TMP/unit.log" 2>&1 && grep -q "success: all tests passed" "$TMP/unit.log"; then
  echo "PASS vvdec_unit_test"; passed=$((passed+1))
else
  echo "FAIL vvdec_unit_test"; tail -20 "$TMP/unit.log" 2>/dev/null; failed=$((failed+1))
fi

emit_ctrf "vvdecapp-conformance-md5" "$passed" "$failed" 0
