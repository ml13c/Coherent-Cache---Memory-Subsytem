# Coherent Cache & Memory Subsystem

Two write-back L1 data caches kept coherent with MESI over an atomic snooping bus, written in synthesizable SystemVerilog and verified with a UVM testbench: constrained-random stimulus against a reference model, SVA protocol checks, functional coverage and mutation testing. A board build for the Nexys A7-100T replaces the testbench with synthesizable traffic generators and memory, runs a false-sharing experiment and reports the performance counters over UART (built and simulated; not yet run on a board).

```mermaid
flowchart LR
    subgraph DUT["coherent_top (RTL)"]
        C0["l1_cache 0"]
        BUS["snoop_bus"]
        C1["l1_cache 1"]
    end
    CPU0["CPU 0<br/>TB agent"] <--> C0
    CPU1["CPU 1<br/>TB agent"] <--> C1
    C0 <--> BUS
    C1 <--> BUS
    BUS <--> MEM["Memory model<br/>TB"]
```

## Stages

| # | Adds | Status |
| --- | --- | --- |
| 0 | Architecture spec, package, memory model, handshake assertions | Done |
| 1 | Direct-mapped read path, reference model | Done |
| 2 | Write-back, write-allocate, byte strobes, dirty eviction | Done |
| 3 | 2-way set associative, LRU | Done |
| 4 | UVM environment, coverage, mutation testing | Done |
| 5 | Synthesis of `l1_cache` | Done |
| 6 | Two caches, atomic snooping bus, MSI | Done |
| 7 | E state, race handling, coherence stress | Done |
| 8 | Performance counters, false-sharing demo, full-system synthesis | Done |
| 9 | Nexys A7-100T board build at 80 MHz: traffic generators, on-chip memory, UART and display (built and simulated; not yet run on a board) | Done |

## Results

| Stage | Regression |
| --- | --- |
| 0 | 13/13 runs pass: package test at `WAYS` = 1, 2; memory model test, 3 configs × 3–5 seeds |
| 1 | 24/24 runs pass. Loads: 3,008 per run, 0 mismatches, 3 memory configs × 3–5 seeds. 8/8 planted RTL bugs caught |
| 2 | 30/30 runs pass. 3,017 requests per run (40%, 0% and 100% stores), 0 mismatches, every WriteBack checked for address and data, all 15 strobe patterns covered. 11/11 planted bugs caught |
| 3 | 47/47 runs pass, every L1 config at `WAYS` = 1 and 2. 3,030 requests per run, 0 mismatches, way and victim checked on every request, victim (way × clean/dirty × load/store) and hit-way × LRU coverage 100%. 12/13 planted bugs caught; the 13th is equivalent until snoops exist (Stage 6) |
| 4 | 49/49 runs pass on a UVM environment (CPU agent, line monitor, scoreboard wrapping the reference model, coverage). Merged functional coverage 100% at `WAYS` = 1 and 2 (6 covergroups). Mutation testing: 31/31 killable planted bugs caught, 1 equivalent until Stage 6 |
| 6 | 59/59 runs pass. `coherent_top` (2 caches + snoop bus): 13 directed coherence scenarios (read from a Modified peer, upgrades, invalidations, dirty eviction through the bus), each step checked for exact bus transactions, memory commands and line states; every load checked against one global memory model; SWMR, arbitration and snoop assertions never fire. Bus coverage 100%. Mutation testing: 32/32 caught, including the one equivalent with a single cache |
| 7 | 79/79 runs pass. MESI with the E state. 20 directed scenarios, including both races forced cycle-accurately on each CPU; 28 random runs with both CPUs issuing at once (6,000 requests each, true and false sharing, conflict sets): 91,110 loads checked, 0 mismatches, 557 lost upgrades and 685 snooped dirty victims handled. MESI transition, snoop × state, eviction and race coverage 100%. Mutation testing: 44/44 caught, including 12 coherence bugs |
| 8 | 84/84 runs pass. 20 hardware performance counters (per cache: loads, stores, fills, upgrades, WriteBacks, invalidations, data supplied, miss wait cycles; system: cycles, bus busy, memory reads and writes), every counter checked exactly against the testbench's own count after each test phase. Mutation testing: 48/48 caught, including 4 counter bugs |
| 9 | 85/85 runs pass. The board top, simulated with its MMCM, runs all three sharing modes from one reset; its UART output is decoded bit by bit and its display per digit, every value matching the counters; the hardware self-check passes and no assertion fires. Bitstream meets timing at 80 MHz. Mutation testing: 56/56 caught, including 8 board bugs |

