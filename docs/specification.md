# Gemmlet Matrix Core: Specification

**An int8 outer-product matrix coprocessor for RISC-V SoCs**

Harishankar Narayanan · rev 1

This is the design specification of the Gemmlet core. Figures are for the T = 8 design point unless stated otherwise. Cycle and utilization figures come from the cycle-level model in `model/` (full results in `bench/model/results.md` and `bench/model/dse.md`), which runs the real instruction bytes and checks every result bit-exact against numpy. The RTL in `rtl/` implements this spec and matches the model cycle for cycle (`verif/`). Post-route area, clock frequency and activity-based energy on sky130hd and ASAP7 are in `flow/results.md` and summarized in `docs/benchmarks.md`.

See [`docs/integration.md`](integration.md) for the SoC integration contract and [`docs/verification.md`](verification.md) for what is and is not proved.

---

## 1. Summary

Gemmlet is an int8 matrix-multiply coprocessor with **64 multipliers** and one 128-bit SRAM read port. It computes int8 or uint8 products into an int32 accumulator tile and can write the result as int32 or as saturating int8 (`MODE[2]`, §10.1). On a 64×64×64 GEMM the cycle model and RTL give **99.2% of peak**: 4,130 cycles against an ideal of 4,096. It executes **2,317 instructions** from a 10-byte kernel plus 40 bytes of configuration, and holds about **6.5 Kbit** of architectural state (8,653 flip-flops in total after place and route with the PPA reference queues). It has no register file, crossbar or rename logic.

The design rests on one idea:

> **A matrix multiply is a sum of outer products.**
> C = Σₖ (column k of A) ⊗ (row k of B)

The core keeps an 8×8 tile of C in place. Every cycle it takes 8 values from a column of A and 8 values from a row of B, multiplies all 64 pairs at once, and adds each product into its place in the tile. The rest of the design exists to keep that loop fed every cycle.

### Why int8

The balance law says a core with **P** multipliers and a port that supplies **W** elements per cycle needs an output tile at least **R = 2P / W** on a side to stay busy. A 128-bit port carries 16 int8 elements per beat, so 64 multipliers balance against an 8×8 tile and each k step takes exactly one beat. At int32 the same port carries 4 elements and would feed only 16 multipliers. The 9×9 multipliers are also small: 64 × 81 = 5,184 partial-product bits for the whole array. int8 is the standard precision for ML inference.

### Key design choices

| Choice | Effect |
| --- | --- |
| Implicit operands and 1-byte instructions (opcode `[7:4]`, argument `[3:0]`) | A whole GEMM is a 10-byte kernel; no register file or rename logic |
| Role-separated storage: QA for A, QB for B, the accumulator tile for C | No crossbar between storage and the multipliers |
| QA and QB are FIFOs fed by a decoupled stream engine | Loads overlap compute; the next k step is prefetched behind the current one |
| 64 MACs per beat (a full 8×8 outer product per k) | 16 bytes per cycle, exactly what a 128-bit port supplies; 4 MACs per element loaded |
| 8×8 int32 accumulator tile, two banks | Draining one tile hides under compute on the next |
| Variable-depth reduction into each accumulator (§4) | Edge tiles keep more multipliers busy |
| Separate write port (shared port optional) | int32 results are 4× wider than the inputs |
| `LOOP_T` hardware tile walker | The tile loop runs without the host |
| Coprocessor beside a host core | Branches and scalar math stay on the host |

### Glossary

| Term | Meaning |
| --- | --- |
| **T** | Tile width and height in elements (default `T = 8`, so a tile is `8 × 8` and the array has `T² = 64` multipliers) |
| **W** | Memory port width in bytes (`W = 2·T·D`, where `D = K_DEPTH`, default `1`: `16` bytes / `128` bits at `T = 8, D = 1`, `32` bytes / `256` bits at `T = 8, D = 2`) |
| **Kp** | Inner dimension `K` padded up to a multiple of `8·D` (`8` at `D = 1`; `Kp = 0` when `K = 0`) |
| **d** | Per-beat k-reduction depth (`r · c · d = T²`: `1`, `2` or `4` depending on tile shape `r × c`) |
| **QA, QB, SC** | The three storage structures: A operand FIFO, B operand FIFO, and double-banked `T × T` int32 accumulator tile |
| **Beat** | One MAC array cycle (`T²` multiplies + accumulate); one `VOUTER_MAC` instruction executes `2` beats |
| **Panel** | One packed `T × Kp` (or `(T/2) × Kp`) slice of `A` or `B` read by a single `STREAM_A` or `STREAM_B` |
| **Tile** | One `T × T` (or edge) submatrix of `C`, computed in `SC` and written out after `SWAP_C` |
| **Drain** | Background write-back of the idle `SC` bank to `C` in memory, one aligned `W`-byte word per cycle |
| **AUTO** | `VOUTER_MAC` shape selector (`arg = 0x8`) that picks `(r, c, d)` from the current tile's remaining rows and columns |
| **SRAM latency `L`** | Cycles from `rd_req && rd_gnt` to `rd_rvalid` (`L = 0` for same-cycle); corresponds to cycle-model `mem_latency = L + 1` |
| **Cycle reference** | The configuration of the model's cycle contract and the `gml_top` defaults: `T = 8`, `FIFO_DEPTH = 8`, `MACQ_DEPTH = 4`, `MAC_PIPE = 2`. Cycle and utilization figures use it unless stated |
| **PPA reference** (queues) | The layout profiles' queues in `flow/ppa.py`: `FIFO_DEPTH = 4`, `MACQ_DEPTH = 3` (lean builds also `LOAD_C = 0`, the `gml_top` default; the inference and AXI profiles set `LOAD_C = 1`). Flip-flop, area and energy figures use it |

---

## 2. Top-level datapath

```
                    ┌──────────────────────────────────────────┐
                    │                 SRAM                     │
                    │  A panels (int8)  B panels (int8)  C (int32)
                    └─────┬───────────┬──────────────▲─────────┘
            128-bit read  │           │              │ 128-bit write
            (16 B/cycle)  │           │              │ (separate port)
                    ┌─────▼───────────▼─────┐        │
   CFG regs ───────▶│     STREAM ENGINE     │        │
   (bases, K, M, N) │  A/B panel walkers    │        │
                    └─────┬───────────┬─────┘        │
                 ┌────────▼───┐   ┌───▼────────┐     │
                 │  QA  FIFO  │   │  QB  FIFO  │     │
                 │ 8 × 16 B   │   │ 8 × 16 B   │     │
                 │ A columns  │   │  B rows    │     │
                 └────────┬───┘   └───┬────────┘     │
                   8 B/beat │           │ 8 B/beat     │
                 ┌────────▼───────────▼────────┐     │
                 │   8×8 MULTIPLIER ARRAY      │     │
                 │   64 × (9×9 → 17-bit)       │     │
                 │   one full 8×8 outer        │     │
                 │   product per beat          │     │
                 └─────────────┬───────────────┘     │
                               │ 64 products
                 ┌─────────────▼───────────────┐     │
                 │  64 ACCUMULATE CELLS        │     │
                 │  (variable arity 1/2/4)     │     │
                 │  ┌─────────┐ ┌─────────┐    │     │
                 │  │ Bank X  │ │ Bank Y  │    │     │
                 │  │8×8 int32│ │8×8 int32│    │     │
                 │  │(compute)│ │ (drain) │────┼──▶ DRAIN UNIT ──┘
                 │  └─────────┘ └─────────┘    │    (1 vector/cycle;
                 └─────────────────────────────┘     one W-byte word)
```

### 2.1 Storage

| Block | Shape | Bits | Semantics | Role |
| --- | --- | --- | --- | --- |
| **QA** | 8 vectors × 16 B | 1 Kbit | FIFO. Stream engine pushes, `VOUTER_MAC` pops | A column slices: one vector = 8 rows × 2 k steps |
| **QB** | 8 vectors × 16 B | 1 Kbit | FIFO. Stream engine pushes, `VOUTER_MAC` pops | B row slices: one vector = 8 columns × 2 k steps |
| **SC** | 2 banks × 8×8 × 32 b | 4 Kbit | One bank active (MAC target), the other idle (draining) | The int32 output tile, held in place for all K steps |
| **CFG** | 8 × 32 b | 0.25 Kbit | Written by `CFG` | Bases, C stride, K, M, N, mode |
| **MAC command queue** | 4 × 52 b | 208 b | In-order queue of `ZERO_C` / `VOUTER_MAC` / `SWAP_C`. A `SWAP_C` entry carries the finished tile's C address and size, computed by the front end. | Lets the decoder run ahead of execution (§5.2) |
| **Total** | | **≈ 6.5 Kbit** | | |

This is the architectural state (1 Kbit = 1024 bits). The RTL adds pipeline registers (the 64 × 17-bit product register and a 2 × 32-byte beat-1 operand register), the two stream command queues and the 64-byte program buffer: **8,653 flip-flops** in total at T = 8 after place and route with the PPA reference queues (FIFO depth 4, MAC queue depth 3; §5.2 and §10.8), the configuration in `flow/results.md`. The retired carry-save form (§10.2) doubled SC to 8 Kbit (12,621 flip-flops with the PPA reference queues).

Each FIFO holds 16 k steps of operands. For an SRAM that responds `L` cycles after `rd_req && rd_gnt` (cycle-model `mem_latency = L + 1`, where the `+ 1` is the operand FIFO write cycle), `FIFO_DEPTH >= L + 1` (`FIFO_DEPTH >= mem_latency`) hides the read latency with zero lost cycles, and a MAC command queue of 3 entries is enough. In the cycle model, `FIFO_DEPTH = 8` hides SRAM latency up to `L = 7` (`mem_latency = 8`) with zero loss and still reaches 89% at `mem_latency = 16`. `FIFO_DEPTH = 16` hides up to `mem_latency = 16` (`bench/model/results.md` §5). Choose the depth from the target SRAM's latency.

### 2.2 Where the reuse happens

