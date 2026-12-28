#!/usr/bin/env python3
"""Compare typing latency of a direct Anvil window and the `--shell` compositor.

Each case runs on a private desktop with isolated app data. The native input
latency probe injects tagged key presses into the window that receives real
input (the Anvil window, or the shell window), and records the time until a
presented frame contains the edit. Hosted cases therefore include the pipe hop,
the hosted render, the frame handoff, and the shell composite.
Locked, display-off, or unavailable console state invalidates a typing baseline.
Shell cases also record when DXGI frame statistics show each frame. Frames that
queue in DXGI let Present return early, so the shown time is the visible latency.
Raw samples remain in the case result. Invalid cases do not enter its summary.
Exit 1 means incomplete/failed execution or a shown p90 over budget.
Exit 2 means environment-invalid execution.

    python tools/run_surface_latency_probe.py --no-build
"""

from __future__ import annotations

import argparse
import ctypes
import json
import shutil
import subprocess
import statistics
import tempfile
from pathlib import Path
from typing import Any

from run_render_perf_gate import (
    ROOT, build_anvil, copy_app_tree, invoke_hidden, native_path, read_key_values,
)
from windows_console_state import read_console_state

DISABLED_PLUGINS = "ipc,autorestart,autoreload,autosave_fast,autosaveonfocuslost"


def run_case(exe: Path, work: Path, mode: str, renderer: str, samples: int,
             warmup_ms: int, run_index: int, sidebar_hover: bool = False,
             diagnostics: bool = False) -> dict[str, Any]:
    run_dir = work / f"{mode}-{renderer}-{run_index}"
    user = run_dir / "user"
    project = run_dir / "project"
    user.mkdir(parents=True)
    project.mkdir(parents=True)
    probe_file = project / "probe.txt"
    probe_file.write_text("Latency probe\n", encoding="utf-8")
    result_file = run_dir / "latency.txt"

    environment = {
        "ANVIL_USERDIR": native_path(user),
        "USERPROFILE": native_path(user),
        "HOME": native_path(user),
        "ANVIL_TEST_DISABLE_PLUGINS": DISABLED_PLUGINS,
        "ANVIL_RENDERER": renderer,
        "ANVIL_INPUT_LATENCY_PROBE": str(samples),
        "ANVIL_INPUT_LATENCY_FILE": native_path(result_file),
        "ANVIL_INPUT_LATENCY_WARMUP_MS": str(warmup_ms),
        "ANVIL_SURFACE_LOG": native_path(run_dir / "surface.log"),
    }
    arguments = ["--shell" if mode == "shell" else "--direct", native_path(probe_file)]
    if sidebar_hover:
        environment["ANVIL_INPUT_LATENCY_SIDEBAR_HOVER"] = "1"
        environment["ANVIL_INPUT_ROUTING_PROBE"] = "1"
    if diagnostics:
        environment["ANVIL_INPUT_LATENCY_DIAGNOSTICS"] = "1"
    config = {
        "exe": native_path(exe),
        "working_directory": native_path(project),
        "arguments": arguments,
        "environment": environment,
        "startup_timeout_seconds": 0,
        "stable_ui_scheduling": False,
    }
    config_path = run_dir / "launch.json"
    config_path.write_text(json.dumps(config, indent=2), encoding="utf-8")
    timeout = int(warmup_ms / 1000 + samples * 0.2 + 45)
    console_before = read_console_state()
    launcher = invoke_hidden(config_path, timeout)
    console_after = read_console_state()
    values = read_key_values(result_file)
    case = {
        "mode": mode, "renderer": renderer, "run": run_index,
        "sidebar_hover": sidebar_hover, "diagnostics": diagnostics,
        "input_path": "native-window" if sidebar_hover and mode == "shell" else "sdl-queue",
        "exit_code": launcher.get("exit_code"), "timed_out": launcher.get("timed_out"),
        "done": values.get("done") == "1",
        "requested": int(values.get("requested", 0) or 0),
        "completed": int(values.get("completed", 0) or 0),
        "run_dir": str(run_dir),
        "console_before": console_before, "console_after": console_after,
    }
    for prefix in ("", "shown_"):
        for key in ("min_ms", "p50_ms", "p90_ms", "p99_ms", "max_ms", "mean_ms"):
            if prefix + key in values:
                case[prefix + key] = float(values[prefix + key])
        samples_ms = values.get(prefix + "samples_ms", "")
        case[prefix + "samples_ms"] = [float(value) for value in samples_ms.split(",") if value]
    case["ok"] = (case["done"] and case["requested"] == samples
                  and case["completed"] == samples and len(case["samples_ms"]) == samples
                  and case["exit_code"] == 0 and not case["timed_out"])
    reasons = []
    for boundary, state in (("before", console_before), ("after", console_after)):
        if state.get("locked") is True:
            reasons.append(f"{boundary}: console locked")
        elif state.get("locked") is not False:
            reasons.append(f"{boundary}: console lock state unavailable")
        if state.get("display_state") == "off":
            reasons.append(f"{boundary}: display off")
        elif state.get("display_state") not in ("on", "dimmed") or "display_error" in state:
            reasons.append(f"{boundary}: display state unavailable")
    case["environment_invalid"] = bool(reasons)
    case["environment_invalid_reasons"] = reasons
    case["baseline_eligible"] = case["ok"] and not reasons
    return case


