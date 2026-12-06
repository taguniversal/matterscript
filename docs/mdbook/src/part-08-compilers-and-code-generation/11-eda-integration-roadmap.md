# EDA Integration Roadmap

## Purpose & Strategic Approach

While **IPL** (and its Zig-based compiler/runtime) is actively maturing its core semantics, visual SVG output, and HTML/VS Code interactive preview workflow, commercial and open-source Electronic Design Automation (EDA) integration should remain **decoupled from the critical path**.

However, enterprise hardware and digital-circuit engineering teams rarely adopt standalone tools in isolation. When IPL is ready for production evaluation, teams will expect clean handoffs into existing simulation, synthesis, equivalence checking, and physical implementation pipelines (e.g., Synopsys, Cadence, Siemens EDA, and open-source flows like Yosys/Verilator).

**Guiding Principle:** Keep the core IPL parser, semantic analyzer, and internal representation (IR) self-contained, while structuring IR metadata so thin, deterministic EDA exporters can be layered on top later without architectural rewrites.

---

## Phase 1: Foundational IR Guardrails (Current Priority)

Before writing any EDA-specific exporters, enforce the following structural invariants inside the IPL compiler and IR:

1. **Deterministic Hierarchical Naming**
   * Ensure every module, block, instance, net, and register has a stable, predictable hierarchical path that survives incremental edits and recompilation.
   * Unstable or auto-incremented names break downstream timing constraints (SDC), waveform viewers, and formal equivalence scripts.
2. **Explicit Bus & Vector Bit-Ordering**
   * Standardize bit-indexing conventions (e.g., MSB-to-LSB `[N-1:0]` vs. LSB-to-MSB `[0:N-1]`) across the IR and preserve bit-width metadata cleanly.
3. **Clear Clock, Reset & Domain Boundaries**
   * Represent clock signals, reset polarity/synchronicity, and domain crossings explicitly in the IR rather than treating them as generic control wires.
4. **Bidirectional Source Traceability (Spans & IDs)**
   * Maintain stable source spans and node IDs linking IPL text $\leftrightarrow$ IR nodes $\leftrightarrow$ SVG diagram elements. These same anchors will later map generated RTL lines, netlist instances, and waveform signals back to the original IPL source.

---

## Phase 2: Front-End HDL & Verification Handoff

Once core language semantics stabilize, prioritize **behavioral and cycle-accurate verification** so hardware engineers can inspect and simulate IPL designs using familiar tools:

| Target Domain | Standard Formats | Integration Role |
| :--- | :--- | :--- |
| **RTL / HDL Export** | **SystemVerilog** (`.sv`), **Verilog** (`.v`), **VHDL** (`.vhd`) | Primary interchange format for RTL synthesis, linting, and third-party simulation. Generated HDL should remain human-readable with comments/attributes referencing IPL source IDs. |
| **Waveform & Trace Output** | **VCD** (Value Change Dump), **FSDB** | Enables engineers to debug signal transitions over time in tools like GTKWave, Verdi, or ModelSim/Questa. |
| **Testbench & Assertions** | SystemVerilog Assertions (**SVA**) | Allows IPL behavioral invariants and test vectors to carry over into standard verification environments. |

---

## Phase 3: Synthesis, Constraints & IP Packaging

To move designs from functional simulation into FPGA or ASIC synthesis flows, support structural metadata and constraint handoffs:

* **Timing & Clock Constraints — SDC (Synopsys Design Constraints):**
  * Export clock definitions, I/O delays, false paths, and multicycle exceptions derived from IPL timing/spatial semantics.
* **Power Intent — UPF / CPF:**
  * Support power-domain boundaries, isolation, and retention rules when targeting low-power ASIC flows.
* **Subsystem & SoC Packaging — IP-XACT (IEEE 1685):**
  * Generate XML metadata describing bus interfaces, register maps, and port definitions so IPL-generated blocks can be dropped cleanly into larger SoC assembly tools.

---

## Phase 4: Netlists & Physical / Layout Boundaries

For downstream FPGA place-and-route or ASIC physical implementation, define clean adapter boundaries without embedding PDK/vendor specifics into the core compiler:

* **Structural Netlists:**
  * **Structural Verilog** and **EDIF** (`.edf`) for FPGA toolchains (e.g., Vivado, Quartus, Radiant).
  * **SPICE / CDL** for transistor/circuit-level simulation and Layout Versus Schematic (LVS) checks.
* **Cell Timing & Physical Exchange (Reference Awareness):**
  * **Liberty** (`.lib`) for standard-cell timing/power characterization.
  * **LEF / DEF** for physical floorplanning, pin placement, and routing handoffs.
* **Mask & Sign-Off Boundaries:**
  * **GDSII** (`.gds`) and **OASIS** sit strictly downstream of physical place-and-route tools; IPL only needs to preserve clean hierarchy and naming so sign-off reports remain traceable.

---

## Verification & Sign-Off Readiness Checklist

When engaging enterprise EDA teams, ensure the exporter layer supports:

* [ ] **Logical Equivalence Checking (LEC):** Generated RTL/netlists can be formally verified against reference models.
* [ ] **Clock Domain Crossing (CDC) Analysis:** Asynchronous boundaries are explicitly isolated and annotatable.
* [ ] **Static Timing Analysis (STA):** Generated hierarchy and net names map 1:1 to emitted SDC constraint files.
* [ ] **Zero Core Coupling:** Removing or disabling an EDA exporter requires zero changes to the IPL parser, type checker, or SVG/HTML preview pipeline.