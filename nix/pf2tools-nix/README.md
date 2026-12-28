# PF2 tools — Nix packaging and portability audit

Audit date: 2026-12-25. This is independent packaging of Vorthas's GPL-3.0-or-later applications, not the original pf2.tools frontend.

## Build status

| Target | Source audit | Patch applicability | Nix evaluation/build | GUI |
| --- | --- | --- | --- | --- |
| pf2scribe / x86_64-linux | done | checked | untested | untested |
| pf2monster / x86_64-linux | done | checked | untested | untested |
| pf2scribe / aarch64-darwin | done | checked | untested | untested |
| pf2monster / aarch64-darwin | done | checked | untested | untested |

The execution environment is x86_64 Linux and lacks Nix, CMake, and Qt 6 development libraries. No build, test, or Nix evaluation was performed. Patches were dry-run using GNU patch against the complete downloaded source archives. The source archives' embedded Git SHA comments confirmed the exact pins below. The recursive SHA-256 hashes in package.nix were calculated from the extracted trees using the NAR serialization format, but have **not** been verified using Nix's fetcher. No flake.lock could be generated here.

## Source revisions

- [pf2scribe b298c311](https://github.com/Vorthas/pf2scribe/tree/b298c31129a9140f90ecce049cb6d401aa88f331)
- [pf2monster 090a5055](https://github.com/Vorthas/pf2monster/tree/090a50555f5c269f922b102077d9cafbbc8ae277)

Both declare project version 0.1.0 with no tags in the inspected repository. Package versions include the upstream commit date.

## Findings

| Area | Source evidence | Assessment / change |
| --- | --- | --- |
| CMake | Both root CMakeLists.txt require 3.21, C++20, Qt6 Widgets >= 6.4; optional Fontconfig; AUTOMOC and Qt resources | Portable build graph; current Qt6 from nixpkgs should satisfy it. No forced compiler/architecture. |
| Installation | Both CMakeLists.txt omit install rules; install.sh moves the binary to ~/bin/pf2tools | Concrete packaging blocker: Nix's CMake install phase has no install target. Each install patch adds target-specific MACOSX_BUNDLE configuration and install rules. |
| Desktop integration | packaging/*.desktop, *.svg and *.png are Linux-style assets; no macOS bundle | Linux desktop entry and SVG installed. Darwin .app made by CMake with a bundle ID and version, plus a CLI symlink. macOS bundle intentionally has the default icon; no signing, notarization, DMG, or Finder document-type registration. Nix store required. |
| Qt plugins | Both src/main.cpp use QApplication; src/Rendering/ImageCache.cpp uses QImageReader | Qt runtime must be wrapped for plugins (Cocoa on macOS; XCB/Wayland on Linux). qtsvg and Linux qtwayland included for extra image/platform support. Explicit wrapQtApp avoids relying on automatic bundle discovery. |
| Native OS APIs | Full-tree source scan of includes, platform conditionals, absolute paths and system/process APIs | No direct Linux-only system calls, X11 headers, Windows APIs, Objective-C, or x86-specific instructions were found. MainWindow, Qt file APIs, Qt threads, QSettings, QPainter and the PDF paths are Qt-based. This is not a compiler/linker proof. |
| C++20 | Monster src/Model/ScribeExport.cpp has two std::ranges::stable_sort calls | Potential compatibility issue with older Apple/libc++ implementations and Qt iterator constraints. Conservative two-call patch to iterator-form std::stable_sort, preserving comparator and stability; not a reproduced compiler failure. |
| Fontconfig | Both src/Rendering/Fonts.cpp hideBrokenInstalledFonts() is conditional on SCRIBE_HAVE_FONTCONFIG; both use QFontDatabase::addApplicationFontFromData for embedded/local fonts | Enable Fontconfig on Linux; disable optional detection on Darwin using CMAKE_DISABLE_FIND_PACKAGE_Fontconfig. CoreText/system fonts and font resources remain available, but automatic installed-font metadata correction is lost on Darwin. |
| Fonts | Both fonts/free contain EB Garamond Regular, Open Sans Regular/Italic/Bold/BoldItalic, Audiowide Regular and SIL OFL texts | Those six font files are embedded by default. Install their license files. Fira Sans, Fira Sans Extra Condensed, commercial fonts and Pathfinder-Icons are not included. Install desired licensed fonts via Font Book / normal NixOS font configuration. Rendering may differ by OS. |
| Preferences | Both src/main.cpp set Qt application/organization names; Scribe src/SettingsMigration.cpp uses QSettings. Monster src/Model/Homebrew.cpp chooses QStandardPaths::GenericDataLocation | Expected macOS preferences in ~/Library/Preferences and homebrew under ~/Library/Application Support/pf2monster/homebrew (not Linux ~/.config and ~/.local/share). No hardcoded Linux production data path. Confirm actual location after launch. |
| Appearance | Both src/Appearance.cpp default to Fusion; check whether Kvantum is installed | Kvantum is optional; leave it out. Qt Fusion remains usable on macOS; not fully macOS-native styling. |
| Keyboard | Scribe src/VimEngine/VimEngine.cpp keyToken reads Qt::ControlModifier; MainWindow.cpp mixes StandardKey and Ctrl sequences | Qt maps ControlModifier to physical Command on macOS; ordinary shortcuts generally become Cmd, but Vim Ctrl-R/Ctrl-V or Ctrl-[ may be wrong for users expecting physical Control. No change made because the native menu/shortcut routing needs a real Mac smoke test. |
| File picker | Both src/Widgets/FavoritesFileDialog.cpp set DontUseNativeDialog | Works through Qt Widgets by design; not Finder's native file dialog. |
| Scribe external tools | src/MainWindow.cpp finds gs via QStandardPaths and launches it with QProcess | Ghostscript is bundled as a PATH dependency by default, including Finder launches. Optional ImageMagick is for tools/scripts/resize_image.sh, not required by the app; not packaged. |
| Monster data | CMake qt_add_resources embeds rules, credits and documentation | Self-contained statblock rules; no Python tools or downloading upstream rules at runtime required for ordinary operation. Keep LICENSE-ORC alongside GPL and font notices. |
| Tests | Both tests/CMakeLists.txt find Qt6 Test; many sub-suite CMakeLists use offscreen and per-suite XDG variables; several PDF tests call Poppler tools. | Optional Linux tests with disposable HOME, per-suite upstream settings, Poppler and offscreen Qt. Run serially. Darwin QSettings/CoreFoundation and QStandardPaths do not honor the same XDG isolation: test enablement is intentionally restricted to Linux pending a per-suite macOS isolation fix. |

## Usage

Extract the archive, then from this folder:

    nix flake lock
    nix build .#pf2scribe -L
    ./result/bin/pf2scribe
    nix build .#pf2monster -L
    ./result/bin/pf2monster

Select native system automatically via the current host. On macOS you can also run:

    open ./result/Applications/pf2monster.app

For both packages on a Mac:

    nix build .#packages.aarch64-darwin.pf2scribe -o result-scribe -L
    nix build .#packages.aarch64-darwin.pf2monster -o result-monster -L
    open ./result-scribe/Applications/pf2scribe.app
    open ./result-monster/Applications/pf2monster.app

On Linux, substitute x86_64-linux for aarch64-darwin. Cross-system builds require a compatible remote builder; testing requires each native host. The output .app is a Nix-dependent bundle, not a redistributable standalone app.

### Existing monorepo

The overlay imports the shared derivation; copy package.nix, overlay.nix and patches/ into the desired location. Add (import ./path/to/overlay.nix) to your overlay list, then use pkgs.pf2scribe and pkgs.pf2monster in environment.systemPackages on NixOS or nix-darwin. Use your existing nixpkgs pin; keep the test flake optional.

Ghostscript is optional:

    pkgs.pf2scribe.override { withGhostscript = false; }

Linux tests are opt-in with:

    nix flake check -L

or use pkgs.pf2monster.override { enableTests = true; }. Darwin flake checks only build the applications.

`nix flake check` also runs this flake's own lint (`statix` over the flake's Nix sources) and its `agent-validate` aggregate, which builds every package without the opt-in test phase; that aggregate is what the agent tooling builds when it validates a change below this directory.

If either source hash disagrees, check the commit before accepting Nix's reported actual hash. Verify using:

    nix store prefetch-file --unpack https://github.com/Vorthas/pf2scribe/archive/b298c31129a9140f90ecce049cb6d401aa88f331.tar.gz
    nix store prefetch-file --unpack https://github.com/Vorthas/pf2monster/archive/090a50555f5c269f922b102077d9cafbbc8ae277.tar.gz

## Noninteractive statblock PDF

pf2monster also installs `pf2monster-render`, added by a source patch
(`patches/pf2monster-render.patch`: `tools/pf2monster-render.cpp` plus one
target in the upstream CMakeLists.txt):

    pf2monster-render <creature or hazard.json> <output.pdf>

It writes one creature or hazard's statblock to a PDF page of the
statblock's own size, without a window: what File -> Export PDF
(Statblock Size) writes. Every input is the app's own:

- the catalogue from `monster::loadCatalogue()`, so homebrew adjustments,
  templates, road maps, domains and traits from the switched-on homebrew
  folders take part;
- `monster::syncGeneratedSpecials()`, the abilities an adjustment adds and
  where they go, which opening a file in the app fills in. It changes the
  in-memory copy only: the input file is read, never rewritten;
- the application identity (`pf2monster`/`pf2monster`), so the settings read
  are the app's own: `view/compactSpacing` and
  `view/proficiencyWithoutLevel`: View -> Compact Line Spacing and
  Creature or Hazard -> Proficiency without Level as last set in the GUI,
  with the app's default (off) when never set;
- the embedded fonts, and `monster::StatblockExport::writePdf()` with
  `PdfPage::Statblock` on the calling thread, as the app exports it. The
  PDF's creator field is the app's display name.

Exit status and streams: `0` the PDF was written; `1` the file couldn't be
read or the PDF written (message on stderr, nothing else written); `2` wrong
arguments. Homebrew files that failed to load are listed on stderr, one line
each starting `homebrew: ` with the file, line and message, and do not fail
the run: the statblock is written without the entries they would have added.

Limitations:

- One creature or hazard per run. No batch mode over a collection folder,
  and no PNG, Scribe markdown, Obsidian markdown or A4-page output.
- The two options come from the saved settings only; there are no per-run
  flags, so changing them means changing them in the app first.
- It is a Qt GUI application without a window, so the platform plugin still
  has to start: on a headless Linux host run it with
  `QT_QPA_PLATFORM=offscreen` (as the package's test phase does), and on
  macOS the Cocoa plugin needs a logged-in desktop session, not an ssh
  login.
- Rendering parity is the same Qt, fonts and rules data the GUI uses, not a
  pixel-identity guarantee across hosts; treat macOS/Linux output and font
  availability the way the GUI's exports are treated.
- No automated test is added: the upstream suites drive the widgets and
  several PDF tests shell out to Poppler, and any Nix-time check would run
  where no display or GUI session exists. The native checks below cover it.

## VS Code statblock preview

`pkgs.pf2monster-vscode-preview` (source in `vscode-extension/`) is a VS
Code extension that shows a recognized pf2monster creature or hazard JSON
file as the statblock PDF `pf2monster-render` writes, replaces the JSON tab
with it, and re-renders that same PDF when the file is saved or changed by
pf2monster. It spawns both programs directly, never through a shell, and
only for `file` URIs in a trusted workspace.

    nix build .#pf2monster-vscode-preview -L

Its types are the only build-time dependency (`@types/vscode`,
`@types/node`, both pinned tarballs in `vscode-extension/default.nix`), so
the package fetches from the npm registry: nothing is installed with npm and
there is no lockfile. It runs its own node tests in `checkPhase`, so building
it — including through the aggregate above — type-checks and tests the
source.

It needs a PDF viewer extension it can hand the file to. [PDF Preview
Next](https://marketplace.visualstudio.com/items?itemName=RicardoFrantz.pdf-preview-next)
provides the editor id `pdf-preview-next.preview` the extension asks for
(`pf2monsterPreview.pdfViewType` changes it). nixpkgs' `vscode-marketplace`
set does not carry it, so a home-manager `programs.vscode` list adds both by
hand:

    programs.vscode.profiles.default.extensions = [
      pkgs.pf2monster-vscode-preview
    ] ++ (pkgs.vscode-utils.extensionsFromVscodeMarketplace [
      {
        name = "pdf-preview-next";
        publisher = "RicardoFrantz";
        version = "<marketplace version>";
        sha256 = "<nix-prefetch-url of the vsix>";
      }
    ]);

Without that viewer the extension reports the missing editor and leaves the
JSON tab open; without a renderer or the `pf2monster` binary it reports the
missing program.

Status: built and tested by this flake on aarch64-darwin, and dogfooded on
macOS — the renderer is a windowless Qt program, so it needs a logged-in
desktop session there. The extension sets `QT_QPA_PLATFORM=offscreen` on a
headless Linux host but has not been exercised on Linux; native Linux
verification is deferred. `vscode-extension/README.md` documents the
recognition rules, the refresh behaviour and the editor-title submenu.

## Acceptance checks before claiming support

1. Build both packages on x86_64-linux and aarch64-darwin, using the same nixpkgs lock. Run Linux tests; investigate failures before skipping any.
2. On the Mac confirm architecture using file on the app binary behind the Qt wrapper, and open the .app from Finder and via the CLI. Confirm the Qt Cocoa plugin loads without setting environment variables manually.
3. Open and save a sample Scribe markdown document and a Monster JSON document. Verify settings survive restart; verify Monster homebrew folder creation and loading.
4. Verify native save/quit menus, keyboard commands, favorites/file picker, clipboard, Scribe Vim physical Ctrl versus Cmd, and Retina preview scaling.
5. Render a PDF in both tools and PNG plus Scribe markdown in Monster; check glyphs, typography, image import, whitespace, bookmark outlines, and Ghostscript shrink in Scribe. Cross-platform output need not be pixel-identical.
6. Install any legally acquired missing fonts through Font Book and verify that their families and action glyphs are actually selected. Never redistribute personal/commercial fonts.
7. For Darwin test execution: use per-test disposable user settings and data roots (explicitly set QSettings format/location and QStandardPaths test mode or test-specific injection), then confirm neither the real user's Preferences nor Application Support gets modified before enabling CTest in the package.
8. For pf2monster-render, on each native host: render a sample creature and a sample hazard and compare against the GUI's File -> Export PDF (Statblock Size) (page size, glyphs, images and spacing should match; PDF metadata may differ); flip View -> Compact Line Spacing and Creature or Hazard -> Proficiency without Level in the GUI and confirm the next run follows; render a file with an applied homebrew adjustment; confirm the input file is byte-identical afterwards; confirm a missing or invalid file exits 1 with a message and leaves no PDF; and on a headless Linux host confirm it works under `QT_QPA_PLATFORM=offscreen`.

## References

- [Qt keyboard modifiers](https://doc.qt.io/qt-6/qt.html#KeyboardModifier-enum)
- [Nixpkgs Qt packaging](https://nixos.org/manual/nixpkgs/stable/#sec-language-qt)
- [Scribe CMakeLists.txt](https://github.com/Vorthas/pf2scribe/blob/b298c31129a9140f90ecce049cb6d401aa88f331/CMakeLists.txt)
- [Monster CMakeLists.txt](https://github.com/Vorthas/pf2monster/blob/090a50555f5c269f922b102077d9cafbbc8ae277/CMakeLists.txt)
- [Monster ScribeExport.cpp](https://github.com/Vorthas/pf2monster/blob/090a50555f5c269f922b102077d9cafbbc8ae277/src/Model/ScribeExport.cpp)
- [Scribe VimEngine.cpp](https://github.com/Vorthas/pf2scribe/blob/b298c31129a9140f90ecce049cb6d401aa88f331/src/VimEngine/VimEngine.cpp)
