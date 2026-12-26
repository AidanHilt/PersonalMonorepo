# pf2monster statblock preview

A VS Code extension that shows a pf2monster creature or hazard JSON file as
the statblock PDF it describes, instead of the JSON text. Opening a
recognized file renders it with `pf2monster-render`, opens the PDF in an
external viewer and puts it where the JSON tab was; saving the JSON, or
changing it from pf2monster itself, re-renders the same PDF in place.

## Requirements

- `pf2monster` with `pf2monster-render`, which this Nix package depends on.
  Its store paths are baked into `nix-paths.json` beside the compiled
  extension; `pf2monsterPreview.rendererPath` and
  `pf2monsterPreview.editorPath` override them.
- [PDF Preview Next](https://marketplace.visualstudio.com/items?itemName=RicardoFrantz.pdf-preview-next),
  whose editor id is `pdf-preview-next.preview`. It owns the PDF tab, its
  live reload and text selection. Without it the extension reports the
  missing viewer and leaves the JSON tab open.

Both the renderer and the editor are spawned as programs with an argument
vector, never through a shell.

## Recognition

A file is a statblock when it parses as a JSON object that:

- has a non-empty `name`, an integer `level` and a string `type`;
- has at least one statistic (`ac`, `hp`, `fortitude`, `perception`,
  `stealth`, ...), each either a number, an object or text;
- has no `kind` or `format` key (homebrew adjustments, templates and road
  maps carry those), and
- reads as a hazard when its type is `hazard`, or as a creature when its
  type is one of the creature types the app offers, empty, `-`, or anything
  at all alongside the app's own `pf2monster` key.

Everything else — malformed JSON, arrays, other JSON files, files over 2 MiB
— is left in the text editor. Only `file` URIs in a trusted workspace are
considered: the extension declares `untrustedWorkspaces: false` and also
checks at run time.

## Refreshing

A save, or a change written by another program, is debounced
(`pf2monsterPreview.debounceMs`, 250 ms by default) and rendered one at a
time. A request that arrives while its file is rendering makes that result
stale: it is never written, and the newer request renders instead. Each PDF
is written to a temporary file and then renamed over the preview, so the
viewer reloads one path and a failed render leaves the previous PDF in
place. A missing renderer, a non-zero exit, a timeout and the homebrew
warnings the renderer prints are reported in the "pf2monster preview" output
channel; failures also raise a notification.

## The editor title submenu

A `pf2monster` submenu appears in the editor title while the active tab
holds a statblock, in either form:

- **The JSON file** — opened directly, opened by **Open JSON**, or left open
  because previewing it is suppressed — offers **Show statblock preview**,
  **Edit in pf2monster** and **Re-render statblock preview**.
- **The rendered PDF** the extension opened offers **Open JSON**, **Edit in
  pf2monster** and **Re-render statblock preview**.

The submenu follows the active tab and is re-checked after an edit, so a
JSON file that stops being a statblock loses it; nothing appears while
`pf2monsterPreview.enabled` is `false` or the workspace is untrusted. The
commands stay in the command palette either way.

**Show statblock preview** renders the file and replaces its tab with the
PDF, which is also what opening a recognized JSON file does on its own.
**Open JSON** opens the source in the preview's column and closes the
preview; the file stays in the text editor, and automatic previewing is
suppressed for it until **Show statblock preview** is used again. **Edit in
pf2monster** starts the packaged `pf2monster` with the source path as its
first argument. **Re-render statblock preview** renders again without
touching tabs, for a homebrew file that has since been fixed.

## Settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `pf2monsterPreview.enabled` | `true` | Replace recognized JSON with its preview. |
| `pf2monsterPreview.pdfViewType` | `pdf-preview-next.preview` | Editor id used to show the PDF. |
| `pf2monsterPreview.rendererPath` | `""` | `pf2monster-render`; empty uses the packaged binary, then `PATH`. |
| `pf2monsterPreview.editorPath` | `""` | `pf2monster`; empty uses the packaged binary, then `PATH`. |
| `pf2monsterPreview.debounceMs` | `250` | Delay before a save or on-disk change renders. |
| `pf2monsterPreview.renderTimeoutMs` | `60000` | Limit for one render. |

Previews live under the extension's workspace storage (`previews/<digest>-<name>/`),
beside a `source.json` recording the source path, so a restored preview tab
still knows its file. Each source keeps its own directory, so several files
can be previewed at once.

## Status

Dogfooded on macOS; the renderer needs a logged-in desktop session there
because it is a windowless Qt program. On a headless Linux host the
extension sets `QT_QPA_PLATFORM=offscreen` for the renderer when no
`DISPLAY` or `WAYLAND_DISPLAY` is set, but Linux has not been exercised:
native Linux verification is deferred.

## Development

```
nix build .#pf2monster-vscode-preview -L   # compile, type-check, run the tests
node --test out/test/*.test.js             # after `tsc -p tsconfig.json`
```

The tests cover recognition and the statblock context the menus test
(`src/test/detect.test.ts`), preview paths (`src/test/preview-paths.test.ts`),
and the debounce/serialization/staleness state machine
(`src/test/lifecycle.test.ts`); they need no editor and no display. The
editor wiring itself is exercised by dogfooding only.