False sharing, measured by the counters (`coh_perf_test`, `WAYS` = 2, 100 load + store pairs per CPU, both CPUs at once):

| Mode | Cycles | Bus transactions | Invalidations |
| --- | --- | --- | --- |
| Private lines | 634 | 2 | 0 |
| False sharing (different words, same line) | 1,890 | 243 | 196 |
| True sharing (same word) | 1,818 | 241 | 196 |

Coherence tracks lines, not words, so false sharing costs as much as true sharing. On the board build, with fixed memory latency, the two are cycle-identical (433 cycles private vs 1,227 for both, [details](docs/architecture.md#board-demo)).

Same stimulus at both widths (`sim/compare_ways.sh`, `l1` config, 3,000 random requests, seeds 1–5):

| | 1 way | 2 ways |
| --- | --- | --- |
| Eviction (conflict + capacity) misses | 1,614–1,790 | 1,275–1,423 (−19 to −22%) |
| Memory reads | 1,693–1,869 | 1,408–1,556 (−15 to −18%) |

Synthesis, out of context, Artix-7 `xc7a100tcsg324-1`, 100 MHz target ([details](docs/architecture.md#synthesis)):

| | `l1_cache` 1 way (Stage 5) | `l1_cache` 2 ways | `coherent_top` (2 caches + bus + counters) |
| --- | --- | --- | --- |
| LUTs / flip-flops | 1,193 / 1,601 | 2,327 / 3,145 | 5,312 / 7,256 |
| Block RAM (RAMB36) | 4 | 16 | 32 |
| Fmax (estimate) | 98.7 MHz | 89.4 MHz | 86.1 MHz |

Critical path: lookup set mux → 64:1 tag mux → tag compare → hit way → store-hit byte write enable on the data BRAM, 73% routing. The single-cycle hit sets the clock. Splitting the tag write port from the state port removed a false path through the compare (76.8 → 86.1 MHz for the full system). The rest would need a 2-cycle hit, which doubles hit latency, so the board build runs at 80 MHz.

Board build (`board_top`, full system + traffic generators + memory + UART + display): 80 MHz from an MMCM, 6,961 LUTs / 9,363 flip-flops / 36 RAMB36, WNS +0.070 ns, 0 DRC violations.

## How to Run

Requires Vivado 2025.2 (xsim) and bash (Git Bash on Windows). The scripts find Vivado through `VIVADO_BIN`, then `PATH`, then the default Windows install.

```
sim/regress.sh                                   # full regression + merged coverage
sim/run.sh -t tb_top -p UVM_TESTNAME=l1_test -s 3 -p STORE_PCT=100   # L1, stores only
sim/run.sh -t tb_top -p UVM_TESTNAME=l1_test -d CACHE_WAYS=1         # L1, direct-mapped
sim/run.sh -t tb_coh -p UVM_TESTNAME=coh_test -c                     # two caches: directed + random coherence
sim/run.sh -t tb_coh -p UVM_TESTNAME=coh_perf_test                # false-sharing demo, counter table
sim/run.sh -t tb_board -u                       # board top with its MMCM: UART, display, LEDs
sim/run.sh -t tb_mem_model -s 7 -p MAX_LAT=20    # memory model test
sim/mutate.sh                                    # mutation testing (sim/mutants.list)
sim/compare_ways.sh l1                           # 1-way vs 2-way misses, after a regression
mkdir -p fpga/out && cd fpga/out && vivado -mode batch -source ../build.tcl   # board bitstream (fpga/out/)
mkdir -p syn/out && cd syn/out && vivado -mode batch -source ../synth_ooc.tcl -tclargs coherent_top 10.0 2   # synthesis: top, period (ns), ways [, explore]
```

Logs are written to `sim/out/<build>/seed_<n>.log`, synthesis reports to `syn/out/<top>_w<ways>/`, the board build to `fpga/out/`.

## Docs

- [Architecture](docs/architecture.md)
- [Verification](docs/verification.md)
- [Bug log](docs/bugs.md)
