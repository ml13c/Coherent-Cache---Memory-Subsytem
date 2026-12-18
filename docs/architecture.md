# Architecture

Target design for the finished system. Sections for parts that are not built yet are marked with the stage that builds them.

## Overview

Two L1 data caches, one per CPU, share memory through an atomic snooping bus. MESI keeps their copies coherent. The CPUs and the memory are testbench models; everything inside `coherent_top` is synthesizable.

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
| `coherent_top` | Two caches + bus | System top for Stages 6–9 |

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

> Planned (Stage 8)

Per cache: hits, misses, writebacks, upgrades, snoops received, invalidations received. Bus: transactions per command, busy cycles. These drive the false-sharing comparison.

## Board Demo

> Planned (Stage 9)

`coherent_top` on a Nexys A7-100T at 100 MHz. Two synthesizable traffic generators replace the CPU agents. A BRAM memory implements the line channel with fixed latency. A switch selects true sharing (both CPUs write the same word) or false sharing (different words in the same line) or no sharing (different lines). The 7-segment display shows bus transactions and invalidations for the selected run.

## Synthesis

Out-of-context synthesis and implementation of `l1_cache` on `xc7a100tcsg324-1` (`syn/synth_ooc.tcl`), 100 MHz clock. Inputs arrive 1 ns after the edge and outputs are needed 1 ns before it: the CPU, memory and bus are assumed registered.

| | `WAYS = 1` | `WAYS = 2` |
| --- | --- | --- |
| LUTs | 1,193 | 2,140 |
| Flip-flops | 1,601 | 3,141 |
| F7 / F8 muxes | 216 / 92 | 472 / 188 |
| Block RAM (RAMB36) | 4 | 8 |
| LUTRAM | 0 | 0 |
| WNS at 10 ns | −0.135 ns | −1.152 ns |
| Fmax (estimate) | 98.7 MHz | 89.7 MHz |

The data array maps to block RAM as intended: one RAMB36 per 64-bit slice of a 256-bit way, 4 per way, with the 32 byte enables on the BRAM write-enable pins. Tags and state stay in flip-flops (`SETS × WAYS × 23` bits = 2,944 of the 3,141 at 2 ways), so the tag read is a 64:1 mux per bit built from LUT6 + MUXF7 + MUXF8.

### Critical Path
Store-hit write enable, all in the accept cycle:

| Step | Cells | Ends at (ns) |
| --- | --- | --- |
| Tag flop clock-to-out + route | FDRE | 2.90 |
| 64:1 tag read mux by `index` + route | LUT6, MUXF7, MUXF8, LUT6 | 6.14 |
| 21-bit tag compare | LUT6, CARRY4 | 7.24 |
| `hit_way` (match and valid), fanout 74 | LUT6 | 8.20 |
| `store_hit`, fanout 104 | LUT6 | 10.32 |
| Byte write enable for the hit way | 2 × LUT6 | 11.51 |
| BRAM `WEBWE` setup | RAMB36E1 | required 10.36 |

Logic is 2.5 ns of the 10.5 ns; routing is 76%. The tag bits are spread over thousands of flops, and `store_hit` fans out to every byte enable of both ways and to every state flop's enable. At `WAYS = 1` there is no way select and half the fanout: the worst path becomes tag compare → tag/state flop enable (a store hit rewrites the tag with the state), and it misses by 0.135 ns.

The second-worst endpoints are the tag flops' clock enables: a store hit writes tag and state together, so every tag flop's enable depends on the hit. Of 7,288 endpoints, 3,498 fail at `WAYS = 2`.

### Closing 100 MHz
The board demo (Stage 9) needs 100 MHz. Options, from least to most invasive:
1. A store hit writes only the state (the tag is unchanged), so tag flop enables depend only on fills. Removes most failing endpoints; likely enough at `WAYS = 1`, not at 2.
2. Write the store-hit data one cycle later from a registered copy (way, index, strobe, data). The BRAM write enable then starts at a flop. A load accepted in that cycle to the same line needs the pending bytes forwarded.
3. Register the CPU request before the tag lookup: a 2-cycle hit.

Option 1 is in place since Stage 6: only a fill writes a tag; store hits, snoops and WriteBacks write the state alone. The numbers above are from before it. The rest is decided with the full-system numbers in Stage 8.

## Reset
Synchronous, active-high `rst`. Every line state goes to I, every LRU bit to 0, and the controller and bus to idle. The data array is not reset: block RAM cannot be, and an I line is never read.
