# Gemmlet cycle model

Cycle-level Python model of the int8 Gemmlet core in `docs/specification.md`.

```
python3 -m pytest -q     # functional + structural proofs (bit-exact vs numpy), ~15 s
python3 -m gemmlet.vectors --m 16 --n 16 --k 16 -o ../build/vectors/16x16x16   # golden vectors for RTL
```

Cycle-level architecture benchmarks (`bench/model/bench.py` → `bench/model/results.md`) and the tile-size design-space sweep (`bench/model/dse.py` → `bench/model/dse.md`) live in `bench/model/`, reading shapes from `bench/workloads/gemm.csv`. The vector and trace formats are in `docs/golden-vectors.md`.

## What it models

- **The real program.** The front end decodes the 10-byte kernel and 40 bytes of `CFG`, including zero-overhead `LOOP_T` and `LOOP_K` and the `AUTO` tile shapes.
- **Host packing.** Panels are packed exactly as in spec §5.3, and the stream engine reads them by address.
- **Size parameters.** Tile T (T×T tile, T² multipliers; the spec's design point is 8) and port width W (default 2T), both set in `Params`. The ISA and kernel don't change with T.
- **The multiplier array.** T² 9×9 multipliers with per-quadrant operand selection for the four k-depth shapes. It asserts that no accumulate cell ever sums more products than its quadrant's hardware arity (TL 4, TR 2, BL 2, BR 1).
- **The accumulator.** 32-bit carry-save (sum, carry) using real 3:2 compressor reduction, with the CPA at drain. The RTL's default plain 32-bit adder (spec §10.2) gives the same values mod 2³² and the same cycles, so the model checks both forms. C is written to memory with C_LD strides and masked lanes.
- **Timing.** One read port, an optional separate write port, fixed SRAM latency, QA/QB FIFO depth, the MAC command queue, the stream command queues, double-banked SC with drain and clear, `SWAP_C` stalls and `FENCE`.

## Assumptions

- The front end decodes 1 instruction per cycle.
- `ZERO_C` and `SWAP_C` toggle bank pointers and take no MAC cycle. Per cycle the MAC unit consumes at most one of them, then at most one `VOUTER_MAC`.
- Loop bodies contain only 1-byte instructions: a `CFG` reached inside a loop stops the core with `ERR_CFG_LOOP`, as in the RTL.
- `VOUTER_MAC` waits until all of its operand bytes are in the FIFOs, then pops them when it starts.
- SRAM reads are pipelined, one W-byte read per cycle, with a fixed latency. Ports always grant unless `gnt_stall` > 0, which withholds each port's `gnt` at random with that probability (seeded by `gnt_seed`, drawn as in `docs/golden-vectors.md`). An ungranted request is held unchanged until granted (OBI request stability; an error stop drops it). Bank conflicts are not modeled.
- Errors stop the core at the end of the cycle that finds them, with the RTL's STATUS code (`Stats.error`, `isa.ERR_*`); the program is NOP-padded to `prog_bytes` (PROG_BYTES). `gemmlet/programs.py` builds the illegal and edge-case programs the model tests and the RTL regression share.
- A panel buffer (`panel_bytes` > 0, off by default, spec §10.9): an A panel that fits is kept as it is read and replayed for the tile row's later tiles, one W-byte vector per cycle (`panel_latency` cycles to QA) without the memory port. A replay waits until no A read is in flight, and an A read waits until no replayed vector is, so QA receives its vectors in order. The RTL implements this with flip-flops; the model does not model the area.
- Int8 output writes C with `C_LD` still a multiple of W, one T-byte tile row per W-byte word at a T-aligned address; odd tile columns use the high half of the word. `read_c` extracts either form.
- Output requantization (implemented in the RTL; spec §6.1 and §10.1): `out_bytes` = 1 writes C as int8, `clip(acc >> out_shift, −128, 127)`, and `drain_lanes` sets the values the drain reads per cycle (0: T lanes for int8 output, W/4 for int32 output, the RTL's two modes). The shift is arithmetic. This is shift-only requantization; there is no per-tensor scale, bias or activation.
- Chaining output layout (`MODE[12]`, `MODE_CHAIN_C`, `chain_c` with `out_bytes` = 1, off by default; spec §6.1, §10.5): C is written in the next layer's A-panel order, column-major with `w = panel_width(rows)` bytes per column and `W/w` columns per W-byte write, so the result is already packed as the next layer's A with half (full-height) or a quarter (half-height) of the int8 row-layout write transactions. Padding rows within `w` are written as zero; `C_BASE` must still be W-aligned while `C_LD` is unused, and the last word of a column block can be a short write (byte enables). Works with shift-only int8 (`MODE[2]`, 1-cycle wide bank snapshot matching the RTL; `chain_snapshot=False` models the T−1-cycle row-serial study in `bench/model/dse.md` §10), the TFLite epilogue (`MODE[9]`/`MODE[10]`, `2·T/L` cycles per W-byte word), `MODE[8]` and `MODE[11]`. `read_c` extracts either layout.
- A column-major tile walk (`MODE[8]`, spec §6.1; `walk_cols` makes `build_gemm` set it, off by default; `bench/model/dse.md` §12): `LOOP_T` walks down tile columns, so consecutive tiles share the B panel and the panel buffer keeps B instead of A. The core reads the walk from `MODE`; a change of `MODE[8]` after the run's first `STREAM_A`/`STREAM_B` is `ERR_CFG_VAL`. `gemmlet/requant.py` holds the TFLite int8 requantization reference (both roundings) for the epilogue (`bench/model/dse.md` §13–14).
- The TFLite int8 epilogue (`MODE[9]` with `MODE[2]`, spec §10.1; `run_gemm(..., epi=dict(bias, m0, shift, zp, act_min, act_max))` builds the parameter table after C and sets `CFG 8`/`9`): the drain requantizes with `requant.requantize` (TFLite double rounding), loads a tile column's parameters (5 port words) through the read port ahead of A/B reads when the column changes, from the next cycle, and processes `epi_lanes` values per cycle (default T/2): groups enter from `max(plain-drain staging cycle, parameters ready)`, a row is written `epi_latency` = 5 cycles after its last group (the RTL lane's five stages), and each later row G = T / L cycles after the previous write. `EPI_OUT` (zero point and clamp) is latched when the drain starts, like `MODE`. Without `epi` the program and memory image are unchanged.
- 4-bit B (`MODE[11]`, W4A8, spec §5.3; `b_int4` makes `build_gemm` pack B with `packing.pack_b4` and set it, off by default; `bench/model/dse.md` §15): B panels hold two columns per byte (even column in the low nibble), so a B panel and its tile-column stride are half the bytes. A `VOUTER_MAC` pops `c·d` bytes of B (half a W-byte vector for full-row shapes; the next instruction takes the other half, and the vector holds its FIFO slot until then) and unpacks them in front of the array, sign-extended with `MODE[1]` (int4) or not (uint4). A change of `MODE[11]` after the run's first `STREAM_A`/`STREAM_B` is `ERR_CFG_VAL`.
- A write is complete when granted (SRAM), unless `wr_ack`: then it completes `wr_resp_latency` cycles after its grant (an AXI B response), `FENCE` waits until no write is outstanding, and no new write is requested while `wr_out_max` are outstanding.
- `build_gemm` asserts that `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` are multiples of W; `GemmletCore` checks alignment at run time when a stream or drain starts and stops with `ERR_ALIGN` on a misaligned address or stride. `run_gemm` pads C rows to whole words.
- The MAC pipeline (`mac_pipe`) and the drain CPA latency only affect when a drain may begin.
