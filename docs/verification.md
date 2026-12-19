# Verification

How the design is checked. Sections for parts not built yet are marked with the stage that builds them.

## Structure

| Path | Contents |
| --- | --- |
| `tb/env/cpu_if.sv`, `line_if.sv` | CPU port and line channel interfaces, with driver and monitor clocking blocks |
| `tb/env/probe_if.sv` | White-box probe of `cache_ctrl` (the way used per request), bound into the RTL |
| `tb/env/tag_probe_if.sv`, `bus_probe_if.sv` | White-box probes for two caches: a line's state in one cache, and each completed bus transaction |
| `tb/env/perf_if.sv` | Performance counter port of `coherent_top`: clear (driven) and counters (sampled) |
| `tb/env/coh_probe_if.sv` | White-box probe of each `cache_ctrl` with two caches: CPU transitions, snoops, evictions and races, one registered event per cycle |
| `tb/env/cpu_agent_pkg.sv` | CPU agent: sequence item, driver, monitor, sequencer |
| `tb/env/line_agent_pkg.sv` | Passive line channel monitor |
| `tb/env/l1_env_pkg.sv` | Configuration, scoreboard, coverage, environment (one cache) |
| `tb/env/coh_env_pkg.sv` | Bus monitor, global data scoreboard, bus and MESI-state coverage, performance counter check, environment (two caches) |
| `tb/mem/mem_pkg.sv` | Memory model class and the initial-content function |
| `tb/model/model_pkg.sv` | Reference model of one cache, wrapped by the scoreboard |
| `tb/sva/` | Protocol assertions bound into `l1_cache`, lookup and snoop assertions bound into `cache_ctrl`, line-state and LRU assertions bound into `tag_array`, bus assertions bound into `snoop_bus`, SWMR bound into `coherent_top` |
| `tb/tests/` | Sequences (`l1_seq_pkg`; two-CPU sequences in `coh_test_pkg`), tests (`l1_test_pkg`, `coh_test_pkg`), the UVM tops `tb_top` (one cache) and `tb_coh` (`coherent_top`), the board test `tb_board`, and the package and memory-model tests |
| `sim/` | File list, run, regression, mutation and comparison scripts |

