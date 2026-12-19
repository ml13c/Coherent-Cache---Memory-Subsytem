# Coherent Cache & Memory Subsystem

Two write-back L1 data caches kept coherent with MESI over an atomic snooping bus, in synthesizable SystemVerilog, verified with a UVM testbench, synthesized for an Artix-7, and built into a Nexys A7-100T demo that measures false sharing with hardware performance counters.

- **Design:** 4 KiB 2-way caches (LRU, write-back, write-allocate, byte strobes), MESI with E on an exclusive fill, round-robin snooping bus, both classic races handled by choosing the bus command at grant time.
- **Verification:** constrained-random UVM against a reference model, 28 SVA properties (handshakes, SWMR, arbitration), 100% functional coverage, 56/56 planted bugs caught.
- **Results:** false sharing costs 120× the bus transactions and 3× the cycles of private data; the full system closes at 86 MHz; the board build meets timing at 80 MHz.

```mermaid
flowchart LR
    subgraph DUT["coherent_top (RTL)"]
        C0["l1_cache 0"]
        BUS["snoop_bus"]
        C1["l1_cache 1"]
    end
    CPU0["CPU 0<br/>TB agent or traffic generator"] <--> C0
    CPU1["CPU 1<br/>TB agent or traffic generator"] <--> C1
    C0 <--> BUS
    C1 <--> BUS
    BUS <--> MEM["Memory<br/>TB model or on-chip RAM"]
```

## Design

Each cache has 64 sets × 2 ways × 32-byte lines, tags and state in flip-flops, and data in true dual-port block RAM (port A for the CPU and fills, port B for snoop data). A hit returns data one cycle after the request is accepted. Misses are blocking: one outstanding miss per cache. The bus carries one coherence transaction at a time (BusRd, BusRdX, BusUpgr, WriteBack), so there are no transient states. A Modified peer supplies the line directly. A cache picks its command and victim when it gets the bus, not when the miss arrives. That one rule handles an upgrade that loses its S copy while waiting (it becomes BusRdX) and a snoop that hits a dirty victim waiting for the bus. Full description: [architecture](docs/architecture.md).

## Verification

| | |
| --- | --- |
| Regression | 85/85 runs: one cache at 1 and 2 ways (36), two caches (35), memory model (11), package (2), board top (1) |
| Data check | Every load checked against a reference model (one cache) or one global memory model (two caches): a load passes only if its value was current at some point during the access |
| Traffic check | Every fill, WriteBack and victim way checked against the reference model; every directed coherence step checked for exact bus commands, memory commands and line states |
| Assertions | 28 SVA properties bound into the RTL: handshake rules, one hit per lookup, no duplicate tags, SWMR, one-hot and round-robin grant, snoop rules |
| Coverage | 11 covergroups (access × hit/miss × victim, strobes, MESI transitions, snoop × state, evictions, races), 100% merged at both widths |
| Stress | Both CPUs at once on hot lines, false-sharing lines and conflict sets: 91,110 loads checked, 557 lost upgrades and 685 snooped dirty victims, 0 mismatches |
| Mutation testing | 56/56 planted bugs caught (read path, writes, LRU, coherence, counters, board) |
| Counters | All 20 performance counters checked exactly against the testbench's own count |

Details: [verification](docs/verification.md). Issues found along the way: [bug log](docs/bugs.md).

## Results

**False sharing** (`coh_perf_test`, 2 ways, both CPUs run 100 load/store pairs at once):

| Mode | Cycles | Bus transactions | Invalidations |
| --- | --- | --- | --- |
| Private lines | 634 | 2 | 0 |
| False sharing (different words, same line) | 1,890 | 243 | 196 |
| True sharing (same word) | 1,818 | 241 | 196 |

