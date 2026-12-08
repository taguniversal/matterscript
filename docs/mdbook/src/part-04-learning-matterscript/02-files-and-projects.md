# Files and Projects

![Files](images/files.jpg)

# MatterScript Project Format

A MatterScript **project** is a self-contained design and deliverable unit built around **Invocation Language (`.ipl`)** network definitions, generated **VHDL**, a testbench vector file, optional generated **HTML + SVG** views, and a single-file **Fossil (`.fossil`)** repository. By keeping the executable network model, the generated hardware description, the testbench, and the visual diagram together in one portable container, a single example can be authored in a standard text editor, simulated against its testbench, flashed to real hardware, and archived or shared as one file.

The unit of a project is **one example, one tag, one fossil file.**

---

## 1. Core Project Layers

For a tag `TAG-XXX`, the project contains:

* **Invocation Language source (`TAG-XXX.ms.ipl` or `example-NN.ms.ipl`):** the canonical network definition, including any sub-definitions.
* **Testbench vector (`TAG-XXX.tb.vec` or `example-NN.tb.vec`):** the input/output rows the simulation and the runtime are both checked against.
* **Generated VHDL (`example-NN.ms.ipl.vhd`, `example-NN.tb.vhd`):** the emitted design unit and its testbench, produced by the compiler.
* **Generated HTML + SVG (`example-NN.html`, `example-NN.svg`):** an assembled view of the IPL source beside a rendered topology diagram, produced by the compiler.
* **Project scripts (`scripts/`):** the small, project-specific scripts that regenerate the VHDL, run the simulation, or flash the design — distinct from the compiler itself.
* **Provenance (`PROVENANCE.md`):** the compiler commit and tool versions that produced the checked-in artifacts.
* **Fossil archive (`TAG-XXX.fossil`):** the SQLite-backed repository holding the tag's history and its deliverable files.

There is no single "book fossil" holding every tag. Cross-tag browsing is done by iterating the archive directory.

---

## 2. How Sources, Artifacts, and Views Fit Together

1. **Author canonical text inputs.** The developer writes the `.ipl` source and the `.tb.vec` vector file.
2. **Generate artifacts.** The compiler validates the IPL, emits VHDL, emits SVG topology, and simulates the testbench against the vectors.
3. **Assemble the HTML view.** A small project script reads the `.ipl`, the `.vhd`, and the `.svg` and produces a single `.html` showing all three side by side.
4. **Archive the deliverables.** The source, the VHDL, the HTML/SVG, and the scripts are committed to `TAG-XXX.fossil` at milestone points.

The artifacts are **derived** from the source. They are committed at milestones so that the archive is a complete deliverable — a user can flash or simulate the tag without having the compiler — but they are never edited by hand.

---

## 3. Layout

Two distinct directories are involved, and they play different roles:

**Source directory** (inside the parent git repo):

```
MATTERSCRIPT_ROOT/
└── examples/docs/
    └── TAG-XXX/
        ├── example-NN.ms.ipl
        ├── example-NN.tb.vec
        └── (generated artifacts, gitignored)
```

**Archive directory** (gitignored from the parent repo, backed up separately):

```
MATTERSCRIPT_ROOT/
└── projects/
    └── TAG-XXX.fossil
```

The tag string `TAG-XXX` is the join key: it names the Linear issue, the source directory, and the archive file. Every artifact is addressable by tag.

Inside a `TAG-XXX.fossil` checkout, the structure is:

```
TAG-XXX.fossil  (checked out)
├── README.md                 # what this project is, how to use it
├── example-NN.ms.ipl         # source of truth
├── example-NN.tb.vec         # test vectors
├── vhdl/
│   ├── example-NN.vhd        # generated design
│   └── example-NN_tb.vhd     # generated testbench
├── docs/
│   ├── example-NN.html       # assembled view
│   └── example-NN.svg        # topology diagram
├── scripts/
│   ├── regenerate.sh         # rebuild artifacts (requires compiler)
│   ├── simulate.sh           # run GHDL against the checked-in VHDL
│   └── flash.sh              # flash to a specific board (project-specific)
└── PROVENANCE.md             # compiler commit, tool versions
```