## UVM Environment
`l1_env` verifies one cache against the memory model (`tb_top`). `coh_env` reuses the same CPU agent and line monitor for `coherent_top` ([Coherence Environment](#coherence-environment)).

```mermaid
flowchart LR
    SEQ["sequences"] --> SQR["sequencer"] --> DRV["driver"] --> CPU["cpu_if"]
    CPU --> DUT["l1_cache"]
    DUT --> LINE["line_if"] <--> MEM["mem_model"]
    CPU --> CMON["cpu monitor"]
    PROBE["probe_if"] --> CMON
    LINE --> LMON["line monitor"]
    CMON --> SB["scoreboard<br/>(cache_model)"]
    LMON --> SB
    SB --> COV["coverage"]
```

| Component | Role |
| --- | --- |
| driver | Presents a request and holds it until accepted. With `wait_resp = 0` it returns at acceptance, so the next request follows back-to-back |
| cpu monitor | Publishes one completed request per response: payload, accept and response cycle, read data, and the way from `probe_if` |
| line monitor | Publishes every accepted memory request with the cycles it waited for `req_ready` |
| scoreboard | Calls the reference model once per response, in order, and checks data, hit latency, traffic and way. Publishes each checked request with its prediction |
| coverage | Samples the covergroups below from the scoreboard's checked requests, so coverage only counts what was also checked |
| mem_model | The memory: random latency and request backpressure. Not a UVM driver; the env starts it |

Monitors sample through clocking blocks, so every value is the one from before the clock edge. In xsim a class waiting on a clocking block wakes after that edge's register updates, so raw signal reads would see the new values (tested). `$sampled` on a virtual interface signal crashes the xsim 2025.2 kernel, which is why `probe_if` has its own clocking block. Reading another interface's clocking block from a process waiting on `cpu_if.mon_cb` returns the pre-edge value in either declaration order (tested).

## Memory Model
The memory model is the slave side of one line channel. It accepts one request at a time, holds `req_ready` low while busy and raises it randomly while idle. Each response waits a random latency in `[min_lat, max_lat]` cycles; latency 0 means the response is valid in the cycle right after acceptance.

A line that was never written reads back a pattern computed from its address: each word holds its own byte address with the upper 16 bits inverted. A reference model can predict any line without sharing state with the memory, and a bug that routes an address into a data path cannot read back a matching value. A WriteBack response carries random data, so a master that uses it gets garbage.

## Reference Model
`cache_model` is a plain class, wrapped unchanged by the scoreboard. It is called once per request, in acceptance order, and makes two independent predictions:

1. **Values.** What a load must return, and what a WriteBack must carry, taken from architectural memory: every accepted store applied byte by byte. It does not depend on cache contents or the replacement policy, so a wrong victim choice cannot make it agree with a wrong answer. The byte merge is the model's own code, not the RTL's `merge_line`.
2. **Traffic.** Hit or miss, the way, and the exact memory requests that follow, from a shadow copy of the cache's tags, dirty bits and LRU bits (victim: first invalid way, else LRU; LRU set to the other way on every hit and fill): a WriteBack of the victim if it is dirty, then `BusRd` (load) or `BusRdX` (store) of the line. The scoreboard compares this list with the requests seen on the memory channel. A missing request and an extra one both fail.

## Assertions
`handshake_sva` checks one valid/ready channel. `line_channel_sva` applies it to both directions of a line channel and adds pairing rules. `cpu_port_sva` applies it to the CPU request and checks that each response is a single pulse for exactly one accepted request, that addresses are word-aligned and that a store's strobe is not zero. Both are attached to `l1_cache` with `bind`. `lookup_sva` is bound into `cache_ctrl` and checks the tag compare. `tag_state_sva` is bound into `tag_array`. It checks every write to a line's state, which is every state change, and checks every set's tags, states and LRU bit every cycle.

| Assertion | Rule |
| --- | --- |
| `a_valid_held` | Once valid is high, it stays high until the handshake |
| `a_payload_stable` | Payload holds while `valid && !ready` |
| `a_ctrl_known` | `valid` and `ready` are never X or Z out of reset |
| `a_valid_low_after_reset` | `valid` is low in the cycle after a reset cycle |
| `a_one_outstanding` | A request is accepted only when none is outstanding |
| `a_resp_has_req` | A response is valid only while a request is outstanding |
| `a_cmd_known` | Command and address are not X while the request is valid |
| `a_strb_nonzero` | A store's strobe is not `0000` |
| `a_no_dirty_overwrite` | A fill (the only tag write) never lands on an M line; its WriteBack must set it to I first |
| `a_tag_with_state` | Every tag write comes with a state write to the same set and way (the tag port is separate only for timing) |
| `a_no_s_single` | No line is written to S while one cache runs alone (memory ties `shared` to 0). Single-cache bench only (`SINGLE = 1`) |
| `a_one_hit` | A lookup hits at most one way (`$onehot0`) |
| `a_no_dup_tag` | No set holds the same tag in two valid ways |
| `a_lru_on_invalid` | If a set has an invalid way, its LRU bit points at an invalid way. True only without snoops: single-cache bench only |
| `a_snoop_not_owner` | A cache is never snooped while it owns the bus or has its own request in flight |
| `a_snoop_cmd` | A WriteBack is never snooped |
| `a_grant_hit_is_upgrade` | At the grant, the requested line is present only for a store to S |
| `a_gnt_onehot` | At most one cache holds `bus_gnt` |
| `a_gnt_held`, `a_gnt_requested` | A grant lasts until the owner's response; it goes only to a cache that asked |
| `a_round_robin` | If both caches were requesting when a grant was decided, it goes to the cache that did not get the previous one |
| `a_req_granted` | A cache drives its line channel only while granted |
| `a_snoop_peer`, `a_snoop_resp` | Only the non-owner is snooped; its response comes exactly one cycle later |
| `a_no_upgr_mem` | BusUpgr never reaches memory |
| `a_swmr` | No line is M or E in one cache while the other holds it valid, checked in every set every cycle |

Every failure message names its assertion (`[a_...]`), because xsim does not print the label; `sim/mutate.sh` classifies by it.

The whole-array checks compute one flag per set in `always_comb` and assert on the flags. A function that reads the arrays from inside the property would see them after the clock edge while the rest of the property sees them before it; the first version did this and fired falsely at `WAYS = 1`.

"Valid must not depend on ready" is a combinational-path rule that a cycle-based assertion cannot observe. It is enforced by registering `valid` in the RTL and checked in review.

## Pass/Fail
A run passes only if its log contains `TEST PASSED` and no line starting with `Error`, `Fatal`, `UVM_ERROR` or `UVM_FATAL` (the UVM summary counts such as `UVM_ERROR :    0` do not count). The simulator's exit code is not used: xsim exits 0 even after `$fatal`. An assertion failure therefore fails a run even when the test's own checks pass. The UVM test prints `TEST PASSED` only if no UVM error or fatal was reported.

Warnings fail a run too: any compile or elaborate warning, and any simulation warning (`WARNING`, `$warning`, `UVM_WARNING`) after the test's `RESET:` line. The one exemption is before reset release, when the FSM state is still X and `unique case` warns. After reset, the same warning means the FSM reached an X or unlisted state. A test that prints no `RESET:` line gets no exemption.

### Checker Sanity (Pass/Fail Rule)
Each case was planted alone and the test run with seed 1 (Stage 1, against the module testbenches of that stage; `run.sh` has not changed the rule since, only extended it to UVM messages).

| Planted | Expected | Result |
| --- | --- | --- |
| `$warning` after `RESET:` in `tb_l1_read` | Fail | Fail |
| `$warning` before `RESET:` in `tb_l1_read` | Pass | Pass |
| `void'($value$plusargs(...))` (elaborate warning) | Fail | Fail |
| `$warning` in `tb_mem_model` (no `RESET:` line) | Fail | Fail |

## Memory Model Test
`tb_mem_model` drives random BusRd, BusRdX and WriteBack requests from a small hot set and the full address space, with random gaps and random response backpressure. It checks read data against a shadow memory, latency against the configured bounds, and `resp_shared = 0`. A run also fails unless the stress it claims was reached: both latency extremes, stalls on each channel with backpressure enabled, and reads of both written and never-written lines.

| Config | Latency | `req_ready` | `resp_ready` |
| --- | --- | --- | --- |
| `mem_default` | 1–10 | 70% | 60% |
| `mem_fast` | 0 | 100% | 100% |
| `mem_slow` | 5–40 | 20% | 20% |

### Checker Sanity (Mutations)
Each bug was planted in the memory model alone and the test run with seed 1.

| Planted bug | Caught by |
| --- | --- |
| Response data changes while waiting | `a_payload_stable`, data check |
| Response valid dropped before handshake | `a_valid_held`, latency check |
| Latency one cycle too long | Latency check |
| Write silently lost | Data check |

## L1 Test
`tb_top` with `l1_test` runs two directed sequences, then `N_REQ` random requests (default 3,000; `N_REQ=0` runs the directed part only). The model's hit, WriteBack and way predictions for the directed sequences are also checked against fixed lists, one per `WAYS`, which validates the reference model itself.

| `l1_conflict_seq`, set 2 (lines A and CONFLICT) | Shows (at `WAYS = 1`; at `WAYS = 2` both lines fit and everything after the two cold misses hits) |
| --- | --- |
| Cold miss, hits, hit to another word, conflict miss 2 KiB away, re-miss, back-to-back hits | Load path |
| Store hit on an E line, then a back-to-back load of the same word | E → M, store visible the next cycle |
| Load to the conflicting line | That M line is evicted: WriteBack, then BusRd |
| Store miss, clean victim, strobe `0101` | No WriteBack; BusRdX, two bytes merged into the fill |
| Reload of both written words | Merge correct; the first store survived WriteBack and refetch |
| Store miss, dirty victim, strobe `1000` | WriteBack, then BusRdX |
| Load miss, dirty victim, then a reload | WriteBack, then BusRd; data correct after a second round trip |

| `l1_lru_seq`, set 5 (lines T0, T1, T2; 2-way behavior) | Shows |
| --- | --- |
| T0, T1 cold | First invalid way: T0 in way 0, T1 in way 1 |
| T0 hit, then T2 | T2 evicts T1, the least recently used, not T0 |
| T0 hit, T1 miss, store hit T1, store hit T0 | A store hit counts as a use: T0 becomes MRU |
| T0 hit again, then T2 | LRU is set, not flipped: a second hit to way 0 leaves T1 the victim. Dirty victim of a load: WriteBack, BusRd |
| Store miss T1, strobe `1001` | Dirty victim of a store (T0): WriteBack, BusRdX, merge |
| Reload T1+4, then T0+8 | Both stores survived their WriteBacks |

`l1_rand_seq` makes each request a store with probability `STORE_PCT` (default 40%). Data, a non-zero strobe and `wait_resp` (about half the requests back-to-back) come from the item's constraints. Addresses mix five modes: LRU sets (2 sets, each cycling over 3 lines, so both hits and misses depend on the LRU choice), hot lines (hits), same index with a new tag (conflict misses), sequential words, and uniform. Half of the conflict-mode tags differ from the previous tag in exactly one bit, so a tag compare that ignores any single bit fails. The address stream depends only on the seed: not on memory timing, the cache's responses or `STORE_PCT`.

The scoreboard checks each request for:
- load data (`DATA`)
- a 1-cycle response on a hit (`LATENCY`)
- the exact memory traffic: a WriteBack (address `TRAFFIC`, data `WB_DATA`) if the victim was dirty, then BusRd or BusRdX. Nothing on a hit.
- the way (`WAY`, white-box): the controller's `way_q`, read through `probe_if`, must equal the model's way: the hit way on a hit, the victim way on a miss.

The first three are black-box and are the main checks. The way check catches a victim choice that only relabels the ways (mutation W1), which no black-box check can see. Its only link to the RTL is the probe bind and one `uvm_config_db` entry in `tb_top`; no component holds a hierarchical path.

`check_phase` fails the run (`REACHED`) unless it reached what the configuration claims: load and store hits and misses, cold misses, clean evictions, dirty evictions caused by both loads and stores, back-to-back requests, a WriteBack held by backpressure, and 100% of the covergroups below. Conditions that a store mix or memory config cannot reach are skipped. `STORE_PCT=0` requires instead that the random phase writes back no more lines than the directed phase left dirty. Memory must see one read per miss and one write per dirty eviction.

Every config runs at `WAYS = 1` and `WAYS = 2` with the same seeds (builds `<config>_w1`, `<config>_w2`).

| Config | `STORE_PCT` | Memory | Seeds |
| --- | --- | --- | --- |
| `l1` | 40 | default | 1–5 |
| `l1_fast` | 40 | `mem_fast` latency and request ready | 1–3 |
| `l1_slow` | 40 | `mem_slow` latency and request ready | 1–3 |
| `l1_loads` | 0 | default | 1–3 |
| `l1_stores` | 100 | default | 1–3 |
| `l1_dir` | directed only (`N_REQ=0`) | default | 1 |

## Coherence Environment
`tb_coh` instantiates `coherent_top` with one CPU agent per cache, a line monitor on the memory channel and a bus monitor fed by `bus_probe_if` (one item per completed transaction: owner, command, line, peer hit, peer dirty).

**Global data check.** Every access has a commit cycle: a hit commits in its accept cycle, a miss or upgrade in the cycle its line is written. Both are exactly one cycle before the CPU response, so the scoreboard processes responses from both CPUs in arrival order against one architectural memory (the value half of `cache_model`): a load must return the latest value of every byte, a store updates it. This is stricter than the plan's "legal at some point between accept and response". Two responses in the same cycle commute: SWMR forbids a store and another access to the same line committing together. Every WriteBack on the memory channel, from an eviction or from a BusRd that hit a Modified peer, must carry the architectural line.

`coherent_top` connects each cache's ports through nets local to its generate block. Connecting array elements directly made xsim 2025.2 assertions sample wrong values ([bugs.md #5](bugs.md)).

## Coherence Test
`coh_test` runs named scenarios one step at a time, then `N_REQ` random requests per CPU (default 3,000; `N_REQ=0` runs the directed part only).

**Directed.** After every step the test compares, exactly and in order, the bus transactions, the memory commands, the state of the named lines in both caches (`tag_probe_if`) and the races `coh_probe_if` saw. A step that should not race fails if one is seen. A load nobody else holds fills E.

| Scenario | Checks |
| --- | --- |
| Cold load; shared read | BusRd from memory, E; a second reader sees a clean peer hit, E → S, both S |
| Store miss, no sharer | BusRdX, M; store and load hits stay on chip |
| Read from a Modified peer | BusRd, peer dirty: memory gets the peer's line, both S, reader gets the stored word |
| Write to a Modified peer's line | BusRdX, peer dirty: no memory access, owner moves, partial strobe merges into the peer's line |
| Upgrade with a sharer | BusUpgr, no memory access; the sharer goes to I |
| Upgrade without a sharer | The sharer left by a silent clean eviction; BusUpgr with a peer miss |
| Silent E to M | Store hit on E: no bus transaction; the next reader gets the line from the M copy |
| Sharer invalidated by BusRdX | Clean peer hit (E), memory read, the peer goes to I |
| Dirty eviction through the bus, each CPU | WriteBack is not snooped; the other CPU then reads the written-back value from memory |
| Clean eviction is silent | No WriteBack for an E victim |
| Snoop invalidates the MRU way (`WAYS = 2`) | The next fill takes the invalid way and keeps the LRU line |
| Both CPUs, same line, different words | Ownership moves three times without memory; the final reader sees all three words |
| Race 1: upgrade lost, each CPU wins once | Both S, both store, the loser one cycle later: winner BusUpgr, loser BusRdX served by the winner's M line; one `RACE_UPGR` on the loser; both stores in the final line |
| Race 2: dirty victim snooped, each CPU, by BusRd and by BusRdX | The evicting cache is accepted with an M victim one cycle after the peer's request: no WriteBack, the fill replaces the line the snoop left in S (or takes the way it left I); one `RACE_WB_TO_S` / `RACE_WB_TO_I` |

20 scenarios, 79 steps at `WAYS = 2` (19 and 66 at `WAYS = 1`). Every load is also data-checked.

**Forcing a race.** `pair()` starts the winner's access, then the loser's one cycle later on the other CPU. The loser is accepted, with its accept-time view of the set, before the winner's snoop arrives (three cycles after the winner's grant request). The bus trace of a lost upgrade is the same as an ordinary store miss, so the race itself is observed white-box: `coh_probe_if` records, at accept, a store to S and a dirty victim, and compares them with the set at the first grant.

**Random.** `coh_stress_vseq` runs one `coh_rand_seq` per CPU at the same time, on one shared `coh_addr_pool`: 4 hot lines both CPUs use (35%), one false-sharing line where CPU *c* uses only words 4*c*..4*c*+3 (15%), one set with `WAYS + 2` lines (20%: evictions, dirty victims, races), 8 private lines per CPU (15%) and uniform addresses (15%). `STORE_PCT` stores; strobes, data and back-to-back issue are random. Checks: the global data check, WriteBack data, every assertion (SWMR included) and the legal-transition check below.

**Performance counters.** After the directed phase (counted from reset) and after the random phase (counted from a clear), every counter must equal the testbench's own count ([Performance Counter Check](#performance-counter-check)).

**Transition check.** `coh_state_cov` names every completed CPU access by its line's from- and to-state. Anything outside the 9 legal MESI transitions (load: I→E, I→S, S→S, E→E, M→M; store: I→M, S→M, E→M, M→M) is an error (`TRANS`).

| Config | `STORE_PCT` | Memory | Seeds |
| --- | --- | --- | --- |
| `coh` | 40 | default | 1–5 |
| `coh_fast` | 40 | `mem_fast` latency and request ready | 1–3 |
| `coh_slow` | 40 | `mem_slow` latency and request ready | 1–3 |
| `coh_stores` | 70 | default | 1–3 |
| `coh_dir` | directed only (`N_REQ=0`) | default | 1 |

Each at `WAYS = 1` and `WAYS = 2`.

## Performance Counter Check
The testbench counts every event itself, from different signals than the RTL uses:

| Counter | Testbench source |
| --- | --- |
| load, store | CPU monitor: completed accesses |
| wait | CPU monitor: response cycle − accept cycle − 1, summed (a hit waits 0) |
| fill, upgrade, writeback | Bus monitor: completed transactions by owner and command |
| inval, supply | Bus monitor: the peer's snoop hit (BusRdX/BusUpgr) and dirty flags |
| mem_rd, mem_wr | Line monitor on the memory channel |
| bus_busy | Bus probe: cycles the bus sequencer is not idle |
| cycles | `coh_perf_monitor`: a model reset by `rst` and by the sampled `perf_clear` |

`check_perf()` runs only while both CPUs and the bus are idle, so no event can fall on either side of a clear or a check, and compares all 20 counters exactly.

`coh_perf_test` is the false-sharing demo ([architecture](architecture.md#false-sharing)): both CPUs load and store one word 100 times (`N_ITER`), with private lines, with two words of one line, and with one shared word. Counters are cleared before and checked after each mode. The test also requires the demo's claims: private lines cost exactly the two cold misses and no invalidation, and false sharing costs at least one bus transaction per iteration and more cycles than private lines. Configs: `coh_perf` at `WAYS = 1` and `2`, seeds 1–2, and `coh_perf_slow` (slow memory) at `WAYS = 2`.

## Board Test
`tb_board` simulates the board top (`fpga/board_top`), MMCM primitive included: `run.sh -u` links Xilinx's `unisims_ver` library and `glbl`. It is not a UVM test: the board has no stimulus to randomize. It reads the board's pins the way a person would, and checks:

| Check | How |
| --- | --- |
| Clock and reset | Waits for the MMCM to lock and the synchronized reset to drop |
| UART report | 8N1 receiver sampling mid-bit, framing checked on every byte; three lines in order P, F, T, exact length and format; every value equals the counter snapshot |
| Self-check status | `ok` for private and false sharing, `--` for true sharing |
| Counter sanity | Each CPU made N + 1 loads and N stores in every mode (catches a missing reset between modes) |
| Demo claims | Private: 2 bus transactions, 0 invalidations; false and true sharing: at least N transactions and more cycles than private |
| 7-segment display | Decodes the segments while each anode is low, for one counter per mode and an unused selection (shows 0) |
| LEDs | Pass for all 3 modes, no fail, done, locked |

The protocol, coherence and SWMR assertions of `tb_coh` are bound here too, so the traffic generators and `bram_mem` are held to the same CPU port and line channel rules as the testbench models. The board parameters change only for simulation speed: baud divider 16 (board: 694) and display refresh 2³ cycles per digit (board: 2¹⁴).

**Blind spot.** The demo never reads a line back from memory after a WriteBack, so a `bram_mem` write-data bug would pass `tb_board`. Memory data is covered by the coherence regression against the testbench memory model.

## Coverage
Sampled by `l1_coverage` from checked requests (one cache), and with two caches by `coh_coverage` from completed bus transactions and `coh_state_cov` from `coh_probe_if` events. `sim/regress.sh` saves one database per run (`run.sh -c`) and merges them with `xcrg`, once per top and `WAYS` value (the covergroups and way bins differ), into `sim/out/coverage/`.

| Covergroup | Bins |
| --- | --- |
| `cg_access` | load/store × hit, cold miss, clean-victim miss, dirty-victim miss |
| `cg_strb` | all 15 non-zero strobes (full, single byte, two contiguous, three contiguous, non-contiguous); `0000` illegal |
| `cg_b2b` | back-to-back request (load/store) after a load/store hit/miss |
| `cg_mem` | BusRd/BusRdX/WriteBack × with/without backpressure; BusUpgr illegal |
| `cg_victim` | victim way × clean/dirty × evicted by load/store |
| `cg_lru_hit` | hit way × the set's LRU bit before the hit |
| `cg_bus` (`coh_coverage`) | cache × bus command; snooped command × peer miss/clean/dirty (BusUpgr with a dirty peer is impossible) |
| `cg_cpu` (`coh_state_cov`) | cache × the 9 legal CPU transitions |
| `cg_snoop` | cache × snooped command (BusRd, BusRdX, BusUpgr) × the line's state I/S/E/M (BusUpgr on E or M is impossible) |
| `cg_evict` | cache × evicted state S, E (silent), M (WriteBack) |
| `cg_race` | cache × upgrade lost, dirty victim snooped to S, dirty victim snooped to I |

**Goal:** 100% of every covergroup in the merged regression at each `WAYS`, and 100% of every reachable covergroup in each single default run. **Result:** 100% merged at `WAYS = 1` and at `WAYS = 2`; every default-config run alone also reaches 100%.

## Mutation Testing
`sim/mutate.sh` plants each bug from `sim/mutants.list` alone in a scratch copy of the sources. For seeds 1, 2 and 3 in turn it runs `l1_test` (one cache, 3,000 random requests), then `coh_test` (two caches, directed scenarios plus 3,000 random requests per CPU), at `WAYS = 2`, and stops at the first failure. Bugs in `snoop_bus`, `coherent_top` or `perf_counters` skip `l1_test`, which has none of them. It reads which checks fired from the log. R, M, T, L and W are the cumulative Stage 1–3 set, retargeted at the Stage 6 controller (earlier stages ran subsets of it against `tb_l1`, the module testbench this environment replaced); C is the coherence set (Stage 7), P the performance counters (Stage 8), B the board demo (Stage 9). Bugs only in `fpga/` run `tb_board` instead, once (it has no random stimulus).

| ID | Planted bug | Caught by (first seed) |
| --- | --- | --- |
| R1 | Hit returns word 0 of the line | Data |
| R2 | Tag compare ignores the line state | `a_resp_known`, `a_one_outstanding`, watchdog |
| R3 | Fill writes its tag into the CPU port's set | `a_lru_on_invalid`, `a_resp_has_req`, `a_one_outstanding`, data, way, traffic, latency, watchdog |
| R4 | Miss returns word 0 of the fill | Data |
| R5 | Tag compare ignores tag bit 0 | Way, Data, traffic, WriteBack data, run requirement |
| R6 | Tag compare ignores the top tag bit | Way, traffic, Data, run requirement, WriteBack data |
| R7 | REQ leaves without waiting for `req_ready` | `a_valid_held`, watchdog |
| R8 | Fill installs the line as I | Traffic, latency, way, Data, run requirement |
| M1 | Store hit ignores the strobe | Data, WriteBack data |
| M2 | Dirty victim not written back | Data, `a_no_dirty_overwrite`, traffic, run requirement |
| M3 | WriteBack to the new line's address | Data, traffic |
| M4 | Store hit leaves the line in E | Data, traffic, WriteBack data, run requirement |
| M5 | Store miss merges at word 0 | WriteBack data, Data |
| M6 | Store miss: the fill overwrites the store bytes | WriteBack data, Data |
| M7 | Clean victim also written back | Traffic, run requirement (data stays correct) |
| M8 | RAM enable not FSM-gated | Data, WriteBack data |
| M9 | WriteBack completion leaves the victim in M | Watchdog (the victim stays M, so every grant writes it back again) |
| M10 | Load fill installs S instead of E | `a_no_s_single`, traffic, latency, covergroup illegal bin |
| T1 | Stimulus may send a store with strobe `0000` | `a_strb_nonzero`, covergroup illegal bin |
| L1 | LRU flipped instead of set to the other way | `a_lru_on_invalid`, way, traffic, latency, run requirement |
| L2 | LRU not updated on store hits | Way, traffic, latency, run requirement |
| L3 | LRU also updated on WriteBack completion | `a_lru_on_invalid` only: the fill that follows writes the same value |
| L4 | Victim ignores invalid ways | `coh_test` only: line state, memory commands, bus transactions (the snoop-invalidated MRU way; `l1_test` cannot see it, an invalid way is always LRU there) |
| L5 | Fill marks the filled way as LRU | `a_lru_on_invalid`, way, traffic, latency, run requirement |
| L6 | Hit marks the hit way as LRU | `a_lru_on_invalid`, way, traffic, latency, run requirement |
| L7 | LRU not updated on fill | `a_lru_on_invalid`, way, traffic, latency, run requirement |
| L8 | Hit updates the LRU bit of the previous request's set | `a_lru_on_invalid`, way, traffic, latency, run requirement |
| W1 | Victim prefers the highest invalid way | Way only: the ways are relabeled consistently, so data and traffic are identical |
| W2 | Hit data always muxed from way 0 | Data |
| W3 | Store hit writes the previous request's way | Data, WriteBack data |
| W4 | Tag compare ignores way 1 | `a_no_dup_tag`, way, traffic, latency, Data, WriteBack data, run requirement |
| W5 | WriteBack address built from way 0's tag | Data, traffic, WriteBack data |
| C1 | Upgrade decided at accept: no state re-check at the grant (race 1) | WriteBack data, Data, race, bus |
| C2 | Victim dirtiness latched at accept, not re-read at the grant (race 2) | WriteBack data, memory commands, bus |
| C3 | Snoop never reports dirty: a Modified peer does not supply its data | Data, WriteBack data, memory commands, bus |
| C4 | BusRd from a Modified peer does not update memory | Data, WriteBack data, memory commands |
| C5 | BusRd snoop leaves E or M unchanged instead of S | `a_swmr`, Data, WriteBack data, line state, bus, race, memory commands |
| C6 | Bus never reports shared: a load fills E next to a sharer | `a_swmr`, Data, WriteBack data, line state, bus, race, memory commands |
| C7 | Fixed-priority arbiter: cache 0 always wins a tie | `a_round_robin` only: arbitration order has no data effect |
| C8 | CPU request accepted during a snoop | `a_no_dup_tag`, `a_swmr`, Data, `a_one_hit`, WriteBack data, `a_grant_hit_is_upgrade` |
| C9 | Completed upgrade leaves the line in S | Data, WriteBack data, line state, memory commands, bus |
| C10 | BusUpgr snoop ignored: the sharer keeps S | `a_swmr`, Data, WriteBack data, line state, bus, memory commands, race |
| C11 | Snoop data always from way 0 | Data, WriteBack data |
| C12 | BusRdX from a Modified peer also reads memory, overwriting the peer's line | Data, WriteBack data, memory commands |
| P1 | Counter clear ignored | Counter check (all 20 counters after the clear) |
| P2 | Invalidation counter also counts BusRd snoop hits | Counter check |
| P3 | Wait counter misses the cycles spent waiting for the grant | Counter check |
| P4 | Supply counter counts clean snoop hits too | Counter check |
| B1 | Generator stores the value + 2 | Self-check status (UART), fail LED |
| B2 | Memory clear stops halfway: lines 32–63 are never zeroed | Self-check status (UART), fail LED |
| B3 | Generator drops a load request without waiting for ready | `a_valid_held`, watchdog |
| B4 | System not reset between modes | Load/store counts |
| B5 | Sequencer moves on when the first generator is done | UART values, display, demo claims, LEDs |
| B6 | UART frame has no stop bit | UART framing |
| B7 | Report prints the hex digits least significant first | UART values |
| B8 | Display shows the digits in reverse order | Display |

**56 of 56 mutants caught, all at seed 1** (Stage 9). L4 was equivalent with one cache and is caught by the two-cache test. C7 is caught only by `a_round_robin`: arbitration order is invisible to every data check. Every bug is caught by at least one check besides the white-box way check, except W1, which has no functional effect. The data check never fires on an LRU mutant: it is independent of the replacement policy by design, so traffic and way carry replacement.

## WAYS = 1 vs WAYS = 2
Seed N drives the same 3,000 random addresses at both widths, so `sim/compare_ways.sh <config>` can compare them from the regression logs. It flags a seed where 2 ways do not reduce eviction misses (misses that replace a valid line: conflict and capacity; the test does not split them).

| `l1`, seed | Eviction misses, 1 way | 2 ways | Change | Memory reads, 1 way | 2 ways | Change |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | 1,656 | 1,292 | −22.0% | 1,735 | 1,425 | −17.9% |
| 2 | 1,671 | 1,326 | −20.6% | 1,750 | 1,459 | −16.6% |
| 3 | 1,614 | 1,275 | −21.0% | 1,693 | 1,408 | −16.8% |
| 4 | 1,790 | 1,394 | −22.1% | 1,869 | 1,527 | −18.3% |
| 5 | 1,756 | 1,423 | −19.0% | 1,835 | 1,556 | −15.2% |

Two ways reduce eviction misses on every seed. Misses depend only on addresses (write-allocate), and the address stream does not depend on `STORE_PCT`, so `l1_loads` and `l1_stores` give the same counts. The reduction is about 20%, not more, because much of the stimulus misses at any associativity: uniform addresses almost never repeat, and sequential walks touch each line once.
