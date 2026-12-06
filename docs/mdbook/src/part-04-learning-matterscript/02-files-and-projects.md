# Files and Projects

![Files](images/files.jpg)

# MatterScript Project Format

A MatterScript project is a self-contained design and documentation unit built around **Invocation Language (`.ipl`)** network definitions, **Markdown (`.md`)** documentation, synchronized **HTML + SVG** visual artifacts, and a single-file **Fossil (`.fossil`)** repository. By keeping executable network models, architectural prose, and visual diagrams together in one portable container, a project can be authored in standard text editors, inspected in any browser, and archived or shared as a single file.

---

## 1. Core Project Layers

* **Invocation Language Sources (`.ipl`):** The canonical source files defining networks, hierarchical sub-definitions, ports, and token propagation topology.
* **Markdown Narrative (`.md`):** Human-readable specifications, design notes, and usage guides that reference `.ipl` files and named definitions rather than duplicating static code snippets.
* **Synchronized HTML + SVG Views (`.html`, `.svg`):** Assembled project documentation and design views where each IPL definition is positioned directly beside its generated SVG topology diagram, preserving exact spatial layout and supporting interactive inspection.
* **Fossil Project Container (`.fossil`):** A single SQLite-backed repository wrapping the entire project—`.ipl` sources, `.md` chapters, visual artifacts, revision history, wiki pages, and issue tickets—with built-in local web viewing via `fossil ui`.

---

## 2. How IPL, Markdown, and HTML/SVG Fit Together

1. **Author Canonical Text Inputs:** Developers write network designs in `.ipl` files and narrative documentation in `.md` files using lightweight anchors that point to specific `.ipl` files or definitions.
2. **Generate Visual Artifacts:** Project build tasks validate the `.ipl` networks and emit corresponding `.svg` diagrams tagged with element and source-line metadata.
3. **Assemble Unified HTML Output:** The project's documentation build resolves the Markdown anchors and pairs each IPL block with its SVG diagram inside structured HTML containers, keeping prose, source code, and visual topology synchronized whenever the project changes.

---

## 3. Suggested MatterScript Project Structure

```text
my-matterscript-project/
├── .fossil-settings/
│   ├── ignore-glob                  # Excludes temporary build caches and scratch outputs
│   └── crnl-glob                    # Prevents line-ending churn across operating systems
├── src/                             # Canonical Invocation Language (.ipl) network definitions
│   ├── top.ipl
│   └── blocks/
│       ├── fulladd.ipl
│       └── router.ipl
├── tests/                           # IPL testbench networks and input stimulus vectors
│   └── fulladd_tb.ipl
├── docs/                            # Project narrative, styling, and assembled HTML+SVG views
│   ├── chapters/
│   │   ├── 01_architecture.md
│   │   └── 02_interfaces.md
│   ├── assets/
│   │   ├── project.css
│   │   └── viewer.js
│   └── out/                         # Assembled HTML + SVG project documentation
│       └── index.html
└── my-matterscript-project.fossil   # Single-file Fossil archive encapsulating the project

```

---

## 4. Operational Gotchas and Best Practices

* **Prevent Append-Only `.fossil` Bloat:** Fossil stores every committed file revision permanently inside its SQLite database without history rewriting (`rebase` or `amend`). Committing large regenerated HTML/SVG bundles on every minor edit will steadily grow the `.fossil` file. Keep `docs/out/` ignored during active drafting and commit compiled HTML/SVG snapshots only at tagged milestones or releases.
* **Never Hand-Edit Assembled HTML:** Treat `docs/out/*.html` strictly as generated build output. Make all edits in `src/*.ipl` or `docs/chapters/*.md` and rebuild so manual changes are never overwritten.
* **Line Endings and File Locks Across Environments:** When editing a project across Windows and WSL/Linux, store the `.fossil` database and working checkouts on the native Linux filesystem to avoid SQLite lock contention, and configure `.fossil-settings/crnl-glob` so `CRLF`/`LF` differences do not pollute diffs.
* **Escape Special Characters in Inline IPL and SVG Labels:** IPL operators and signal names containing `<`, `>`, `&`, or quotes must be XML/HTML-escaped when rendered into HTML code blocks or SVG `<text>` elements so browsers do not break layout or truncate diagrams.
* **Use Relative or Inlined Assets for Fossil Embedded Docs:** When serving project documentation directly from Fossil (`/doc/trunk/docs/out/index.html`), avoid root-relative paths like `/assets/...`; inline CSS/JS into the generated HTML or use strict relative paths (`../assets/...`) so views render cleanly both offline and inside `fossil ui`.