Reuse comes only from the size of the output tile, not from keeping operands in the queues:

- Each A element meets **8** B elements, one per column of the tile.
- Each B element meets **8** A elements, one per row.
- 64 MACs per 16 elements loaded gives **4 MACs per element** (0.25 bytes read per MAC).

So QA and QB can be plain destructive FIFOs. Nothing has to stay in them, because the accumulator stays put.

---

## 3. How one instruction works: `VOUTER_MAC`

In the default 8×8 mode, one instruction pops **one vector from QA and one from QB** and runs **two beats**, one per k step:

```
QA vector (16 B):  [ A[0..7][k]   |  A[0..7][k+1] ]
QB vector (16 B):  [ B[k][0..7]   |  B[k+1][0..7] ]

beat 0:  SC[r][c] += A[r][k]   × B[k][c]      for all 64 (r, c)
beat 1:  SC[r][c] += A[r][k+1] × B[k+1][c]    for all 64 (r, c)
```

```
                 B[k][0]  B[k][1]  ...  B[k][7]
               ┌────────┬────────┬─────┬────────┐
     A[0][k]   │  ×+    │  ×+    │ ... │  ×+    │   each cell:
     A[1][k]   │  ×+    │  ×+    │ ... │  ×+    │   SC[r][c] += A[r][k]·B[k][c]
       ...     │  ...   │  ...   │     │  ...   │
     A[7][k]   │  ×+    │  ×+    │ ... │  ×+    │   64 MACs, 1 cycle
               └────────┴────────┴─────┴────────┘
```

- **2 beats × 64 MACs = 128 MACs** per instruction.
- **2 vectors popped per 2 cycles.** The 128-bit port delivers exactly 2 vectors in 2 cycles, so compute and bandwidth are balanced with no slack in either direction.
- K/2 consecutive `VOUTER_MAC`s complete the tile.

### 3.1 MAC pipeline

```
 issue → MUL: 9×9 signed multiply → 17-bit product → ACC: add into SC (32-bit)
```

- **9×9 signed multipliers** cover int8 and uint8 alike. The 9th bit is the operand's sign or zero extension, chosen by `MODE`. The RTL builds each as a 7×7 unsigned product plus one 7-bit correction row per operand and a small sign term, all summed in one partial-product tree (about 65 partial-product bits, against 64 for a signed 8×8 and 81 for a full 9×9), so supporting uint8 costs a few XOR gates per row and column, not a wider array.
- **Two stages by default** (`MAC_PIPE = 2`): a product register between the multiply and the accumulate. `MAC_PIPE = 1` drops it (64 × 17 bits at T = 8): multiply and accumulate in one cycle, the bank holds the result a cycle earlier, and the critical path runs through the multiplier and the adder (for a 100 MHz MCU/FPGA target). `MAC_PIPE = 3` (`HW_CONFIG3[3]`) adds a clock-gated stage-1 operand register between per-quadrant operand selection and the `9×9` multipliers (`+1` cycle per tile before `SWAP_C`/`LOAD_C`), closing `> 1.07 GHz` (`> 1.10 GHz` reg-to-reg) on ASAP7 (`t8_mac3`; the cycle model has the same option, `mac_pipe`).
- Products are only 17 bits wide, so a full carry-propagate add inside the multiplier is cheap. Each accumulate cell then adds its products (1, 2 or 4 by quadrant, §4) to the stored 32-bit value with one carry-propagate adder, in one cycle. Because the accumulate loop is one cycle, the core can update the same 64 accumulators every cycle with no forwarding and no stall. After place and route the core reaches 1,030.3 MHz (+29 ps setup slack at the 1 GHz target) on ASAP7 (`flow/results.md`); the multiplier stage, not the accumulator, sets the clock (§10.2).
- **Overflow:** |int8 × int8| ≤ 2¹⁴ and uint8 × uint8 < 2¹⁶. An int32 accumulator therefore cannot overflow for any K ≤ 32,768 in any signedness mode.
- The drain reads finished int32 values directly.

---

## 4. Variable arity: k-depth reduction

Variable-depth reduction solves one specific problem: **edge tiles**.

**The problem.** A tile with only 4 valid rows uses just 32 of the 64 multipliers per beat, so it runs at 50% utilization. A 4×4 corner tile runs at 25%.

**The fix.** Use the idle multipliers on *additional k steps*, and let each accumulator add 2 or 4 products per cycle instead of 1. The tile shape *r × c* and the reduction depth *d* always satisfy:

> **r × c × d = 64 multipliers**

| Shape (r × c × d) | Used for | Products per accumulator | Bytes per beat (A + B) | Port cycles per beat | Utilization | Without depth arity |
| --- | --- | --- | --- | --- | --- | --- |
| 8 × 8 × 1 | Interior tiles | 1 | 8 + 8 = 16 | 1 | **100%** | 100% |
| 8 × 4 × 2 | Right-edge tiles (≤ 4 columns left) | 2 | 16 + 8 = 24 | 1.5 | **67%** | 50% |
| 4 × 8 × 2 | Bottom-edge tiles (≤ 4 rows left) | 2 | 8 + 16 = 24 | 1.5 | **67%** | 50% |
| 4 × 4 × 4 | Corner tiles | 4 | 16 + 16 = 32 | 2 | **50%** | 25% |

### 4.1 Hardware: arity fixed by quadrant

The 8×8 multiplier array splits into four 4×4 quadrants. In a reduced mode, a multiplier at (r+4, c) works on the same output element as (r, c), one k step later. Its product therefore goes to accumulator cell (r, c) instead of cell (r+4, c).

```
 multiplier array            accumulate-cell arity (max products summed per cycle)
 ┌──────────┬──────────┐     ┌──────────┬──────────┐
 │ TL       │ TR       │     │  4       │  2       │   8×8×1 : every cell adds 1 product
 │ rows 0-3 │ rows 0-3 │     │ +4 prods │ +2 prods │   4×8×2 : rows 0-3 add products from r and r+4
 ├──────────┼──────────┤     ├──────────┼──────────┤   8×4×2 : cols 0-3 add products from c and c+4
 │ BL       │ BR       │     │  2       │  1       │   4×4×4 : TL cells add all four quadrants
 │ rows 4-7 │ rows 4-7 │     │ +2 prods │ +1 prod  │
 └──────────┴──────────┘     └──────────┴──────────┘
```

- **Routing is fixed.** Each product wire goes to its own cell and to at most one reduced-mode cell. Gating selects which one is active, so no crossbar is needed.
- **Each quadrant has its own operand inputs:** 4 bytes of A and 4 bytes of B, chosen by a small mux. Quadrant (qi, qj) uses k offset 0 in 8×8×1 mode, qi in 4×8×2, qj in 8×4×2, and 2·qi + qj in 4×4×4. A mux per row is not enough, because in 4×4×4 mode the left and right halves of a row need different k steps. The simulator models this routing and asserts the arity limits above.
- **Only the TL quadrant needs a 4-product adder.** It is the only place where the accumulate tree grows.

### 4.2 Choosing the shape

`VOUTER_MAC AUTO` (the default in the kernel) picks the shape from the tile walker's position: r = 4 if 4 or fewer rows remain, otherwise 8, and likewise for c. A tile with 5–7 rows left therefore still uses 8 rows. The stream engine reads the same position, so it fetches exactly the bytes each beat needs.

### 4.3 Lane-level tails

When the number of remaining rows or columns isn't a multiple of 4, the host packer pads that panel with zeros up to 4. The drain unit masks the writes to the padding lanes. No instruction support is needed.

---

## 5. Keeping everything busy

### 5.1 The three-way overlap

| Activity | Hardware | Per 8×8 tile (K = 64) |
| --- | --- | --- |
| Load A and B panels | Stream engine + read port | 2 × 8 × 64 B = 1,024 B = **64 cycles** |
| Compute | Multiplier array + active SC bank | 32 ops × 2 beats = **64 cycles** |
| Drain previous tile | Drain unit + idle SC bank + write port | 64 × int32 = 16 vectors = **16 cycles** |

```
cycle →    0           64          128         192         256
read port  [ A0 B0   ][ A1 B1    ][ A2 B2    ][ A3 B3    ]
MAC array    [ tile 0  ][ tile 1   ][ tile 2   ][ tile 3   ]
SC bank X    [ compute 0 ]drain     [ compute 2 ]drain
SC bank Y               [ compute 1 ]drain     [ compute 3 ]
write port              [d0]        [d1]       [d2]
```

- Loading and compute take the same time per tile, so neither waits on the other.
- The drain (16 writes, plus about 3 cycles of MAC pipeline and CPA latency) hides under the next tile's compute (Kp cycles). In the model it is **fully hidden once Kp ≥ 24**. At Kp = 16 it overruns by about 1 cycle per tile (91% utilization), and at Kp = 8 utilization drops to 46%.
- **The separate write port is required at int8.** Results are int32 while inputs are int8, so the drain carries a quarter of the read traffic. On a shared port each tile would take 64 + 16 = 80 cycles, which is only 80% utilization. The int8 output mode (§10.1) writes one tile row per drain write (8 writes per tile at T = 8), which cuts the drain traffic by half and lifts a shared port at 64³ from 79.8% to 88.7% in the cycle model (`bench/model/dse.md` §8).

### 5.2 Instruction issue

At int8 a `VOUTER_MAC` lasts only 2 cycles, so the four bookkeeping instructions per tile (`STREAM_A`, `STREAM_B`, `LOOP_K`, `SWAP_C`) could open a bubble between tiles. Two mechanisms prevent it:

