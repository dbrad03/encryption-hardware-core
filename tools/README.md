# rtl-viz: interactive block diagram of the AEAD core

A small React app that draws the XChaCha20-Poly1305 design as a nested block
diagram. It shows modules inside their parents, ports on each instance, and
the main datapath, key-setup and tag-check connections between them.

Built with [React Flow](https://reactflow.dev/) (`@xyflow/react`) for
rendering and [ELK](https://eclipse.dev/elk/) (`elkjs`) for layered
auto-layout.

## Run it

```sh
cd tools
npm install
npm run dev        # http://localhost:5173
npm run build      # type-check + production build into dist/
```

Requires Node 18+.

## What it shows

- **Hierarchy:** `xchacha20_poly1305_axil` (TOP) → `u_core` → `u_hchacha`,
  `u_ks`, `u_xor`, `u_poly`, `u_tc`. Both `u_hchacha` and `u_ks` wrap a
  `chacha20_core` instance. Use the `+` / `−` buttons to expand or collapse an
  instance. The layout reflows each time.
- **Ports:** collapsed instances list their inputs on the left and outputs on
  the right, with bit widths for buses.
- **Connections:** three paths. The encrypt datapath runs keystream → XOR →
  the ciphertext tee that feeds both `m_axis` and Poly1305. The key-setup path
  runs key/nonce → HChaCha20 → subkey. The decrypt auth path runs
  computed vs. received tag → `auth_ok`. Buses are drawn thicker than
  single-bit signals.
- **Export SVG:** a minimal export of the current viewport. Nodes are HTML,
  not SVG, so the exported file may not show everything you see on screen.

## Where the data comes from

| What | Source |
|---|---|
| Module hierarchy, port names and widths | `../design_graph.json` (repo root) |
| Edges between instances | Hand-written in `src/schema-adapter.ts` (`addEdge(...)` calls) |

`design_graph.json` was hand-extracted from `hdl/*.sv`. Nothing regenerates
it, so if you change ports or instances in the RTL, update the JSON by hand.
If you add or rename connections, also update the `addEdge` calls.
`design_graph.json` lists each instance's port-to-net connections
(`modules.*.instances[].connections`) and has a `highlights` section, but the
viewer doesn't read either one yet.

## Files

| File | Role |
|---|---|
| `src/schema-adapter.ts` | JSON → React Flow nodes; the edge list |
| `src/layout.ts` | ELK layered layout over the visible nodes |
| `src/ModuleNode.tsx` | Custom node: header, expand toggle, port handles |
| `src/App.tsx` | Visibility, expand/collapse, re-layout, SVG export |

## Possible next steps

- Build edges from `modules.*.instances[].connections` instead of hard-coding them.
- Generate `design_graph.json` from the RTL (slang, Verible or Yosys `write_json`) rather than by hand.
- Draw each AXI-Stream bus as one edge you can expand into its signals, as the JSON's `highlights` section suggests.
