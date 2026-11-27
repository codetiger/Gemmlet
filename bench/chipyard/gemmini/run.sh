#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Run the Gemmini 8x8 baseline (Configs.scala, Gemmini8x8RocketConfig) in Chipyard's Verilator
# simulation on the same 64 x 64 x 64 GEMM as the Gemmlet SoC bench (gemmini_gemm_test.c, checked
# against numpy's product from bench/chipyard/gemmlet/export_gemm.py). Same Chipyard volume and
# container as generate.sh and bench/chipyard/gemmlet/run.sh (bench/chipyard/setup.sh).
#
#   bench/chipyard/gemmini/run.sh          # -> build/gemmini/<config>/run-gemmini_gemm_test.log
#   SAIF=1 bench/chipyard/gemmini/run.sh   # also switching activity of the GEMM -> <config>/gemmini_gemm.saif
#
# gemmini-rocc-tests includes rocc-software/src/xcustom.h, whose repository no longer exists;
# sw/rocc-software/src/xcustom.h provides the macros it uses.
#
# Activity (SAIF=1): Chipyard 1.15.0's Verilator (5.022) has no SAIF output, so the debug
# simulator is built with Verilator VERILATOR_TAG (the version flow/activity.py uses for gml_top),
# compiled once into the Docker volume. Verilator's SAIF counts from time 0 (it ignores the
# harness's +dump-start), so the program runs twice more, built with TRACE_EXIT=1 (exits right
# after the GEMM's fence) and 2 (right before its first instruction); each differs from the checked
# build in one data word. saif_diff.py subtracts the two: gemmini_gemm.saif is the GEMM window for
# the whole SoC (TestHarness), gemmini_gemm_core.saif the Gemmini instance alone.
set -euo pipefail

CHIPYARD_TAG=${CHIPYARD_TAG:-1.15.0}
CONFIG=${CONFIG:-Gemmini8x8RocketConfig}
IMAGE=${IMAGE:-ubuntu:24.04}
VOLUME=${VOLUME:-gemmlet-chipyard}
NAME=${NAME:-gemmlet-chipyard-gemmini}
TEST=gemmini_gemm_test
SAIF=${SAIF:-0}
VERILATOR_TAG=${VERILATOR_TAG:-v5.054}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
OUT=$ROOT/build/gemmini/$CONFIG
mkdir -p "$OUT/include" "$OUT/bin"
python3 "$ROOT/bench/chipyard/gemmlet/export_gemm.py" "$OUT/include/gml_gemm_ref.h"

docker run --rm --name "$NAME" --platform linux/arm64 -v "$VOLUME:/work" -v "$ROOT:/gml:ro" -v "$OUT:/out" \
  -e TAG="$CHIPYARD_TAG" -e CONFIG="$CONFIG" -e TEST="$TEST" -e SAIF="$SAIF" -e VTAG="$VERILATOR_TAG" -e MINIFORGE="${MINIFORGE:-}" "$IMAGE" bash -euo pipefail -c '
  source /gml/bench/chipyard/setup.sh
  if ! ls $RISCV/riscv64-unknown-elf/lib/libgloss_htif.a > /dev/null 2>&1; then
    ./scripts/build-toolchain-extra.sh riscv-tools -p $RISCV > /out/toolchain-extra.log 2>&1 \
      || { tail -30 /out/toolchain-extra.log; exit 1; }
  fi
  cp /gml/bench/chipyard/gemmini/Configs.scala generators/chipyard/src/main/scala/config/GemmletGemminiConfigs.scala
  # include/gemmini_params.h is written by the elaboration (DIM 8 for this config)
  echo "== build $CONFIG"
  make -C sims/verilator CONFIG=$CONFIG -j"$(nproc)" > /out/build.log 2>&1 || { tail -40 /out/build.log; exit 1; }
  grt=generators/gemmini/software/gemmini-rocc-tests
  grep -q "define DIM 8$" $grt/include/gemmini_params.h || { echo "gemmini_params.h is not DIM 8"; exit 1; }
  # tests/atexit-workaround.c: GCC 16 nano newlib dereferences a NULL _on_exit_args at exit
  for v in 0 1 2; do
    riscv64-unknown-elf-gcc -O2 -mcmodel=medany -specs=htif_nano.specs -std=gnu99 -Wall -Wno-unused-function -Wno-unused-variable \
        -DTRACE_EXIT=$v -I$grt -I/gml/bench/chipyard/gemmini/sw -I/out/include /gml/bench/chipyard/gemmini/$TEST.c \
        -Wl,--wrap=atexit tests/atexit-workaround.c -lm -o /out/bin/$TEST-$v.riscv
  done
  echo "== $CONFIG $TEST"
  make -C sims/verilator CONFIG=$CONFIG run-binary BINARY=/out/bin/$TEST-0.riscv LOADMEM=1 \
      > /out/run-$TEST.log 2>&1 || true
  grep -h "^gemmini:\|Assertion failed" /out/run-$TEST.log | uniq
  grep -q "^gemmini: PASS" /out/run-$TEST.log
  [ "$SAIF" = 1 ] || exit 0
  vl=/work/verilator-${VTAG#v}
  if [ ! -x $vl/bin/verilator ]; then
    echo "== build Verilator $VTAG"
    apt-get install -y -qq autoconf flex bison help2man libfl-dev zlib1g-dev > /dev/null
    rm -rf /work/verilator-src && git clone -q --depth 1 --branch $VTAG https://github.com/verilator/verilator /work/verilator-src
    (cd /work/verilator-src && autoconf && ./configure --prefix=$vl > /dev/null \
      && make -j"$(nproc)" > /out/verilator-build.log 2>&1 && make install > /dev/null)
  fi
  echo "== activity $CONFIG $TEST (Verilator $VTAG)"
  # OBJCACHE=: a Verilator built where ccache exists would call it; the container has none
  PATH=$vl/bin:$PATH make -C sims/verilator CONFIG=$CONFIG debug TRACING_OPTS=--trace-saif OBJCACHE= -j"$(nproc)" \
      > /out/build-saif.log 2>&1 || { tail -40 /out/build-saif.log; exit 1; }
  for v in 1 2; do
    PATH=$vl/bin:$PATH make -C sims/verilator CONFIG=$CONFIG run-binary-debug TRACING_OPTS=--trace-saif OBJCACHE= \
        BINARY=/out/bin/$TEST-$v.riscv LOADMEM=1 > /out/run-saif-$v.log 2>&1 || { tail -20 /out/run-saif-$v.log; exit 1; }
    cp sims/verilator/output/chipyard.harness.TestHarness.$CONFIG/$TEST-$v.vcd /out/$TEST-$v.saif
  done
'
[ "$SAIF" = 1 ] || exit 0
python3 "$HERE/saif_diff.py" "$OUT/$TEST-1.saif" "$OUT/$TEST-2.saif" "$OUT/gemmini_gemm.saif"
python3 "$HERE/saif_diff.py" --scope gemmini "$OUT/$TEST-1.saif" "$OUT/$TEST-2.saif" "$OUT/gemmini_gemm_core.saif"