- **MAC command queue (depth 4).** The decoder issues one instruction per cycle, and each `VOUTER_MAC` executes for 2 cycles, so the decoder runs ahead and fills the queue. At the end of a tile the queue holds about 8 cycles of work, which covers the bookkeeping instructions. `SWAP_C` goes through the same queue, so the bank swap lands exactly between the last op of one tile and the first op of the next. In the cycle model, utilization at 64³ is 94.8% with depth 1, 97.7% with depth 2, and 99.2% with depth 3 or more. Depth 4 leaves margin. Each cycle the MAC unit consumes at most one `ZERO_C` or `SWAP_C` from the head of the queue, then at most one `VOUTER_MAC`. A `SWAP_C` and the next tile's first `VOUTER_MAC` therefore issue in the same cycle, with no bubble.
- **Stream prefetch.** `STREAM_A/B` go into the stream engine's own command queue (depth 2 per stream). The kernel issues them for tile *t+1* **before** computing tile *t*, so the engine moves straight from one panel to the next. Commands past the last tile are ignored.

### 5.3 Memory layout (host packing)

- **A** is packed into **column panels**: 8 rows × Kp, k-major, so 8 contiguous bytes per k and one 16-byte vector covers 2 k steps. The last panel is 4 rows wide when 4 or fewer rows remain, and rows beyond M are zero-padded.
- **B** is packed into **row panels**: Kp × 8, k-major, padded the same way.
- **Kp** is K rounded up to a multiple of 8, with zeros in the padding. This lets every shape consume whole vectors.
- Panels are contiguous, so their addresses come from K alone. A panel *ti* is at `A_BASE + ti·8·Kp`, and B panel *tj* is at `B_BASE + tj·8·Kp`.
- **4-bit B** (`MODE[11]`, W4A8): each k row of a B panel holds two columns per byte, the even column in the low nibble, so the element order is that of the int8 panel and a panel is half the bytes: B panel *tj* is at `B_BASE + tj·4·Kp`. The values are int4 (`[−8, 7]`, sign-extended) with `MODE[1]`, uint4 (`[0, 15]`) without it; A stays 8-bit.

The analytic model doesn't charge for packing. Real workloads need either a packing pass or a strided stream mode (§10.5).

---

## 6. Instruction set

Encoding: `opcode [7:4] | arg [3:0]`. `CFG` is the only multi-byte instruction. Instructions whose `arg` is unused (`NOP`, `STREAM_A`, `STREAM_B`, `ZERO_C`, `SWAP_C`, `FENCE`) require `arg = 0`; any non-zero `arg` raises `ERR_OPCODE`.

| Op | Mnemonic | Bytes | Effect |
| --- | --- | --- | --- |
| `0x0` | `NOP` | 1 | Does nothing (`arg` must be `0`) |
| `0x1` | `CFG r, imm32` | 5 | Writes config register r (0–9). Stalls until the MAC command queue, active beat and stream command queues are empty so queued commands always see the registers that were active when they were decoded. |
| `0x2` | `STREAM_A` | 1 | Queues the next A panel for the stream engine. Non-blocking. |
| `0x3` | `STREAM_B` | 1 | Queues the next B panel. Non-blocking. |
| `0x4` | `ZERO_C` | 1 | Clears both SC banks (used once at start). Waits while a bank is draining, like `SWAP_C`. |
| `0x5` | `VOUTER_MAC s` | 1 | 2-beat outer-product MAC of shape `s` into the active bank. Stalls only if a queue is empty; raises `ERR_OPERAND` if the streams finish without enough vectors. |
| `0x6` | `SWAP_C` | 1 | Swaps the active and idle banks, then drains and clears the finished bank in the background. Stalls only if the idle bank is still draining. |
| `0x7` | `LOOP_K n` | 1 | Repeats the next n instructions Kp / 2d times, with zero overhead. d comes from the current tile's `AUTO` shape. Loop bodies may contain only 1-byte instructions (no `CFG`), so the body is n bytes long. Loops nest 2 deep (`n >= 1`, and an inner loop may not extend past its outer loop's end). A loop whose count is 0 skips its body. |
| `0x8` | `LOOP_T n` | 1 | Repeats the next n instructions once per output tile. The tile walker advances. One per program: the stream counters walk the tiles once, so a second `LOOP_T` is an error (`ERR_LOOP`). When `M = 0` or `N = 0` the tile count is 0 and the body is skipped. |
| `0x9` | `FENCE` | 1 | Waits until all streams and drains finish (synchronizes with the host). Raises `ERR_OPERAND` if any operand bytes remain in `QA` or `QB`. |
| `0xA` | `LOAD_C` | 1 | Preloads the current output tile's initial `int32` values from `C_BASE + T·ti·C_LD + 4·T·tj` into the active `SC` bank (`2·rows` aligned `W`-byte reads at `K_DEPTH = 1`, `rows` at `K_DEPTH = 2`, clearing masked tail rows/columns) before `VOUTER_MAC` (`arg` must be `0`; requires `LOAD_C = 1` at synthesis, `HW_CONFIG3[0] = 1`). Enables in-core `C += A × B` (`β = 1` BLAS) and bounded-SRAM `K`-chunking (`gml_gemm_run_ktiled`, `gml_layer_run_ktiled`). |

**`VOUTER_MAC` argument:** `arg[3] = AUTO`. Otherwise `arg[1] = (r == T)` and `arg[0] = (c == T)`, which gives d = T² / (r·c). `arg[2]` is reserved and must be `0` (`ERR_OPCODE` if set). An explicit shape must consume the exact panel bytes produced by `STREAM_A` and `STREAM_B` for that tile; leftover or missing operand vectors raise `ERR_OPERAND`.

**What each shape pops per instruction (2 beats):**

| Shape | QA vectors | QB vectors | k steps covered |
| --- | --- | --- | --- |
| 8×8×1 | 1 | 1 | 2 |
| 8×4×2 | 2 | 1 | 4 |
| 4×8×2 | 1 | 2 | 4 |
| 4×4×4 | 2 | 2 | 8 |

### 6.1 Config registers

