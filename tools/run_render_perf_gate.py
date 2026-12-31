#!/usr/bin/env python3
"""Run deterministic Anvil render benchmarks on an isolated Windows desktop.

The benchmark process receives its own app tree, USERDIR, work directory, and
hidden Win32 desktop. It never kills, focuses, moves, or captures the user's
interactive Anvil window.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import statistics
import subprocess
import sys
import time
from typing import Any, Iterable

try:
    import msvcrt
except ImportError:  # Unit-testable metric/specimen helpers on non-Windows hosts.
    msvcrt = None  # type: ignore[assignment]

try:
    from PIL import Image, ImageChops
except ImportError:  # The non-visual harness remains usable without Pillow.
    Image = None  # type: ignore[assignment]

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
from tools import perf_diagnostics, perf_workloads

BUILD = ROOT / "build-windows-x86_64"
RESULTS_ROOT = ROOT / "tools" / "perf-results" / "render-gate"
BASELINE_PATH = ROOT / "tools" / "baselines" / "render_perf_windows.json"
GOLDEN_ROOT = ROOT / "tools" / "baselines" / "render"
EDITOR_BASELINE_ROOT = RESULTS_ROOT / "editor-baseline"
DIFF_BASELINE_ROOT = RESULTS_ROOT / "diff-baseline"
HIDDEN_LAUNCHER = ROOT / "tools" / "run_anvil_hidden_desktop.ps1"
IMAGE_COMPARATOR = ROOT / "tools" / "compare_anvil_screenshot.ps1"
# Each gate and scenario run writes a folder named for its start time. Old runs are deleted, but these stay: the
# newest KEEP_RUNS runs, every run from the last KEEP_RUN_DAYS days, and each run that a saved baseline names.
RUN_NAME = re.compile(r"(\d{8})[-_](\d{6})(?:_\d+)?$")
KEEP_RUNS = 20
KEEP_RUN_DAYS = 14
MARKDOWN_LONG_LINK_PAYLOAD_REPETITIONS = 4950

SCENARIOS: dict[str, dict[str, Any]] = {
    "wrapped-document-steady": {
        "start_line": 1700,
        "window_width": 1400,
        "window_height": 1400,
        "visual": True,
        "paced": True,
    },
    "wrapped-document-scroll": {
        "start_line": 1200,
        "scroll_lines": 1,
        "window_width": 1400,
        "window_height": 1400,
        "visual": True,
        "paced": True,
    },
    "tab-heavy-titlebar": {
        "start_line": 1700,
        "tab_count": 40,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": True,
    },
    "caret-repeat": {
        "start_line": 1200,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": True,
    },
    "filetree-edit-repeat": {
        "start_line": 1,
        "visible_rows": 425,
        "collapsed_children": 1800,
        "window_width": 1400,
        "window_height": 900,
        "visual": False,
        "paced": True,
    },
    "markdown-long-link-caret-repeat": {
        "fixture": "markdown-long-link",
        "payload_repetitions": MARKDOWN_LONG_LINK_PAYLOAD_REPETITIONS,
        "start_line": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": False,
    },
    "renderer-primitives": {
        "start_line": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": False,
    },
    "font-raster-correctness": {
        "start_line": 1,
        "window_width": 1400,
        "window_height": 1400,
        "visual": True,
        "paced": False,
        # This limit is a continuity limit. It does not lock one theme color.
        "seam_channel_threshold": 12,
        "directwrite_reference": {
            "source": "recorded Edge comparison; not repeated by this gate",
            "continuous_at_ppem": [15, 16, 18, 24],
        },
    },
}

STANDARD_SCENARIOS = tuple(SCENARIOS)
LEGACY_MEASURE_FRAMES = 600
LEGACY_WARMUP_FRAMES = 180

# Use this focused scene explicitly until it has a full-suite baseline.
SCENARIOS["image-viewer"] = {
    "start_line": 1,
    "window_width": 1400,
    "window_height": 900,
    "visual": True,
    "paced": False,
}
SCENARIOS["image-filtering"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["image-overlay"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["image-zoom"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["context-menu"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["project-paths-dialog"] = dict(SCENARIOS["image-viewer"])
# The port and discovery file name change per process. Use with --report-only.
SCENARIOS["mcp-server-dialog"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["databases-dialog"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["tabular-data-preview"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-results"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-results-edit"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-results-drag"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-symbols"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-files"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-table-design"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["sql-table-design-foreign"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["databases-dialog-empty"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["databases-dialog-windows"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["databases-dialog-light"] = dict(SCENARIOS["image-viewer"], theme="light")
SCENARIOS["file-types-dialog"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["machines-dialog"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["machines-dialog-others"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["machines-dialog-invites"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["update-dialog"] = dict(SCENARIOS["image-viewer"])
# The UI Gallery's pages. Some pages also show in the other themes.
for _page in ("buttons", "inputs", "choices", "pickers", "lists", "status", "layout", "look"):
    SCENARIOS["ui-gallery-" + _page] = dict(SCENARIOS["image-viewer"])
SCENARIOS["ui-gallery-layout-end"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["ui-gallery-status-end"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["ui-gallery-pickers-open"] = dict(SCENARIOS["image-viewer"])
for _page in ("buttons", "choices", "pickers", "status"):
    for _theme in ("light", "light2", "dark3"):
        SCENARIOS["ui-gallery-%s-%s" % (_page, _theme)] = dict(SCENARIOS["image-viewer"], theme=_theme)
SCENARIOS["keyboard-map"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["external-agent-view"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["project-chat"] = dict(SCENARIOS["external-agent-view"])
for _name in ("pi-conversation", "pi-conversation-working", "pi-conversation-commands", "pi-conversation-usage", "pi-conversation-edit",
              "pi-conversation-agents", "pi-conversation-agents-aside"):
    SCENARIOS[_name] = dict(SCENARIOS["image-viewer"])
    SCENARIOS[_name + "-light"] = dict(SCENARIOS["image-viewer"], theme="light")
SCENARIOS["pi-conversation-agents-aside-narrow"] = dict(SCENARIOS["image-viewer"], window_width=800)
SCENARIOS["project-launcher"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["project-launcher-light"] = dict(SCENARIOS["image-viewer"], theme="light")
SCENARIOS["project-launcher-narrow"] = dict(SCENARIOS["image-viewer"], window_width=600)
SCENARIOS["project-launcher-end"] = dict(SCENARIOS["image-viewer"], window_width=600, window_height=500)
SCENARIOS["terminal-images"] = dict(SCENARIOS["image-viewer"])
SCENARIOS["glyph-cache-growth"] = {
    "start_line": 1,
    "window_width": 1400,
    "window_height": 900,
    "visual": True,
    "paced": False,
}
SCENARIOS["terminal-blocks"] = {
    "start_line": 1,
    "window_width": 1400,
    "window_height": 1100,
    "visual": True,
    "paced": False,
}
# Project Sidebar rows, age groups and Terminal Session groups from a fixed model.
SCENARIOS["project-sidebar"] = {
    "start_line": 1,
    "window_width": 1100,
    "window_height": 1000,
    "theme": "light",
    "visual": True,
    "paced": False,
}
# The Git tables beside the Project names. The narrow Sidebar of the other scenes moves them below the names.
SCENARIOS["project-sidebar-wide"] = dict(SCENARIOS["project-sidebar"])
SCENARIOS["project-sidebar-wide-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
SCENARIOS["project-sidebar-search"] = dict(SCENARIOS["project-sidebar"])
# The same Project Sidebar in the dark default theme.
SCENARIOS["project-sidebar-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
# A Tab held over a drop line inside a Pane Group, in the light and dark themes.
SCENARIOS["project-sidebar-drag"] = dict(SCENARIOS["project-sidebar"])
SCENARIOS["project-sidebar-drag-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
# A loaded Project dragged part of the way over the Project above it, in the light and dark themes.
SCENARIOS["project-sidebar-reorder"] = dict(SCENARIOS["project-sidebar"])
SCENARIOS["project-sidebar-reorder-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
# Terminals with tags, in the light and dark themes.
SCENARIOS["project-sidebar-tags"] = dict(SCENARIOS["project-sidebar"])
SCENARIOS["project-sidebar-tags-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
SCENARIOS["focus-feedback"] = dict(SCENARIOS["project-sidebar"], window_height=500)
# A short scrolled Sidebar with a Terminal that needs the user below the main list's edge: an Attention Pill there.
SCENARIOS["project-sidebar-pills"] = dict(SCENARIOS["project-sidebar"], window_height=520)
SCENARIOS["project-sidebar-pills-dark"] = dict(SCENARIOS["project-sidebar"], window_height=520, theme="default")
# A Tab's Context Menu beside the Sidebar, with the outline of its row, in the light and dark themes.
SCENARIOS["project-sidebar-menu"] = dict(SCENARIOS["project-sidebar"])
SCENARIOS["project-sidebar-menu-dark"] = dict(SCENARIOS["project-sidebar"], theme="default")
# A loaded Project that asks "Unload?" after Left.
SCENARIOS["project-sidebar-unload"] = dict(SCENARIOS["project-sidebar"], theme="default")
# A confirmation in the nag bar over a document: one line, and a File Tree operation list.
SCENARIOS["nag-bar"] = {
    "start_line": 1700,
    "window_width": 1100,
    "window_height": 700,
    "theme": "default",
    "visual": True,
    "paced": False,
}
SCENARIOS["nag-bar-light"] = dict(SCENARIOS["nag-bar"], theme="light")
SCENARIOS["nag-bar-list"] = dict(SCENARIOS["nag-bar"])
# A list longer than the card's height, in a tall Window: the card stops growing and its message scrolls.
SCENARIOS["nag-bar-long"] = dict(SCENARIOS["nag-bar"], window_height=1200)
SCENARIOS["autocomplete-popup"] = dict(SCENARIOS["nag-bar"])
SCENARIOS["autocomplete-popup-light"] = dict(SCENARIOS["nag-bar"], theme="light")
SCENARIOS["find-bar"] = dict(SCENARIOS["nag-bar"])
SCENARIOS["find-bar-replace"] = dict(SCENARIOS["nag-bar"])
SCENARIOS["find-bar-light"] = dict(SCENARIOS["nag-bar"], theme="light")
# The pointer rests on the regex toggle, so the toggle shows its hover and tooltip.
SCENARIOS["find-bar-hover"] = dict(SCENARIOS["nag-bar"])
# A live Terminal with its find card, matches on the screen and marks on the scrollbar.
SCENARIOS["terminal-find"] = dict(SCENARIOS["nag-bar"], start_line=1)
SCENARIOS["prompt-bar"] = dict(SCENARIOS["nag-bar"])
SCENARIOS["prompt-bar-list"] = dict(SCENARIOS["nag-bar"])
SCENARIOS["prompt-bar-light"] = dict(SCENARIOS["nag-bar-list"], theme="light")
# The Fuzzy Searcher over a document: File Search, Text Search and the Command Palette.
SCENARIOS["fuzzy-picker-files"] = dict(SCENARIOS["nag-bar"], window_width=1400, window_height=900)
SCENARIOS["fuzzy-picker-files-light"] = dict(SCENARIOS["fuzzy-picker-files"], theme="light")
SCENARIOS["fuzzy-picker-text"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-commands"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-projects"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-other-projects"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-other-text"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-menu"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["fuzzy-picker-create"] = dict(SCENARIOS["fuzzy-picker-files"])
# The Git View Log over a small fixture repository, with the newest commit's details.
SCENARIOS["git-view"] = dict(SCENARIOS["fuzzy-picker-files"])
SCENARIOS["git-view-light"] = dict(SCENARIOS["git-view"], theme="light")
SCENARIOS["titlebar-file-drop"] = {
    "start_line": 1700,
    "tab_count": 8,
    "window_width": 1100,
    "window_height": 700,
    "visual": True,
    "paced": False,
}
# Simple Mode's Menu Bar before the Title Bar Tabs, with its File menu open.
SCENARIOS["titlebar-simple-menu"] = dict(SCENARIOS["titlebar-file-drop"])
for wallpaper_theme in ("light", "light2", "dark3"):
    SCENARIOS[f"wallpaper-{wallpaper_theme}"] = {
        "start_line": 1700,
        "window_width": 1400,
        "window_height": 900,
        "theme": wallpaper_theme,
        "visual": True,
        "paced": False,
    }
SCENARIOS["markdown-callout-shift"] = {
    "fixture": "video-callout",
    "window_width": 320,
    "window_height": 400,
    "visual": False,
    "paced": False,
    "video": True,
}
SCENARIOS["markdown-task-overindent"] = dict(
    SCENARIOS["markdown-callout-shift"], fixture="video-task", window_width=420,
)
SCENARIOS["markdown-table-tour"] = dict(
    SCENARIOS["markdown-callout-shift"], fixture="video-table",
    window_width=900, window_height=560,
)
# A typical note settles its first parse before its first frame. A long
# note parses in its worker and lays out its visible lines first.
SCENARIOS["markdown-open"] = dict(
    SCENARIOS["markdown-callout-shift"], fixture="video-open",
    window_width=900, window_height=560, open_sections=5,
)
SCENARIOS["markdown-open-long"] = dict(SCENARIOS["markdown-open"], open_sections=24)
# Selected source ranges, folded gaps, and note cards in one Code Tour.
SCENARIOS["code-tour"] = {
    "start_line": 1,
    "window_width": 1200,
    "window_height": 760,
    "visual": True,
    "paced": False,
}
# Footnote cards beside a Live Preview lane, including two references on one line.
SCENARIOS["markdown-footnotes"] = {
    "fixture": "markdown-footnotes",
    "start_line": 1,
    "window_width": 1400,
    "window_height": 700,
    "visual": True,
    "paced": False,
}
# A file drop hovering over a Live Preview line marks its insertion point.
SCENARIOS["markdown-file-drop"] = dict(SCENARIOS["markdown-footnotes"])
SCENARIOS["context-menu-markdown"] = dict(SCENARIOS["markdown-footnotes"])
SCENARIOS["context-menu-query"] = dict(SCENARIOS["markdown-footnotes"])
# The first footnote's card while its editor is open.
SCENARIOS["markdown-footnotes-edit"] = dict(SCENARIOS["markdown-footnotes"], edit_note=True)
# A view too narrow for the margin shows each card below its block.
SCENARIOS["markdown-footnotes-inline"] = dict(SCENARIOS["markdown-footnotes"], window_width=900)
SCENARIOS["markdown-footnotes-inline-edit"] = dict(SCENARIOS["markdown-footnotes-inline"], edit_note=True)
# The Heading Outline left of a Live Preview lane, scrolled into its third section.
SCENARIOS["markdown-heading-outline"] = dict(
    SCENARIOS["markdown-footnotes"], fixture="markdown-heading-outline", start_line=40,
)
# Table cells that hold only an image draw it. A cell with text keeps a label.
SCENARIOS["markdown-table-images"] = dict(
    SCENARIOS["markdown-footnotes"], fixture="markdown-table-images", window_width=900,
)
# A selection across a list, wrapped paragraphs, headings and a table.
SCENARIOS["markdown-selection"] = dict(
    SCENARIOS["markdown-footnotes"], fixture="markdown-selection", window_width=1100, window_height=960,
)
FOOTNOTES_SOURCE = """# Chapter one

From Terrahawks[^1] it went
on to Space Precinct[^2] and then to Captain Scarlet[^3].

