# Coherent Cache & Memory Subsystem

Two write-back L1 data caches kept coherent with MESI over an atomic snooping bus, written in synthesizable SystemVerilog and verified with a UVM testbench: constrained-random stimulus against a reference model, SVA protocol checks, functional coverage and mutation testing.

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
| 8 | Performance counters, false-sharing demo | – |
| 9 | Nexys A7-100T board demo | – |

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

Same stimulus at both widths (`sim/compare_ways.sh`, `l1` config, 3,000 random requests, seeds 1–5):

| | 1 way | 2 ways |
| --- | --- | --- |
| Eviction (conflict + capacity) misses | 1,614–1,790 | 1,275–1,423 (−19 to −22%) |
| Memory reads | 1,693–1,869 | 1,408–1,556 (−15 to −18%) |

Synthesis of `l1_cache`, out of context, Artix-7 `xc7a100tcsg324-1`, 100 MHz target ([details](docs/architecture.md#synthesis)):

| | 1 way | 2 ways |
| --- | --- | --- |
| LUTs / flip-flops | 1,193 / 1,601 | 2,140 / 3,141 |
| Block RAM (RAMB36) | 4 | 8 |
| Fmax (estimate) | 98.7 MHz | 89.7 MHz |

Critical path: tag flops → 64:1 tag mux → tag compare → hit way → store-hit byte write enable on the data BRAM. 76% of it is routing.

## How to Run

Requires Vivado 2025.2 (xsim) and bash (Git Bash on Windows). The scripts find Vivado through `VIVADO_BIN`, then `PATH`, then the default Windows install.

```
sim/regress.sh                                   # full regression + merged coverage
sim/run.sh -t tb_top -p UVM_TESTNAME=l1_test -s 3 -p STORE_PCT=100   # L1, stores only
sim/run.sh -t tb_top -p UVM_TESTNAME=l1_test -d CACHE_WAYS=1         # L1, direct-mapped
sim/run.sh -t tb_coh -p UVM_TESTNAME=coh_test -c                     # two caches: directed + random coherence
sim/run.sh -t tb_mem_model -s 7 -p MAX_LAT=20    # memory model test
sim/mutate.sh                                    # mutation testing (sim/mutants.list)
sim/compare_ways.sh l1                           # 1-way vs 2-way misses, after a regression
vivado -mode batch -source syn/synth_ooc.tcl -tclargs l1_cache 10.0 2   # synthesis: top, period (ns), ways
```

Logs are written to `sim/out/<build>/seed_<n>.log`, synthesis reports to `syn/out/<top>_w<ways>/`.

## Docs

- [Architecture](docs/architecture.md)
- [Verification](docs/verification.md)
- [Bug log](docs/bugs.md)