Coherence tracks lines, not words, so false sharing costs as much as true sharing. On the board build, with fixed memory latency, the two are cycle-identical: 1,227 cycles each vs 433 for private lines ([board demo](docs/architecture.md#board-demo)).

**Associativity** (same 3,000 random requests, seeds 1–5): 2 ways cut eviction misses by 19–22% and memory reads by 15–18% versus direct-mapped.

**Synthesis** (Artix-7 `xc7a100tcsg324-1`, out of context, 100 MHz target):

| | `l1_cache` 1 way | `l1_cache` 2 ways | `coherent_top` | `board_top` (board build) |
| --- | --- | --- | --- | --- |
| LUTs / flip-flops | 1,193 / 1,601 | 2,327 / 3,145 | 5,312 / 7,256 | 6,961 / 9,363 |
| Block RAM (RAMB36) | 4 | 16 | 32 | 36 |
| Clock | 98.7 MHz (Fmax) | 89.4 MHz (Fmax) | 86.1 MHz (Fmax) | 80 MHz, timing met |

The critical path is the single-cycle hit: lookup set mux → 64:1 tag mux → tag compare → hit way → store-hit write enable on the data BRAM. Splitting the tag write port from the state port removed a false path through the compare (76.8 → 86.1 MHz for the full system). Closing 100 MHz would take a 2-cycle hit, which doubles hit latency, so the board runs at 80 MHz from an MMCM ([synthesis](docs/architecture.md#synthesis)).

## Stages

Each stage passed its regression before the next began; each is a git tag.

| # | Adds | Tag |
| --- | --- | --- |
| 0 | Architecture spec, package, memory model, handshake assertions | [stage-0](../../tree/stage-0) |
| 1 | Direct-mapped read path, reference model | [stage-1](../../tree/stage-1) |
| 2 | Write-back, write-allocate, byte strobes, dirty eviction | [stage-2](../../tree/stage-2) |
| 3 | 2-way set associative, LRU | [stage-3](../../tree/stage-3) |
| 4 | UVM environment, coverage, mutation testing | [stage-4](../../tree/stage-4) |
| 5 | Synthesis of `l1_cache` | [stage-5](../../tree/stage-5) |
| 6 | Two caches, atomic snooping bus, MSI | [stage-6](../../tree/stage-6) |
| 7 | E state, race handling, coherence stress | [stage-7](../../tree/stage-7) |
| 8 | Performance counters, false-sharing demo, full-system synthesis | [stage-8](../../tree/stage-8) |
| 9 | Nexys A7-100T board build at 80 MHz (built and simulated; not yet run on a board) | [stage-9](../../tree/stage-9) |

## Repository

| Path | Contents |
| --- | --- |
| `rtl/` | Synthesizable cache, bus and counter RTL |
| `tb/` | UVM agents and environments, tests, reference model, memory model, SVA bind modules |
| `fpga/` | Board demo: board top, traffic generators, on-chip memory, UART, display, constraints, build script |
| `sim/` | File list, run, regression and mutation scripts |
| `syn/` | Out-of-context synthesis script |
| `docs/` | Architecture, verification, bug log |

## How to Run

Requires Vivado 2025.2 (xsim) and bash (Git Bash on Windows). The scripts find Vivado through `VIVADO_BIN`, then `PATH`, then the default Windows install.

```
sim/regress.sh                                        # full regression + merged coverage
sim/run.sh -t tb_coh -p UVM_TESTNAME=coh_test -c      # two caches: directed + random coherence
sim/run.sh -t tb_coh -p UVM_TESTNAME=coh_perf_test    # false-sharing demo
sim/run.sh -t tb_top -p UVM_TESTNAME=l1_test -d CACHE_WAYS=1   # one cache, direct-mapped
sim/run.sh -t tb_board -u                             # board top with its MMCM
sim/mutate.sh                                         # mutation testing
mkdir -p syn/out && cd syn/out && vivado -mode batch -source ../synth_ooc.tcl -tclargs coherent_top 10.0 2
mkdir -p fpga/out && cd fpga/out && vivado -mode batch -source ../build.tcl   # board bitstream
```

Simulation logs go to `sim/out/<build>/seed_<n>.log`, synthesis reports to `syn/out/`, the board build to `fpga/out/`.
