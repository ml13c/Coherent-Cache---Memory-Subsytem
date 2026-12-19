# Architecture

Design of the finished system.

## Overview

Two L1 data caches, one per CPU, share memory through an atomic snooping bus. MESI keeps their copies coherent. In verification the CPUs and the memory are testbench models; in the board build, synthesizable traffic generators and an on-chip memory take their place ([Board Demo](#board-demo)). Everything inside `coherent_top` is synthesizable.

```mermaid
flowchart LR
    subgraph DUT["coherent_top (RTL)"]
        C0["l1_cache 0"]
        BUS["snoop_bus<br/>round-robin arbiter<br/>transaction sequencer"]
        C1["l1_cache 1"]
    end
    CPU0["CPU 0<br/>TB agent"] <--> C0
    CPU1["CPU 1<br/>TB agent"] <--> C1
    C0 <-->|"line channel + snoop"| BUS
    C1 <-->|"line channel + snoop"| BUS
    BUS <-->|"line channel"| MEM["Memory model<br/>TB, random latency"]
```

Stages 1–5 built and verified one `l1_cache` connected directly to the memory model. Stage 6 places two caches behind `snoop_bus`. The cache's memory-side port is the same line channel in both builds, so the miss path is written once. The single-cache testbench still runs: it ties `bus_gnt` to `bus_req` and never snoops.

| Module | Role | Why it is a separate module |
| --- | --- | --- |
| `cache_pkg` | Parameters, types, MESI and bus command enums, address helpers | One source for every size; no magic numbers |
| `tag_array` | Tags, line state, LRU bits (flops) | Pure storage. Coherence changes the controller, not storage |
| `data_array` | Line data, true dual-port block RAM | Isolates RAM inference so synthesis maps it predictably |
| `cache_ctrl` | Controller FSM: lookup, victim, miss path, snoop response | All policy in one place |
| `l1_cache` | Cache top: arrays + controller | The unit that is verified and synthesized alone |
| `snoop_bus` | Arbiter, transaction sequencing, memory master | The only shared block; a cache never needs to know its peer |
| `perf_counters` | Event counters with clear | Observation only: removing it changes nothing else |
| `coherent_top` | Two caches + bus + counters; defines the counter events | System top for Stages 6–9 |

## Parameters and Address Breakdown

| Parameter | Value | Derived |
| --- | --- | --- |
| `ADDR_W` | 32 | |
| `WORD_W` | 32 | `STRB_W` = 4 |
| `LINE_BYTES` | 32 | `LINE_W` = 256, `WORDS_PER_LINE` = 8, `OFFSET_W` = 5 |
| `SETS` | 64 | `INDEX_W` = 6 |
| `WAYS` | 2 | `TAG_W` = 32 − 6 − 5 = 21 |

| Field | Bits | Width | Selects |
| --- | --- | --- | --- |
| tag | `[31:11]` | 21 | Which memory line occupies a way |
| index | `[10:5]` | 6 | One of 64 sets |
| word | `[4:2]` | 3 | One of 8 words in the line |
| byte | `[1:0]` | 2 | Always 0 on the CPU port; stores use byte strobes |

```mermaid
flowchart LR
    A["addr[31:0]"] --> T["tag [31:11]"]
    A --> I["index [10:5]"]
    A --> W["word [4:2]"]
    I --> S0["way 0<br/>state + tag (flops)<br/>256-bit line (BRAM)"]
    I --> S1["way 1<br/>state + tag (flops)<br/>256-bit line (BRAM)"]
    I --> L["LRU bit (flop)"]
    T --> CMP["per-way compare<br/>tag match AND state != I"]
    S0 --> CMP
    S1 --> CMP
    CMP --> MUX["line mux by hit way"]
    S0 --> MUX
    S1 --> MUX
    W --> SEL["word select"]
    MUX --> SEL
```

| Storage | Size per cache | Implementation |
| --- | --- | --- |
| Data | 2 × 64 × 256 bit = 4 KiB | Block RAM, registered read, byte write enables |
| Tags | 2 × 64 × 21 bit | Flops |
| State | 2 × 64 × 2 bit | Flops |
| LRU | 64 × 1 bit | Flops |

### Line State
Each way stores a 2-bit `{I, S, E, M}` state instead of separate valid and dirty bits. `valid = (state != I)`, `dirty = (state == M)`. An illegal "dirty but invalid" combination cannot be encoded. A single cache never uses S: a fill sets E, a store sets M.

### Tags in Flops, Data in BRAM
Tags are compared combinationally in the cycle a request is accepted, so the hit way is known before the data array output arrives. Both ways are read in parallel and the hit way selects the line one cycle later. Tags in BRAM would add a cycle before the compare.

## Interfaces

RTL modules use plain ports. The testbench wraps them in SystemVerilog interfaces.

### CPU Port (per cache)

| Signal | Dir | Meaning |
| --- | --- | --- |
| `cpu_req_valid` | in | Request present |
| `cpu_req_ready` | out | Cache can accept |
| `cpu_req_we` | in | 1 = store, 0 = load |
| `cpu_req_addr[31:0]` | in | Word-aligned byte address |
| `cpu_req_wdata[31:0]` | in | Store data |
| `cpu_req_strb[3:0]` | in | Store byte enables |
| `cpu_resp_valid` | out | One-cycle pulse; loads and stores both get one |
| `cpu_resp_rdata[31:0]` | out | Load data |

The cache accepts at most one request until it responds. It can accept the next request in the same cycle it returns a response, so back-to-back hits complete one per cycle. The response has no ready: a CPU with one request in flight always has room for its answer.

### Line Channel (cache ↔ memory, cache ↔ bus, bus ↔ memory)

| Signal | Dir (master) | Meaning |
| --- | --- | --- |
| `req_valid` / `req_ready` | out / in | Request handshake |
| `req_cmd` | out | `BusRd`, `BusRdX`, `BusUpgr`, `WriteBack` |
| `req_addr[31:5]` | out | Line address |
| `req_wdata[255:0]` | out | Line data for `WriteBack` |
| `resp_valid` / `resp_ready` | in / out | Response handshake |
| `resp_rdata[255:0]` | in | Line data for reads |
| `resp_shared` | in | Another cache holds the line (E vs S on fill). Memory drives 0 |

- Both channels follow AXI handshake rules: `valid` does not depend on `ready`, `valid` stays high until the handshake, and the payload holds stable while `valid && !ready`.
- One request outstanding. Every request gets exactly one response; a `WriteBack` response carries no data.
- A full line moves in one beat. Bursts would add beat counters to every master and slave without teaching anything about caching.
- Memory treats `BusRd` and `BusRdX` as reads and `WriteBack` as a write. `BusUpgr` never reaches memory.

### Bus Port

| Signal | Dir (cache) | Meaning |
| --- | --- | --- |
| `bus_req` | out | Cache needs a bus transaction |
| `bus_gnt` | in | Cache owns the bus until its response |

The cache drives the line channel only while it holds `bus_gnt`. It picks the command after the grant arrives, not when it raises `bus_req` (see [Races](#races)). This is why arbitration is a separate request/grant pair: an AXI-style request could not change its command while waiting.

### Snoop Port

| Signal | Dir (cache) | Meaning |
| --- | --- | --- |
| `snoop_valid` | in | Snoop present |
| `snoop_cmd` | in | `BusRd`, `BusRdX`, `BusUpgr` |
| `snoop_addr[31:5]` | in | Line address |
| `snoop_resp_valid` | out | Exactly one cycle after `snoop_valid` |
| `snoop_hit` | out | Line was valid here |
| `snoop_dirty` | out | Line was M; `snoop_rdata` is valid |
| `snoop_rdata[255:0]` | out | Line data, read on data array port B |

Snoops have fixed latency and no ready. They win the tag lookup over the CPU (the CPU stalls one cycle) and read data on their own RAM port, so nothing can delay them.

## Cache Controller

```mermaid
stateDiagram-v2
    direction LR
    [*] --> IDLE
    IDLE --> IDLE: hit, or snoop served
    IDLE --> ARB: miss, or store to S
    ARB --> REQ: grant, command chosen
    REQ --> WAIT: request accepted
    WAIT --> ARB: WriteBack done
    WAIT --> IDLE: fill or upgrade done
```

With one cache and no bus, `bus_gnt` is tied to `bus_req`, so ARB lasts one cycle.

| State | Action |
| --- | --- |
| IDLE | Serve a snoop if present (`cpu_req_ready` is low that cycle). Otherwise accept a CPU request and compare tags. A hit completes here; a miss or a store to S leaves IDLE. |
| ARB | Hold `bus_req`. Snoops may still arrive. On grant, re-read the set: choose the victim and the command (below). |
| REQ | Hold `req_valid` with the chosen command until accepted. |
| WAIT | Wait for the response. After a WriteBack, the victim becomes I and the cache asks for the bus again. After a fill or upgrade, write the line (or the store bytes), set state and LRU, and respond next cycle. |

### Hits
A hit updates data, state and LRU at the end of its accept cycle. The next request, accepted one cycle later, sees those updates, so back-to-back hits need no forwarding.

| Cycle | Load hit | Store hit (E or M) |
| --- | --- | --- |
| 0 | Accept, compare tags, read both ways, update LRU | Accept, compare tags, write word with byte enables, state → M, update LRU |
| 1 | Mux line by hit way, select word, `cpu_resp_valid` | `cpu_resp_valid` |

A store to an S line is not a hit for writing: it needs `BusUpgr`.

### Command Choice

| Condition at the moment of choosing | Command |
| --- | --- |
| Miss and victim is M | `WriteBack` of the victim, then the fill |
| Load miss | `BusRd` |
| Store miss | `BusRdX` |
| Store to a line still in S | `BusUpgr` |
| Store to a line that was S but is now I | `BusRdX` |
| Victim was M but is now S or I | No WriteBack; go straight to the fill |

## Write Policy and Eviction

### Write-Back, Write-Allocate
A store hit updates only the cache and sets M. A store miss fetches the line with `BusRdX`, merges the store bytes into the returned line and writes the whole line once, ending in M.

### Byte Strobes
The data array has one write enable per byte (32 per line). A store shifts its 4-bit strobe to the word position given by `addr[4:2]`. A strobe of `0000` is illegal: a CPU store writes at least one byte.

### Dirty Eviction
If the selected victim contains modified data, memory is stale. The cache therefore writes the victim line back before requesting the new one. The victim stays in the array until the WriteBack is issued; there is no writeback buffer. A snoop that arrives while the cache waits for the bus finds the line in the array as usual. The cost is one extra memory round trip on every dirty miss.

The WriteBack data comes from the data RAM's port A output register, not from a copy. The lookup read in the accept cycle leaves the whole set in that register, and port A is enabled only by an accepted CPU request (IDLE), a fill or an upgrade (WAIT). Snoops read port B. A new CPU request presented during REQ or WAIT is not accepted, so it cannot enable the RAM, and the register holds the victim line until the WriteBack completes. The WriteBack response returns no data and does not touch the RAM; the controller tells it from a fill response by the command it sent.

```mermaid
sequenceDiagram
    participant CPU as CPU 0
    participant C0 as L1 0
    participant BUS as snoop_bus
    participant MEM as Memory
    CPU->>C0: load Y (miss, victim X is M)
    C0->>BUS: bus_req
    BUS->>C0: bus_gnt
    Note over C0: re-check victim X: still M
    C0->>BUS: WriteBack X + line
    BUS->>MEM: WriteBack X + line
    MEM->>BUS: ack
    BUS->>C0: ack, X becomes I
    C0->>BUS: bus_req
    BUS->>C0: bus_gnt
    C0->>BUS: BusRd Y
    BUS->>MEM: BusRd Y
    MEM->>BUS: line Y
    BUS->>C0: line Y, shared = 0
    Note over C0: fill Y in E
    C0->>CPU: load data
```

## Replacement

The victim is the first invalid way; if every way is valid, the LRU way. One bit per set names the way to evict next. Every hit (load or store, at the end of its accept cycle) and every fill sets it to the other way. It is set, not flipped: a second hit to the same way leaves it unchanged. A WriteBack does not touch it. Snoops do not touch it either: they are not uses by this cache's CPU.

The victim way and its dirty bit are chosen when the bus grant arrives, from a fresh read of the set, not in the accept cycle: a snoop while waiting can invalidate a way or clean the victim. This also keeps the victim mux off the accept-cycle timing path.

Without snoops, an invalid way is always the LRU way: lines become invalid only through the WriteBack of the LRU victim. With two caches, a snoop can invalidate the most recently used way; first-invalid selection then fills that way and keeps the LRU line, which is still in use.

`WAYS` is a parameter, 1 or 2. At `WAYS = 1` (direct-mapped) the LRU bit is always 0 and synthesis removes it. Elaboration rejects more than 2 ways: one bit per set is exact LRU only for 2. A 4-way build would use tree-PLRU (3 bits per set).

## Coherence

### MESI States

| State | Valid | Dirty | Other cache may hold it | Store without bus |
| --- | --- | --- | --- | --- |
| M | yes | yes | no | yes |
| E | yes | no | no | yes (→ M) |
| S | yes | no | yes, in S | no (`BusUpgr`) |
| I | no | – | – | – |

```mermaid
stateDiagram-v2
    direction LR
    [*] --> I
    I --> E: load, no sharer (BusRd)
    I --> S: load, sharer (BusRd)
    I --> M: store (BusRdX)
    E --> M: store, silent
    S --> M: store (BusUpgr)
    E --> S: snoop BusRd
    M --> S: snoop BusRd, supply line
    E --> I: snoop BusRdX, or evict
    S --> I: snoop BusRdX or BusUpgr, or evict
    M --> I: snoop BusRdX (supply line), or evict (WriteBack)
```

Hits stay in their state and are omitted.

### Bus Transactions

| Command | Issued for | Peer action | Data source | Requester ends in |
| --- | --- | --- | --- | --- |
| `BusRd` | Load miss | M → S (supplies line, memory updated); E → S; S stays S | Peer if it was M, else memory | S if peer hit, else E |
| `BusRdX` | Store miss, lost upgrade | Any → I (M supplies line) | Peer if it was M, else memory | M |
| `BusUpgr` | Store to S | S → I | None | M |
| `WriteBack` | Dirty eviction | Not snooped | Requester → memory | Victim → I |

- **Memory is updated on `BusRd` from an M peer.** Both copies end clean in S, so neither needs a writeback later. Avoiding that write needs an Owned state (MOESI), which is out of scope.
- **Memory is not updated on `BusRdX` from an M peer.** The requester ends in M, so memory would be stale again at once.
- **`WriteBack` is not snooped.** A line in M has no other copy.

### Atomic Bus
The bus serves one transaction at a time, from grant to response. A cache never sees a snoop for a line while its own transaction is on the bus, so no transient states are needed. The cost is no overlap between transactions. The round-robin arbiter gives priority to the other cache after each grant, so neither cache can starve.

### Snoop Bus Sequencing
`snoop_bus` runs one transaction from grant to response:

| State | Action |
| --- | --- |
| `B_IDLE` | Grant a requesting cache, round robin |
| `B_GNT` | Accept the owner's line channel request |
| `B_SNOOP` | Snoop the peer (BusRd, BusRdX, BusUpgr; a WriteBack skips this) |
| `B_SNP_RESP` | Peer answers: hit, dirty, line. Decide the memory command |
| `B_MEM_REQ` / `B_MEM_WAIT` | Memory read (BusRd/BusRdX, peer not M), WriteBack of the peer's line (BusRd, peer M), or the owner's WriteBack |
| `B_RESP` | Respond to the owner: the peer's line if it was M, else memory's, and `shared` = the peer hit. The grant ends with this handshake |

BusRdX with a Modified peer and BusUpgr never reach memory.

### Snoop Response
A snoop takes the tag read port for one cycle; a CPU request waiting that cycle is accepted the next. The state changes at the end of the snoop cycle (BusRd: any → S; BusRdX, BusUpgr: any → I) and the response follows one cycle later, with the line read on data array port B. A cache is snooped only while the other cache owns the bus, so a snoop never meets its own REQ or WAIT.

### Read From a Modified Peer

```mermaid
sequenceDiagram
    participant CPU as CPU 0
    participant C0 as L1 0
    participant BUS as snoop_bus
    participant C1 as L1 1 (M)
    participant MEM as Memory
    CPU->>C0: load X (miss)
    C0->>BUS: bus_req
    BUS->>C0: bus_gnt
    C0->>BUS: BusRd X
    BUS->>C1: snoop BusRd X
    C1->>BUS: hit, dirty, line X
    Note over C1: M becomes S
    BUS->>MEM: WriteBack X + line
    MEM->>BUS: ack
    BUS->>C0: line X, shared = 1
    Note over C0: fill X in S
    C0->>CPU: load data
```

### E State
`shared` on the bus response is the peer's snoop hit. A load fill that nobody else holds installs E, so a later store to it hits silently (E → M, no bus transaction). Stores fill M and ignore `shared`. Without E, every private line written after a read costs a BusUpgr.

### Races
Both races are handled by one rule: **the controller chooses its bus command when the grant arrives, from the state at that moment, not when it raised `bus_req`.**

| Race | While waiting for the grant | Found at grant | Command issued | Without the re-check |
| --- | --- | --- | --- | --- |
| Upgrade loses the bus | Peer's `BusRdX` or `BusUpgr` invalidates our S line | Line is I | `BusRdX` instead of `BusUpgr` | The cache writes into a stale line and claims M: the peer's store is lost |
| Snoop during dirty eviction | Peer's `BusRd` (victim M → S) or `BusRdX` (victim → I) | Victim not M | Skip WriteBack, issue the fill | The cache writes back a line it no longer owns |

Both races need the snoop to land between accept and grant. The directed tests force them: the winner issues at cycle k, the loser at k + 1, so the loser has made its accept-time decision before the winner's snoop arrives (a cache is accepted at the latest at k + 1, and the winner's snoop is at k + 4).

### Invariants
- **SWMR:** if one cache holds a line in M or E, the other holds it in I.
- At most one way hits per lookup; no set holds the same tag twice.
- Exactly zero or one cache holds `bus_gnt`.

## Performance Counters

`perf_counters` holds one 32-bit counter per event and a synchronous clear (`perf_clear`) that wins over an event in the same cycle. `coherent_top` defines the events from signals that already cross the cache/bus boundary, so no cache or bus logic changes. Counters wrap at 2³² (43 s at 100 MHz).

| Counter (per cache) | Counts |
| --- | --- |
| load, store | Accepted CPU requests |
| fill | BusRd or BusRdX issued (misses) |
| upgrade | BusUpgr issued (store to S) |
| writeback | WriteBack issued (dirty evictions) |
| inval | Snoop BusRdX or BusUpgr that hit: a valid line lost to the peer |
| supply | Snoop that hit an M line: this cache supplied the data |
| wait | Cycles with `bus_req` or `bus_gnt`: the CPU is blocked on the bus |

| Counter (system) | Counts |
| --- | --- |
| cycles | Every cycle |
| bus_busy | Cycles the bus is not idle |
| mem_rd, mem_wr | Memory reads, memory writes |

Hits are accesses − fills − upgrades: every access ends as a hit, a fill or an upgrade.

### False Sharing
Both CPUs run the same loop, 100 times: load a word, store it. Measured at `WAYS = 2` (`coh_perf_test`, default memory):

| Mode | Words | Cycles | Bus transactions | Invalidations | Wait cycles |
| --- | --- | --- | --- | --- | --- |
| Private | One word in each CPU's own line | 634 | 2 | 0 | 34 |
| False sharing | Two different words of one line | 1,890 | 243 | 196 | 2,470 |
| True sharing | The same word | 1,818 | 241 | 196 | 2,316 |

Private lines cost only the two cold misses: each fill is E and the store is silent. With false sharing the line moves between the caches on almost every access, exactly as with true sharing, although the CPUs never touch each other's data. The peer usually takes the line between a CPU's load and its store, so most transactions are BusRdX served by the peer's M copy (over both sharing modes: 302 BusRdX, 92 BusRd, 90 BusUpgr, 59 lost upgrades). Coherence works on lines, not words: the fix is in software (pad the data to separate lines).

## Board Demo

`fpga/` builds the false-sharing experiment for a Nexys A7-100T, with no testbench: hardware CPUs and memory replace the agents and the memory model. It is built and simulated in Vivado (`fpga/build.tcl`, `tb_board`); it has not run on a board.

| Module | Role | Why it is a separate module |
| --- | --- | --- |
| `board_top` | Pins, MMCM (100 → 80 MHz), reset and switch synchronizers | The only file with primitives and pin names |
| `demo_top` | Sequencer, counter snapshot, outputs | Portable demo logic |
| `traffic_gen` | Synthesizable CPU: N × (load word, store word + 1), then a check load | One per cache, same loop as `coh_perf_test` |
| `bram_mem` | Line-channel memory: fixed latency (8 cycles), 64 lines, self-clearing | Replaces the testbench memory model |
| `uart_tx`, `uart_report` | 8N1 serializer (115200 baud); one ASCII line per mode | Bit timing apart from formatting |
| `seg7_display` | 8-digit hex display, multiplexed | Display timing apart from the demo |

### Sequence
After reset, `demo_top` runs private, false sharing and true sharing in that order. Each run starts cold: the caches, counters and generators are held in reset while the memory zeroes itself, so every run of a mode gives the same numbers. When both generators finish, all 20 counters are copied into a snapshot for that mode and printed:

```
P ok 00000065 00000064 00000001 ...   (20 counters, cache_pkg PERF_* order)
F ok ...
T -- ...
```

The status is the generators' self-check. In private and false sharing each CPU is the only writer of its word, so after N updates the word must read N (`ok`, else `ER`). In true sharing a load and store pair is not atomic and lost updates are legal, so the value is not checked (`--`). Afterwards `SW[1:0]` picks the mode and `SW[6:2]` the counter shown on the 7-segment display. LEDs 0–2 show pass per mode, 3–5 fail, 6 done, 7 MMCM locked. `CPU_RESET` reruns everything.

Simulated on the board top (N = 100, memory latency 8 cycles):

| Mode | Cycles | Bus transactions | Invalidations | Memory reads |
| --- | --- | --- | --- | --- |
| Private | 433 | 2 | 0 | 2 |
| False sharing | 1,227 | 200 | 198 | 1 |
| True sharing | 1,227 | 200 | 198 | 1 |

With a fixed memory latency, false and true sharing are cycle-identical: the bus sees lines, not words. After the first fill every miss is served by the peer's Modified copy, so memory is read once.

### Clock, Reset and Build
The MMCM multiplies the 100 MHz oscillator to an 800 MHz VCO and divides by 10. `CPU_RESETN` and the MMCM's `locked` are asynchronous to the 80 MHz clock: a 2-flop synchronizer turns them into the synchronous `rst`, and its flops power up as 1 so the design starts in reset. The switches pass 2-flop synchronizers too. The button, switches, LEDs, display and UART are false paths in `nexys_a7.xdc`.

`coherent_top` carries `DONT_TOUCH`. The generators use 4 constant addresses, and without it synthesis propagates them into the caches and removes the storage of the 60 sets the demo never uses ([bug 6](bugs.md#6-board-build-timed-a-trimmed-cache)).

| `board_top`, `xc7a100tcsg324-1` | |
| --- | --- |
| Clock | 80 MHz (12.5 ns) from the MMCM |
| LUTs / flip-flops | 6,961 / 9,363 (`coherent_top`: 5,256 / 7,242) |
| Block RAM (RAMB36) | 36 (32 cache data, 4 memory) |
| WNS / WHS | +0.070 ns / +0.043 ns, timing-driven implementation |
| DRC | 0 violations; bitstream written |

The critical path is the in-context version of the one in [Synthesis](#critical-path): the snoop bus's state → `snoop_valid` → lookup set mux → tag compare → store-hit write enable. Out of context, the snoop inputs were modeled as arriving 1 ns after the clock edge; here they come from the bus FSM, which uses most of the 0.9 ns margin. With default implementation the build misses by 0.079 ns.

## Synthesis

Out-of-context synthesis and implementation on `xc7a100tcsg324-1` (`syn/synth_ooc.tcl`), 100 MHz clock. Inputs arrive 1 ns after the edge and outputs are needed 1 ns before it: the CPU, memory and bus are assumed registered.

| | `l1_cache` 1 way (Stage 5) | `l1_cache` 2 ways (Stage 5) | `l1_cache` 2 ways (final) | `coherent_top` 2 ways (final) |
| --- | --- | --- | --- | --- |
| LUTs | 1,193 | 2,140 | 2,327 | 5,312 |
| Flip-flops | 1,601 | 3,141 | 3,145 | 7,256 |
| Block RAM (RAMB36) | 4 | 8 | 16 | 32 |
| LUTRAM | 0 | 0 | 0 | 0 |
| WNS at 10 ns | −0.135 ns | −1.152 ns | −1.191 ns | −1.613 ns |
| Fmax (estimate) | 98.7 MHz | 89.7 MHz | 89.4 MHz | 86.1 MHz |

The data array maps to block RAM as intended, with the 32 byte enables on the BRAM write-enable pins. Stage 6 made it true dual-port (port B serves snoops), and a true dual-port RAMB36 is at most 36 bits wide per port instead of 72, so the BRAM count doubled. Tags and state stay in flip-flops (`SETS × WAYS × 23` = 2,944 bits per cache), so a tag read is a 64:1 mux per bit built from LUT6 + MUXF7 + MUXF8. The full system is two caches plus the bus, the counters (20 × 32 flip-flops) and the line-wide bus datapath.

### Tag Write Port
The first full-system run reached only 76.8 MHz (WNS −3.025 ns, with routing congestion). Its critical path ended at the clock enable of a tag flop. `tag_array` had one write port shared by state and tag writes, driven by a priority chain (snoop > store hit > WriteBack > fill > upgrade). Only fills write tags, and a fill never depends on the tag compare. But synthesis cannot know that a fill and a hit are mutually exclusive, so the shared index and way put the compare in front of every tag flop's enable.

`tag_array` now has a separate tag port, driven only by fills and only from registered signals. The state and LRU ports use the lookup set directly: it is the set every state write targets anyway. The behavior is unchanged: the same seeds give identical traffic, and `a_tag_with_state` checks that every tag write comes with a state write to the same set and way. Result: 86.1 MHz, congestion gone.

### Critical Path
Store-hit write enable in `coherent_top`, all in the accept cycle:

| Step | Cells | Ends at (ns) |
| --- | --- | --- |
| FSM state flop + lookup set mux (snoop, CPU or held request), fanout 325 → 463 | FDRE, LUT | 4.52 |
| 64:1 tag read mux + route | LUT6, MUXF7, MUXF8 | 6.67 |
| 21-bit tag compare, match and valid | LUT, 2 × CARRY4 | 8.24 |
| `hit_way` | LUT | 9.18 |
| `store_hit`, fanout 117 | LUT | 10.17 |
| Byte write enable for the hit way | 2 × LUT | 11.97 |
| BRAM `WEA` setup | RAMB36E1 | required 10.36 |

12 logic levels, 73% routing. This is the Stage 5 path, with the snoop-aware lookup mux in front of it. Grouping all 750 failing endpoints shows it is not a single path. The data BRAM write enable (−1.61 ns), the state flop inputs (−0.80 ns), the FSM state enable (−0.70 ns), the LRU bits (−0.64 ns) and the read data output (−0.36 ns) all start from the same chain: choose the set, read 2 of 64 tags, compare, select the way. Tool effort does not close the gap: timing-driven directives at every step (`synth_ooc.tcl ... explore`) reached −1.69 ns.

### Closing 100 MHz
The 1-cycle hit is the limit: a hit commits data, state and LRU at the end of its accept cycle (a locked decision). The options were:
1. A store hit writes only the state, not the tag. Done (Stage 6), and finished by the tag write port above.
2. Write the store-hit data one cycle later from a register, forwarding it to a load of the same line. Fixes only the BRAM endpoint; the state, FSM and LRU paths still miss by up to 0.8 ns.
3. Register the lookup: a 2-cycle hit. Reaches 100 MHz, but doubles hit latency (20 ns per hit at 100 MHz vs 11.6 ns at 86 MHz).

The design keeps the 1-cycle hit. The board build runs the system at 80 MHz, from an MMCM on the 100 MHz board clock ([Board Demo](#clock-reset-and-build)).

## Reset
Synchronous, active-high `rst`. Every line state goes to I, every LRU bit to 0, and the controller and bus to idle. The data array is not reset: block RAM cannot be, and an I line is never read.