def summarize(cases: list[dict[str, Any]], key: str = "samples_ms") -> dict[str, Any]:
    eligible = [case for case in cases if case["baseline_eligible"]]
    samples = sorted(value for case in eligible for value in case.get(key, []))

    def pick(quantile: float) -> float:
        if not samples:
            return 0.0
        return samples[min(len(samples) - 1, int(quantile * (len(samples) - 1) + 0.5))]

    return {
        "runs": len(cases),
        "ok_runs": sum(1 for case in cases if case.get("ok", False)),
        "eligible_runs": len(eligible),
        "environment_invalid_runs": sum(1 for case in cases if case["environment_invalid"]),
        "samples": len(samples),
        "p50_ms": pick(0.50), "p90_ms": pick(0.90), "p99_ms": pick(0.99),
        "max_ms": samples[-1] if samples else 0.0,
        "mean_ms": statistics.fmean(samples) if samples else 0.0,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--no-build", action="store_true")
    parser.add_argument("--reference-exe", type=Path, help="copy a saved reference executable into the isolated app")
    parser.add_argument("--reference-data", type=Path, help="use the saved reference's matching runtime data")
    parser.add_argument("--project-case", action="append", choices=[
        "select-terminal-hold",
        "windows-sidebar-layout",
        "windows-sidebar-folding",
        "windows-close-terminals-keep", "windows-close-terminals-end",
        "windows-close-restart", "windows-close-scratch",
        "launch-terminal-editor", "launch-terminal-move", "launch-file-search", "launch-path-search",
        "restore-placement", "restore-loaded", "restore-order", "restore-select-late", "navigate-sidebar", "windows-close-cleanup", "windows-close-cleanup-cancel", "windows-close-cleanup-unload", "windows-close-update-disconnect",
        "windows-new", "windows-open", "windows-menu", "windows-picker", "windows-picker-command", "windows-picker-late", "windows-picker-native", "windows-owner-close", "windows-sidebars", "windows-sidebars-recovery", "windows-move", "windows-move-close", "windows-move-target-close", "windows-move-dialog", "windows-close-dirty", "windows-close-launch", "windows-close-hang", "windows-close-crash", "windows-close-gpu", "windows-close-quit", "windows-close-all-terminals", "windows-close-all-cancel", "windows-close-reopen", "launch-forward", "launch-files", "launch-machine-server", "launch-machine-project", "launch-machine-unfocused", "launch-link", "launch-handoff", "launch-concurrent", "launch-stale", "launch-hung", "launch-userdir", "restore-crash", "restore-sequential", "restore-argument", "restore-invalid", "restore-missing", "restore-offscreen", "restore-stagger", "adopt-return", "adopt-crash", "adopt-crash-loop", "adopt-timeout", "adopt-stale", "adopt-hung", "adopt-userdir", "resize-live", "resize-stall", "partial-redraw", "layers", "hang-overlay", "theme-global", "theme-empty", "reveal", "maximize-button", "zoom-global", "select-hold", "peek", "terminal-focus", "agent-projects", "wakeup", "toggle-sidebar", "alt-navigation", "project-menu", "project-menu-background", "project-reorder", "popup-sidebar", "launch", "arguments", "option-arguments", "invalid", "quit", "quit-error",
        "shell-loss", "end-loss", "stalled-loss", "restart", "switch", "new-window", "recovery", "shell-empty", "shell-sidebar",
        "duplicate", "foreground", "conflict", "controls", "routing", "move", "dialogs",
        "dialog-error", "dialog-late", "dialog-close", "dialog-blocked-close", "close", "force-close",
        "fault-alloc", "fault-event", "fault-window-size", "fault-open", "fault-acquire", "fault-present", "fault-resize",
        "fault-write", "fault-pipe", "fault-busy", "fault-stale", "fault-malformed", "fault-device",
        "fault-startup", "fault-release", "fault-project-release", "fault-texture", "fault-pipe-force-close",
        "probe-exit-error", "startup-reader", "startup-writer", "startup-timer", "restart-startup-timer",
        "hidden-render", "hidden-close", "hidden-startup", "hidden-close-cancel",
        "loaded-switch", "loaded-launch", "loaded-restart", "identity-trailing", "identity-cwd",
        "identity-alias", "loaded-focus", "loaded-quit", "loaded-resolve", "identity-allocation", "identity-notice", "identity-notice-expiry", "identity-notice-stale",
        "dormant-unload", "dormant-launch", "dormant-dialog", "dormant-last", "dormant-last-close", "dormant-terminal", "dormant-terminal-end", "dormant-terminal-cancel", "dormant-crash", "dormant-hang", "dormant-cancel", "dormant-background-quit", "dormant-unload-crash", "dormant-unload-restart", "sidebar-model", "sidebar-worker", "sidebar-demand", "sidebar-process", "sidebar-log", "sidebar-recovery", "sidebar-recovery-reset", "sidebar-gpu", "sidebar-minimized", "sidebar-idle", "dormant-terminal-sidebar"],
                        help="run an owned Project lifecycle check instead of typing")
    parser.add_argument("--samples", type=int, default=120)
    parser.add_argument("--sidebar-hover", action="store_true",
                        help="send rapid typing and Sidebar motion through the shell's native message queue")
    parser.add_argument("--diagnostics", action="store_true",
                        help="record native input and presentation stages")
    parser.add_argument("--runs", type=int, default=2)
    parser.add_argument("--warmup-ms", type=int, default=5000)
    parser.add_argument("--renderer", action="append", choices=["d3d11", "software"])
    parser.add_argument("--mode", action="append", choices=["direct", "shell"])
    parser.add_argument("--max-shown-p90-ms", type=float, default=70.0,
                        help="fail when a shell case's shown p90 exceeds this budget")
    parser.add_argument("--keep", action="store_true", help="keep the temporary work directory")
    parser.add_argument("--json", type=Path, help="write the full results to this file")
    args = parser.parse_args()
    if args.sidebar_hover and args.mode != ["shell"]:
        parser.error("--sidebar-hover requires --mode shell")
    if args.reference_data and (not args.reference_exe or not args.reference_data.is_dir()):
        parser.error("--reference-data requires --reference-exe and a saved runtime data directory")

    if not args.no_build:
        build_anvil()
    renderers = args.renderer or ["d3d11", "software"]
    modes = args.mode or ["direct", "shell"]

    # Projects report long paths. A TEMP with an 8.3 short name would not match them.
    work = Path(tempfile.mkdtemp(prefix="anvil-surface-latency-")).resolve()
    try:
        exe = copy_app_tree(work / "app")
        if args.reference_exe:
            shutil.copy2(args.reference_exe, exe)
        if args.reference_data:
            shutil.copytree(args.reference_data, exe.parent.parent / "share/anvil", dirs_exist_ok=True)
        if args.project_case:
            shutil.copy2(ROOT / "tests/fixtures/hosted_project_probe.lua",
                         work / "app/share/anvil/plugins/hosted_project_probe.lua")
            # Probes that open Sidebar menus load this helper from DATADIR.
            shutil.copy2(ROOT / "tests/fixtures/shell_sidebar_menu.lua", work / "app/share/anvil/shell_sidebar_menu.lua")
            failed = False
            for mode in args.mode or ["shell"]:
                for action in args.project_case:
                    case_dir = work / f"project-{mode}-{action}"
                    for name in ("driver", "Project", "Replacement", "user"):
                        (case_dir / name).mkdir(parents=True)
                    if action.startswith(("windows-move", "windows-close", "restore-", "adopt-")):
                        (case_dir / "Other").mkdir()
                    fixture = "loaded_projects_probe.lua" if action.startswith("loaded-") else "hosted_project_probe.lua"
                    if action.startswith("windows-"):
                        fixture = "windows_move_probe.lua" if action.startswith("windows-move") else "several_windows_probe.lua"
                        if action.startswith("windows-close"):
                            fixture = "windows_close_probe.lua"
                            (case_dir / "Other/edited.txt").write_bytes(b"on disk\n")
                    if action.startswith("identity-"):
                        fixture = "project_identity_probe.lua"
                    if action.startswith("launch-"):
                        fixture = "shell_launch_probe.lua"
                    if action.startswith(("restore-", "adopt-")):
                        fixture = "shell_restore_probe.lua"
                    if action.startswith("resize-"):
                        fixture = "shell_resize_probe.lua"
                    if action == "layers":
                        fixture = "shell_layers_probe.lua"
                    if action == "partial-redraw":
                        fixture = "shell_partial_redraw_probe.lua"
                    if action == "hang-overlay":
                        fixture = "shell_hang_probe.lua"
                    if action in ("theme-global", "theme-empty", "reveal"):
                        fixture = "color_theme_probe.lua"
                    if action == "zoom-global":
                        fixture = "zoom_probe.lua"
                    if action == "maximize-button":
                        fixture = "shell_caption_buttons_probe.lua"
                    if action in ("select-hold", "select-terminal-hold"):
                        fixture = "shell_selection_probe.lua"
                    if action == "terminal-focus":
                        fixture = "shell_terminal_focus_probe.lua"
                    if action == "agent-projects":
                        fixture = "shell_agent_projects_probe.lua"
                    if action == "wakeup":
                        fixture = "shell_wakeup_probe.lua"
                    if action == "toggle-sidebar":
                        fixture = "shell_sidebar_layout_probe.lua"
                    if action == "alt-navigation":
                        fixture = "shell_alt_navigation_probe.lua"
                    if action in ("windows-sidebar-layout", "windows-sidebar-folding"):
                        fixture = "shell_sidebar_windows_probe.lua"
                    if action == "navigate-sidebar":
                        fixture = "shell_sidebar_navigation_probe.lua"
                    if action == "peek":
                        fixture = "shell_peek_probe.lua"
                    if action in ("project-menu", "project-menu-background", "project-reorder"):
                        fixture = "shell_project_menu_probe.lua"
                    if action == "popup-sidebar":
                        fixture = "shell_popup_probe.lua"
                    if action in ("recovery", "shell-empty", "shell-sidebar"):
                        fixture = "shell_recovery_probe.lua"
                    if action.startswith("dormant-"):
                        fixture = "dormant_projects_probe.lua"
                    if action.startswith("sidebar-"):
                        fixture = "project_sidebar_probe.lua"
                        for name in ("Recent", "Other"):
                            (case_dir / name).mkdir()
                        (case_dir / "user/appstate.lua").write_text(
                            'return {recents={' + ','.join(json.dumps(str(case_dir / name).replace("\\", "/"))
                                for name in ("Project", "Recent", "Replacement")) + '}}', encoding="utf-8")
                    if action in ("launch-files", "launch-path-search", "wakeup"):
                        (case_dir / "user/appstate.lua").write_text(
                            'return {recents={' + ','.join(json.dumps(str(case_dir / name).replace("\\", "/"))
                                for name in ("Project", "Replacement")) + '}}', encoding="utf-8")
                    if action == "launch-link":
                        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", native_path(case_dir / "app-link"),
                                        native_path(work / "app")], check=True, capture_output=True)
                    if action in ("identity-alias", "launch-forward"):
                        subprocess.run(["cmd.exe", "/d", "/c", "mklink", "/J", native_path(case_dir / "alias"),
                                        native_path(case_dir / "Project")], check=True, capture_output=True)
                    shutil.copy2(ROOT / "tests/fixtures" / fixture, work / "app/share/anvil/plugins/hosted_project_probe.lua")
                    (case_dir / "Replacement/edited.txt").write_bytes(b"on disk\n")
                    (case_dir / "Project/edited.txt").write_bytes(b"on disk\n")
                    if action in ("routing", "windows-open"):
                        (case_dir / "Project/edited.txt").write_text("0123456789\n" * 200, encoding="utf-8")
                    if action == "windows-open":
                        (case_dir / "Replacement/edited.txt").write_text("0123456789\n" * 200, encoding="utf-8")
                    (case_dir / "Project/second.txt").write_bytes(b"second instance\n")
                    namespace = "anvil-test-" + work.name.rsplit("-", 1)[-1] + "-" + action
                    init = ('local open = shmem.open\nshmem.open = function(name, capacity)\n'
                            f'  return open(name == "anvil-ipc" and "{namespace}" or name, capacity)\nend\n')
                    # A hand-off needs the IPC check that finds the Project in another instance.
                    if action != "launch-handoff" and (action == "dialog-blocked-close" or action.startswith(("windows-", "fault-", "startup-", "identity-", "launch-", "restore-", "adopt-", "resize-")) or action in ("layers", "partial-redraw", "hang-overlay", "theme-global", "theme-empty", "reveal", "maximize-button", "zoom-global", "select-hold", "select-terminal-hold", "peek", "terminal-focus", "agent-projects", "wakeup", "toggle-sidebar", "alt-navigation", "project-menu", "project-menu-background", "project-reorder", "popup-sidebar", "conflict", "arguments", "option-arguments", "controls", "routing", "move", "dialogs", "dialog-error", "dialog-late", "dialog-close", "close", "force-close", "hidden-render", "hidden-close", "loaded-switch")):
                        init += 'local config = require "core.config"\nconfig.single_instance = false\n'
                    (case_dir / "user/init.lua").write_text(init, encoding="utf-8")
                    if action in ("theme-global", "reveal"):
                        (case_dir / "user/user_settings.lua").write_text(
                            'return {["config"]={["theme"]="light"}}', encoding="utf-8")
                    if action == "peek":
                        (case_dir / "user/user_settings.lua").write_text(
                            'return {["config"]={["sidebar_peek"]=true}}', encoding="utf-8")
                    if action == "theme-empty":
                        (case_dir / "user/user_settings.lua").write_text(
                            'return {["config"]={["theme"]="light",["wallpaper"]="none"}}', encoding="utf-8")
                    if action in ("launch-userdir", "adopt-userdir"):
                        (case_dir / "user2").mkdir()
                        (case_dir / "user2/init.lua").write_text(init, encoding="utf-8")
                    result = case_dir / "result.lua"
                    config = {
                        "exe": native_path(exe), "working_directory": native_path(case_dir / "driver"),
                        "arguments": ["--direct", native_path(case_dir / "driver")],
                        "environment": {
                            "ANVIL_USERDIR": native_path(case_dir / "user"),
                            "USERPROFILE": native_path(case_dir / "user"), "HOME": native_path(case_dir / "user"),
                            "ANVIL_PROJECT_PROBE": action, "ANVIL_PROJECT_PROBE_MODE": mode,
                            "ANVIL_INPUT_ROUTING_PROBE": "1" if action in ("zoom-global", "partial-redraw", "navigate-sidebar", "peek", "dormant-last", "dormant-last-close", "routing", "windows-open", "layers", "hang-overlay", "terminal-focus", "toggle-sidebar", "alt-navigation", "project-menu", "project-menu-background", "project-reorder", "popup-sidebar", "recovery", "shell-empty", "shell-sidebar") or action.startswith("windows-move") else "",
                            "ANVIL_PROJECT_PROBE_ROOT": native_path(case_dir).replace("\\", "/"),
                            "ANVIL_PROJECT_PROBE_RESULT": native_path(result),
                            "ANVIL_TEST_DISABLE_PLUGINS": "autorestart,autoreload,autosave_fast,autosaveonfocuslost",
                            "ANVIL_RENDERER": (args.renderer or ["d3d11"])[0],
                            "ANVIL_SURFACE_LOG": native_path(case_dir / "surface.log"),
                            # A run from an Anvil Terminal must not make probe launches Terminal requests.
                            "ANVIL_TERMINAL_ID": "", "ANVIL_TERMINAL_PROJECT": "",
                        }, "startup_timeout_seconds": 0, "stable_ui_scheduling": False,
                    }
                    if action == "wakeup":
                        pi, node = shutil.which("pi"), shutil.which("node")
                        if not pi or not node:
                            parser.error("the wakeup case needs Pi and Node on PATH")
                        config["environment"].update({
                            "ANVIL_TEST_PI": pi, "ANVIL_TEST_NODE": node,
                            "ANVIL_PROBE_MODEL": native_path(ROOT / "tests/fixtures/control-model.cjs"),
                            "PI_CODING_AGENT_DIR": native_path(case_dir / "agent"),
                            "PI_CODING_AGENT_SESSION_DIR": native_path(case_dir / "sessions")})
                    if action == "launch-link":
                        config["environment"]["ANVIL_PROBE_LINKED_EXE"] = native_path(case_dir / "app-link/bin/anvil.exe")
                    if action == "windows-sidebar-folding":
                        config["environment"]["ANVIL_INPUT_ROUTING_PROBE"] = "1"
                    if action == "dialog-error":
                        config["environment"]["SDL_FILE_DIALOG_DRIVER"] = "invalid-probe-driver"
                    if action in ("windows-picker", "windows-picker-command", "windows-picker-late"):
                        config["environment"]["ANVIL_SHELL_PICKER_PROBE"] = "1"
                    if action.startswith(("windows-", "fault-", "startup-", "loaded-", "dormant-", "sidebar-")) or action in ("dialog-blocked-close", "hidden-startup"):
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                    if action.startswith("identity-"):
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                    if action == "identity-alias":
                        short_path = ctypes.create_unicode_buffer(32768)
                        get_short_path = ctypes.windll.kernel32.GetShortPathNameW
                        get_short_path.argtypes = [ctypes.c_wchar_p, ctypes.c_wchar_p, ctypes.c_uint32]
                        length = get_short_path(native_path(case_dir / "Project"), short_path, len(short_path))
                        if length and short_path.value.casefold() != native_path(case_dir / "Project").casefold():
                            config["environment"]["ANVIL_PROJECT_SHORT_PATH"] = short_path.value
                    if action in ("loaded-resolve", "identity-notice-stale"):
                        config["environment"]["ANVIL_SURFACE_FAULT_IDENTITY_DELAY"] = "1"
                    if action == "sidebar-worker":
                        config["environment"]["ANVIL_SIDEBAR_SCAN_DELAY"] = "1"
                    if action == "restore-stagger":
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                    if action in ("layers", "partial-redraw", "hang-overlay", "theme-global", "theme-empty", "reveal", "select-hold", "select-terminal-hold", "peek", "terminal-focus", "toggle-sidebar", "project-menu", "project-menu-background", "project-reorder", "popup-sidebar", "recovery", "shell-empty", "shell-sidebar"):
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                        config["environment"]["ANVIL_SHELL_CAPTURE_DIR"] = native_path(case_dir)
                    if action == "theme-global":
                        # An opaque Sidebar shows its Color Theme's exact colours.
                        config["environment"]["ANVIL_RENDERER"] = "software"
                    # Cases that end without a next shell shorten the adoption period.
                    if action in ("shell-loss", "end-loss", "stalled-loss", "adopt-timeout"):
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                        config["environment"]["ANVIL_SURFACE_FAULT_ADOPTION_PERIOD_MS"] = "2000"
                    if action == "adopt-hung":
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                        config["environment"]["ANVIL_SURFACE_FAULT_ADOPTION"] = "hang"
                    if action in ("loaded-launch", "dormant-launch", "windows-close-launch", "restore-stagger"):
                        config["environment"]["ANVIL_SURFACE_FAULT_STARTUP"] = "selection-launch"
                    if action.startswith("startup-"):
                        config["environment"]["ANVIL_SURFACE_FAULT_STARTUP"] = action.removeprefix("startup-")
                    if action == "restart-startup-timer":
                        config["environment"]["ANVIL_SURFACE_FAULT_PROBE"] = "1"
                        config["environment"]["ANVIL_SURFACE_FAULT_STARTUP"] = "replacement-timer"
                    if action in ("fault-startup", "hidden-startup"):
                        config["environment"]["ANVIL_SURFACE_FAULT_NO_FRAME"] = "1"
                    config_path = case_dir / "launch.json"
                    config_path.write_text(json.dumps(config), encoding="utf-8")
                    launcher = invoke_hidden(config_path, 330 if action == "wakeup" else 150 if action in ("sidebar-recovery-reset", "toggle-sidebar") else 60)
                    text = result.read_text(encoding="utf-8") if result.exists() else "missing result"
                    ok = ('["ok"]=true' in text and not launcher.get("timed_out")
                          and launcher.get("exit_code") == 0)
                    failed |= not ok
                    print(f"Project {mode}/{action}: {'PASS' if ok else 'FAIL'} "
                          f"exit={launcher.get('exit_code')} {text}", flush=True)
            return int(failed)
        cases: list[dict[str, Any]] = []
        # Interleave modes so drift on the machine affects both equally.
        for run_index in range(args.runs):
            for renderer in renderers:
                for mode in modes:
                    case = run_case(exe, work, mode, renderer, args.samples, args.warmup_ms, run_index,
                                    args.sidebar_hover, args.diagnostics)
                    cases.append(case)
                    status = "ok" if case["ok"] else f"failed exit={case['exit_code']}"
                    if case["environment_invalid"]:
                        status += " environment-invalid (" + "; ".join(case["environment_invalid_reasons"]) + ")"
                    print(f"{mode:7} {renderer:8} run {run_index}: {status} "
                          f"{case['completed']}/{case['requested']} p50={case.get('p50_ms', 0):.2f}ms "
                          f"shown={len(case['shown_samples_ms'])} p50={case.get('shown_p50_ms', 0):.2f}ms",
                          flush=True)

        summary = {}
        over_budget = False
        print()
        print("Baseline summary excludes incomplete and environment-invalid runs.")
        print("present: until Present returns. shown: until DXGI frame statistics show the frame (shell only).")
        print(f"{'mode':7} {'renderer':8} {'end':8} {'valid':>5} {'samples':>8} {'p50':>8} {'p90':>8} "
              f"{'p99':>8} {'max':>8} {'mean':>8}")
        for renderer in renderers:
            for mode in modes:
                group = [case for case in cases if case["mode"] == mode and case["renderer"] == renderer]
                for end, key in (("present", "samples_ms"), ("shown", "shown_samples_ms")):
                    result = summarize(group, key)
                    if end == "shown" and not result["samples"]:
                        continue
                    summary[f"{mode}-{renderer}" + ("" if end == "present" else "-shown")] = result
                    late = end == "shown" and result["p90_ms"] > args.max_shown_p90_ms
                    over_budget |= late
                    print(f"{mode:7} {renderer:8} {end:8} {result['eligible_runs']}/{result['runs']:<3} "
                          f"{result['samples']:>8} {result['p50_ms']:>8.2f} {result['p90_ms']:>8.2f} "
                          f"{result['p99_ms']:>8.2f} {result['max_ms']:>8.2f} {result['mean_ms']:>8.2f}"
                          + (f"  over the {args.max_shown_p90_ms:.0f} ms p90 budget" if late else ""))
        if args.json:
            args.json.write_text(json.dumps({"summary": summary, "cases": cases}, indent=2), encoding="utf-8")
        failed = over_budget or any(not case["ok"] for case in cases)
        return 1 if failed else 2 if any(case["environment_invalid"] for case in cases) else 0
    finally:
        if args.keep:
            print(f"work directory: {work}")
        else:
            shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