[^1]: A **great** show. Check the `air dates` before the [next draft](https://example.com) goes out.

[^2]: Later.

[^3]: Remake?

A plain paragraph between the footnotes that wraps across more than one visual row in a wide view,
so that the cards have some room to settle beside their references.

Here a footnote[^4] sits in the sentence, and ==an aside==^[A Text Note keeps its text in the line.] follows it.

[^4]: Footnotes can hold *inline* Markdown.

A wide table uses the free space right of the lane and stops before the cards.

| Status | Functions | Share | Bytes | Byte share | Meaning |
|---|--:|--:|--:|--:|---|
| matching | 5,013 | 92.39% | 871.04 KB | 68.81% | byte for byte identical to the original build output |
| drift | 140 | 2.58% | 59.00 KB | 4.66% | almost identical, with small differences in register use |
"""
HEADING_OUTLINE_PARAGRAPH = (
    "A paragraph of prose that wraps across more than one visual row in the reading lane, "
    "so that each section is tall enough to scroll past.\n\n"
)
HEADING_OUTLINE_SOURCE = "".join(
    f"{heading}\n\n" + HEADING_OUTLINE_PARAGRAPH * 3
    for heading in (
        "# Field guide",
        "## Getting **started**",
        "### Install",
        "### First run",
        "## Using `anvil` every day",
        "### Projects and the Sidebar",
        "#### Too deep to list",
        "### A heading with a very long title that does not fit in the outline",
        "## Settings",
        "## Troubleshooting",
    )
)
SELECTION_SOURCE = """**The distinction matters:**

- **First:** vehicles started late **and** took substantially longer to manufacture.
- **Second:** vehicles generally took about the expected time, but started late.

These are measured schedule differences. They do not, by themselves, identify whether the cause was simulation logic, inputs, production constraints, or changed priorities.

## Removing weekends and factory shutdowns

Calendar duration can mislead when a vehicle crosses the summer shutdown.

| Working-day measure | First | Second |
| --- | --- | --- |
| Average planned duration | 31.8 | 41.6 |
| Average actual duration | **52.5** | **41.8** |
| Average completion delay | **31.2** | **6.3** |

**The first plant took approximately 65% more working days than planned. The second plant's average was almost exact.**

> A quote that runs long enough to wrap across more than one visual row of this reading lane.

```lua
local delay = actual - planned
```

## Where the first plant was most inaccurate

The largest error was in **HERO** vehicles.

Same pre-start comparison:
"""
TABLE_IMAGES_SOURCE = """# Table images

| Image | Name | Notes |
| --- | --- | --- |
| ![Logo](data:image/png;base64,{logo}) | Acme | An embedded image |
| ![[table-photo.png\\|80]] | Beta | A file image with a width |
| ![[table-photo.png]] | Gamma | A file image |
| text ![[table-photo.png]] | Delta | Text and an image |

After the table.
"""


def write_table_images_fixture(path: Path) -> None:
    import base64
    import io

    def png(width: int, height: int, color: tuple[int, int, int]) -> bytes:
        image = Image.new("RGB", (width, height), color)
        for x in range(width):
            for y in range(max(0, x * height // width - 4), min(height, x * height // width + 4)):
                image.putpixel((x, y), (250, 250, 250))
        data = io.BytesIO()
        image.save(data, "PNG")
        return data.getvalue()

    (path.parent / "table-photo.png").write_bytes(png(240, 150, (70, 130, 180)))
    logo = base64.b64encode(png(96, 48, (200, 120, 40))).decode("ascii")
    path.write_text(TABLE_IMAGES_SOURCE.format(logo=logo), encoding="utf-8", newline="\n")


OPEN_NOTE_SECTION = """## Section {index}

A paragraph with **bold**, *italic*, `code`, a [link](https://example.com/{index}) and a
[[wiki link {index}]]. It is long enough to wrap across more than one visual row in the view.

- [ ] Open task {index}
- [x] Done task {index}
    - Nested item with ==highlight==

> [!NOTE] Callout {index}
> Callout body text.

| Name | Value |
| --- | ---: |
| alpha | {index} |

```lua
local value = {index}
```

"""


def open_note_source(sections: int) -> str:
    return "# Opened note\n\n" + "".join(
        OPEN_NOTE_SECTION.format(index=index) for index in range(1, sections + 1)
    )


TABLE_TOUR_SOURCE = """# Project status

Some intro paragraph before the table.

| Task | Owner | Status | Estimate |
| :--- | :---: | --- | ---: |
| Write the parser | Ana | **done** | 3 d |
| Draw the grid | *Bo* | ~~blocked~~ in progress | 5 d |
| Ship `v1.0` | Cy | todo, see [notes](https://example.com/notes) | 1 d |

Text after the table.

| Ejercicio | Nombre | Unidades | PrecioVenta | ImporteVenta | Margen | Consumo | Comentario largo |
| --- | --- | ---: | ---: | ---: | ---: | ---: | --- |
| 2025 | Nelec 2026 | 10 | 200.000 | 2.000.000 | 40 | 1.200.000 | revisar con el equipo de ventas antes del cierre |
| 2025 | HeroA | 100 | 195.000 | 19.500.000 | 35 | 12.675.000 | ok |
"""


def uses_performance_baseline(renderer: str) -> bool:
    return renderer == "d3d11"


def performance_workload_settings(settings: dict[str, Any]) -> dict[str, Any]:
    normalized = dict(settings)
    normalized.pop("directwrite_reference", None)
    normalized.pop("fixture_sha256", None)
    return normalized


def native_path(path: Path | str) -> str:
    """Format a path for the Windows app, even under MinGW Python.

    MinGW Python writes C:/dir paths, even from pathlib.PureWindowsPath. Lua's
    Windows path helpers split on backslashes only, so a forward-slash path
    breaks them.
    """
    return str(path).replace("/", "\\")


def workload_root(work: Path, scenario: str, settings: dict[str, Any]) -> Path:
    if settings.get("root"):
        return Path(settings["root"])
    # Pixel references need the same Project caption as the measured scene.
    name = scenario.removesuffix("-reference") if settings.get("reference_overview") else scenario
    return work / name


SPECIMEN_SCENARIOS: dict[str, dict[str, Any]] = {
    "specimen-startup": {
        "fixture": "external",
        "start_line": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": False,
    },
    "specimen-scroll": {
        "fixture": "external",
        "start_line": 1,
        "scroll_lines": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": True,
    },
    "specimen-caret-repeat": {
        "fixture": "external",
        "start_line": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": True,
    },
    "specimen-soak": {
        "fixture": "external",
        "start_line": 1,
        "window_width": 1400,
        "window_height": 900,
        "visual": True,
        "paced": True,
    },
}
SCENARIOS.update(SPECIMEN_SCENARIOS)
SCENARIOS.update(perf_workloads.SCENARIOS)

SUITES = {
    "quick": ["wrapped-document-steady", "wrapped-document-scroll", "tab-heavy-titlebar"],
    "full": list(STANDARD_SCENARIOS) + list(perf_workloads.DIFF_WHEEL_SCENARIOS),
    "visual": [name for name in STANDARD_SCENARIOS if SCENARIOS[name]["visual"]],
    "specimen": list(SPECIMEN_SCENARIOS),
    "stress": [name for name in perf_workloads.SCENARIOS
               if name not in perf_workloads.EDITOR_SCENARIOS]
              + ["filetree-edit-repeat", "markdown-long-link-caret-repeat"],
    "interactive": [name for name, settings in perf_workloads.SCENARIOS.items()
                    if name not in perf_workloads.EDITOR_SCENARIOS and settings["kind"] != "diff"],
    "diff": [name for name, settings in perf_workloads.SCENARIOS.items() if settings["kind"] == "diff"],
    "editor-regression": list(perf_workloads.EDITOR_SCENARIOS),
}

LOWER_IS_BETTER = {
    "action_ms_p50": (0.08, 0.10),
    "action_ms_p95": (0.12, 0.20),
    "frame_ms_p50": (0.05, 0.15),
    "frame_ms_p95": (0.08, 0.25),
    "draw_emit_ms_p50": (0.05, 0.12),
    "draw_emit_ms_p95": (0.08, 0.20),
    "renderer_end_ms_p50": (0.05, 0.12),
    "renderer_end_ms_p95": (0.08, 0.20),
    "rencache_command_replay_ms_p50": (0.08, 0.15),
    "rencache_command_replay_ms_p95": (0.12, 0.25),
    "text_render_glyph_bitmap_cache_miss_ms_p50": (0.12, 0.15),
    "text_render_glyph_bitmap_cache_miss_ms_p95": (0.15, 0.30),
    "update_ms_p50": (0.08, 0.10),
    "update_ms_p95": (0.12, 0.20),
    "draw_calls_avg": (0.03, 10.0),
    "rencache_commands_avg": (0.03, 10.0),
    "paced_interval_ms_p95": (0.10, 0.30),
    "paced_interval_over_33_33_fraction": (0.25, 0.01),
    "startup_total_ms": (0.10, 20.0),
}
HIGHER_IS_BETTER = {
    "active_fps": (0.05, 2.0),
    "quads_per_draw_avg": (0.05, 0.10),
    "paced_active_fps": (0.05, 2.0),
}


def run(command: list[str], *, cwd: Path = ROOT, env: dict[str, str] | None = None,
        timeout: int | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    completed = subprocess.run(
        command, cwd=str(cwd), env=env, timeout=timeout,
        text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    if check and completed.returncode != 0:
        raise RuntimeError(
            f"command failed ({completed.returncode}): {' '.join(command)}\n{completed.stdout}"
        )
    return completed


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_font_raster_metadata(path: Path) -> list[dict[str, Any]]:
    if not path.exists():
        raise RuntimeError(f"font raster metadata missing: {path}")
    with path.open(newline="", encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    numeric_float = {"origin_x", "text_top", "baseline", "requested_size", "advance"}
    numeric_int = {
        "run_length", "background_r", "background_g", "background_b",
        "foreground_r", "foreground_g", "foreground_b",
        "assert_continuity",
    }
    for row in rows:
        for key in numeric_float:
            row[key] = float(row[key])
        for key in numeric_int:
            row[key] = int(row[key])
    return rows


def analyze_font_raster_seams(
    screenshot: Path, fixtures: list[dict[str, Any]], threshold: int,
) -> dict[str, Any]:
    """Measure connected-line continuity without requiring exact pixels."""
    if Image is None:
        raise RuntimeError("Pillow is required for font raster seam analysis")
    image = Image.open(screenshot).convert("RGB")
    width, height = image.size
    analyses: list[dict[str, Any]] = []
    failures: list[dict[str, Any]] = []

    for fixture in fixtures:
        if fixture.get("kind") != "connected-line":
            continue
        origin = float(fixture["origin_x"])
        advance = float(fixture["advance"])
        run_length = int(fixture["run_length"])
        background = tuple(int(fixture[f"background_{channel}"]) for channel in "rgb")
        top = max(0, int(float(fixture["text_top"]) - 2))
        bottom = min(height, int(float(fixture["baseline"]) + float(fixture["requested_size"]) * 0.5 + 3))
        first_x = max(0, int(origin + advance))
        last_x = min(width - 1, int(origin + advance * (run_length - 1)))
        if last_x <= first_x or bottom <= top:
            raise RuntimeError(f"invalid font raster fixture geometry: {fixture}")

        stroke_rows = []
        for y in range(top, bottom):
            covered = 0
            for x in range(first_x, last_x + 1):
                pixel = image.getpixel((x, y))
                if max(abs(pixel[channel] - background[channel]) for channel in range(3)) > 4:
                    covered += 1
            if covered >= max(2, int((last_x - first_x + 1) * 0.75)):
                stroke_rows.append(y)

        row_results = []
        for y in stroke_rows:
            boundary_differences = []
            boundary_pixels = []
            control_pixels = []
            for index in range(2, run_length - 2):
                boundary_x = min(width - 1, max(0, int(math.floor(origin + index * advance + 0.5))))
                control_x = min(width - 1, max(0, int(math.floor(origin + (index + 0.5) * advance + 0.5))))
                boundary = image.getpixel((boundary_x, y))
                control = image.getpixel((control_x, y))
                boundary_pixels.append(boundary)
                control_pixels.append(control)
                boundary_differences.append(max(
                    abs(boundary[channel] - control[channel]) for channel in range(3)
                ))
            max_contrast = max(boundary_differences, default=0)
            shift = max(1, int(math.floor(advance + 0.5)))
            periodic_differences = []
            for x in range(first_x, last_x - shift + 1):
                first = image.getpixel((x, y))
                second = image.getpixel((x + shift, y))
                periodic_differences.append(sum(
                    abs(first[channel] - second[channel]) for channel in range(3)
                ) / 3.0)
            periodic_energy = (
                sum(periodic_differences) / len(periodic_differences)
                if periodic_differences else 0.0
            )
            row_result = {
                "y": y,
                "max_boundary_contrast": max_contrast,
                "periodic_energy": periodic_energy,
                "boundary_channel_range": [
                    min((pixel[channel] for pixel in boundary_pixels), default=0)
                    for channel in range(3)
                ] + [
                    max((pixel[channel] for pixel in boundary_pixels), default=0)
                    for channel in range(3)
                ],
            }
            row_results.append(row_result)
        asserted = bool(int(fixture.get("assert_continuity", 1)))
        analysis = {
            "fixture": fixture["id"],
            "renderer": fixture.get("renderer", ""),
            "asserted": asserted,
            "stroke_rows": row_results,
            "max_boundary_contrast": max(
                (row["max_boundary_contrast"] for row in row_results), default=0
            ),
            "passed": bool(row_results) and all(
                row["max_boundary_contrast"] <= threshold for row in row_results
            ),
        }
        if not row_results and asserted:
            failures.append({"fixture": fixture["id"], "error": "no stroke rows found"})
        elif asserted:
            for row in row_results:
                if row["max_boundary_contrast"] > threshold:
                    failures.append({
                        "fixture": fixture["id"], "row": row["y"],
                        "max_boundary_contrast": row["max_boundary_contrast"],
                    })
        analyses.append(analysis)

    stable_sizes = []
    for requested_size in sorted({
        int(float(fixture["requested_size"]))
        for fixture in fixtures
        if str(fixture.get("id", "")).startswith("size-")
    }):
        size_results = [
            analysis for analysis in analyses
            if analysis["fixture"].startswith(f"size-{requested_size}-")
        ]
        if len(size_results) >= 2 and all(result["passed"] for result in size_results):
            stable_sizes.append(requested_size)

    return {
        "threshold": threshold,
        "passed": bool(analyses) and not failures,
        "first_stable_stroke_ppem": min(stable_sizes) if stable_sizes else None,
        "fixtures": analyses,
        "failures": failures,
    }


def copy_external_specimen(source: Path, destination: Path) -> tuple[Path, dict[str, Any]]:
    """Copy a private specimen into an isolated run without retaining its path."""
    source = source.expanduser().resolve()
    if not source.is_file():
        raise RuntimeError(f"specimen is not a regular file: {source}")
    destination.mkdir(parents=True, exist_ok=True)
    suffix = source.suffix.lower()
    if not suffix or len(suffix) > 16:
        suffix = ".txt"
    copied = destination / f"specimen{suffix}"
    shutil.copy2(source, copied)

    byte_count = 0
    line_count = 0
    max_line_bytes = 0
    with copied.open("rb") as stream:
        for line in stream:
            byte_count += len(line)
            line_count += 1
            logical = line[:-1] if line.endswith(b"\n") else line
            if logical.endswith(b"\r"):
                logical = logical[:-1]
            max_line_bytes = max(max_line_bytes, len(logical))
    metadata = {
        "sha256": sha256(copied),
        "bytes": byte_count,
        "lines": line_count,
        "max_line_bytes": max_line_bytes,
        "extension": suffix,
    }
    return copied, metadata


def build_anvil() -> None:
    meson = Path(r"C:\msys64\mingw64\bin\meson.exe")
    if not meson.exists():
        raise RuntimeError(f"Meson not found: {meson}")
    env = os.environ.copy()
    env["PATH"] = str(meson.parent) + os.pathsep + env.get("PATH", "")
    completed = run([str(meson), "compile", "-C", str(BUILD)], env=env, timeout=900)
    if completed.stdout.strip():
        print(completed.stdout.rstrip())


def baseline_runs() -> set[Path]:
    """Returns the run folders that saved baselines name. A baseline uses its run's executable as the reference."""
    files = list((ROOT / "tools" / "baselines").glob("*.json"))
    for child in RESULTS_ROOT.iterdir() if RESULTS_ROOT.is_dir() else ():
        if child.is_dir() and not RUN_NAME.match(child.name):
            files.extend(child.rglob("render_perf.json"))
    runs = set()
    for path in files:
        try:
            run_dir = json.loads(path.read_text(encoding="utf-8")).get("run_dir")
        except (OSError, ValueError, AttributeError):
            continue
        if run_dir:
            runs.add(Path(run_dir).resolve())
    return runs


def prune_runs(results_root: Path) -> None:
    """Deletes old run folders under results_root. Call it only while holding the gate lock."""
    if not results_root.is_dir():
        return
    runs = []
    for child in results_root.iterdir():
        match = RUN_NAME.match(child.name)
        if child.is_dir() and match:
            started = time.mktime(time.strptime(match[1] + match[2], "%Y%m%d%H%M%S"))
            runs.append((started, child))
    runs.sort(reverse=True)
    protected = baseline_runs()
    cutoff = time.time() - KEEP_RUN_DAYS * 86400
    removed = 0
    for started, run in runs[KEEP_RUNS:]:
        if started < cutoff and run.resolve() not in protected:
            shutil.rmtree(run, ignore_errors=True)
            removed += 1
    if removed:
        print(f"Removed {removed} runs older than {KEEP_RUN_DAYS} days from {results_root}", flush=True)


def copy_app_tree(destination: Path) -> Path:
    exe = BUILD / "src" / "anvil.exe"
    start_lua = BUILD / "start.lua"
    if not exe.exists() or not start_lua.exists():
        raise RuntimeError("Anvil build outputs are missing; run without --no-build")

    bindir = destination / "bin"
    datadir = destination / "share" / "anvil"
    bindir.mkdir(parents=True)
    datadir.mkdir(parents=True)
    shutil.copy2(exe, bindir / "anvil.exe")
    for name in ("core", "compat", "plugins", "colors", "fonts", "widget", "treesitter", "tools", "models"):
        source = ROOT / "data" / name
        if source.exists():
            shutil.copytree(source, datadir / name)
    shutil.copy2(start_lua, datadir / "core" / "start.lua")
    # Scenario runs and Lua tests share these scene modules as `scenes.<name>`.
    shutil.copytree(ROOT / "tests" / "scenes", datadir / "scenes")
    shutil.copytree(ROOT / "resources" / "icons", datadir / "icons")
    conpty = datadir / "conpty"
    conpty.mkdir()
    for name in ("conpty.dll", "OpenConsole.exe"):
        shutil.copy2(BUILD / name, conpty / name)
    return bindir / "anvil.exe"


def generate_fixture(work: Path) -> tuple[Path, Path, Path]:
    fixture_dir = work / "fixtures"
    tab_dir = fixture_dir / "tabs"
    tab_dir.mkdir(parents=True)
    fixture = fixture_dir / "render-benchmark.lua"
    lines = [
        "-- Deterministic Anvil renderer benchmark fixture.\n",
        "local RenderBenchmark = { values = {} }\n",
        "\n",
    ]
    for i in range(1, 721):
        lines.extend([
            f"function RenderBenchmark:calculate_{i:04d}(input, enabled)\n",
            f"  local label = \"office -> affine [{i:04d}] éλ漢字\"\n",
            "  local description = \"wrapped renderer fixture with syntax colors, repeated words, clipping boundaries, Unicode glyphs éλ漢字, and enough deterministic text to cross the centered Editor width on every generated record\"\n",
            f"  local value = (input * {i % 97 + 3}) + 0x{i % 65535:04x}\n",
            "  if enabled and value > 42 then\n",
            f"    self.values[{i}] = {{ label = label, description = description, value = value, active = true }}\n",
            "  else self.values[#self.values + 1] = { label = label, value = -value } end\n",
            "  return self.values[#self.values]\n",
            "end\n",
            "\n",
        ])
    lines.append("return RenderBenchmark\n")
    fixture.write_text("".join(lines), encoding="utf-8", newline="\n")
    (fixture_dir / "table.csv").write_text(
        "id,name,city,total,note\n" + "".join(
            f'{i},Customer {i},Lisbon,{i}.25,"A note, with a comma"\n' for i in range(1, 1001)
        ), encoding="utf-8", newline="\n",
    )
    for i in range(1, 41):
        (tab_dir / f"benchmark-tab-{i:03d}.lua").write_text(
            f"-- benchmark tab {i}\nreturn {{ id = {i}, title = 'tab-{i:03d}' }}\n",
            encoding="utf-8", newline="\n",
        )
    markdown_fixture = fixture_dir / "markdown-long-link.md"
    # Match the roughly 59 KiB rich rendered links in the captured workload.
    payload = "A/0123456789" * MARKDOWN_LONG_LINK_PAYLOAD_REPETITIONS
    markdown_fixture.write_text(
        "[embedded](data:image/png;base64," + payload + ")\nnext\n",
        encoding="utf-8", newline="\n",
    )
    return fixture, tab_dir, markdown_fixture


def generate_filetree_fixture(work: Path) -> None:
    tree = work / "fixtures" / "editable-tree"
    folder = tree / "folded"
    folder.mkdir(parents=True)
    for i in range(1, 2224):
        path = (tree if i <= 423 else folder) / f"file-{i:04d}.txt"
        path.write_text("File Tree edit fixture\n", encoding="utf-8", newline="\n")
        os.utime(path, (1700000000, 1700000000))
    for path in (folder, tree):
        os.utime(path, (1700000000, 1700000000))


def generate_git_view_fixture(work: Path) -> None:
    """A small repository with refs, a merge and a commit message body. Fixed dates keep the hashes fixed."""
    repo = work / "fixtures" / "git-view-repo"
    repo.mkdir(parents=True)
    clock = [1790000000]

    def git(*args: str, author: tuple[str, str] = ("Ada Lovelace", "ada@example.com")) -> None:
        clock[0] += 5 * 60 * 60
        stamp = f"{clock[0]} +0100"
        env = dict(os.environ, GIT_AUTHOR_NAME=author[0], GIT_AUTHOR_EMAIL=author[1], GIT_AUTHOR_DATE=stamp,
                   GIT_COMMITTER_NAME="Ada Lovelace", GIT_COMMITTER_EMAIL="ada@example.com",
                   GIT_COMMITTER_DATE=stamp)
        run(["git", "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", *args], cwd=repo, env=env)

    def write(path: str, text: str) -> None:
        target = repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8", newline="\n")

    grace = ("Grace Hopper", "grace@example.com")
    run(["git", "init", "-q", "-b", "main", str(repo)])
    write("README.md", "# Engine\n\nA small analytical engine.\n")
    write("src/engine.lua", "local engine = {}\n\nreturn engine\n")
    git("add", "-A")
    git("commit", "-q", "-m", "Start the analytical engine")
    git("tag", "v0.1.0")
    write("src/cards.lua", "local cards = {}\n\nfunction cards.read(deck)\n  return deck\nend\n\nreturn cards\n")
    git("add", "-A")
    git("commit", "-q", "-m", "Read punched cards", author=grace)
    git("checkout", "-q", "-b", "feature/loops")
    write("src/loops.lua", "local loops = {}\n\nfunction loops.repeat_card(card, n)\n  for _ = 1, n do card() end\nend\n\nreturn loops\n")
    git("add", "-A")
    git("commit", "-q", "-m", "Repeat a card sequence", author=grace)
    git("checkout", "-q", "main")
    write("docs/notes.md", "# Notes\n\nThe engine weaves algebraic patterns.\n")
    git("add", "-A")
    git("commit", "-q", "-m", "Write the first notes")
    git("merge", "-q", "--no-ff", "feature/loops", "-m", "Merge branch 'feature/loops'")
    write("src/engine.lua", "local cards = require \"cards\"\nlocal loops = require \"loops\"\n\n"
          "local engine = {}\n\nfunction engine.run(deck)\n  for _, card in ipairs(cards.read(deck)) do\n"
          "    loops.repeat_card(card, 1)\n  end\nend\n\nreturn engine\n")
    write("src/mill.lua", "local mill = {}\n\nfunction mill.add(a, b) return a + b end\n\nreturn mill\n")
    write("README.md", "# Engine\n\nA small analytical engine.\n\nRun `engine.run(deck)` with a deck of cards.\n")
    (repo / "docs" / "notes.md").unlink()
    git("add", "-A")
    git("commit", "-q", "-m", "Run decks through the mill", "-m",
        "The engine now reads each card and repeats it through the loop unit. "
        "The mill does the arithmetic, so the store only keeps numbers.",
        "-m", "The old notes moved into the README.")
    git("tag", "v0.2.0")


def read_key_values(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.exists():
        return values
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        key, separator, value = line.partition("=")
        if separator:
            values[key] = value
    return values


def percentile(values: Iterable[float], quantile: float) -> float:
    ordered = sorted(values)
    if not ordered:
        return 0.0
    position = (len(ordered) - 1) * quantile
    lower = int(position)
    upper = min(lower + 1, len(ordered) - 1)
    fraction = position - lower
    return ordered[lower] * (1 - fraction) + ordered[upper] * fraction


def longest_run_over(values: Iterable[float], threshold: float) -> int:
    longest = current = 0
    for value in values:
        if value > threshold:
            current += 1
            longest = max(longest, current)
        else:
            current = 0
    return longest


def progression_slope(values: list[float]) -> float:
    """Return the least-squares per-sample slope without duplicating the workload."""
    count = len(values)
    if count < 2:
        return 0.0
    mean_x = (count - 1) / 2
    mean_y = statistics.fmean(values)
    numerator = sum((index - mean_x) * (value - mean_y) for index, value in enumerate(values))
    denominator = sum((index - mean_x) ** 2 for index in range(count))
    return numerator / denominator if denominator else 0.0


def add_progression_metrics(result: dict[str, float], key: str, values: list[float]) -> None:
    if not values:
        return
    quarter = max(1, len(values) // 4)
    result[f"{key}_max"] = max(values)
    result[f"{key}_first_quarter_avg"] = statistics.fmean(values[:quarter])
    result[f"{key}_last_quarter_avg"] = statistics.fmean(values[-quarter:])
    result[f"{key}_progression_slope"] = progression_slope(values)
    window = min(60, len(values))
    rolling_p95 = [
        percentile(values[start:start + window], 0.95)
        for start in range(0, len(values) - window + 1)
    ]
    result[f"{key}_rolling_p95_max"] = max(rolling_p95 or [percentile(values, 0.95)])


def summarize_metrics(path: Path) -> dict[str, float]:
    with path.open(newline="", encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    if not rows:
        raise RuntimeError(f"metrics file has no rows: {path}")
    if "total_ms" in rows[0] and "sleep_actual_ms" in rows[0]:
        for row in rows:
            # Scripted actions run between loop snapshots, not inside event dispatch.
            row["work_ms"] = (max(0, float(row["total_ms"]) - float(row["sleep_actual_ms"]))
                              + float(row.get("action_ms") or 0))

    def numbers(key: str) -> list[float]:
        return [float(row.get(key) or 0) for row in rows]

    result: dict[str, float] = {"frames": float(len(rows))}
    for key in (
        "action_ms", "update_ms", "draw_emit_ms", "renderer_end_ms", "frame_ms",
        "present_ms", "core_step_ms", "total_ms", "work_ms", "draw_calls", "quad_instances",
        "texture_batch_breaks", "quad_batches", "unique_batch_srvs",
        "repeated_batch_srvs", "texture_uploads", "texture_upload_bytes", "text_render_hb_shapes",
        "rencache_commands", "rencache_text_commands",
        "rencache_command_bytes", "display_packet_replays",
        "display_packet_commands_replayed", "display_packet_frame_bytes_copied",
        "display_packet_replay_ms", "text_render_calls", "text_render_glyphs",
        "text_render_hb_shape_ms", "lua_heap_kib", "event_ms", "pre_draw_ms",
        "rencache_command_replay_ms", "d3d11_glyph_push_ms",
        "text_render_glyph_bitmap_cache_misses", "text_render_glyph_bitmap_cache_miss_ms",
        "textview_line_packet_builds", "textview_line_packet_build_ms",
        "textview_line_packet_hits", "textview_line_packet_misses",
        "rootpanel_initial_layout_ms", "textview_body_ms", "textview_gutter_ms",
        "run_threads_ms", "gc_ms", "text_width_calls", "text_width_bytes",
        "text_render_shaped_cache_hits", "text_render_shaped_cache_misses",
    ):
        if key in ("texture_upload_bytes", "text_render_hb_shapes", "work_ms") and key not in rows[0]:
            continue
        vals = numbers(key)
        result[f"{key}_avg"] = statistics.fmean(vals)
        result[f"{key}_p50"] = percentile(vals, 0.50)
        result[f"{key}_p95"] = percentile(vals, 0.95)
        result[f"{key}_p99"] = percentile(vals, 0.99)
        if key == "texture_uploads":
            result["texture_uploads_max"] = max(vals)
        if key in ("texture_upload_bytes", "text_render_hb_shapes"):
            result[f"{key}_max"] = max(vals)
            result[f"{key}_total"] = sum(vals)
        if key.endswith("_ms") or key.endswith("_kib"):
            add_progression_metrics(result, key, vals)
    draws = result["draw_calls_avg"]
    result["quads_per_draw_avg"] = result["quad_instances_avg"] / draws if draws else 0.0
    completion = numbers("completion_ms")
    if completion and completion[-1] > 0:
        result["observed_fps"] = len(completion) * 1000.0 / completion[-1]
        intervals = [completion[0]] + [
            current - previous for previous, current in zip(completion, completion[1:])
        ]
        result["interval_ms_p50"] = percentile(intervals, 0.50)
        result["interval_ms_p95"] = percentile(intervals, 0.95)
        result["interval_ms_p99"] = percentile(intervals, 0.99)
        result["interval_ms_max"] = max(intervals)
        result["interval_over_6_06_fraction"] = sum(value > 6.06 for value in intervals) / len(intervals)
        for label, threshold in (
            ("16_67", 16.67), ("33_33", 33.33), ("50", 50.0),
            ("100", 100.0), ("250", 250.0),
        ):
            count = sum(value > threshold for value in intervals)
            result[f"interval_over_{label}_count"] = float(count)
            result[f"interval_over_{label}_fraction"] = count / len(intervals)
        result["interval_longest_over_16_67_run"] = float(longest_run_over(intervals, 16.67))
        add_progression_metrics(result, "interval_ms", intervals)
    return result


def parse_launcher_output(output: str) -> dict[str, Any]:
    for line in reversed(output.splitlines()):
        try:
            value = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(value, dict) and "exit_code" in value:
            value["raw_output"] = output
            return value
    raise RuntimeError(f"hidden desktop launcher produced no structured result: {output!r}")


def classify_case_failure(
    launcher: dict[str, Any], heartbeat: dict[str, str] | None = None,
) -> dict[str, Any]:
    heartbeat = heartbeat or {}
    reason = str(launcher.get("termination_reason") or "")
    timed_out = bool(launcher.get("timed_out")) or int(launcher.get("exit_code", 0)) == 124
    if timed_out and not reason:
        reason = "wall_timeout"
    return {
        "status": "timeout" if timed_out else "failed",
        "failure_kind": reason or "process_exit",
        "exit_code": int(launcher.get("exit_code", -1)),
        "last_phase": str(launcher.get("last_phase") or heartbeat.get("phase") or "not_started"),
        "elapsed_ms": float(launcher.get("elapsed_ms") or 0),
        "process_tree_terminated": bool(launcher.get("process_tree_terminated", False)),
        "performance_penalty": "infinite" if timed_out else "invalid",
        "launcher": launcher,
    }


def read_lifecycle(path: Path) -> dict[str, float]:
    if not path.exists():
        return {}
    milestones: dict[str, float] = {}
    with path.open(newline="", encoding="utf-8") as stream:
        for row in csv.DictReader(stream):
            name = str(row.get("milestone") or "").strip()
            if name:
                milestones[f"{name}_ms"] = float(row.get("elapsed_ms") or 0)
    return milestones


def summarize_resource_samples(path: Path) -> dict[str, float]:
    if not path.exists():
        return {}
    with path.open(newline="", encoding="utf-8") as stream:
        rows = list(csv.DictReader(stream))
    if not rows:
        return {}
    working_set = [float(row.get("working_set_bytes") or 0) for row in rows]
    private_bytes = [float(row.get("private_bytes") or 0) for row in rows]
    result = {
        "samples": float(len(rows)),
        "working_set_peak_bytes": max(working_set),
        "working_set_growth": working_set[-1] - working_set[0],
        "working_set_progression_slope": progression_slope(working_set),
        "private_bytes_peak_bytes": max(private_bytes),
        "private_bytes_growth": private_bytes[-1] - private_bytes[0],
        "private_bytes_progression_slope": progression_slope(private_bytes),
    }
    return result


def summarize_runs(summaries: list[dict[str, float]]) -> dict[str, float]:
    """Use representative costs, but do not hide a rare stall or memory peak."""
    keys = sorted(set().union(*(summary.keys() for summary in summaries)))
    return {
        key: (max if key.endswith(("_max", "_peak_bytes")) else statistics.median)(
            summary[key] for summary in summaries if key in summary)
        for key in keys
    }


def relative_mad(values: list[float]) -> float:
    if not values:
        return 0.0
    center = statistics.median(values)
    if center == 0:
        return 0.0
    return statistics.median(abs(value - center) for value in values) / abs(center)


def relative_spread(values: list[float]) -> float:
    if not values:
        return 0.0
    center = statistics.median(values)
    if center == 0:
        return 0.0
    if len(values) < 5:
        return (max(values) - min(values)) / abs(center)
    return (percentile(values, 0.90) - percentile(values, 0.10)) / abs(center)


def invoke_hidden(config_path: Path, timeout_seconds: int) -> dict[str, Any]:
    command = [
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", str(HIDDEN_LAUNCHER), "-Config", str(config_path),
        "-TimeoutSeconds", str(timeout_seconds),
    ]
    try:
        completed = run(command, timeout=timeout_seconds + 20, check=False)
    except subprocess.TimeoutExpired as exc:
        output = exc.stdout or ""
        if isinstance(output, bytes):
            output = output.decode("utf-8", errors="replace")
        return {
            "exit_code": 124,
            "timed_out": True,
            "termination_reason": "launcher_timeout",
            "last_phase": "unknown",
            "elapsed_ms": float((timeout_seconds + 20) * 1000),
            "process_tree_terminated": True,
            "raw_output": output,
        }
    result = parse_launcher_output(completed.stdout.strip())
    result["launcher_exit_code"] = completed.returncode
    return result


class BenchmarkCaseError(RuntimeError):
    def __init__(self, message: str, details: dict[str, Any]):
        super().__init__(message)
        self.details = details


def run_case(
    *, exe: Path, work: Path, user: Path, fixture: Path, tab_dir: Path,
    external_fixture: Path | None = None,
    scenario: str, settings: dict[str, Any], mode: str, run_dir: Path,
    renderer: str,
    frames: int, warmup_frames: int, screenshot: bool,
    total_timeout_seconds: int | None = None, startup_timeout_seconds: int = 30,
    heartbeat_timeout_seconds: int = 15,
    action_timeout_seconds: int = 30,
    launch_arguments: list[str] | None = None,
    extra_environment: dict[str, str] | None = None,
    end_phases: list[str] | None = None,
) -> dict[str, Any]:
    run_dir.mkdir(parents=True)
    if mode == "video":
        (run_dir / "frames").mkdir()
    result_file = run_dir / "result.txt"
    metrics_file = run_dir / "metrics.csv"
    heartbeat_file = run_dir / "heartbeat.txt"
    lifecycle_file = run_dir / "lifecycle.csv"
    resource_samples_file = run_dir / "resources.csv"
    timeout_dump_file = run_dir / "timeout.dmp"
    screenshot_file = run_dir / "screenshot.png"
    raster_metadata_file = run_dir / "font-raster-metadata.csv"
    image_metadata_file = run_dir / "image-metadata.csv"
    actions_file = run_dir / "actions.csv"
    workload_file = run_dir / "workload.json"
    if settings.get("kind"):
        workload_file.write_text(json.dumps(dict(settings, root=native_path(workload_root(work, scenario, settings)))), encoding="utf-8")
    case_fixture = (
        work / "fixtures" / "markdown-long-link.md"
        if settings.get("fixture") == "markdown-long-link" else fixture
    )
    if settings.get("fixture") == "markdown-footnotes" and settings.get("edit_note"):
        environment_edit_note = "1"
    else:
        environment_edit_note = "0"
    if settings.get("fixture") == "markdown-footnotes":
        case_fixture = work / "fixtures" / "markdown-footnotes.md"
        case_fixture.write_text(FOOTNOTES_SOURCE, encoding="utf-8", newline="\n")
    if settings.get("fixture") == "markdown-heading-outline":
        case_fixture = work / "fixtures" / "markdown-heading-outline.md"
        case_fixture.write_text(HEADING_OUTLINE_SOURCE, encoding="utf-8", newline="\n")
    if settings.get("fixture") == "markdown-selection":
        case_fixture = work / "fixtures" / "markdown-selection.md"
        case_fixture.write_text(SELECTION_SOURCE, encoding="utf-8", newline="\n")
    if settings.get("fixture") == "markdown-table-images":
        case_fixture = work / "fixtures" / "markdown-table-images.md"
        write_table_images_fixture(case_fixture)
    if settings.get("fixture") == "video-callout":
        case_fixture = work / "fixtures" / "markdown-callout.md"
    elif settings.get("fixture") == "video-task":
        case_fixture = work / "fixtures" / "markdown-task.md"
    elif settings.get("fixture") == "video-table":
        case_fixture = work / "fixtures" / "markdown-table.md"
    elif settings.get("fixture") == "video-open":
        case_fixture = work / "fixtures" / "markdown-open-start.md"
    if settings.get("fixture") == "external":
        if not external_fixture:
            raise RuntimeError(f"scenario {scenario} requires an external specimen")
        case_fixture = external_fixture
    environment = {
        "ANVIL_USERDIR": native_path(user),
        "USERPROFILE": native_path(user),
        "HOME": native_path(user),
        "GIT_CEILING_DIRECTORIES": native_path(work.parent),
        "ANVIL_RENDERER": renderer,
        # The IPC plugin uses a process-global shared-memory channel. Disable
        # it before startup so a benchmark can never hand its fixture to the
        # user's interactive Anvil instance.
        "ANVIL_TEST_DISABLE_PLUGINS": "ipc,autorestart,autoreload,autosave_fast,autosaveonfocuslost",
        "ANVIL_D3D11_PRESENT_SYNC_INTERVAL": "1" if mode == "paced-metrics" or settings.get("cadence") == "normal" else "0",
        "ANVIL_PERF_BENCHMARK": "1",
        "ANVIL_PERF_BENCHMARK_SCENARIO": scenario,
        "ANVIL_PERF_BENCHMARK_EDIT_NOTE": environment_edit_note,
        "ANVIL_PERF_BENCHMARK_THEME": str(settings.get("theme", "")),
        "ANVIL_PERF_BENCHMARK_MODE": mode,
        "ANVIL_PERF_BENCHMARK_FILE": native_path(case_fixture),
        "ANVIL_PERF_BENCHMARK_TAB_DIR": native_path(tab_dir),
        "ANVIL_PERF_BENCHMARK_RESULT": native_path(result_file),
        "ANVIL_PERF_BENCHMARK_METRICS": native_path(metrics_file),
        "ANVIL_PERF_BENCHMARK_ACTIONS": native_path(actions_file),
        "ANVIL_PERF_BENCHMARK_WORKLOAD": native_path(workload_file) if settings.get("kind") else "",
        "ANVIL_PERF_BENCHMARK_PROFILE_DIR": native_path(run_dir),
        "ANVIL_PERF_BENCHMARK_ACTION_TIMEOUT": str(action_timeout_seconds),
        "ANVIL_PERF_BENCHMARK_HEARTBEAT": native_path(heartbeat_file),
        "ANVIL_PERF_BENCHMARK_LIFECYCLE": native_path(lifecycle_file),
        "ANVIL_PERF_BENCHMARK_SCREENSHOT": native_path(screenshot_file) if screenshot else "",
        "ANVIL_PERF_BENCHMARK_CAPTURE_ACTIONS": "1" if screenshot and settings.get("capture_actions") else "0",
        "ANVIL_PERF_BENCHMARK_VIDEO_DIR": native_path(run_dir / "frames") if mode == "video" else "",
        "ANVIL_PERF_BENCHMARK_RASTER_METADATA": native_path(raster_metadata_file),
        "ANVIL_PERF_BENCHMARK_IMAGE_METADATA": native_path(image_metadata_file),
        "ANVIL_PERF_BENCHMARK_CAPTURE_FRAMES": "3",
        "ANVIL_PERF_BENCHMARK_CAPTURE_SETTLE_FRAMES": "5",
        "ANVIL_PERF_BENCHMARK_WARMUP_FRAMES": str(warmup_frames),
        "ANVIL_PERF_BENCHMARK_FRAMES": str(frames),
        "ANVIL_PERF_BENCHMARK_START_LINE": str(settings.get("start_line", 1)),
        "ANVIL_PERF_BENCHMARK_SCROLL_LINES": str(settings.get("scroll_lines", 1)),
        "ANVIL_PERF_BENCHMARK_TAB_COUNT": str(settings.get("tab_count", 40)),
        "ANVIL_PERF_BENCHMARK_WINDOW_WIDTH": str(settings["window_width"]),
        "ANVIL_PERF_BENCHMARK_WINDOW_HEIGHT": str(settings["window_height"]),
    }
    if mode == "metrics" and settings.get("capture_actions"):
        environment["ANVIL_DOCVIEW_STATS"] = "1"
    environment.update(extra_environment or {})
    launch_config = {
        "stable_ui_scheduling": True,
        "exe": native_path(exe),
        "working_directory": native_path(workload_root(work, scenario, settings) if settings.get("kind") else work),
        # The benchmark plugin owns file/view activation. Passing the fixture
        # on the command line would enqueue a second deferred open that can
        # steal focus back from custom visual scenes during warmup.
        "arguments": launch_arguments or ["--direct"],
        "environment": environment,
        # A hosted shell keeps running after the measured Project finishes.
        "end_phases": end_phases or [],
        "heartbeat_path": native_path(heartbeat_file),
        "resource_samples_path": native_path(resource_samples_file),
        "timeout_dump_path": native_path(timeout_dump_file),
        "startup_timeout_seconds": startup_timeout_seconds,
        "heartbeat_timeout_seconds": heartbeat_timeout_seconds,
    }
    config_path = run_dir / "launch.json"
    config_path.write_text(json.dumps(launch_config, indent=2), encoding="utf-8")
    timeout_seconds = total_timeout_seconds or max(90, int((frames + warmup_frames) / 20) + 60)
    launcher = invoke_hidden(config_path, timeout_seconds)
    (run_dir / "launcher.json").write_text(json.dumps(launcher, indent=2), encoding="utf-8")
    values = read_key_values(result_file)
    heartbeat = read_key_values(heartbeat_file)
    if launcher.get("timed_out") or int(launcher.get("exit_code", 0)) != 0:
        failure = classify_case_failure(launcher, heartbeat)
        failure.update({"scenario": scenario, "mode": mode, "run_dir": str(run_dir)})
        failure["error"] = values.get("error", "")
        raise BenchmarkCaseError(
            f"benchmark {failure['status']}: scenario={scenario} mode={mode} "
            f"kind={failure['failure_kind']} phase={failure['last_phase']}",
            failure,
        )
    if values.get("done") != "1":
        failure = classify_case_failure(launcher, heartbeat)
        failure.update({
            "scenario": scenario, "mode": mode, "run_dir": str(run_dir),
            "failure_kind": "benchmark_error",
            "error": values.get("error", "missing result"),
        })
        raise BenchmarkCaseError(
            f"benchmark failed: scenario={scenario} mode={mode} "
            f"error={values.get('error', 'missing result')}",
            failure,
        )
    if mode == "video":
        captured = sorted((run_dir / "frames").glob("frame-*.png"))
        if len(captured) != int(values.get("capture_frames", 0)) or not captured:
            raise RuntimeError("video frame count does not match the completed capture")
        return {"status": "passed", "frames": len(captured), "run_dir": str(run_dir),
                "reproduced": values.get("video_reproduced") == "true"}
    result: dict[str, Any] = {
        "scenario": scenario,
        "renderer": renderer,
        "mode": mode,
        "run_dir": str(run_dir),
        "active_fps": float(values["active_fps"]),
        "elapsed_ms": float(values["elapsed_ms"]),
        "measured_frames": int(values["measured_frames"]),
        "warmup_frames": int(values["warmup_frames"]),
        "action_count": int(values.get("action_count", 0)),
        "renderer_path": values.get("renderer_path", ""),
        "sync_interval": int(float(values.get("sync_interval", 0))),
        "target_fps": float(values.get("target_fps", 0)),
        "scale": float(values.get("scale", 0)),
        "status": "passed",
        "launcher": launcher,
        "lifecycle": read_lifecycle(lifecycle_file),
        "resources": summarize_resource_samples(resource_samples_file),
        "heartbeat": heartbeat,
        "launch_to_plugin_loaded_ms": float(launcher.get("first_heartbeat_ms") or 0),
        "peak_working_set_bytes": float(launcher.get("peak_working_set_bytes") or 0),
        "peak_private_bytes": float(launcher.get("peak_private_bytes") or 0),
        "state_settle": {
            "frames": int(float(values.get("state_settle_frames", 0))),
            "max_frames": int(float(values.get("state_settle_max_frames", 0))),
            "scroll_to_x": float(values.get("scroll_to_x", 0)),
            "scroll_to_y": float(values.get("scroll_to_y", 0)),
        },
        "state": {
            "doc_lines": int(values.get("buffer_lines", 0)),
            "wrapped_rows": int(values.get("wrapped_rows", 0)),
            "text_revision": int(values.get("text_revision", 0)),
            "selection_line": int(values.get("selection_line", 0)),
            "selection_col": int(values.get("selection_col", 0)),
            "scroll_x": float(values.get("scroll_x", 0)),
            "scroll_y": float(values.get("scroll_y", 0)),
        },
    }
    if settings.get("kind"):
        actions = perf_diagnostics.read_actions(actions_file, settings["actions"])
        result["actions"] = actions["summary"]
        result["action_rows"] = actions["rows"]
        result["state"]["action_sequence"] = actions["sequence"]
        result["state"].update({key: value for key, value in values.items()
                                if key.startswith(("workload_", "diff_", "editor_", "scene_"))
                                or key == "code_scale"})
    elif result["measured_frames"] != frames:
        raise RuntimeError(f"workload mismatch: expected {frames}, got {result['measured_frames']}")
    if settings.get("scroll_lines") and result["action_count"] == 0:
        raise RuntimeError("scroll workload completed without sending any scroll actions")
    if renderer == "d3d11" and result["renderer_path"] != "commands":
        raise RuntimeError(f"expected D3D11 command renderer, got {result['renderer_path']!r}")
    if renderer == "software" and result["renderer_path"] != "none":
        raise RuntimeError(f"expected software renderer path 'none', got {result['renderer_path']!r}")
    if mode in ("metrics", "paced-metrics", "diagnostic"):
        result["metrics"] = summarize_metrics(metrics_file)
        if result["metrics"]["frames"] != result["measured_frames"]:
            raise RuntimeError("metrics row count does not match the completed redraw count")
        result["metrics_file"] = str(metrics_file)
        perf_diagnostics.write_timeline(run_dir)
    if mode == "diagnostic":
        if not (run_dir / "profile_summary.txt").exists():
            raise RuntimeError("diagnostic capture did not produce a summary")
        result["diagnostics"] = perf_diagnostics.build_profile(run_dir)
        if result["diagnostics"]["imbalanced_frames"]:
            raise RuntimeError("diagnostic draw scopes are imbalanced")
    if screenshot:
        if not screenshot_file.exists():
            raise RuntimeError(f"screenshot missing: {screenshot_file}")
        stability_files = [
            screenshot_file,
            screenshot_file.with_name(f"{screenshot_file.stem}-stability-2{screenshot_file.suffix}"),
            screenshot_file.with_name(f"{screenshot_file.stem}-stability-3{screenshot_file.suffix}"),
        ]
        for path in stability_files:
            if not path.exists():
                raise RuntimeError(f"stability screenshot missing: {path}")
        hashes = [sha256(path) for path in stability_files]
        if len(set(hashes)) != 1:
            raise RuntimeError(
                f"static frame instability detected for {scenario}: "
                + ", ".join(f"{path.name}={digest}" for path, digest in zip(stability_files, hashes))
            )
        result["screenshot"] = str(screenshot_file)
        result["stability_screenshots"] = [str(path) for path in stability_files]
        if settings.get("capture_actions"):
            checkpoints = sorted(run_dir.glob("action-*.png"))
            expected = {f"action-{index:02d}" for index in settings["capture_checkpoints"]}
            if {path.stem for path in checkpoints} != expected:
                raise RuntimeError(
                    f"action captures did not match checkpoints: {sorted(expected)}"
                )
            result["action_screenshots"] = {path.stem: str(path) for path in checkpoints}
        if scenario == "glyph-cache-growth":
            with Image.open(screenshot_file) as capture:
                pixels = capture.convert("RGB")
                with image_metadata_file.open(newline="", encoding="utf-8") as metadata:
                    sample = next(csv.DictReader(metadata))
                x, y, reference_x, width, height = (
                    int(sample[key]) for key in ("x", "y", "reference_x", "w", "h")
                )
                cold = pixels.crop((x, y, x + width, y + height))
                warm = pixels.crop((reference_x, y, reference_x + width, y + height))
                if len(cold.getcolors(width * height) or []) < 2:
                    raise RuntimeError("glyph cache scene contains no visible glyphs")
                # Equal glyph coverage at different screen positions can
                # differ by one channel unit after GPU blend rounding.
                # Golden comparisons and repeated captures remain exact.
                difference = ImageChops.difference(cold, warm)
                if any(high > 1 for _, high in difference.getextrema()):
                    raise RuntimeError("glyph cache growth changed rendered pixels")
            result["glyph_cache_growth"] = "passed"
        if scenario in ("image-filtering", "terminal-images"):
            with Image.open(screenshot_file) as capture:
                pixels = capture.convert("RGB")
                with image_metadata_file.open(newline="", encoding="utf-8") as metadata:
                    for sample in csv.DictReader(metadata):
                        actual = pixels.getpixel((int(sample["x"]), int(sample["y"])))
                        expected = tuple(int(sample[channel]) for channel in ("r", "g", "b"))
                        if any(abs(a - e) > 3 for a, e in zip(actual, expected)):
                            raise RuntimeError(
                                f"{scenario} failed: {sample['name']}: expected {expected}, got {actual}"
                            )
            result[scenario.replace("-", "_")] = "passed"
        if scenario == "terminal-blocks":
            with Image.open(screenshot_file) as capture:
                pixels = capture.convert("RGB")
                with image_metadata_file.open(newline="", encoding="utf-8") as metadata:
                    for sample in csv.DictReader(metadata):
                        x, y = int(sample["x"]), int(sample["y"])
                        expected = tuple(int(sample[channel]) for channel in ("r", "g", "b"))
                        def matches(color, tolerance=1):
                            return all(abs(a - e) <= tolerance for a, e in zip(color, expected))
                        if sample["kind"] == "cursor_ink":
                            reference = tuple(int(sample[f"reference_{channel}"]) for channel in ("r", "g", "b"))
                            cursor = tuple(int(sample[f"cursor_{channel}"]) for channel in ("r", "g", "b"))
                            ink = [(px, py) for py in range(y, y + int(sample["h"]))
                                   for px in range(x, x + int(sample["w"]))
                                   if all(abs(a - e) <= 3 for a, e in zip(pixels.getpixel((px, py)), reference))]
                            if not ink:
                                raise RuntimeError(f"terminal cursor reference has no full ink: {sample['name']}")
                            target_dx = int(sample["target_x"]) - x
                            covered = {px for px in range(x, x + int(sample["w"]))
                                       if all(abs(a - e) <= 1 for a, e in
                                              zip(pixels.getpixel((px + target_dx, y)), cursor))}
                            if not covered:
                                raise RuntimeError(f"terminal block cursor is not opaque: {sample['name']}")
                            checked = 0
                            for px, py in ink:
                                if px not in covered:
                                    continue
                                checked += 1
                                actual = pixels.getpixel((px + target_dx, py))
                                if not matches(actual, 3):
                                    raise RuntimeError(
                                        f"terminal cursor text lacks contrast: {sample['name']} at {px},{py}: "
                                        f"expected {expected}, got {actual}"
                                    )
                            if not checked:
                                raise RuntimeError(f"terminal cursor covers no reference ink: {sample['name']}")
                        elif sample["kind"] == "grid_ink":
                            # The glyph has ink in its own cell and none in the
                            # two cells after it, where a drifted glyph lands.
                            w, h = int(sample["w"]), int(sample["h"])
                            def has_ink(left, width):
                                return any(not matches(pixels.getpixel((px, py)), 24)
                                           for py in range(y, y + h)
                                           for px in range(left, left + width))
                            if not has_ink(x, w):
                                raise RuntimeError(f"terminal grid cell has no ink: {sample['name']}")
                            if has_ink(int(sample["target_x"]), 2 * w):
                                raise RuntimeError(f"terminal grid glyph drifted past its cell: {sample['name']}")
                        elif sample["kind"] == "coverage":
                            count = sum(matches(pixels.getpixel((px, py)))
                                        for py in range(y, y + int(sample["h"]))
                                        for px in range(x, x + int(sample["w"])))
                            if count != int(sample["count"]):
                                raise RuntimeError(f"terminal shade coverage failed: {sample}: got {count}")
                        elif not matches(pixels.getpixel((x, y))):
                            raise RuntimeError(
                                f"terminal block pixels failed: {sample['name']} at {x},{y}: "
                                f"expected {expected}, got {pixels.getpixel((x, y))}"
                            )
            result["terminal_blocks"] = "passed"
        if scenario == "font-raster-correctness":
            fixtures = read_font_raster_metadata(raster_metadata_file)
            result["font_raster"] = analyze_font_raster_seams(
                screenshot_file, fixtures, int(settings["seam_channel_threshold"]),
            )
            if (renderer == "d3d11" and mode == "metrics"
                    and result["metrics"].get("texture_uploads_max", 0) > 0):
                result["font_raster"]["passed"] = False
                result["font_raster"]["failures"].append({
                    "error": "glyph texture uploads continued after warm-up",
                    "texture_uploads_max": result["metrics"]["texture_uploads_max"],
                })
            result["font_raster_metadata"] = str(raster_metadata_file)
    return result


def summarize_case_lifecycle(cases: list[dict[str, Any]]) -> dict[str, float]:
    lifecycle_rows = [case.get("lifecycle", {}) for case in cases if case.get("lifecycle")]
    if not lifecycle_rows:
        return {}
    lifecycle = summarize_runs(lifecycle_rows)
    launch_to_plugin = statistics.median(
        float(case.get("launch_to_plugin_loaded_ms") or 0) for case in cases
    )
    lifecycle["launch_to_plugin_loaded_ms"] = launch_to_plugin
    if "first_ready_frame_ms" in lifecycle:
        lifecycle["startup_total_ms"] = launch_to_plugin + lifecycle["first_ready_frame_ms"]
    return lifecycle


def states_consistent(states: Iterable[dict[str, Any] | None]) -> bool:
    """Require every captured observable state to match exactly."""
    captured = list(states)
    return bool(captured) and all(state == captured[0] for state in captured)


def run_case_safely(**kwargs: Any) -> dict[str, Any]:
    try:
        return run_case(**kwargs)
    except BenchmarkCaseError as exc:
        return exc.details
    except Exception as exc:
        run_dir = Path(kwargs.get("run_dir", ""))
        heartbeat = read_key_values(run_dir / "heartbeat.txt") if run_dir else {}
        return {
            "status": "failed",
            "failure_kind": "harness_error",
            "error": str(exc),
            "scenario": str(kwargs.get("scenario", "unknown")),
            "mode": str(kwargs.get("mode", "unknown")),
            "run_dir": str(run_dir),
            "last_phase": heartbeat.get("phase", "unknown"),
            "heartbeat": heartbeat,
            "lifecycle": read_lifecycle(run_dir / "lifecycle.csv") if run_dir else {},
            "resources": summarize_resource_samples(run_dir / "resources.csv") if run_dir else {},
            "performance_penalty": "invalid",
        }


def run_case_pair(reference_exe: Path | None, references: dict[str, list], **kwargs: Any) -> dict[str, Any]:
    if reference_exe is None:
        return run_case_safely(**kwargs)
    directory = kwargs["run_dir"]
    reference_args = dict(kwargs, exe=reference_exe, screenshot=False,
                          run_dir=directory.with_name("reference-" + directory.name),
                          user=kwargs["user"].with_name("reference-" + kwargs["user"].name))
    # Alternate order so the candidate does not always receive the warmer machine.
    candidate = None
    if len(references.get(kwargs["mode"], [])) % 2 == 1:
        candidate = run_case_safely(**kwargs)
    reference = run_case_safely(**reference_args)
    references.setdefault(kwargs["mode"], []).append(reference)
    if reference.get("status") != "passed":
        return dict(reference, failure_kind="reference_" + reference.get("failure_kind", "failed"))
    return candidate if candidate is not None else run_case_safely(**kwargs)


def summarize_measurements(runs: dict[str, list]) -> dict[str, Any]:
    throughput, metrics = runs["throughput"], runs.get("metrics", [])
    result = {
        "active_fps": statistics.median(item["active_fps"] for item in throughput),
        "active_fps_runs": [item["active_fps"] for item in throughput],
        "metrics": summarize_runs([item["metrics"] for item in metrics]),
        "lifecycle": summarize_case_lifecycle(throughput),
        "state": throughput[0].get("state"),
        "actions": {
            name: summarize_runs([item["actions"][name] for item in throughput])
            for name in throughput[0].get("actions", {})
        },
        "runs": runs,
    }
    if runs.get("paced-metrics"):
        paced = runs["paced-metrics"]
        result["paced"] = {
            "active_fps": statistics.median(item["active_fps"] for item in paced),
            "metrics": summarize_runs([item["metrics"] for item in paced]),
        }
    return result


def compare_image(baseline: Path, current: Path, output_json: Path) -> dict[str, Any]:
    completed = run([
        "powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
        "-File", str(IMAGE_COMPARATOR), "-Baseline", str(baseline),
        "-Current", str(current), "-OutputJson", str(output_json),
        "-PixelTolerance", "0", "-MaxMismatchedPixels", "0",
        "-IgnoreEdgePixels", "0", "-AllowVisualMismatch",
    ])
    return json.loads(completed.stdout)


def compare_action_captures(
    captures: dict[str, str], golden_root: Path, scenario: str,
    renderer: str, run_dir: Path,
) -> dict[str, dict[str, Any]]:
    diffs = {}
    for name, path in captures.items():
        golden = golden_root / f"{scenario}-{renderer}-{name}.png"
        if not golden.exists():
            diffs[name] = {"visual_pass": False, "error": "missing golden"}
        else:
            diffs[name] = compare_image(
                golden, Path(path), run_dir / f"{name}-visual-diff.json",
            )
    return diffs


def machine_info(exe: Path, fixture: Path) -> dict[str, Any]:
    return {
        "node": platform.node(),
        "platform": platform.platform(),
        "processor": platform.processor(),
        "ui_thread_policy": "highest allowed logical CPU; above-normal thread priority",
        "python": platform.python_version(),
        "exe_sha256": sha256(exe),
        "fixture_sha256": sha256(fixture),
    }


def repository_info() -> dict[str, Any]:
    revision = run(["git", "rev-parse", "HEAD"], check=False).stdout.strip()
    status = run(["git", "status", "--short"], check=False).stdout.splitlines()
    return {"revision": revision, "dirty": bool(status), "changed_paths": status}


def timing_mode(metric: str) -> str | None:
    if metric.startswith("paced_") and ("_ms" in metric or metric.endswith("fps")):
        return "paced-metrics"
    if metric in ("active_fps", "startup_total_ms") or metric.startswith("action."):
        return "throughput"
    return "metrics" if "_ms" in metric else None


def paired_timing_confidence(now: dict, before: dict, metric: str) -> dict[str, float] | None:
    mode = timing_mode(metric)
    groups = now.get("runs") or {"throughput": now.get("throughput_runs", []),
                                 "metrics": now.get("metric_runs", []),
                                 "paced-metrics": now.get("paced", {}).get("runs", [])}
    pairs = list(zip(groups.get(mode, []), before.get("runs", {}).get(mode, [])))

    def value(item: dict) -> float | None:
        if metric in ("active_fps", "paced_active_fps"):
            return item.get("active_fps")
        if metric == "startup_total_ms":
            return summarize_case_lifecycle([item]).get(metric)
        if metric.startswith("action."):
            name, statistic = metric[7:].rsplit(".", 1)
            return item.get("actions", {}).get(name, {}).get(statistic)
        key = metric.removeprefix("paced_")
        return item.get("metrics", {}).get(key)

    values = [(value(a), value(b)) for a, b in pairs]
    if len(values) < 2 or any(a is None or b is None for a, b in values):
        return None
    direction = -1 if metric in HIGHER_IS_BETTER else 1
    differences = [(a - b) * direction for a, b in values]
    # One-sided 95% Student t bounds, with each process as one observation.
    # The n=10 value remains conservative for larger samples.
    critical = {2: 6.314, 3: 2.920, 4: 2.353, 5: 2.132, 6: 2.015,
                7: 1.943, 8: 1.895, 9: 1.860}.get(len(pairs), 1.833)

    def lower(values: list[float]) -> float:
        return statistics.mean(values) - critical * statistics.stdev(values) / math.sqrt(len(values))

    result = {"pairs": len(pairs), "absolute_lower_95": lower(differences)}
    if all(b > 0 for _, b in values):
        result["relative_lower_95"] = lower([
            difference / pair[1] for difference, pair in zip(differences, values)
        ])
    return result


def uncertain_pairs(scenario: str, mode: str, runs: dict, references: dict) -> bool:
    current = summarize_measurements(runs)
    current.update(status="passed", reference=summarize_measurements(references))
    findings = compare_performance({"scenarios": {scenario: current}},
                                   {"scenarios": {scenario: current["reference"]}})
    return any(item["status"] == "inconclusive" and timing_mode(item["metric"]) == mode
               for item in findings)


def compare_performance(current: dict[str, Any], baseline: dict[str, Any]) -> list[dict[str, Any]]:
    findings: list[dict[str, Any]] = []
    for scenario, now in current["scenarios"].items():
        if now.get("status") != "passed":
            findings.append({
                "scenario": scenario,
                "metric": "reliability",
                "status": "regression",
                "current": 1.0,
                "baseline": 0.0,
                "relative_change": 1.0,
            })
            continue
        before = baseline.get("scenarios", {}).get(scenario)
        if not before:
            findings.append({"scenario": scenario, "metric": "baseline", "status": "missing"})
            continue
        if before.get("state") is not None and now.get("state") != before.get("state"):
            findings.append({
                "scenario": scenario,
                "metric": "observable_state",
                "status": "regression",
                "current": 1.0,
                "baseline": 0.0,
                "relative_change": 1.0,
                "current_state": now.get("state"),
                "baseline_state": before.get("state"),
            })
        before = now.get("reference", before)
        pairs = {"active_fps": (now["active_fps"], before["active_fps"])}
        lower_limits = dict(LOWER_IS_BETTER)
        if scenario in perf_workloads.EDITOR_SCENARIOS:
            # Forty action frames can contain one unrelated scheduling stall.
            # Keep the relative check, but require an observable slowdown.
            lower_limits["frame_ms_p95"] = (0.08, 1.0)
            lower_limits["draw_emit_ms_p95"] = (0.08, 0.75)
            lower_limits["renderer_end_ms_p95"] = (0.08, 0.5)
            lower_limits["update_ms_p95"] = (0.12, 1.0)
            if scenario == "editor-fuzzy-open":
                # Eight queries make p95 depend on one frame. Median and FPS
                # remain strict; require a larger change in the tail.
                lower_limits["frame_ms_p95"] = (0.08, 3.0)
                lower_limits["draw_emit_ms_p95"] = (0.08, 2.5)
        for action, values in now.get("actions", {}).items():
            for stat in ("latency_ms_p50", "latency_ms_p95"):
                if stat not in values:
                    continue
                metric = f"action.{action}.{stat}"
                previous = before.get("actions", {}).get(action, {})
                if stat not in previous:
                    findings.append({"scenario": scenario, "metric": metric, "status": "missing"})
                    continue
                pairs[metric] = (values[stat], previous[stat])
                lower_limits[metric] = (0.10, 2.0)
        if now.get("paced") and before.get("paced"):
            pairs["paced_active_fps"] = (
                now["paced"]["active_fps"], before["paced"]["active_fps"]
            )
            pairs["paced_interval_ms_p95"] = (
                now["paced"]["metrics"]["interval_ms_p95"],
                before["paced"]["metrics"]["interval_ms_p95"],
            )
            # Report maxima, but do not compare single scheduling outliers.
            # P95 and sustained missed-frame fractions remain gated.
            pairs["paced_interval_over_33_33_fraction"] = (
                now["paced"]["metrics"].get("interval_over_33_33_fraction", 0),
                before["paced"]["metrics"].get("interval_over_33_33_fraction", 0),
            )
        if now.get("lifecycle") and before.get("lifecycle"):
            pairs["startup_total_ms"] = (
                now["lifecycle"].get("startup_total_ms", 0),
                before["lifecycle"].get("startup_total_ms", 0),
            )
        for metric in LOWER_IS_BETTER:
            if metric in now["metrics"] and metric in before.get("metrics", {}):
                pairs[metric] = (now["metrics"][metric], before["metrics"][metric])
        for metric in HIGHER_IS_BETTER:
            if metric != "active_fps" and metric in now["metrics"] and metric in before.get("metrics", {}):
                pairs[metric] = (now["metrics"][metric], before["metrics"][metric])
        for metric, (value, reference) in pairs.items():
            relative = (
                (value - reference) / reference if reference
                else 1.0 if value > 0
                else -1.0 if value < 0
                else 0.0
            )
            if metric in lower_limits:
                rel_limit, abs_limit = lower_limits[metric]
                failed = value - reference > abs_limit and relative > rel_limit
            else:
                rel_limit, abs_limit = HIGHER_IS_BETTER[metric]
                if metric == "active_fps":
                    rel_limit = max(
                        rel_limit,
                        2 * relative_mad(now.get("active_fps_runs", [])),
                        2 * relative_mad(before.get("active_fps_runs", [])),
                    )
                failed = reference - value > abs_limit and -relative > rel_limit
            status = "regression" if failed else "pass"
            confidence = None
            if failed and timing_mode(metric) and now.get("reference"):
                confidence = paired_timing_confidence(now, before, metric)
                if not confidence or confidence["absolute_lower_95"] <= abs_limit or (
                    confidence.get("relative_lower_95", math.inf) <= rel_limit
                ):
                    status = "inconclusive"
            findings.append({
                "scenario": scenario,
                "metric": metric,
                "current": value,
                "baseline": reference,
                "relative_change": relative,
                "relative_limit": rel_limit,
                "status": status,
                "paired_confidence": confidence,
            })
    for item in findings:
        scenario = current.get("scenarios", {}).get(item.get("scenario"), {})
        if (item.get("metric") == "active_fps"
                and item.get("status") == "regression"
                and not scenario.get("throughput_stable", True)):
            item["status"] = "inconclusive"
    return findings


def markdown_report(report: dict[str, Any]) -> str:
    hard_failure = report.get("budget_failed") or any(
        case.get("status") == "failed" for case in report.get("scenarios", {}).values()
    ) or any(
        item.get("status") in ("regression", "missing")
        for item in report.get("performance_findings", [])
    ) or any(
        scenario.get("visual", {}).get("status") in ("regression", "missing", "not_updated")
        for scenario in report.get("scenarios", {}).values()
    ) or report.get("baseline_status") == "missing" or any(
        value is False for value in report.get("baseline_compatibility", {}).values()
    )
    verdict = (
        "PASS" if report["passed"] else
        "INCONCLUSIVE" if report.get("inconclusive") and not hard_failure else
        "FAIL"
    )
    lines = [
        "# Anvil render performance gate",
        "",
        f"- Suite: `{report['suite']}`",
        f"- Renderer: `{report.get('renderer', 'd3d11')}`",
        f"- Performance baseline: `{report.get('baseline_status', 'compared')}`",
        f"- Timing reference: `{'paired replay' if report.get('reference_exe') else 'stored measurements'}`",
        f"- Result: **{verdict}**",
        f"- Absolute budget flags: {sum(len(case.get('red_flags', [])) for case in report['scenarios'].values())}",
        f"- Run directory: `{report['run_dir']}`",
        "",
        "| Scenario | Active FPS | Paced FPS | Startup ready | Metrics tax | Frame p50 | Frame p95 | Frame max | >33ms | Draw p50 | Renderer p50 | Visual |",
        "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|",
    ]
    for name, scenario in report["scenarios"].items():
        if scenario.get("status") != "passed":
            failures = scenario.get("failures", [])
            detail = failures[0] if failures else scenario
            lines.append(
                f"| {name} | FAIL | FAIL | FAIL | n/a | n/a | n/a | n/a | n/a | n/a | n/a | "
                f"{detail.get('failure_kind', 'failed')} ({detail.get('last_phase', 'unknown')}) |"
            )
            continue
        metrics = scenario["metrics"]
        visual = scenario.get("visual", {}).get("status", "n/a")
        lines.append(
            f"| {name} | {scenario['active_fps']:.1f} | "
            f"{scenario.get('paced', {}).get('active_fps', 0):.1f} | "
            f"{scenario.get('lifecycle', {}).get('startup_total_ms', 0):.1f} ms | "
            f"{scenario['telemetry_overhead_fraction']:.1%} | "
            f"{metrics['frame_ms_p50']:.3f} | "
            f"{metrics['frame_ms_p95']:.3f} | {metrics.get('frame_ms_max', 0):.3f} | "
            f"{metrics.get('interval_over_33_33_count', 0):.0f} | "
            f"{metrics['draw_emit_ms_p50']:.3f} | "
            f"{metrics['renderer_end_ms_p50']:.3f} | {visual} |"
        )
    action_cases = [(name, action, values) for name, case in report["scenarios"].items()
                    for action, values in case.get("actions", {}).items()]
    if action_cases:
        lines.extend(["", "## Action latency (unprofiled)", "",
                      "| Scenario | Action | Count | Dispatch p95 | Ready p95 | Completed p50 | Completed p95 | Visible p50 | Visible p95 | Completed max |",
                      "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|"])
        for name, action, values in action_cases:
            visible = [f"{values[key]:.3f}" if key in values else "—"
                       for key in ("visible_ms_p50", "visible_ms_p95")]
            lines.append(f"| {name} | {action} | {values['latency_ms_count']:.0f} | "
                         f"{values['dispatch_ms_p95']:.3f} | {values['ready_ms_p95']:.3f} | "
                         f"{values['latency_ms_p50']:.3f} | {values['latency_ms_p95']:.3f} | "
                         f"{visible[0]} | {visible[1]} | "
                         f"{values['latency_ms_max']:.3f} |")
    flags = [dict(scenario=name, **flag) for name, case in report["scenarios"].items()
             for flag in case.get("red_flags", [])]
    if flags:
        lines.extend(["", "## Absolute budget flags", "",
                      "These flags show measured costs. They do not prove a cause.", ""])
        for flag in sorted(flags, key=lambda item: item["ratio"], reverse=True)[:20]:
            lines.append(f"- `{flag['scenario']}` `{flag.get('action') or 'frame'}` "
                         f"`{flag['metric']}`: {flag['value']:.2f} ms; budget {flag['budget']:.2f} ms.")
    if report.get("diagnose"):
        lines.extend(["", "Open `report.html` for ranked draw scopes, flame graphs, timelines, and raw captures."])
    regressions = [item for item in report.get("performance_findings", []) if item["status"] == "regression"]
    if regressions:
        lines.extend(["", "## Regressions", ""])
        for item in regressions:
            lines.append(
                f"- `{item['scenario']}` `{item['metric']}`: {item['baseline']:.3f} -> "
                f"{item['current']:.3f} ({item['relative_change']:+.1%})"
            )
    inconclusive = [
        item for item in report.get("performance_findings", [])
        if item["status"] == "inconclusive"
    ]
    if inconclusive:
        lines.extend(["", "## Inconclusive under system load", ""])
        for item in inconclusive:
            lines.append(
                f"- `{item['scenario']}` `{item['metric']}`: {item['baseline']:.3f} -> "
                f"{item['current']:.3f} ({item['relative_change']:+.1%})"
            )
    return "\n".join(lines) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--suite", choices=sorted(SUITES), default="quick")
    parser.add_argument("--scenario", choices=sorted(SCENARIOS), action="append",
                        help="run this scenario instead of a suite; repeat to run several")
    parser.add_argument("--renderer", choices=("d3d11", "software"), default="d3d11")
    parser.add_argument("--runs", type=int)
    parser.add_argument("--metrics-runs", type=int)
    parser.add_argument("--paced-runs", type=int)
    parser.add_argument("--max-runs", type=int, default=9)
    parser.add_argument("--frames", type=int)
    parser.add_argument("--warmup-frames", type=int)
    parser.add_argument("--timeout-seconds", type=int,
                        help="hard wall-clock deadline for each benchmark process")
    parser.add_argument("--startup-timeout-seconds", type=int, default=30,
                        help="deadline for the first in-app heartbeat")
    parser.add_argument("--heartbeat-timeout-seconds", type=int, default=15,
                        help="terminate when an in-app heartbeat stops advancing")
    parser.add_argument("--user-state-mode", choices=("clean", "reuse"), default="clean",
                        help="fresh USERDIR per process or reuse it across repetitions")
    parser.add_argument("--specimen", type=Path,
                        help="private local file copied into the isolated run; its path is not reported")
    parser.add_argument("--baseline", type=Path)
    parser.add_argument("--golden-root", type=Path)
    parser.add_argument("--update-baseline", action="store_true")
    parser.add_argument("--update-goldens", action="store_true")
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--no-visual", action="store_true")
    parser.add_argument("--video", action="store_true",
                        help="record one explicit visual repro instead of running the performance gate")
    parser.add_argument("--diagnose", action="store_true",
                        help="repeat each workload with draw scopes and LuaJIT stack samples")
    parser.add_argument("--report-only", action="store_true",
                        help="report costs and budget flags without requiring a local baseline")
    parser.add_argument("--actions", type=int, help="measured actions per stress workload (first-open stays one)")
    parser.add_argument("--action-timeout-seconds", type=int, default=30)
    parser.add_argument("--frame-budget-ms", type=float, default=6.06)
    parser.add_argument("--action-budget-ms", type=float, default=100)
    parser.add_argument("--fail-on-budget", action="store_true",
                        help="return failure when an absolute action or frame budget is exceeded")
    args = parser.parse_args()
    # Acceptance checks enforce budgets. Report-only runs keep their explicit opt-in.
    args.fail_on_budget = args.fail_on_budget or not args.report_only

    if os.name != "nt":
        raise RuntimeError("the isolated D3D11 gate requires Windows")
    stress = args.suite in ("stress", "interactive", "diff") or any(
        name in perf_workloads.SCENARIOS for name in args.scenario or ())
    selected_scenarios = list(dict.fromkeys(args.scenario)) if args.scenario else SUITES[args.suite]
    legacy_scoring = (uses_performance_baseline(args.renderer) and not args.report_only
                      and any(name in STANDARD_SCENARIOS for name in selected_scenarios))
    full = args.suite == "full"
    runs = args.runs if args.runs is not None else (5 if full else 3)
    metrics_runs = args.metrics_runs if args.metrics_runs is not None else 3
    paced_runs = args.paced_runs if args.paced_runs is not None else 1
    # Quick and full suites use identical per-scenario workloads so both can
    # compare against one full-suite baseline. Quick is faster by selecting
    # fewer scenarios and repetitions, not by changing the workload.
    frames = args.frames if args.frames is not None else (
        120 if stress and not legacy_scoring else LEGACY_MEASURE_FRAMES)
    warmup_frames = args.warmup_frames if args.warmup_frames is not None else (
        20 if stress and not legacy_scoring else LEGACY_WARMUP_FRAMES)
    if (runs < 1 or metrics_runs < 1 or paced_runs < 1 or frames < 2
            or warmup_frames < 1 or args.max_runs < 1):
        parser.error("run and frame counts must be positive")
    if ((args.timeout_seconds is not None and args.timeout_seconds < 1)
            or args.startup_timeout_seconds < 1 or args.heartbeat_timeout_seconds < 1):
        parser.error("watchdog timeouts must be positive")
    if args.max_runs < runs:
        parser.error("--max-runs must be greater than or equal to --runs")
    if args.update_baseline and not uses_performance_baseline(args.renderer):
        parser.error("software runs do not use a performance baseline")
    if args.report_only and (args.update_baseline or args.update_goldens):
        parser.error("report-only runs cannot update baselines or goldens")
    if (args.actions is not None and args.actions < 1) or args.action_timeout_seconds < 1:
        parser.error("action counts and timeouts must be positive")
    if any(not math.isfinite(value) or value <= 0 for value in (args.frame_budget_ms, args.action_budget_ms)):
        parser.error("budgets must be finite and positive")

    if legacy_scoring and (frames < LEGACY_MEASURE_FRAMES or warmup_frames < LEGACY_WARMUP_FRAMES):
        parser.error(
            "short legacy runs are smoke checks; use --report-only, or at least "
            f"{LEGACY_MEASURE_FRAMES} frames and {LEGACY_WARMUP_FRAMES} warmup frames")
    if args.actions is not None and any(
        name in perf_workloads.EDITOR_SCENARIOS for name in selected_scenarios
    ):
        parser.error("editor regression scenes use fixed actions and checkpoints")
    if args.video and (not args.scenario or len(selected_scenarios) != 1
                       or not SCENARIOS[selected_scenarios[0]].get("video")):
        parser.error("--video requires a video-enabled --scenario")
    if not args.video and any(SCENARIOS[name].get("video") for name in selected_scenarios):
        parser.error("video scenarios require --video")
    if args.user_state_mode == "reuse" and any(SCENARIOS[name].get("kind") == "open" for name in selected_scenarios):
        parser.error("first-open workloads require --user-state-mode clean")
    suite_label = f"scenario:{','.join(selected_scenarios)}" if args.scenario else args.suite
    specimen_selected = any(name in SPECIMEN_SCENARIOS for name in selected_scenarios)
    if specimen_selected and not args.specimen:
        parser.error("specimen scenarios require --specimen PATH")
    if args.specimen and not specimen_selected:
        parser.error("--specimen is only valid with --suite specimen or a specimen scenario")
    specimen_source = args.specimen.expanduser().resolve() if args.specimen else None
    if specimen_source and not specimen_source.is_file():
        parser.error(f"specimen is not a regular file: {specimen_source}")
    specimen_digest = sha256(specimen_source) if specimen_source else None
    local_specimen_root = (
        RESULTS_ROOT / "specimen-baselines" / specimen_digest / args.user_state_mode
        if specimen_digest else None
    )
    editor_names = [name for name in selected_scenarios if name in perf_workloads.EDITOR_SCENARIOS]
    if editor_names and len(editor_names) != len(selected_scenarios):
        parser.error("editor regression scenes cannot run with other scenarios")
    editor_selected = bool(editor_names)
    diff_selected = all(SCENARIOS[name].get("kind") == "diff" for name in selected_scenarios)
    default_root = local_specimen_root or (EDITOR_BASELINE_ROOT if editor_selected else
                                          DIFF_BASELINE_ROOT if diff_selected else None)
    args.baseline = args.baseline or (
        default_root / "render_perf.json" if default_root else BASELINE_PATH
    )
    golden_root = args.golden_root or (
        default_root / "goldens" if default_root else GOLDEN_ROOT
    )

    baseline = None
    if args.baseline.exists():
        baseline = json.loads(args.baseline.read_text(encoding="utf-8"))
    reference_exe = None
    if baseline and uses_performance_baseline(args.renderer) and not (args.report_only or args.update_baseline):
        if not baseline.get("run_dir"):
            parser.error("baseline runtime snapshot is missing; establish a fresh baseline")
        reference_exe = Path(baseline["run_dir"]) / "app" / "bin" / "anvil.exe"
        if not reference_exe.is_file():
            parser.error("baseline runtime snapshot is missing; establish a fresh baseline")
        if sha256(reference_exe) != baseline.get("machine", {}).get("exe_sha256"):
            parser.error("baseline executable changed; establish a fresh baseline")
    baseline_scenario_names = set(
        SPECIMEN_SCENARIOS if specimen_selected else
        perf_workloads.EDITOR_SCENARIOS if editor_selected else
        SUITES["diff"] if diff_selected else SUITES["full"]
    )
    partial_baseline_update = set(selected_scenarios) != baseline_scenario_names
    if args.update_baseline and partial_baseline_update and not baseline:
        parser.error("partial baseline updates require an existing full baseline")

    if not args.no_build:
        build_anvil()

    run_id = time.strftime("%Y%m%d_%H%M%S") + f"_{os.getpid()}"
    run_root = RESULTS_ROOT / run_id
    app_root = run_root / "app"
    # Fuzzy Searcher displays absolute Project paths. Keep fixture paths
    # stable so exact-pixel goldens can compare separate private runs.
    work = EDITOR_BASELINE_ROOT / "fixture-work" if editor_selected else run_root / "work"
    user = run_root / "user"
    if editor_selected and work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)
    user.mkdir(parents=True)
    exe = copy_app_tree(app_root)
    fixture, tab_dir, _markdown_fixture = generate_fixture(work)
    # Startup Project services and Git status colors inspect the work root.
    # Keep their Git search inside the private run. The source checkout can
    # have large ignored directories and outside Git activity.
    run(["git", "init", "-q", str(work)])
    if args.video:
        scenario = selected_scenarios[0]
        if scenario == "markdown-callout-shift":
            fixture_name = "markdown-callout.md"
            source = "> [!NOTE] Callout words that wrap across several visual rows\n\nsentinel"
        elif scenario == "markdown-table-tour":
            fixture_name = "markdown-table.md"
            source = TABLE_TOUR_SOURCE
        elif SCENARIOS[scenario].get("fixture") == "video-open":
            fixture_name = "markdown-open-start.md"
            source = "# Start\n\nThe note opened before the measured open.\n"
            (work / "fixtures" / "markdown-open-note.md").write_text(
                open_note_source(SCENARIOS[scenario]["open_sections"]), encoding="utf-8"
            )
        else:
            fixture_name = "markdown-task.md"
            source = "- [ ] parent\n    - [ ] \n    - [ ] sibling\nplain\n"
        (work / "fixtures" / fixture_name).write_text(source, encoding="utf-8")
        case = run_case_safely(
            exe=exe, work=work, user=user, fixture=fixture, tab_dir=tab_dir,
            scenario=scenario, settings=SCENARIOS[scenario], renderer=args.renderer,
            mode="video", run_dir=run_root / scenario / "video-1",
            frames=2, warmup_frames=1, screenshot=False,
            total_timeout_seconds=args.timeout_seconds,
            startup_timeout_seconds=args.startup_timeout_seconds,
            heartbeat_timeout_seconds=args.heartbeat_timeout_seconds,
        )
        if case["status"] != "passed":
            print(f"Video replay failed: {case.get('error', case.get('failure_kind'))}")
            print(f"Artifacts: {case['run_dir']}")
            return 1
        video_dir = Path(case["run_dir"])
        video = video_dir / "repro.mp4"
        ffmpeg = shutil.which("ffmpeg")
        if not ffmpeg:
            raise RuntimeError("FFmpeg is required to encode the video")
        run([
            ffmpeg, "-y", "-loglevel", "error", "-framerate", "4",
            "-i", str(video_dir / "frames" / "frame-%04d.png"),
            "-vf", "scale=iw*2:ih*2:flags=neighbor",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
            str(video),
        ])
        print(f"Video: {video}")
        print(f"Frames: {case['frames']} ({video_dir / 'frames'})")
        print(f"Test failure visible: {'yes' if case['reproduced'] else 'no'}")
        return 0
    if "filetree-edit-repeat" in selected_scenarios:
        generate_filetree_fixture(work)
    if any(name.startswith("git-view") for name in selected_scenarios):
        generate_git_view_fixture(work)
    workload_manifests = {}
    for name in selected_scenarios:
        if name in perf_workloads.SCENARIOS:
            root = workload_root(work, name, SCENARIOS[name])
            workload_manifests[name] = perf_workloads.generate(root, SCENARIOS[name])
            (root / "manifest.json").write_text(json.dumps(workload_manifests[name], indent=2), encoding="utf-8")
    external_fixture = None
    specimen_metadata = None
    if specimen_source:
        external_fixture, specimen_metadata = copy_external_specimen(
            specimen_source, work / "private-specimen"
        )

    report: dict[str, Any] = {
        "schema": 2,
        "suite": suite_label,
        "run_id": run_id,
        "run_dir": str(run_root),
        "runs": runs,
        "metrics_runs": metrics_runs,
        "paced_runs": paced_runs,
        "frames": frames,
        "warmup_frames": warmup_frames,
        "user_state_mode": args.user_state_mode,
        "renderer": args.renderer,
        "machine": machine_info(exe, external_fixture or fixture),
        "specimen": specimen_metadata,
        "repository": repository_info(),
        "scenarios": {},
        "passed": True,
        "diagnose": args.diagnose,
        "report_only": args.report_only,
        "reference_exe": str(reference_exe) if reference_exe else None,
        "budgets": {"frame_ms": args.frame_budget_ms, "action_ms": args.action_budget_ms},
        "workload_manifests": workload_manifests,
    }

    if args.update_baseline and partial_baseline_update:
        baseline_scenarios = baseline.get("scenarios", {})
        untouched_scenarios = set(baseline_scenarios) - set(selected_scenarios)
        incompatible = []
        missing_scenarios = baseline_scenario_names - set(baseline_scenarios)
        if missing_scenarios - set(selected_scenarios):
            incompatible.append("the existing baseline is missing untouched scenarios")
        if baseline.get("machine", {}).get("node") != report["machine"]["node"]:
            incompatible.append("machine")
        if (baseline.get("machine", {}).get("fixture_sha256")
                != report["machine"]["fixture_sha256"]):
            incompatible.append("fixture")
        if baseline.get("frames") != frames or baseline.get("warmup_frames") != warmup_frames:
            incompatible.append("frame counts")
        if baseline.get("user_state_mode", "clean") != args.user_state_mode:
            incompatible.append("user state mode")
        if baseline.get("renderer", "d3d11") != args.renderer:
            incompatible.append("renderer")
        if any(
            performance_workload_settings(
                baseline_scenarios.get(name, {}).get("settings", {})
            ) != performance_workload_settings(SCENARIOS[name])
            for name in untouched_scenarios
        ):
            incompatible.append("untouched scenario settings")
        if incompatible:
            parser.error(
                "partial baseline update is incompatible with the existing baseline: "
                + ", ".join(incompatible)
            )

    for scenario in selected_scenarios:
        settings = dict(SCENARIOS[scenario])
        if settings.get("kind"):
            settings["fixture_sha256"] = workload_manifests[scenario]["sha256"]
            if args.actions and settings["kind"] != "open":
                settings["actions"] = args.actions
        case_watchdogs = {
            "total_timeout_seconds": args.timeout_seconds,
            "startup_timeout_seconds": args.startup_timeout_seconds,
            "heartbeat_timeout_seconds": args.heartbeat_timeout_seconds,
            "action_timeout_seconds": args.action_timeout_seconds,
        }
        throughput_runs = []
        reference_runs: dict[str, list] = {}
        case_failures = []
        def case_user(mode: str, index: int) -> Path:
            if args.user_state_mode == "reuse":
                return user / f"{scenario}-reused"
            return user / f"{scenario}-{mode}-{index}"
        state_primer = None
        if args.user_state_mode == "reuse":
            print(f"[{scenario}] user-state primer", flush=True)
            state_primer = run_case_pair(reference_exe, {},
                exe=exe, work=work, user=case_user("primer", 0),
                fixture=fixture, external_fixture=external_fixture,
                tab_dir=tab_dir, scenario=scenario, settings=settings,
                renderer=args.renderer,
                mode="throughput", run_dir=run_root / scenario / "state-primer",
                frames=2, warmup_frames=1, screenshot=False,
                **case_watchdogs,
            )
            if state_primer.get("status") != "passed":
                report["scenarios"][scenario] = {
                    "status": "failed", "settings": settings,
                    "failures": [state_primer], "state_primer": state_primer,
                }
                report["passed"] = False
                print(
                    f"  primer: {state_primer.get('failure_kind', 'failed')} "
                    f"phase={state_primer.get('last_phase', 'unknown')}", flush=True,
                )
                continue
        print(f"[{scenario}] throughput runs: {runs} minimum", flush=True)
        while True:
            index = len(throughput_runs) + 1
            case = run_case_pair(reference_exe, reference_runs,
                exe=exe, work=work, user=case_user("throughput", index),
                fixture=fixture, external_fixture=external_fixture,
                tab_dir=tab_dir, scenario=scenario, settings=settings,
                renderer=args.renderer,
                mode="throughput", run_dir=run_root / scenario / f"throughput-{index}",
                frames=frames, warmup_frames=warmup_frames, screenshot=False,
                **case_watchdogs,
            )
            if case.get("status") != "passed":
                case_failures.append(case)
                print(
                    f"  run {index}: {case.get('failure_kind', 'failed')} "
                    f"phase={case.get('last_phase', 'unknown')}", flush=True,
                )
                break
            throughput_runs.append(case)
            print(f"  run {index}: {case['active_fps']:.1f} fps", flush=True)
            if len(throughput_runs) < runs:
                continue
            noise = relative_mad([item["active_fps"] for item in throughput_runs])
            if reference_runs:
                noise = max(noise, relative_mad([item["active_fps"] for item in reference_runs["throughput"]]))
            uncertain = reference_runs and uncertain_pairs(
                scenario, "throughput", {"throughput": throughput_runs}, reference_runs)
            if (args.report_only or not uses_performance_baseline(args.renderer)
                    or (noise <= 0.06 and not uncertain) or len(throughput_runs) >= args.max_runs):
                break
            print(f"  throughput noise {noise:.1%}, uncertain={bool(uncertain)}; adding a repetition", flush=True)

        if case_failures:
            report["scenarios"][scenario] = {
                "status": "failed", "settings": settings, "failures": case_failures,
                "throughput_runs": throughput_runs,
            }
            report["passed"] = False
            continue

        print(f"[{scenario}] metrics runs: {metrics_runs}", flush=True)
        metric_runs = []
        visual_run: dict[str, Any] | None = None
        while True:
            index = len(metric_runs) + 1
            take_screenshot = (
                index >= metrics_runs and settings["visual"] and not args.no_visual
                and not settings.get("capture_actions")
            )
            case = run_case_pair(reference_exe, reference_runs,
                exe=exe, work=work, user=case_user("metrics", index),
                fixture=fixture, external_fixture=external_fixture,
                tab_dir=tab_dir, scenario=scenario, settings=settings,
                renderer=args.renderer,
                mode="metrics", run_dir=run_root / scenario / f"metrics-{index}",
                frames=frames, warmup_frames=warmup_frames,
                screenshot=take_screenshot,
                **case_watchdogs,
            )
            if case.get("status") != "passed":
                case_failures.append(case)
                print(
                    f"  run {index}: {case.get('failure_kind', 'failed')} "
                    f"phase={case.get('last_phase', 'unknown')}", flush=True,
                )
                break
            metric_runs.append(case)
            if take_screenshot:
                visual_run = case
            print(
                f"  run {index}: frame p50={case['metrics']['frame_ms_p50']:.3f}ms "
                f"p95={case['metrics']['frame_ms_p95']:.3f}ms",
                flush=True,
            )
            if len(metric_runs) < metrics_runs:
                continue
            if reference_runs and len(metric_runs) < args.max_runs and uncertain_pairs(
                scenario, "metrics", {"throughput": throughput_runs, "metrics": metric_runs}, reference_runs
            ):
                print("  uncertain paired timing; automatically adding a repetition", flush=True)
                continue
            break

        if (not case_failures and settings["visual"] and not args.no_visual
                and settings.get("capture_actions")):
            print(f"[{scenario}] visual replay (excluded from scores)", flush=True)
            visual_run = run_case_safely(
                exe=exe, work=work, user=case_user("visual", 1),
                fixture=fixture, external_fixture=external_fixture,
                tab_dir=tab_dir, scenario=scenario, settings=settings,
                renderer=args.renderer,
                mode="visual", run_dir=run_root / scenario / "visual-1",
                frames=frames, warmup_frames=warmup_frames, screenshot=True,
                **case_watchdogs,
            )
            if visual_run.get("status") != "passed":
                case_failures.append(visual_run)
                print(
                    f"  visual replay: {visual_run.get('failure_kind', 'failed')} "
                    f"phase={visual_run.get('last_phase', 'unknown')}", flush=True,
                )

        if case_failures:
            report["scenarios"][scenario] = {
                "status": "failed", "settings": settings, "failures": case_failures,
                "throughput_runs": throughput_runs, "metric_runs": metric_runs,
            }
            report["passed"] = False
            continue

        scenario_report = {
            "status": "passed",
            "active_fps": statistics.median(item["active_fps"] for item in throughput_runs),
            "active_fps_runs": [item["active_fps"] for item in throughput_runs],
            "metrics_active_fps": statistics.median(item["active_fps"] for item in metric_runs),
            "metrics": summarize_runs([item["metrics"] for item in metric_runs]),
            "throughput_runs": throughput_runs,
            "metric_runs": metric_runs,
            "settings": settings,
            "lifecycle": summarize_case_lifecycle(throughput_runs),
            "resources": summarize_runs([
                item.get("resources", {}) for item in throughput_runs if item.get("resources")
            ]),
            "state": throughput_runs[0].get("state"),
            "state_primer": state_primer,
            "actions": {
                name: summarize_runs([item["actions"][name] for item in throughput_runs])
                for name in throughput_runs[0].get("actions", {})
            },
        }
        states = [item.get("state") for item in throughput_runs + metric_runs]
        if visual_run:
            states.append(visual_run.get("state"))
        scenario_report["state_consistent"] = states_consistent(states)
        if not scenario_report["state_consistent"]:
            scenario_report["status"] = "failed"
            scenario_report["failures"] = [{
                "failure_kind": "state_instability",
                "last_phase": "finished",
                "states": states,
            }]
            report["scenarios"][scenario] = scenario_report
            report["passed"] = False
            continue
        scenario_report["throughput_relative_mad"] = relative_mad(
            scenario_report["active_fps_runs"]
        )
        scenario_report["throughput_relative_spread"] = relative_spread(
            scenario_report["active_fps_runs"]
        )
        scenario_report["throughput_stable"] = scenario_report["throughput_relative_mad"] <= 0.06
        if (not args.report_only and uses_performance_baseline(args.renderer)
                and not scenario_report["throughput_stable"]):
            report["passed"] = False
        scenario_report["telemetry_overhead_fraction"] = (
            (scenario_report["active_fps"] - scenario_report["metrics_active_fps"])
            / scenario_report["active_fps"]
            if scenario_report["active_fps"] else 0.0
        )
        scenario_report["red_flags"] = perf_diagnostics.red_flags(
            scenario_report, args.frame_budget_ms, args.action_budget_ms)
        if args.diagnose:
            print(f"[{scenario}] diagnostic replay (excluded from scores)", flush=True)
            diagnostic = run_case_safely(
                exe=exe, work=work, user=case_user("diagnostic", 1),
                fixture=fixture, external_fixture=external_fixture, tab_dir=tab_dir,
                scenario=scenario, settings=settings, renderer=args.renderer,
                mode="diagnostic", run_dir=run_root / scenario / "diagnostic-1",
                frames=frames, warmup_frames=warmup_frames, screenshot=False, **case_watchdogs,
            )
            scenario_report["diagnostic_runs"] = [diagnostic]
            if diagnostic.get("status") != "passed":
                print(f"  diagnostic failed: {diagnostic.get('failure_kind')} "
                      f"phase={diagnostic.get('last_phase')}: {diagnostic.get('error', '')[:250]}", flush=True)
                scenario_report["status"] = "failed"
                scenario_report["failures"] = [diagnostic]
                report["passed"] = False
            elif not states_consistent([scenario_report["state"], diagnostic["state"]]):
                scenario_report["status"] = "failed"
                scenario_report["failures"] = [{"failure_kind": "diagnostic_state_instability",
                                                "states": [scenario_report["state"], diagnostic["state"]]}]
                report["passed"] = False
        if settings.get("paced"):
            print(f"[{scenario}] present-paced runs: {paced_runs}", flush=True)
            paced_results = []
            while True:
                index = len(paced_results) + 1
                case = run_case_pair(reference_exe, reference_runs,
                    exe=exe, work=work, user=case_user("paced", index),
                    fixture=fixture, external_fixture=external_fixture,
                    tab_dir=tab_dir, scenario=scenario, settings=settings,
                    renderer=args.renderer,
                    mode="paced-metrics", run_dir=run_root / scenario / f"paced-{index}",
                    frames=frames, warmup_frames=warmup_frames, screenshot=False,
                    **case_watchdogs,
                )
                if case.get("status") != "passed":
                    case_failures.append(case)
                    print(
                        f"  run {index}: {case.get('failure_kind', 'failed')} "
                        f"phase={case.get('last_phase', 'unknown')}", flush=True,
                    )
                    break
                paced_results.append(case)
                print(
                    f"  run {index}: {case['active_fps']:.1f} fps, "
                    f"interval p95={case['metrics']['interval_ms_p95']:.3f}ms",
                    flush=True,
                )
                if len(paced_results) < paced_runs:
                    continue
                if reference_runs and len(paced_results) < args.max_runs and uncertain_pairs(
                    scenario, "paced-metrics", {"throughput": throughput_runs, "metrics": metric_runs,
                                               "paced-metrics": paced_results}, reference_runs
                ):
                    print("  uncertain paced timing; automatically adding a repetition", flush=True)
                    continue
                break
            if case_failures:
                scenario_report["status"] = "failed"
                scenario_report["failures"] = case_failures
                report["passed"] = False
                report["scenarios"][scenario] = scenario_report
                continue
            scenario_report["paced"] = {
                "active_fps": statistics.median(item["active_fps"] for item in paced_results),
                "active_fps_runs": [item["active_fps"] for item in paced_results],
                "target_fps": statistics.median(item["target_fps"] for item in paced_results),
                "metrics": summarize_runs([item["metrics"] for item in paced_results]),
                "runs": paced_results,
            }
            scenario_report["paced"]["target_attainment"] = (
                scenario_report["paced"]["active_fps"]
                / scenario_report["paced"]["target_fps"]
                if scenario_report["paced"]["target_fps"] else 0.0
            )
        if reference_runs:
            scenario_report["reference"] = summarize_measurements(reference_runs)
            reference_states = [item.get("state") for group in reference_runs.values() for item in group]
            if not states_consistent(reference_states + [scenario_report["state"]]):
                scenario_report["status"] = "failed"
                scenario_report["failures"] = [{"failure_kind": "reference_state_instability"}]
                report["passed"] = False
            if relative_mad(scenario_report["reference"]["active_fps_runs"]) > 0.06:
                scenario_report["throughput_stable"] = False
                report["passed"] = False
        if visual_run:
            current = Path(visual_run["screenshot"])
            golden = golden_root / f"{scenario}-{args.renderer}.png"
            action_screenshots = visual_run.get("action_screenshots", {})
            if scenario == "font-raster-correctness":
                scenario_report["font_raster"] = visual_run["font_raster"]
                if not visual_run["font_raster"]["passed"]:
                    scenario_report["status"] = "failed"
                    scenario_report.setdefault("failures", []).append({
                        "failure_kind": "font_raster_seam",
                        "details": visual_run["font_raster"]["failures"],
                    })
                    report["passed"] = False
            if args.report_only:
                scenario_report["visual"] = {"status": "captured", "current": str(current),
                                             "actions": action_screenshots}
            elif args.update_goldens:
                scenario_report["visual"] = {
                    "status": "pending_update",
                    "golden": str(golden), "current": str(current),
                    "action_goldens": {
                        name: str(golden_root / f"{scenario}-{args.renderer}-{name}.png")
                        for name in action_screenshots
                    },
                    "actions": action_screenshots,
                }
            elif not golden.exists():
                scenario_report["visual"] = {
                    "status": "missing",
                    "golden": str(golden), "current": str(current),
                }
                report["passed"] = False
            else:
                diff_path = Path(visual_run["run_dir"]) / "visual_diff.json"
                diff = compare_image(golden, current, diff_path)
                action_diffs = compare_action_captures(
                    action_screenshots, golden_root, scenario,
                    args.renderer, Path(visual_run["run_dir"]),
                )
                passed = bool(diff["visual_pass"]) and all(
                    value["visual_pass"] for value in action_diffs.values()
                )
                scenario_report["visual"] = {
                    "status": "pass" if passed else "regression",
                    "golden": str(golden), "current": str(current), "diff": diff,
                    "action_diffs": action_diffs,
                }
                if not passed:
                    report["passed"] = False
        report["scenarios"][scenario] = scenario_report

    report["inconclusive"] = (
        uses_performance_baseline(args.renderer)
        and any(
            not scenario.get("throughput_stable", True)
            for scenario in report["scenarios"].values()
        )
    )

    if args.report_only:
        report["performance_findings"] = []
        report["baseline_status"] = "not_requested"
    elif not uses_performance_baseline(args.renderer):
        report["performance_findings"] = []
        report["baseline_status"] = "not_applicable"
    elif baseline and not args.update_baseline:
        same_machine = baseline.get("machine", {}).get("node") == report["machine"]["node"]
        same_fixture = (
            baseline.get("machine", {}).get("fixture_sha256")
            == report["machine"]["fixture_sha256"]
        )
        same_frame_counts = (
            baseline.get("frames") == report["frames"]
            and baseline.get("warmup_frames") == report["warmup_frames"]
        )
        same_scenario_settings = all(
            performance_workload_settings(
                baseline.get("scenarios", {}).get(name, {}).get("settings", {})
            ) == performance_workload_settings(scenario.get("settings", {}))
            for name, scenario in report["scenarios"].items()
        )
        same_user_state_mode = (
            baseline.get("user_state_mode", "clean") == report["user_state_mode"]
        )
        same_renderer = baseline.get("renderer", "d3d11") == report["renderer"]
        same_workload = same_frame_counts and same_scenario_settings and same_user_state_mode
        report["baseline_compatibility"] = {
            "same_machine": same_machine,
            "same_fixture": same_fixture,
            "same_frame_counts": same_frame_counts,
            "same_scenario_settings": same_scenario_settings,
            "same_user_state_mode": same_user_state_mode,
            "same_renderer": same_renderer,
            "same_workload": same_workload,
        }
        findings = (
            compare_performance(report, baseline)
            if same_machine and same_fixture and same_workload and same_renderer else []
        )
        report["performance_findings"] = findings
        if any(item["status"] == "inconclusive" for item in findings):
            report["inconclusive"] = True
        if (not same_machine or not same_fixture or not same_workload or not same_renderer
                or any(item["status"] in ("regression", "missing", "inconclusive")
                       for item in findings)):
            report["passed"] = False
    else:
        report["performance_findings"] = []
        report["baseline_status"] = "updated" if args.update_baseline else "missing"
        if not args.update_baseline:
            report["passed"] = False

    report["budget_failed"] = args.fail_on_budget and any(case.get("red_flags") for case in report["scenarios"].values())
    if report["budget_failed"]:
        report["passed"] = False

    if args.update_goldens:
        for scenario in report["scenarios"].values():
            visual = scenario.get("visual")
            if not visual or visual.get("status") != "pending_update":
                continue
            if report["passed"]:
                golden = Path(visual["golden"])
                golden.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(Path(visual["current"]), golden)
                for name, path in visual.get("actions", {}).items():
                    shutil.copy2(Path(path), Path(visual["action_goldens"][name]))
                visual["status"] = "updated"
            else:
                visual["status"] = "not_updated"

    report_path = run_root / "report.json"
    report_md_path = run_root / "report.md"
    report_path.write_text(json.dumps(report, indent=2), encoding="utf-8")
    report_md_path.write_text(markdown_report(report), encoding="utf-8")
    perf_diagnostics.write_report(report, run_root)

    if args.update_baseline and report["passed"]:
        args.baseline.parent.mkdir(parents=True, exist_ok=True)
        baseline_document = {
            "schema": report["schema"],
            "created": run_id,
            "run_dir": report["run_dir"],
            "machine": report["machine"],
            "repository": {
                "revision": report["repository"]["revision"],
                "dirty": report["repository"]["dirty"],
            },
            "suite": report["suite"],
            "runs": runs,
            "metrics_runs": metrics_runs,
            "paced_runs": paced_runs,
            "frames": frames,
            "warmup_frames": warmup_frames,
            "user_state_mode": args.user_state_mode,
            "renderer": args.renderer,
            "scenarios": {
                name: {
                    "active_fps": item["active_fps"],
                    "active_fps_runs": item["active_fps_runs"],
                    "metrics_active_fps": item["metrics_active_fps"],
                    "telemetry_overhead_fraction": item["telemetry_overhead_fraction"],
                    "paced": ({
                        "active_fps": item["paced"]["active_fps"],
                        "active_fps_runs": item["paced"]["active_fps_runs"],
                        "target_fps": item["paced"]["target_fps"],
                        "target_attainment": item["paced"]["target_attainment"],
                        "metrics": item["paced"]["metrics"],
                    } if item.get("paced") else None),
                    "metrics": item["metrics"],
                    "actions": item.get("actions", {}),
                    "lifecycle": item.get("lifecycle", {}),
                    "resources": item.get("resources", {}),
                    "state": item.get("state"),
                    "settings": item["settings"],
                }
                for name, item in report["scenarios"].items()
            },
        }
        if partial_baseline_update and baseline:
            merged = dict(baseline.get("scenarios", {}))
            merged.update(baseline_document["scenarios"])
            baseline_document["scenarios"] = merged
            for key in ("suite", "runs", "metrics_runs", "paced_runs"):
                baseline_document[key] = baseline.get(key, baseline_document[key])
        args.baseline.write_text(json.dumps(baseline_document, indent=2), encoding="utf-8")
        print(f"Updated performance baseline: {args.baseline}")
    elif args.update_baseline:
        print("Performance baseline was not updated because the gate was not stable and passing.")

    print(report_md_path.read_text(encoding="utf-8"))
    print(f"JSON report: {report_path}")
    print(f"HTML report: {run_root / 'report.html'}")
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    lock_stream = None
    try:
        RESULTS_ROOT.parent.mkdir(parents=True, exist_ok=True)
        if msvcrt is None:
            raise RuntimeError("the isolated D3D11 gate requires Windows")
        lock_path = RESULTS_ROOT.parent / "render-gate.lock"
        lock_stream = lock_path.open("a+b")
        lock_stream.seek(0)
        if lock_stream.tell() == 0:
            lock_stream.write(b"0")
            lock_stream.flush()
        lock_stream.seek(0)
        try:
            msvcrt.locking(lock_stream.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError as exc:
            raise RuntimeError("another render performance gate is already running") from exc
        prune_runs(RESULTS_ROOT)
        raise SystemExit(main())
    except Exception as exc:
        print(f"render performance gate failed: {exc}", file=sys.stderr)
        raise SystemExit(2)
    finally:
        if lock_stream is not None:
            try:
                lock_stream.seek(0)
                msvcrt.locking(lock_stream.fileno(), msvcrt.LK_UNLCK, 1)
            except OSError:
                pass
            lock_stream.close()
