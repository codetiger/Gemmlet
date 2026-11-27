#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Harishankar Narayanan
# SPDX-License-Identifier: LicenseRef-Gemmlet-Proprietary
#
# Build Chipyard Rocket SoCs with Gemmlet attached (Gemmlet.scala: GemmletRocketConfig,
# GemmletRoccConfig, GemmletFbusConfig, GemmletOneIdConfig), simulate them in Verilator and run
# the bare-metal programs TESTS on the Rocket core:
#   gml_gemm_test   C = A x B (int32) on Gemmlet, checked against numpy's product
#                  (gml_gemm_ref.h, written here by export_gemm.py)
#   gml_layer_test  real DS-CNN / ResNet-8 int8 layers through the epilogue, checked against
#                  TFLite's tensors (gml_layers.h, written here by export_layers.py), plus host
#                  SWAR transpose8/transpose4, fused gml_pack_a_conv, and `wfi` IRQ wait timing
#
#   bench/chipyard/gemmlet/run.sh                       # GemmletRocketConfig -> build/soc/<config>/
#   CONFIGS="GemmletRocketConfig GemmletRoccConfig" bench/chipyard/gemmlet/run.sh
#   TESTS=gml_layer_test bench/chipyard/gemmlet/run.sh   # one program
# Logs: build/soc/<config>/build.log and run-<program>.log.
set -euo pipefail

CHIPYARD_TAG=${CHIPYARD_TAG:-1.15.0}
CONFIGS=${CONFIGS:-${CONFIG:-GemmletRocketConfig}}
IMAGE=${IMAGE:-ubuntu:24.04}
VOLUME=${VOLUME:-gemmlet-chipyard}
NAME=${NAME:-gemmlet-chipyard-soc}
TESTS=${TESTS:-"gml_gemm_test gml_layer_test"}
PYTHON=${PYTHON:-python3}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
SOC=$ROOT/build/soc
mkdir -p "$SOC/include" "$SOC/bin"
for c in $CONFIGS; do mkdir -p "$SOC/$c"; done
"$PYTHON" "$HERE/export_layers.py" "$SOC/include/gml_layers.h"
"$PYTHON" "$HERE/export_gemm.py" "$SOC/include/gml_gemm_ref.h"

docker run --rm --name "$NAME" --platform linux/arm64 -v "$VOLUME:/work" -v "$ROOT:/gml:ro" -v "$SOC:/soc" \
  -e TAG="$CHIPYARD_TAG" -e CONFIGS="$CONFIGS" -e TESTS="$TESTS" -e MINIFORGE="${MINIFORGE:-}" "$IMAGE" bash -euo pipefail -c '
  source /gml/bench/chipyard/setup.sh
  if ! ls $RISCV/riscv64-unknown-elf/lib/libgloss_htif.a > /dev/null 2>&1; then
    ./scripts/build-toolchain-extra.sh riscv-tools -p $RISCV > /soc/toolchain-extra.log 2>&1 \
      || { tail -30 /soc/toolchain-extra.log; exit 1; }
  fi
  mkdir -p generators/chipyard/src/main/scala/gemmlet
  cp /gml/bench/chipyard/gemmlet/Gemmlet.scala generators/chipyard/src/main/scala/gemmlet/Gemmlet.scala
  # Build a symbol-prefixed 32-bit SWAR object from sw/gml.c so gml_layer_test compares transpose4 vs transpose8
  riscv64-unknown-elf-gcc -O2 -mcmodel=medany -std=c99 -Wall -Werror -ffreestanding -fno-builtin \
      -DGML_FORCE_32BIT_SWAR -I/gml/sw -c /gml/sw/gml.c -o /soc/bin/gml32_raw.o
  riscv64-unknown-elf-objcopy --prefix-symbols=swar32_ /soc/bin/gml32_raw.o /soc/bin/gml32.o
  # tests/atexit-workaround.c: GCC 16 nano newlib dereferences a NULL _on_exit_args at exit
  for t in $TESTS; do
    extra_obj=""
    [ "$t" = "gml_layer_test" ] && extra_obj="/soc/bin/gml32.o"
    riscv64-unknown-elf-gcc -O2 -mcmodel=medany -specs=htif_nano.specs -std=c99 -Wall -Werror \
        -Wl,--wrap=atexit -I/gml/sw -I/soc/include /gml/bench/chipyard/gemmlet/$t.c /gml/sw/gml.c \
        $extra_obj tests/atexit-workaround.c -o /soc/bin/$t.riscv
    riscv64-unknown-elf-gcc -O2 -mcmodel=medany -specs=htif_nano.specs -std=c99 -Wall -Werror -DGML_ROCC \
        -Wl,--wrap=atexit -I/gml/sw -I/soc/include /gml/bench/chipyard/gemmlet/$t.c /gml/sw/gml.c \
        $extra_obj tests/atexit-workaround.c -o /soc/bin/$t.rocc.riscv
  done
  # The RTL is read at elaboration, which make does not track: regenerate when it changes.
  sum=$(cd /gml && cat rtl/files.f $(cat rtl/files.f) bench/chipyard/gemmlet/vsrc/gml_chipyard.sv bench/chipyard/gemmlet/vsrc/gml_chipyard_rocc.sv bench/chipyard/gemmlet/Gemmlet.scala | sha256sum | cut -c1-16)
  for c in $CONFIGS; do
    gen=sims/verilator/generated-src/chipyard.harness.TestHarness.$c
    [ "$(cat $gen.gml-sources 2>/dev/null)" = "$sum" ] || rm -rf $gen $gen.gml-sources
    echo "== build $c"
    make -C sims/verilator CONFIG=$c CONFIG_PACKAGE=chipyard.gemmlet -j"$(nproc)" > /soc/$c/build.log 2>&1 \
      || { tail -40 /soc/$c/build.log; exit 1; }
    echo $sum > $gen.gml-sources
  done
  for c in $CONFIGS; do
    for t in $TESTS; do
      bin=/soc/bin/$t.riscv
      case "$c" in *Rocc*) bin=/soc/bin/$t.rocc.riscv ;; esac
      make -C sims/verilator CONFIG=$c CONFIG_PACKAGE=chipyard.gemmlet run-binary-fast BINARY=$bin \
          TIMEOUT_CYCLES=50000000 LOADMEM=1 > /soc/$c/run-$t.log 2>&1 &
    done
  done
  wait || true
  fail=0
  for c in $CONFIGS; do
    for t in $TESTS; do
      echo "== $c $t"
      grep -h "^gml:\|^gmlbus:\|Assertion failed" /soc/$c/run-$t.log | uniq
      grep -q "^gml: PASS" /soc/$c/run-$t.log || fail=1
    done
  done
  exit $fail
'
