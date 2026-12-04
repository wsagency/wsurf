<!-- SPDX-FileCopyrightText: 2026 WSurf Agency -->
<!-- SPDX-License-Identifier: BUSL-1.1 -->
# Tandem motion demos — Illustrated walkthroughs

These short silent walkthroughs for `wsurf.app/media/demos/` are **illustrated walkthroughs** rendered deterministically from native SwiftUI views (`ImageRenderer`) and encoded with `ffmpeg`. They are not screen recordings of live user sessions, private browsing data, or network sync sign-ins, and they do not represent or benchmark real iCloud sync latency.

## Deliverables (`wsurf.app/media/demos/` and `wsurf.app/media/`)

| Files | Feature | Duration | Dimensions / Aspect | Spec |
|---|---|---|---|---|
| `demos/hero.mp4`, `demos/hero.jpg` | Four-act flagship showcase: built-in themes (`WSurf Day`, `Nord Dark`, `Catppuccin`, `Rosé Pine`, `Dracula`), 6 Dock finishes, 3 Window Modes (`Standard`, `Minimal ⇧⌘M`, `Micro ⌥⇧⌘N`), Dual Engines (`WK` / `CR`) & `Free Memory` / `Sleep inactive tabs`, opt-in E2EE iCloud `Shared Space` sync & `Encrypted Vault` (host match + Touch ID), and Native MCP v2 `Agent Micro Window` (`Blind Vault Fill`) with instant `Take Over` | 16.0 s (60 fps) | 1280×800 (16:10) | H.264 High (`avc1`), `yuv420p`, BT.709, muted (`-an`), `+faststart` |
| `demos/spaces.mp4`, `demos/spaces.jpg` | Shared project Space across two Macs (`Studio MacBook` → `Desk Mac`), opening a tab on Mac A and delivering it to Mac B while each Mac keeps its own selection | 8.0 s (60 fps) | 1280×800 (16:10) | H.264 High (`avc1`), `yuv420p`, BT.709, muted (`-an`), `+faststart` |
| `demos/micro.mp4`, `demos/micro.jpg` | Moving a page out of a normal WSurf window into a compact Micro Window (`Move to Micro Window`), auto-hiding and revealing the Micro bar, and returning it (`Move Back to Main Window`) | 8.5 s (60 fps) | 1280×800 (16:10) | H.264 High (`avc1`), `yuv420p`, BT.709, muted (`-an`), `+faststart` |
| `og-wsurf.png` | Deterministic OpenGraph social preview card featuring the canonical Tandem mark, homepage headline, capability summary, and miniature WSurf + Agent Micro Window preview | Static still | 1200×630 | sRGB PNG (2× supersampled) |

## Fidelity and brand rules

- **Tandem Day identity:** ground `#F5F5F7`, surface `#FFFFFF`, sidebar `#EAEAEE`, ink `#1D1D1F`, muted `#636366`, lead accent `#3B1FD1`.
- **Mint reserved for assistant:** Tandem mint (`#14C79A` / `#2FE0B2`, Day text `#087258`) is strictly reserved for assistant / MCP activity (Act 4 `Agent Micro Window` and the canonical Tandem mark) and omitted from all human chrome, indicators, and sample pages.
- **Accurate WSurf UI & labels (checked against source):**
  - `ThemeCatalog.swift`: exact published sRGB palettes for `WSurf Day`, `Nord Dark`, `Catppuccin`, `Rosé Pine`, and `Dracula`.
  - `DockIcon.swift` & `wsurf.app/design-system/assets/Dock/`: all 6 Dock finishes (`Anodized`, `Steel`, `Copper`, `Light`, `Dark`, `Mono`).
  - `SidebarSpaceSwitcher.swift`: bottom space dots with `icloud.fill` badge and `"Shared Space — …"` naming.
  - `SidebarReveal.swift` & `SidebarRowInk.swift`: inverse dark fill on active rows, unseen-tab accent dot (`SidebarNewMark`), and two-swell accent reveal pulse (`SidebarRevealPulse`).
  - `MicroWindowBadge.swift`, `MicroBar.swift`, `MicroShell.swift`, `IslandBar.swift`, `MainMenu.swift`: Minimal floating bar (`⇧⌘M`), Micro Window (`⌥⇧⌘N`), `Float on Top` (`⌥⌘T`), `WK` / `CR` engine pill, `Sleep inactive tabs`, `Free Memory`, `AgentMicroControlBar` (`Take Over` / `Hand Back`), and `Blind Vault Fill`.
- **Synthetic neutral examples:** local-only placeholder domains (`*.fieldguide.example`, `*.meadow.example`) and synthetic accounts (`alex@fieldguide.example`) with zero real personal data or exposed credentials.

## Rebuild

All build intermediates stay inside `<repo>/build/motion-demos/` (gitignored):

```sh
# Rebuild all deliverables (hero, og, spaces, micro):
zsh branding/tandem/motion-demos/src/build_demos.sh

# Or rebuild a specific subset:
zsh branding/tandem/motion-demos/src/build_demos.sh hero og
```
