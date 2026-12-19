# Bug Log

Bugs found by the testbench (and one by build review, #6), in the order found.

## 1. Test master raised valid in the cycle after reset

| | |
| --- | --- |
| Stage | 0 |
| Found by | `handshake_sva.a_valid_low_after_reset` in `tb_mem_model` |
| Seed | 3 (all three memory configs) |
| Component | Testbench (`tb_mem_model` master), not RTL |

**Symptom.** `mem_if.req: valid high in the cycle after reset` at 55 ns. The test itself printed `TEST PASSED`; the run failed only because the regression script treats any `Error:` line as a failure.

**Root cause.** The master waited `repeat (5) @(posedge clk)`, released `rst`, then waited `@(lif.mst_cb)` for one idle cycle. Both events fire on the same edge, so the clocking-block wait returned in the same timestep instead of one cycle later. When the seed chose a zero-cycle gap before the first request, `req_valid` rose in the cycle after the last reset cycle.

**Fix.** The master waits only on the clocking block (`repeat (5) @(lif.mst_cb)`). One process should never mix `@(posedge clk)` and `@(clocking block)`.

## 2. Conflict-address generator returned X (simulator bug)

| | |
| --- | --- |
| Stage | 1 |
| Found by | `cpu_port_sva.a_addr_aligned` and `a_resp_known`, then the data check, in `tb_l1_read` |
| Seed | 1 |
| Component | Testbench stimulus; root cause in Vivado 2025.2 xsim |

**Symptom.** At 845 ns the CPU port carried an address of `xxxxxX88`; `resp_valid` went X one cycle later and the load check failed. Only the same-index conflict mode produced X.

**Root cause.** The generator picked a new tag with `do t = tag_t'($urandom()); while (t == get_tag(prev));` inside an automatic function. In xsim 2025.2, a `do`-`while` whose body is a single statement without `begin`/`end` never performs the assignment, so `t` stayed X. A standalone test confirmed it: the same loop with `begin`/`end` works.

**Fix.** No loop: `t = get_tag(prev) + nonzero random offset`, which is bounded and always differs. Rule for this code base: a `do`-`while` body always gets `begin`/`end`.

## 3. LRU assertion compared two different cycles

| | |
| --- | --- |
| Stage | 3 |
| Found by | `tag_state_sva.a_lru_on_invalid` firing at `WAYS = 1`, where it cannot fail |
| Seed | 1 (both widths) |
| Component | Testbench (assertion), not RTL |

**Symptom.** `l1.tags: set 2 has an invalid way but LRU points at valid way 0` in the directed phase at `WAYS = 1`. With one way the LRU bit is always 0, so "an invalid way exists" already means way 0 (the LRU way) is invalid: the property is a tautology there.

**Root cause.** The property called a function, `any_invalid(s)`, that read the `states` array directly, next to a plain sampled reference `states[s][lru[s]]`. Arguments and plain references in a concurrent assertion are sampled before the clock edge; a function body reading module variables sees their values after it. When a WriteBack set the victim to I, the function saw the new I while the other half saw the old M, and the property failed.

**Fix.** Compute the per-set flags (`dup_tag`, `any_inv`, `lru_bad`) in `always_comb` and assert on the flag signals, which are sampled like any other signal. Rule: a concurrent assertion never calls a function that reads design state except through its arguments.

## 4. Loads-only requirement assumed a clean cache

| | |
| --- | --- |
| Stage | 3 |
| Found by | Regression: `Not reached: no WriteBack without stores` in `l1_loads_w2` |
| Seed | 1, 2, 3 (`WAYS = 2` only) |
| Component | Testbench (coverage requirement), not RTL |

**Symptom.** With `STORE_PCT=0`, the random phase made 3 WriteBacks at `WAYS = 2`. Data and traffic checks all passed.

**Root cause.** The requirement said a loads-only random phase writes nothing back, but the directed phase runs first and contains stores. At `WAYS = 1` its last accesses happen to leave every line clean. At `WAYS = 2` both lines of the first directed set fit, so A, CONFLICT and T1 are still dirty when the random phase starts, and random loads evict them. The WriteBacks were correct.

**Fix.** The model counts dirty lines at the end of the directed phase (`n_dirty`), and the requirement became: random-phase WriteBacks ≤ that count.

## 5. xsim samples ports connected to array elements wrongly in assertions

| | |
| --- | --- |
| Stage | 6 |
| Found by | Every bound port assertion in cache 1 of `coherent_top` failing from the first cycle (`a_valid_low_after_reset`, `a_ctrl_known`, `a_resp_known`) |
| Seed | 1 (any seed) |
| Component | Simulator (xsim 2025.2), not RTL or testbench logic |

**Symptom.** Thousands of SVA failures in `g_cache[1].u_l1`, a few in `g_cache[0]` (`a_addr_aligned` reporting the aligned address `0x820`). `get_value` showed every signal, including the assertion module's own ports, at the correct value.

**Root cause.** Reduced to a 20-line reproduction: a module port connected to an array element or bit-select (`.v(v[1])`, packed or unpacked) is read correctly by design logic but wrongly by a concurrent assertion that samples it, whether the checker is bound or instantiated. A port connected to a plain net works.

**Fix.** `coherent_top` connects each cache through nets local to its generate block (`assign req_valid = cpu_req_valid[i];`) and never connects an array element to a port directly. A positive control in the reproduction (bit 1 = 1) still fails exactly where it should.

## 6. Board build timed a trimmed cache

| | |
| --- | --- |
| Stage | 9 |
| Found by | Review of the hierarchical utilization report after a passing build, not by the testbench |
| Seed | n/a (synthesis) |
| Component | Board build (`fpga/demo_top.sv`), not the cache RTL |

**Symptom.** The first board build met timing at 80 MHz with 2.2 ns of slack, and its critical path was in the UART. The whole board used 3,701 LUTs and 3,246 flip-flops, less than `coherent_top` alone out of context (5,312 / 7,256). `utilization_hier.rpt` showed 103 flip-flops per cache instead of about 3,100.

**Root cause.** The traffic generators use 4 constant addresses. Synthesis flattens the hierarchy and propagates constants, so it proved that only 4 of the 64 sets are ever indexed and removed the tags and states of the other 60, with the compare logic that read them. The bitstream would have carried, and been timed on, a cache that is not the verified design. Simulation cannot see this: it runs the RTL, not the netlist.

**Fix.** `(* DONT_TOUCH = "TRUE" *)` on the `coherent_top` instance in `demo_top`. The hierarchy boundary is kept, so constants cannot cross it, and the full cache is built (7,242 flip-flops in `coherent_top`). Its timing is then the real one: WNS −0.079 ns at 80 MHz with default implementation, +0.070 ns with timing-driven directives (`fpga/build.tcl`).