| r | Name | Meaning |
| --- | --- | --- |
| 0 | `A_BASE` | Address of the first packed A panel |
| 1 | `B_BASE` | Address of the first packed B panel |
| 2 | `C_BASE` | Address of C[0][0], int32 or int8 according to `MODE[2]` |
| 3 | `C_LD` | Row stride of C, in bytes (multiple of W in either output mode, and at least one row wide: `C_LD >= 4·N` for int32 or `>= N` for int8 when `M, N > 0`) |
| 4 | `K` | Inner dimension (`0 <= K <= 32,768` for overflow-free int32 accumulation; hardware enforces `T · Kp < 2³²`). `K = 0` is a valid GEMM: the panels are empty and `C` is written with zeros. |
| 5 | `M` | Rows of A and C (`0 <= M <= 65,535 · T`, i.e. `<= 524,280` at `T = 8`): sets the tile count, `AUTO` shapes and edge masks. `M = 0` is a valid no-op GEMM (`STREAM_A`/`STREAM_B` and `SWAP_C` do nothing, `LOOP_T` skips its body, and `FENCE` completes without writes). |
| 6 | `N` | Columns of B and C (`0 <= N <= 65,535 · T`), used the same way; `N = 0` is a valid no-op GEMM. |
| 7 | `MODE` | bit 0: A signed, bit 1: B signed, bit 2: int8 output, bits [7:3]: arithmetic right shift (0–31) before saturating int8 clamp (§10.1), bit 8: column-major tile walk (below; it may change only before the run's first `STREAM_A`/`STREAM_B`, else `ERR_CFG_VAL`), bit 9: TFLite int8 epilogue (§10.1; needs bit 2, and replaces the bits [7:3] shift), bit 10: the epilogue's single rounding (§10.1; needs bit 9), bit 11: 4-bit B (§5.3; like bit 8 it may change only before the run's first `STREAM_A`/`STREAM_B`), bit 12: chaining output layout (§10.5; needs bit 2, writes int8 C directly in the next layer's A-panel order). Bits [31:13] are reserved and must be `0` (`ERR_CFG_VAL`). |
| 8 | `EPI_BASE` | Address of the epilogue parameter table (§10.1), a multiple of W (`ERR_ALIGN` when a tile column's parameters are fetched). Per tile column j at `EPI_BASE + 5·W·j`: T × int32 bias, T × int32 multiplier `M0`, T × int8 shift, zero-padded to 5 port words. Used only with `MODE[9]`. |
| 9 | `EPI_OUT` | Epilogue per-tensor values: bits [7:0] output zero point, [15:8] activation minimum, [23:16] activation maximum (all int8). Bits [31:24] are reserved (`ERR_CFG_VAL`). Used only with `MODE[9]`. |

Tile walk: row-major over the ⌈M/T⌉ × ⌈N/T⌉ tiles, or column-major with `MODE[8]` (down each tile column, then the next column). In the column walk consecutive tiles share the B panel and the output channels, so the panel buffer (§10.9) keeps the B panel instead of the A panel; software picks the walk per GEMM (`bench/model/dse.md` §12: the same utilization, 6–18% fewer SRAM bytes per MAC on convolutions, and per-column epilogue parameters fetched once per tile column). `STREAM_A`/`STREAM_B` follow the same order. Because the stream engine's state (active panels, reads in flight, FIFO credits) belongs to one walk order, a `CFG MODE` that changes bit 8 after the run's first `STREAM_A`/`STREAM_B` stops with `ERR_CFG_VAL`; set it with the other `CFG`s before the kernel. Tile (ti, tj) writes to `C_BASE + T·ti·C_LD + ob·T·tj`, where `ob = 4` for int32 output and `ob = 1` for int8 output (T = 8: `C_BASE + 8·ti·C_LD + 32·tj` for int32, `+ 8·tj` for int8).

**Alignment and range checks:** `A_BASE`, `B_BASE`, `C_BASE` and `C_LD` must be multiples of the port width W (16 bytes at T = 8). The host pads each C row to whole words, so every read and every drain write is one aligned W-byte word. In int32 mode the valid bytes start at the low byte. In int8 mode one write carries one T-byte tile row in the low or high half of the word (odd tile columns use the high half), so byte enables are contiguous within a half but not necessarily from the low byte. A C row wastes at most W − 4 bytes in int32 mode and at most W − 1 bytes in int8 mode. `build_gemm` asserts alignment on the host side, while `GemmletCore` and the RTL stop with `ERR_ALIGN` on a misaligned base or `C_LD` and with `ERR_CFG_VAL` on an out-of-range `K`, `M`, `N`, reserved `MODE[31:13]` bits, or `C_LD` narrower than a row (§6.3, §6.4).

### 6.2 Complete GEMM kernel

```asm
; host: CFG 0..7 (bases, C stride, K, M, N, MODE)  40 bytes, once per GEMM
        ZERO_C              ; both banks clear
        STREAM_A            ; prime: tile 0 A panel
        STREAM_B            ; prime: tile 0 B panel
        LOOP_T 5            ; for each 8x8 output tile:
          STREAM_A          ;   prefetch NEXT tile's A panel
          STREAM_B          ;   prefetch NEXT tile's B panel
          LOOP_K 1          ;   Kp/2d times:
            VOUTER_MAC AUTO ;     128 MACs / 2 beats, paced by queues
          SWAP_C            ;   finished tile drains in background
        FENCE
```

The kernel is **10 bytes** (plus 40 bytes of `CFG`) and runs any M×N×K int8 GEMM. For 64³ it executes 8 + 4 + 64 tiles × 36 + 1 = **2,317 instructions**, a count the simulator matches exactly. Because of the loop buffer, those 10 bytes are fetched only once.

Two execution rules keep the hardware simple and cycle-exact with the model: the MAC unit consumes at most one `ZERO_C`/`SWAP_C` per cycle (§5.2), and loop bodies contain only 1-byte instructions.

### 6.3 Memory interface

The core has two native ports, W = 2T bytes wide, with OBI-style (OpenHW Open Bus Interface) handshakes. They connect directly to tightly coupled SRAM, or to an interconnect through a thin adapter (for example an AXI4 master: panels are contiguous, so each panel becomes INCR bursts).

| Port | Signals | Rules |
| --- | --- | --- |
| Read | `rd_req`, `rd_addr` → `rd_gnt`; `rd_rvalid`, `rd_rdata` | A request is accepted when `req && gnt`. Responses return in order, any number of cycles later (including the request cycle). The stream engine only requests when the destination FIFO has room for the response, so `rvalid` never needs backpressure. With separate ports `rd_req` and `rd_addr` come from a request register: the stream engine decides a read in one cycle and requests it from the next, so no core logic reaches the read port in the same cycle. |
| Write | `wr_req`, `wr_addr`, `wr_be`, `wr_wdata` → `wr_gnt`; `wr_done` | Drain writes, accepted when `req && gnt`. In int32 mode byte enables are contiguous from the low byte; in int8 mode they are contiguous within the low or high T-byte half of the word (§6.1). With `SHARED_PORT` the core never requests both ports in one cycle, so both can share a single-port SRAM (§5.1). `wr_done` is the write response, used when the core is built with `WR_ACK` (below). |

- Requests never depend combinationally on `gnt`, and a request that isn't granted stays asserted with the same address and data until it is (OBI, and AXI `xVALID`, request stability). `START`, `ABORT` or an error stop drops an ungranted request.
- Every read and every drain write is one aligned W-byte word (alignment rule, §6.1). C rows are padded to whole words, which wastes at most W − 4 bytes per row in int32 mode and W − 1 bytes in int8 mode.
- **Memory contract.** A, B and C must not overlap. The core assumes the host does not write A, B or C while a run is active, and it is not coherent with a host data cache: flush or invalidate the operand and result buffers before/after a run, or place them in uncached memory. See [`docs/integration.md`](integration.md).
- With an SRAM that always grants and answers L cycles after the request, the RTL matches the cycle model run with `mem_latency = L + 1`. The extra cycle is the operand FIFO write. SRAM latency costs only FIFO depth: `FIFO_DEPTH >= L + 1` (`FIFO_DEPTH >= mem_latency`) hides `L`-cycle SRAM latency with zero lost cycles, and `FIFO_DEPTH = 8` hides up to `L = 7` (`mem_latency = 8`) with zero loss and `L = 8` (`mem_latency = 9`) at ≥ 99% at every T (`bench/model/dse.md` §5).
- **Write completion.** On an SRAM a write is complete when it is granted, and `wr_done` is tied to 0. Behind an interconnect such as AXI a write is complete only at its response, so the core is built with `WR_ACK = 1`: each granted write stays outstanding until its `wr_done` pulse (in order, in the grant cycle or later), `FENCE` (and so `DONE`) waits until none is outstanding, and no new write is requested while `WR_OUT_MAX` are. When software sees `DONE = 1` with `ERROR = 0` and `BUS_ERR = 0`, `C` is valid in memory (an error stop also pulses `DONE` so a host waiting on the `DONE` interrupt wakes up on an illegal program too, §6.4). With responses in the grant cycle the timing is that of an SRAM; the cycle model has the same option (`wr_ack`, `wr_resp_latency`).
- **AXI and OBI adapters.** `gml_axi_mem` turns the two ports into an AXI4 master with a native W-byte or narrower `AXI_DATA_W`-bit (e.g. 32 or 64-bit) data bus and `MEM_ADDR_W`-bit physical addresses (`32..64`, upper bits from `ADDR_HI`). With `BURST_BEATS = 1` (the default) each port word is one INCR read (`RATIO = (W×8)/AXI_DATA_W` narrow beats); with `BURST_BEATS > 1` reads use a `LINES`-slot read burst buffer that issues aligned `BURST_BEATS`-word INCR bursts and invalidates cached lines on `START`/`ABORT` (`flush_o`) or core writes to the same line. Writes are single-word INCR (`WR_BURST_BEATS = 1`, default) or coalesced INCR bursts up to `WR_BURST_BEATS` consecutive W-byte words (`WR_BURST_BEATS > 1`). `RREADY` and `BREADY` are always 1, AR and AW/W ready act as `gnt`, dropped requests are finished and discarded as orphans, and `SLVERR`/`DECERR` on a live core transaction sets `STATUS.BUS_ERR` (§6.4). `gml_top_axi` combines it with `gml_axil_regs` (§6.4) and `WR_ACK = 1`. For pure-OBI RV32/RV64 systems (CV32E40P/X, Ibex, PULP), `gml_obi_mem` (`gml_top_obi`) arbitrates both core ports onto one `OBI_DATA_W`-bit OBI v1.x master (`WR_RVALID = 1` or `0`).
- `gnt` back-pressure is supported and part of the cycle model: an ungranted request holds the port. With separate ports the request register keeps the read and no new read is decided until it is granted (panel loads go on); on a shared port the held read keeps its stream (no re-arbitration and no panel loads meanwhile), and a held read or write keeps the port. The RTL matches the model cycle for cycle under random stalls of up to 80% on both ports.

### 6.4 Host interface

The core exposes one 32-bit register port (OBI-style: always grants, read data one cycle after the request, word-aligned decode on `addr[11:2]` with byte enables `reg_be_i[3:0]`) and an interrupt. Bus or CPU attachment is a thin adapter on this port: AXI4-Lite (`gml_axil_regs`), AMBA APB3/APB4 (`gml_apb_regs`, 0 wait states), native 32-bit OBI (`gml_top_obi`), ratified CORE-V-XIF v1.0 for custom-instruction issue from CVA6 (`X_ISSUE_REGISTER_SPLIT = 1`) or CV32E40X (`X_ISSUE_REGISTER_SPLIT = 0`) (`gml_xif_regs`: `gml.wr rs1, rs2` writes register `rs1[11:0]`, `gml.rd rd, rs1` reads it; R-type on `custom-0`, funct3 0 / 1, made only after the instruction commits, validated against both OpenHW `CV32E40X` (`RV32IM`) and `CVA6` (`RV64GC`) RTL in `bench/xif/`), or Rocket Custom Coprocessor (`gml_rocc_regs` / `gml_top_rocc`: `custom-0` RoCC interface for Rocket/BOOM/Chipyard cores, `XLEN = 32` or `64`, validated on Chipyard Rocket in `bench/chipyard/gemmlet/`). A GEMM is 50 bytes of program, after which the host only waits, so the interface carries very little traffic.

| Offset | Name | Access | Reset | Contents |
| --- | --- | --- | --- | --- |
| `0x000` | `ID` | RO | `0x474D_0001` | `0x474D_0001` ("GM", register map version 1) |
| `0x004` | `HW_CONFIG` | RO | param | `[7:0]` T, `[15:8]` FIFO depth, `[19:16]` MAC queue depth, `[20]` shared port, `[21]` `ADDR_HI` present (`MEM_ADDR_W > 32`), `[22]` single accumulator bank (`BANKS = 1`), `[23]` chaining output layout (`MODE[12]`), `[31:24]` program buffer bytes / 4. Software reads this instead of assuming a size. |
| `0x008` | `CTRL` | WO | – | bit 0 `START` (run the program buffer from offset 0), bit 1 `ABORT`. If both bits are written as `1` in the same cycle, `ABORT` wins. Both act on the core the cycle after the write (a register stage that keeps the host port out of the core's timing paths); `STATUS` already reads an accepted `START` as `BUSY` and an accepted `ABORT` as not `BUSY`. A `START` while `BUSY` or while stale reads are still draining (`drop_busy`) is ignored. |
| `0x00C` | `STATUS` | RO | `0x0000_0000` | bit 0 `BUSY`, bit 1 `DONE` (sticky until an accepted `START`), bit 2 `ERROR`, bit 3 `BUS_ERR` (an interconnect error response to one of the run's memory accesses, sticky until `START`; the run itself continues, so C must be treated as invalid), bit 4 `PENDING` (`1` while the core or its external memory adapter still has reads, pipeline beats, outstanding writes or dropped transactions in flight), `[11:8]` error code. `ABORT` clears `BUSY` but does not set `DONE` or `ERROR`; poll `PENDING = 0` before reusing memory. |
| `0x010` / `0x014` | `IRQ_EN` / `IRQ_STATUS` | RW / W1C | `0x0000_0000` | bit 0 done, bit 1 error, bit 2 bus error. `IRQ_STATUS` latches hardware events regardless of `IRQ_EN`; `irq_o = |(IRQ_STATUS & IRQ_EN)`. A hardware set wins over a same-cycle W1C clear of the same bit, and `START` does not clear `IRQ_STATUS`. |
| `0x018` | `HW_CONFIG2` | RO | param | Features and build options: `[0]` column-major walk (`MODE[8]`), `[1]` TFLite epilogue (`MODE[9]`, `CFG` 8/9), `[2]` epilogue single rounding (`MODE[10]`), `[3]` 4-bit B (`MODE[11]`), `[4]` `PERF`, `[5]` `WR_ACK`, `[6]` reserved (reads 0; it reported the carry-save accumulator up to `v0.3.0`), `[7]` `MAC_PIPE = 1`, `[15:8]` `WR_OUT_MAX` (saturates at 255), `[19:16]` log2 `EPI_LANES` (`[2:1]` and `[19:16]` read 0 in a build without the epilogue, `EPI_LANES = 0`), `[31:20]` `PANEL_BYTES / W` (0 = no panel buffer). None of these change results. |
| `0x01C` | `ADDR_HI` | RW | `0x0000_0000` | Upper physical address bits `[MEM_ADDR_W-1:32]` prepended to all core read/write addresses when `MEM_ADDR_W > 32` (writable while `!BUSY && !PENDING`; reads `0` with zero flops when `MEM_ADDR_W = 32`). |
| `0x020`–`0x030` | `PERF_CYCLES`, `PERF_INSTRET`, `PERF_BEATS`, `PERF_READS`, `PERF_WRITES` | RO | `0x0000_0000` | 32-bit wrapping counters, cleared at `START`. Every benchmark result can be read from the hardware. `PERF = 0` builds tie them to 0. |
| `0x034` | `HW_CONFIG3` | RO | param | `v0.3+` capabilities: `[0]` `LOAD_C` (`OP_LOAD_C = 0xA` in-core `C += A × B`), `[2:1]` log2 `K_DEPTH` (`D = 1 << [2:1]`, `W = 2·T·D`), `[3]` `MAC_PIPE = 3`, `[4]` `HAS_MEM_ATTR` (`MEM_ATTR` writable), `[10:5]` `USER_W` (`0..32` bits of `MEM_USER`). |
| `0x038` | `MEM_ATTR` | RW | param | Idle-writable AXI4 bus attributes, on `gml_top_axi` only (reads 0 and ignores writes on the other tops; `HW_CONFIG3[4]` says which): `[2:0]` `AxPROT`, `[7:4]` `AxCACHE`, `[11:8]` `AxQOS`, `[15:12]` `AxREGION` (resets to `AXPROT`/`AXCACHE`/`AXQOS`/`AXREGION`). |
| `0x03C` | `MEM_USER` | RW | param | Idle-writable AXI4 `AxUSER` sideband `[USER_W-1:0]` when `USER_W > 0` (resets to `AXUSER`; for RISC-V IOMMU `device_id`, SiFive WorldGuard `WGID`, or Arm SMMU StreamID; reads `0` with zero flops when `USER_W = 0`). |
| `0x040`–`0x064` | `CFG[0..9]` | RO | `0x0000_0000` | Configuration registers as last written by the program. Preserved across `ABORT` for post-mortem inspection and cleared to 0 on an accepted `START`. |
| `0x100`– | `PROG` | WO | `0x0000_0000` | Program buffer (64 bytes by default): `CFG` instructions + kernel. The loop buffer runs from here, so writes while `BUSY` are ignored. Bytes past the program should be 0 (`NOP`): running off the end is error 5. |

Reads of write-only (`CTRL`, `PROG`) or unmapped offsets return `0`, and writes to read-only or unmapped offsets are ignored (`gml_axil_regs` responds `OKAY` by default, or `SLVERR` to unprivileged/non-secure accesses when `CHECK_PROT = 1`).

Error codes:

| Code | Name | Raised by |
| --- | --- | --- |
| 1 | `ERR_OPCODE` | An undefined opcode or non-zero reserved instruction bits |
| 2 | `ERR_CFG_REG` | `CFG` to a register ≥ 10 |
| 3 | `ERR_LOOP` | A zero-length loop body, a third loop level, an inner loop extending past its outer loop, or a second `LOOP_T` |
| 4 | `ERR_CFG_LOOP` | `CFG` inside a loop body |
| 5 | `ERR_PC` | An instruction or skipped loop extending past the program buffer |
| 6 | `ERR_ALIGN` | A misaligned base, `C_LD` (when `MODE[12] = 0`) or `EPI_BASE` |
| 7 | `ERR_CFG_VAL` | Out-of-range `K`/`M`/`N`; non-zero `MODE[31:13]` or `EPI_OUT[31:24]`; `MODE[9]` or `MODE[12]` without `MODE[2]`; `MODE[10]` without `MODE[9]`; a change of `MODE[8]` or `MODE[11]` after the run's first `STREAM_A`/`STREAM_B`; `C_LD` narrower than a row (when `MODE[12] = 0`); a `SWAP_C` while `M` or `N` is 0 (no tile to drain) |
| 8 | `ERR_OPERAND` | Leftover `QA`/`QB` operands at `FENCE`, or a core that can make no further progress: the front end stopped (at `FENCE`, on a full MAC or stream command queue, or on a `CFG` waiting for idle queues), no beat, drain or write pending, no reads in flight, every stream finished or blocked on a full FIFO, and the MAC queue empty or its head a `VOUTER_MAC` without its operands. Legal programs never get there. |

The front end checks the instruction it executes, the stream engine a panel's base when it loads the panel, and the MAC unit a tile's C address, `C_LD` and operand balance. The core stops at the end of that cycle (pulsing both `DONE` and `ERROR`): work still in its queues is dropped (the last tile's drain may be incomplete), memory requests stop, and accesses already in flight complete. The next `START` begins from a clean state once `PENDING = 0`. The cycle model reports the same codes at the same cycle. After an error or abort, wait for `STATUS.PENDING = 0` before reusing A, B or C.

---

## 7. Performance (64×64×64, cycle model)

Ideal = 262,144 MACs ÷ 64 = **4,096 cycles**. The simulated fixed overhead is **34 cycles**: 16 at the start (8 `CFG` writes, the kernel prologue and the first SRAM latency) and 18 at the end (the last drain).

| Metric | **Gemmlet int8** (separate write port) | Gemmlet int8 (shared port) |
| --- | --- | --- |
| Multipliers | 64 (9×9) | 64 (9×9) |
| Peak MACs per cycle | 64 | 64 |
| Cycles | **4,130** | 5,131 |
| Utilization | **99.2%** | 79.8% |
| SRAM reads | 64 KB (65,536 elements) | 64 KB |
| MACs per element loaded | 4.0 | 4.0 |
| Dynamic instructions | 2,317 | 2,317 |
| Program bytes fetched | 10 + 40 CFG | 10 + 40 CFG |
| Architectural state | ≈ 6.5 Kbit | ≈ 6.5 Kbit |
| Flip-flops after place and route (PPA reference queues) | 8,653 | 8,654 |

With `MODE[2]` set, the same run writes C as int8. The cycle count is unchanged on a separate port at 64³; on a shared port the drain halves to 8 writes per tile and 64³ reaches 88.7% instead of 79.8% (`bench/model/dse.md` §8).

### 7.1 What the cycle model shows

Every run below also matched numpy bit-for-bit. Defaults: SRAM latency 2, FIFO depth 8, separate write port.

| Workload | Cycles | Utilization | What limits it |
| --- | --- | --- | --- |
| 16³ | 101 | 63.4% | 37 overhead cycles (the 34-cycle fixed start/end cost + 3 inter-tile drain-wait cycles at K = 16) |
| 32³ | 546 | 93.8% | The fixed overhead |
| 64³ | 4,130 | 99.2% | Nothing significant |
| 128³ / 256³ | 32,802 / 262,178 | 99.9% / ≈ 100% | Nothing significant |
| 60³ | 3,860 | 87.4% | Edge tiles are port-bound at 67% or 50%, and K = 60 is padded to 64 |
| 65³ | 5,525 | 77.7% | The single extra row and column use 4-wide tiles with 1 useful lane, and K = 65 is padded to 72 |
| 100³ | 16,920 | 92.3% | Edge tiles and K padding |
| 1×512×512 (GEMV) | 24,594 | 16.7% | 4×8×2 shape with 1 of 4 rows useful (see §10) |

Confirmed: the 99% steady state, exactly 4 MACs per element loaded, the instruction count, 80% on a shared port, edge-shape utilization of 66.4% (predicted 67%) and 48.1% (predicted 50%), and the per-quadrant arity limits.

Not predicted by the analytic model:

- **Small GEMMs pay a fixed 34-cycle start/end cost** (34% of a 101-cycle 16³ multiply, plus 3 cycles of inter-tile drain wait at K = 16 for 37 overhead cycles in total). Back-to-back GEMMs without a `FENCE` in between would hide it (§10).
- **K padding to a multiple of 8 wastes up to 7/Kp** of the compute, for example 11% at K = 65. On the real network layers (MLPerf Tiny, BERT-tiny) it costs at most 1.4% of a network's MACs, all from the first 3×3×3 convolution (K = 27 → 32), so a per-shape Kp, which would change packing and the meaning of K in the ISA, is not worth it.
- **Odd M or N costs more than the edge-shape table suggests,** because a 1-row remainder still occupies a 4-wide tile.

Same-flow silicon comparisons with UC Berkeley's 8×8 Gemmini (`leanConfig`) and TU Wien's `Vicuna` RVV 1.0 are in [`docs/benchmarks.md`](benchmarks.md) §5; a same-flow comparison against an RVV core with `Zvdot4a8i` int8 dot-product instructions remains open.

### 7.2 Real-hardware reference: Apple AMX (M2 Pro)

These measurements were taken on an M2 Pro (`bench/amx/`). AMX is undocumented, so the kernels use the encodings from corsix/amx. The full data is in `bench/amx/results.md` and `bench/amx/ablation.md`.

**What the measurements show about AMX itself**

- **Peak:** one P-cluster unit does one 16×16 fp32 outer product per cycle, which is **0.815 TMAC/s**. Each op takes about 4 cycles, so full rate needs all 4 Z accumulator tiles in flight.
- **A hand-written AMX GEMM** (32×32 tile in Z, pre-packed operands) costs **4.29 cycles per k step** (ideal 4), **68 cycles per output tile** to store Z, which can't overlap compute, and **142 cycles per call**.
- Both engines read **0.25 bytes per MAC**. AMX's 32×32 fp32 tile does 16 MACs per element loaded, and Gemmlet's 8×8 int8 tile does 4.

**What can be compared, and what can't.** The two engines differ in precision (fp32 against int8), size (256 against 64 MACs per cycle) and kind of evidence (silicon against a model with ideal SRAM). So **no throughput, energy or area comparison is valid**. Comparing utilization curves directly would also be biased by tile size. A 32³ multiply is a single tile for AMX but 16 tiles for Gemmlet. Instead, the double-bank claim is tested in two ways that don't depend on precision:

1. **Ablation inside one model.** The simulator runs with one SC bank and with two.
2. **One first-order model for both engines:** cycles = F + tiles × (K·c_k + D_exposed), where D_exposed is the drain cost per tile that compute can't overlap.
   - For Gemmlet, the parameters come from the design, not a fit, and the model is within 4.7% of the simulator.
   - For AMX, the parameters are fitted on K sweeps at 1, 4 and 16 tiles. The model then predicts held-out square sizes within 4% from 128³ up, and within 13–17% for 32³ and 64³, which are sub-microsecond calls.

**Result (64×64×K utilization):**

| K | AMX (measured, 1 accumulator) | Gemmlet, 1 bank (sim) | Gemmlet, 2 banks (sim) |
| --- | --- | --- | --- |
| 8 | 16.8% | 30.5% | 46.0% |
| 16 | 39.9% | 46.7% | 91.3% |
| 32 | 62.2% | 63.7% | 98.4% |
| 128 | 81.5% | 87.5% | 99.6% |
| 1024 | 90.9% | 98.2% | 99.9% |

- Measured in its own k steps, AMX's exposed drain is **about 16 k steps** and a single-bank Gemmlet's is **19**. Both fall to about half throughput at K ≈ 16–19.
- The second bank removes that loss: 46.7% → 91.3% at K = 16, and 77.8% → 99.2% at 64³.
- This is the supported claim. **Double-banking the accumulator removes the per-tile drain stall that a production outer-product engine measurably pays.**

**Why AMX doesn't double-bank.** The measured fp32 accumulate latency of about 4 ops means 4 independent accumulators must be in flight, and Z holds exactly 4 fp32 tiles. Splitting Z into two halves that take turns would cap compute at the measured 2-chain rate, about 50%. This limit comes from floating point. Gemmlet's 1-cycle int accumulate is what leaves room for a second bank, so **the advantage does not carry over to an fp32 Gemmlet**.

**Still open:**

- An integer-to-integer measurement. AMX `mac16` (int16) did not scale with independent chains in the peak benchmark, and that is unexplained.
- Apple publishes no die area or power breakdown for AMX, so AMX comparisons remain utilization-only; Gemmlet's own post-route area and energy are in `flow/results.md`.

### 7.3 Scaling the tile (cycle model)

The model and the RTL take T as a parameter (`bench/model/dse.md`). The RTL is verified at T = 4, 8, 16 and 32. Every shape, the quadrant arity limits and the kernel stay the same: shapes become T or T/2 rows and columns with reduction depth 1, 2 or 4. All results are bit-exact.

| | T = 8 | T = 16 | T = 32 |
| --- | --- | --- | --- |
| MACs/cycle, read port | 64, 128 b | 256, 256 b | 1024, 512 b |
| State (bits per MAC) | 6.5 Kbit (103) | 20.5 Kbit (82) | 72.5 Kbit (72) |
| Bytes read per MAC | 0.25 | 0.125 | 0.0625 |
| Drain hidden when | Kp ≥ 24 | Kp ≥ 40 | Kp ≥ 72 |
| 64³ / 256³ utilization | 99.2% / 100% | 95.3% / 99.9% | 75.1% / 99.5% |
| Geometric mean over the `dse` workload shapes | 56.0% | 35.4% | 20.0% |

- **The port must be exactly 2T bytes.** At T = 16, a 128-bit port gives 49.8%; a 256-bit port gives 99.4% and a 512-bit port 99.6%, so the extra width buys almost nothing.
- **FIFO depth doesn't depend on T.** In W-byte vectors, depth 8 hides 8 cycles of latency at every size.
- **Drain hiding needs Kp ≥ 2T + 8** for int32 output and **Kp ≥ T + 8** for int8 output, because an int32 tile drains 2T W-byte words (T rows × 4T bytes ÷ W) and an int8 tile drains T writes (one T-byte row per W-byte word).
- **Large tiles lose on small and narrow problems.** The half-width shapes recover only up to 50% of the array, so a 1-row remainder or a GEMV wastes more as T grows.
- **The T = 16 record closes 741 MHz** (779 MHz post-route) against a 1 GHz target (`flow/results.md`); quote its energy at that clock until a T = 16 clock sweep is recorded.

---

## 8. Hardware budget

| Block | Contents |
| --- | --- |
| Multiplier array | 64 × 9×9 signed multipliers, 17-bit output, 1 pipeline stage |
| Accumulate cells | 64 cells, shared by both banks, each a 32-bit adder of its products and the stored value: 16 × 4 products (TL), 32 × 2 (TR, BL), 16 × 1 (BR) |
| Accumulator storage | 2 banks × 64 × 32-bit flops |
| Operand routing | Per-quadrant mux selecting 4 A bytes and 4 B bytes from up to 4 k offsets (k-depth modes) |
| Drain unit | Staging register, T-lane saturating int8 shift/clamp, edge-mask byte enables, C address generator |
| Stream engine | 2 increment-only panel walkers, A/B arbiter on one read port, 2-deep command queues |
| Pipeline registers | Product register (64 × 17 b) and beat-1 operand register (2 × 32 B), so a beat's multiply and accumulate take one stage each |
| Clock gates | One integrated clock-gating cell per register group (§10.8): the accumulator banks (one per bank and quadrant), the product register, the beat-1 operands (their upper halves open only for the half-width or half-height shapes that read them), each wide queue entry, the drain staging register, each program-buffer byte and each `CFG` register (each of the last two groups behind one parent gate). The exact count depends on the queue depths and build options |
| Control | 4-bit opcode decoder, 4-deep MAC command queue, 2-level loop counters, 64-byte program buffer (holds `CFG` + kernel, so the loop body is never refetched), tile walker with running address offsets (no multipliers), AUTO shape logic |
| Not needed | Register file, operand crossbar, rename or scoreboard, branch unit |

---

## 9. Positioning

At a high level, Gemmlet takes the **outer-product tile dataflow of Apple's AMX and Arm SME** and pairs it with **Gemmini's decoupled load, compute and store queues**. Unlike AMX and SME, it has no vector or tile register file: two destructive FIFOs feed one double-banked accumulator tile. Unlike Gemmini, it leaves out the large scratchpad SRAM and runs autonomously from a 10-byte hardware loop instead of CPU-issued instructions. The AMX details come from community reverse-engineering (corsix/amx), not from Apple.

- **Strengths:** it runs autonomously from a 10-byte kernel, so a small in-order host is enough. It holds about 6.5 Kbit of architectural state (8,653 flip-flops at T = 8 with the PPA reference queues), against 24 KB of SRAM (plus 43,971 flip-flops) in a minimal 8×8 Gemmini (`leanConfig`) or 256 KB in a default one. It reaches near-peak utilization without a scoreboard or register file, edge tiles are cheap, and `MODE[2]` / `MODE[9]` give saturating shift or TFLite-exact per-channel int8 result paths without a separate host requantization pass.
- **Weaknesses:** there is no reuse between tiles without the optional panel buffer (A and B panels are re-read from SRAM for every tile; §10.9), operands must be pre-packed (though `MODE[12]` eliminates repacking between chained int8 layers), the memory ports expect low-latency SRAM rather than cached DRAM, the core is not coherent with host caches, built-in convolution lowering (`im2col`), non-clamp activations (sigmoid, tanh), and floating-point scales remain on the host (int8 output is shift-only by default, with optional `MODE[9]`/`MODE[10]` TFLite per-channel bias/scale/clamp), and there is no compiler. It also doesn't scale to TPU size: the balance law makes the tile grow with the multiplier count, and broadcasting operands across a large tile becomes a wiring problem.
- **Target niche:** a matrix engine for microcontroller-class or edge SoCs, sitting beside a small core with fast on-chip memory. This is the space of Arm's Ethos-U55 class of parts, not of datacenter TPUs.

---

## 10. Design choices and open questions

1. **Output requantization (implemented: shift-only; scale deferred).** With `MODE[2]` set, the drain writes C as int8: each 32-bit accumulator value is arithmetically shifted right by `MODE[7:3]` (0–31) and saturated to [−128, 127]. The drain reads T values and writes one T-byte tile row per W-byte word, so at T = 8 an int32 tile takes 16 writes and an int8 tile takes 8. In the cycle model, on a separate write port this takes 64³ from 99.2% to 99.4%, 64×64×8 from 46.0% to 85.2% and 64×64×16 from 91.3% to 97.5%; on a shared port it lifts 64³ from 79.8% to 88.7%, 64×64×8 from 33.1% to 49.5% and 64×64×16 from 49.7% to 66.2% (`bench/model/dse.md` §8). More than T lanes does not help, since a row has T values. A tile row is T bytes, half a port word, so odd tile columns use byte enables in the high half of the word (§6.1).

   **TFLite epilogue (`MODE[9]`).** With `MODE[9]` the drain computes, per value of output column j, `out = clamp(MultiplyByQuantizedMultiplier(acc + bias[j], M0[j], shift[j]) + zp_out, act_min, act_max)`. The input zero point is folded into `bias` by the compiler (−z_a·Σw).

   - **Rounding.** TFLite's default double rounding (`SaturatingRoundingDoublingHighMul`, then `RoundingDivideByPOT`), or with `MODE[10]` the `TFLITE_SINGLE_ROUNDING` form (`(x·M0 + 2^(30−shift)) >> (31 − shift)` on the 64-bit product of the unshifted `acc + bias`). The two differ by one LSB on a small fraction of values, and TFLite's kernels do not agree on one form: its reference `CONV_2D`, TFLite Micro and CMSIS-NN (by default) round twice, while LiteRT's reference int8 `FULLY_CONNECTED`, TFLite's optimized `CONV_2D` and builds with `TFLITE_SINGLE_ROUNDING` (and CMSIS-NN's single-rounding option) round once, so software picks the form of the kernel it must match, per layer.
   - **Exactness.** Both forms are bit-exact with TFLite's code (`model/gemmlet/requant.py`). The RTL lane is proved equal to it for every input in both forms (`verif/formal/gml_requant.sby`), and the MLPerf Tiny DS-CNN and ResNet-8 run bit-exact end to end (`bench/e2e`).
   - **Parameters.** `bias`, `M0` and `shift` (clamped to [−31, 30]) come from the table at `EPI_BASE` (`CFG` 8); `zp_out` and the clamp come from `EPI_OUT` (`CFG` 9), latched when the tile's drain starts (as `MODE[9]` and `MODE[10]` are), so a `CFG EPI_OUT` during a drain applies from the next tile.
   - **Parameter fetch.** When a drain starts on a tile whose column's parameters are not loaded, the core reads that column's 5 port words through the read port from the next cycle, ahead of A/B reads (but after a read already requested and not yet granted), into a T × 9-byte register; A/B panels are not loaded while it does. The column-major walk (`MODE[8]`) makes this once per tile column instead of once per tile.
   - **Lanes.** `EPI_LANES` values are requantized per cycle, one 32 × 32 multiply each, in a five-stage lane: + bias and shift; the multiply's four 16 × 17 partial products; their sum with the rounding term; the rounding shifts; + zero point and clamp, so the lane closes the reference clock. Both rounding forms share the lane's 64-bit adder and one 64-bit arithmetic right shifter, and take the same cycles. Groups of L values enter from the cycle a plain drain would stage its first word, or the cycle the parameters arrive if later; a row is written 5 cycles after its last group as one T-byte word, and a row whose write waits for `gnt` holds the lanes.
   - **Build option.** `EPI_LANES` defaults to 0: a build without the epilogue has no lanes, parameter table or tile-column queue, `MODE[9]` and `MODE[10]` are reserved (`ERR_CFG_VAL`) and `HW_CONFIG2[2:1]` read 0, so a driver falls back to the shift-only int8 output or the host. `EPI_LANES = T/4` is the inference profile, `T/2` the fastest.
   - **Utilization** (cycle model, T = 8, best walk per layer, `bench/model/dse.md` §14): 96.5% on DS-CNN, 82.4% on MobileNet VWW, 98.7% on ResNet-8 and 99.7% on BERT-tiny with L = 4 (shift-only int8: 97.1%, 89.0%, 99.2%, 100.0%), and 86.5% on VWW with L = 8. Parameter reads are under 1% of reads except on GEMV (4%).

2. **Accumulator form (settled: plain adder).** Each cell keeps one 32-bit value and adds its products with one carry-propagate adder in the loop. A carry-save form, a (sum, carry) pair with 3:2 compressors in the loop and the carry-propagate add in the drain, was built, verified, and placed and routed up to `v0.3.0` (RTL `9cd0d99`, records `t8_csa`), and was then retired. At T = 8 on sky130hd (100 MHz target) and ASAP7 (1 GHz target) the plain adder uses 17.9% / 17.1% less cell area, has 31.4% fewer flip-flops and uses 15.9% / 15.2% less energy per MAC. Carry-save reached a 2.7% higher clock on ASAP7 (1,059.4 MHz vs. 1,030.3 MHz) and the same on sky130hd, but the plain adder's accumulate loop already closes the 1 GHz target, so that margin bought nothing while carry-save doubled SC and loaded the clock tree. `HW_CONFIG2[6]`, which reported it, now reads 0.
3. **Data types.** int8 and uint8 with int32 accumulation only. int4 doubles the MACs per beat, so by the balance law the tile has to grow. fp16 and bf16 need a floating-point accumulator: its accumulate latency removes the double-bank advantage (§7.2), so they need their own accumulator design.
4. **Host interface (settled).** A register port with thin adapters (§6.4), so one core works with every host.
5. **Packing and chaining output layout (`MODE[12]`).** Input operands are pre-packed by the host (`sw/gml.c` `gml_pack_a`, `gml_pack_a_conv`, `gml_pack_b`, `gml_pack_b4`). A strided stream mode that reads unpacked row-major data would save the first layer's packing pass, at the cost of more address logic, SRAM bank-conflict risk, and losing the one-aligned-word-per-read property (§6.3).

   - **Layout.** Between consecutive int8 layers, **`MODE[12]` (`GML_MODE_CHAIN_C`, `HW_CONFIG[23]`)** writes each output tile `(ti, tj)` directly in the next layer's A-panel order at `C_BASE + T·ti·kp(N) + T·tj·w` (`w = panel_width(rows, T)`, `C_LD` unused), packing `W/w` columns (`2` full-height or `4` half-height columns) into each `W`-byte write and forcing padding rows `r ≥ rows` within `w` to `0`. This eliminates host `gml_pack_a` between chained layers and halves full-height int8 write transactions (`4` words/tile at `T = 8` vs. `8` for int8 rows and `16` for int32).
   - **Transposed accumulation.** The array accumulates `Cᵀ` in this mode (B's slice, shape and signedness in the A role and A's in the B role, after the 4-bit unpack), so the drain's ordinary row read port returns one C column, one k-slice of the next layer's A panel, per cycle: no second bank read port. A column-group read port with a `2T`-value snapshot (a pre-release design, replaced before `v0.3.0`) wrote a word per cycle but cost about 16k cells, 19% of the `T = 8` core.
   - **Shift-only int8 (`MODE[2]`).** `W/w` columns combine into the staged word, which is written with its last column, and the bank is free as soon as its last column is read, its last word leaving staging ahead of the next drain's first. Utilization equals the int8 row layout from `K = 16`; below it a tile's compute barely covers its column reads (`90.0%` on `64×64×8` and `93.6%` on `2304×16×8`, `bench/model/dse.md` §10).
   - **With the TFLite epilogue (`MODE[9]`/`MODE[10]`).** The lanes read a column's values through the row port and the parameters of that column, `W/min(EPI_LANES, w)` cycles per `W`-byte word, combining cleanly with `MODE[8]` and `MODE[11]`.
6. **Matrix-vector work (M = 1).** Every element of the matrix is used once, so with 8-bit weights the port caps it at 16 MACs per cycle (25% of peak). The array caps it there too, whatever the weight width: a beat's shape has at least T/2 rows (4×8×2 at T = 8), and with M = 1 only one of them is useful. With 8-bit B the A panel (padded to 4 rows) and B together need 1.5 port reads per beat, so the core reaches 16.7%, or 24.6% with the panel buffer (item 9). **4-bit B (`MODE[11]`) reaches the 25% cap without a buffer**: A 8 + B 8 bytes, one read per beat (`bench/model/dse.md` §15: 25.0% at 1×256×K, and 99.8% on 4×512×512 batched decode, where int8 needs the buffer for 99.1%), and it halves the weight bytes. Going past 25% at M = 1 would need a quarter-row shape (T/4 rows: new operand routing in the array) together with 4-bit B and a vector that is not re-streamed; that is not planned. When `K` exceeds on-chip SRAM capacity (or `PANEL_BYTES`), `LOAD_C` (`0xA`, `gml_gemm_run_ktiled` / `gml_layer_run_ktiled`) splits `K` across passes into the int32 `C` buffer in SRAM with hardware `MODE[9]` requantization on the final chunk.
7. **Small-GEMM overhead (not pursued).** The fixed 34-cycle start and end cost could be hidden by letting the host queue the next GEMM's `CFG` and streams before the previous one's `FENCE`, with a shadow `CFG` set, or by host-writable `CFG` registers (8 cycles). Measured on the real network layers (MLPerf Tiny, BERT-tiny), the cycles before the first beat and after the last are at most 0.8% of a network's cycles at T = 8 and 2.5% at T = 16, so even hiding all of them would add at most 0.5 and 2.4 points of utilization. The overhead matters only for tiny standalone GEMMs (16³: 63%), so it does not pay for a shadow `CFG` and a new instruction.

8. **Clock gating (settled).** Every wide register group has its own clock gate (`CLK_GATE`, default on), opened only in cycles where the group is written: an accumulator bank quadrant for an accumulate that reaches it (in the reduced-depth shapes only part of the tile receives products), the product register on a beat, a queue entry on its push, a program-buffer byte on its register write, and each `CFG` register on a `CFG` write. Placed and routed at T = 8, gating cuts power by 25–54% on sky130hd and 25–48% on ASAP7, cell area by 9.1% / 10.8% and energy per MAC by 38.1% / 35.2%; the relative power saving is larger at lower utilization because the gated clock trees and registers stop switching.

   - **Gate structure.** The program-buffer and `CFG` gates are clocked by one parent gate per group, opened only for a program write or a `CFG` write or clear, so their clock pins do not toggle in every cycle.
   - **Lazy clear.** A clear does not write a bank: it sets a zero flag per bank and quadrant (eight flags at any T), a flagged quadrant reads as zero as an accumulate's base and at the drain read port, and the next accumulate overwrites it. This removes the bank's write per clear and the values' pass through zero between tiles, and is observably the same as writing zeros (`verif/formal/gml_mac_array.sby`). Gated registers keep their write condition, so turning the gates off gives an equivalent enable-flop design, which is what the formal proofs check.
   - **What remains.** The remaining power is mostly the multiplier array's combinational switching, which follows the operands rather than the clock. Its inputs already change only when a beat consumes operands (they come from the FIFO heads, which move only on a pop, and every quadrant is used in every shape), so isolating them on idle cycles has nothing to remove. The drain's output path is isolated instead: only the selected output mode (int32 lanes or the int8 shift and clamp) sees the bank values, and the write data holds the last word between writes.
   - **Integration.** Gating needs an integrated clock-gating cell in the target library (`rtl/common/gml_icg.sv` maps to it); an SoC with scan must replace it with a cell that has a test enable and connect that enable to the scan-mode signal.

9. **A panel buffer (option; implemented, default off).** The stream engine reads the A panel of tile (i, j) again for every j, although it is the same T × Kp bytes for the whole tile row. With `PANEL_BYTES > 0` the stream engine keeps the panel it reads, if it fits, and serves a later `STREAM_A` of the same panel from the buffer, one W-byte vector per cycle without using the memory port. The ISA and the kernel do not change: the hit is found by the panel's address and length. With the column-major walk (`MODE[8]`) the buffer keeps the B panel instead, which repeats down a tile column; the rules below then apply to B and QB. QA receives its vectors in order: a replay starts only when no A read is in flight, and an A read waits until no replayed vector is. In the cycle model (`bench/model/dse.md` §7, T = 8, 4 KiB, K ≤ 512) it removes 44–48% of the SRAM reads on square shapes from 60³ up (20% at 16³, 37.5% at 32³) at the same cycle count, and it lifts the cases the port limits: M = 1 from 16.7% to 24.8% of peak (the port cap is 25%), 4×64×1024 from 66.4% to 93.6%, and the FC autoencoder from 16.5% to 24.1%. For a GEMM whose B panel is the more reused one, software sets the column walk (`MODE[8]`); a GEMV keeps the row walk, since with one tile row only the A panel repeats.

   `PANEL_BYTES` is implemented via `rtl/common/gml_sram_1rw.sv`, a portable single-port synchronous `1RW` SRAM wrapper (`gml_stream` guarantees writes and replay reads never coincide): it maps to `sky130_sram_1rw1r_128x256_8` (`GML_SRAM_SKY130`) on sky130hd, FakeRAM `1RW` macros (`GML_SRAM_ASAP7`) on ASAP7, inferred block RAM on FPGAs, and clock-gated flops under `FORMAL` / `DEPTH <= 8`. The `1 KiB` panel profile (`t8_panel1k`) is defined in `flow/ppa.py` for the `v0.3.0` post-route PPA batch.

Tile size is a parameter rather than a choice (§7.3): larger T reads fewer bytes per MAC and improves dense area efficiency per kGE (`T = 16` on ASAP7 reaches 0.447 MACs/cycle/kGE vs. 0.362 at `T = 8`, +23%, `flow/results.md`), though not per mm² at its own clock (11.93 vs 12.81 TOPS/mm², because T = 16 closes at 779 MHz against 1,030 MHz at T = 8), and it uses the array less well on small and irregular shapes, so the right T depends on the SoC's workloads and clock target.

---

## 11. Integration, known limitations, and versioning

The full SoC integration contract and the canonical **Known limitations** list are in [`docs/integration.md`](integration.md) (§8); the verification scope is in [`docs/verification.md`](verification.md). Key points for integrators:

- **Memory contract.** A, B and C must not overlap. The core is not coherent with a host data cache: flush/invalidate the buffers before and after a run, or place them in uncached memory. No host writes to A, B or C while `BUSY` or `PENDING`. The memory port must be W bytes wide, honor per-byte write enables (including the high-half int8 strobes), return reads in order with no `rvalid` backpressure, and have latency hidden by the FIFO depth ([`docs/integration.md`](integration.md) §4).
- **AXI.** `gml_top_axi` exposes an AXI4-Lite slave and a full AXI4 master data path: `AxID`/`RID`/`BID`, runtime-configurable `AxPROT`/`AxCACHE`/`AxQOS`/`AxREGION` (`MEM_ATTR` `0x038`), and parameterized `AxUSER` (`USER_W`, `MEM_USER` `0x03C`) for RISC-V IOMMU / WorldGuard / SMMU integration. The read burst line buffer is invalidated on `START`/`ABORT` (`flush_o`) and on core writes to a cached line, and over-reads up to `(BURST_BEATS - 1) × W` bytes at the end of an unaligned panel ([`docs/integration.md`](integration.md) §5).
- **DFT.** `test_en_i` is threaded from `gml_top*` through every `gml_cg` / `gml_icg` cell (`en_i || test_en_i` in simulation/generic synthesis, `.SE(test_en_i)` on `OPENROAD_CLKGATE` in ORFS). For ASIC tapeout, replace `rtl/common/gml_icg.sv` with the foundry library ICG cell and connect `test_en_i` to scan mode (`rtl/README.md`).
- **Int8 output is shift-only or TFLite per-channel.** Shift-only (`MODE[2]`, `MODE[7:3]`) is always present; TFLite per-channel requantization (`MODE[9]`/`MODE[10]`, `EPI_LANES > 0`) is a synthesis option. Other activations (sigmoid, tanh) and float scales stay on the host.
- **Panel buffer (`PANEL_BYTES`).** `PANEL_BYTES > 0` uses `rtl/common/gml_sram_1rw.sv` (`t8_panel1k` profile in `flow/ppa.py`); replace the macro branch with your foundry's `1RW` SRAM macro for ASIC tapeout.
- **T = 16 closes at 741 MHz** (779 MHz post-route), not 1 GHz; on 256-bit buses where 1 GHz closure and `8×8` tile utilization matter, `T = 8, K_DEPTH = 2` (`t8_d2`, 128 MACs/cycle, `flow/ppa.py`) keeps the `8×8` tile geometry.
- **Cached memory is an integration result, not a performance point.** On the Chipyard Rocket SoC (`docs/benchmarks.md` §6) a 64³ GEMM runs at 70.8% (`GemmletRocketConfig`, MMIO) / 69.9% (`GemmletRoccConfig`, RoCC) and DS-CNN's first 1×1 convolution at 76.9% / 74.1% with read bursts of a cache line, an AXI ID per line slot and per write (`gml_axi_mem` `WR_IDS`), and the 16-byte system bus; with one AXI ID on the 8-byte front bus, 24.0% and 31.6%. Tightly coupled SRAM keeps the model's cycles.
- **Not every build parameter is discoverable.** `HW_CONFIG`, `HW_CONFIG2` and `HW_CONFIG3` report the size, the features and the options that change results or timing; `CLK_GATE` and the adapter burst/line parameters are not readable (the stream command queues are fixed at depth 2). The SoC ROM/device tree (`hw/devicetree/`) should still record the build ([`docs/integration.md`](integration.md) §3).
- **Host control semantics.** `START` while `BUSY` or `drop_busy` is ignored; `ABORT` clears `BUSY` (and wins over a same-cycle `START`) but does not set `DONE`; after an error or abort, poll `STATUS.PENDING = 0` before reusing A, B or C. `BUS_ERR` lets the run continue, so C must be treated as invalid.
- **Adapters.** AXI4-Lite (`gml_axil_regs`), AMBA APB3/APB4 (`gml_apb_regs`), OBI (`gml_obi_mem` / `gml_top_obi`), AXI4 (`gml_axi_mem` / `gml_top_axi`), CORE-V-XIF v1.0 (`gml_xif_regs` / `gml_top_xif`, co-simulated on both OpenHW `CV32E40X` and `CVA6` in `bench/xif/`), and RoCC (`gml_rocc_regs` / `gml_top_rocc`, validated on Chipyard Rocket in `bench/chipyard/gemmlet/`) are verified in cocotb and SymbiYosys.

### 11.1 Versioning and compatibility policy

Releases follow `vMAJOR.MINOR.PATCH`:

- **Register map (`ID = 0x474D_0001`).** The low 16 bits of `ID` encode the register-map revision. Any incompatible change to an existing register offset, bit position or access mode increments `ID[15:0]` and `MAJOR`. Defining previously reserved bits (`STATUS`, `HW_CONFIG`, `HW_CONFIG2`, `HW_CONFIG3`) or adding new registers in unmapped space is backwards-compatible (`MINOR` or `PATCH`).
- **Instruction set.** Defined opcodes (`0x0`–`0xA`), `CFG` register indices (`0`–`9`), and `MODE[12:0]` bit meanings remain compatible across `0.x` and `1.x`. Reserved opcodes (`0xB`–`0xF`), non-zero reserved instruction arguments, `CFG` registers above the defined ones, and `MODE[31:13]` raise `ERR_OPCODE` / `ERR_CFG_VAL` so software never silently relies on undefined encodings.
- **Cycle-exact reference contract.** At the cycle reference configuration (`T = 8`, `FIFO_DEPTH = 8`, `MACQ_DEPTH = 4`, `MAC_PIPE = 2`, the `gml_top` defaults), legal GEMM cycle counts and memory traces match the cycle model bit-for-bit and cycle-for-cycle.
- **Golden vectors and `meta.json`.** New keys or files (such as `gnt.txt` and `out_bytes`) may be added in `MINOR`/`PATCH` releases; removing or renaming existing keys or changing hex layouts requires a `MAJOR` bump.
- **C driver API/ABI (`sw/gml.h`) and RTL parameters/ports (`gml_top*`).** Existing function signatures, status codes, and RTL parameter/port names and defaults remain compatible across `0.x` and `1.x`; new optional hooks (`gml_set_cache_ops`) or defaulted ports/parameters (`flush_o`, `ext_pending_i`, `CHECK_PROT`) may be added with backwards-compatible defaults. Defaulted input ports lose their default only under the `GML_NO_PORT_DEFAULTS` define, for tools without input port defaults (`docs/integration.md` §8).