---

## 4. The Archive as a Deliverable

A `TAG-XXX.fossil` archive serves two audiences:

**Developers** who modify the IPL. They check out the compiler (tier 1), edit the `.ipl`, and run `scripts/regenerate.sh` (tier 2), which invokes the compiler to rebuild the VHDL and the HTML/SVG. The archive is checked out, the compiler is on `$PATH`, the artifacts are regenerated, and the change is committed back to the archive.

**Users** who consume the artifacts. They run `scripts/flash.sh` or `scripts/simulate.sh` (tier 3), which invoke external tools — synthesis, GHDL, the programmer — against the VHDL that is already checked into the archive. They never need the compiler. They may never see the `.ipl` file.

Both audiences use the same archive. The difference is which scripts they run and which tools they install.

This is why per-tag archives make sense. A tier-3 user who wants to build a specific board cares about that board's tag, not the whole book, and certainly not the compiler. They fork or clone `TAG-XXX.fossil`, edit `scripts/flash.sh` for their board, and the design files stay untouched. Their fork is independent; their modifications never reach the source.

**PROVENANCE.md** records what produced the checked-in artifacts:

```
IPL source:       example-12.3.ms.ipl
Generated VHDL:   vhdl/example-12.3.vhd
Generated by:     matterscript commit abc1234 (2026-12-07)
Test status:      4/4 passed (example-12.3.tb.vec)
GHDL version:     4.1.0
```

That's the minimum needed to regenerate the artifacts deterministically later. The compiler binary is not vendored into the archive; the commit hash identifies which version of the compiler repo to check out.

---

## 5. Operational Gotchas and Best Practices

* **Commit artifacts at milestones, not every build.** Fossil is append-only — every committed revision is stored permanently in the SQLite database. A tag under active development will regenerate its VHDL and HTML dozens of times per day; committing each regeneration bloats the archive without adding anything a reader wants. Commit source continuously, commit generated artifacts when the tag is done.

* **Never hand-edit generated files.** `vhdl/*.vhd`, `docs/*.html`, and `docs/*.svg` are outputs. All edits go in the `.ipl` and `.tb.vec`, followed by a regenerate. If the output is wrong, fix the source or fix the compiler, not the artifact.

* **Fossil files live in `MATTERSCRIPT_ROOT/projects/`, outside the source tree.** The parent git repo tracks sources only. The `.fossil` files are backed up by whatever mechanism the developer already uses for backups (Dropbox, rclone, Time Machine, an external drive). There is no fossil server; a single developer with a single main machine doesn't need one, and Dropbox (or equivalent) provides the offsite copy.

* **Line endings.** Configure `.fossil-settings/crnl-glob` inside each archive to list `*.ipl`, `*.vec`, `*.vhd`, `*.md`, so CRLF/LF differences across Windows and WSL/Linux don't pollute diffs.

* **Escape special characters in IPL and SVG labels.** IPL syntax uses `<`, `>`, `&` (the port and direction markers). Any rendering to HTML or SVG must XML-escape them. The common failure is `<text>A<></text>` in an SVG label producing malformed markup; escape to `A&lt;&gt;` before writing.

* **Use relative or inlined assets for embedded docs.** When the assembled HTML is served from `fossil ui` at `/doc/trunk/docs/example-NN.html`, root-relative paths (`/assets/...`) won't resolve. Inline CSS and JS into the HTML, or use paths relative to the HTML file's location.

* **Regeneration requires the compiler; flashing does not.** The `scripts/regenerate.sh` script should check for the compiler on `$PATH` and fail with a clear message if it's missing. The `scripts/flash.sh` and `scripts/simulate.sh` scripts should not depend on the compiler at all — they operate on the checked-in VHDL. That's what keeps the archive useful to tier-3 users who don't have the compiler installed.
