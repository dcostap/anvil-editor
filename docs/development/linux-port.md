# Full Anvil shell on Linux and Windows

## Release condition

Ship one application with the same shell on both platforms. A direct editor Window is useful for diagnosis, not a Linux release. Keep Windows usable at each step. Share behavior and tests. Put only OS operations behind platform boundaries. Do not fork the shell or replace the Windows renderer to start the port.

The initial estimate is 3–6 months for one experienced developer. This is a planning range, not a delivery date. Estimate again after the first two-Project shell, a persistent Terminal, and native GPU measurements.

**Current assessment:** Linux process isolation, frame transport, and live PTY reattachment worked in isolated tests. No prototype yet runs Anvil's shell on Linux. The main open design question is how to present hardware-accelerated frames across processes. Keep D3D11 working while we answer it.

## Coverage and acceptance

| Area | Run the same task on both platforms |
| --- | --- |
| Windows and Projects | Open several Projects in one Window. Move a Project and a Pane to another Window. Restore each Workspace, order, and selection. Check external launches, Scratch, single instance, close cancellation, restart, and recovery after process loss. |
| Sidebar and input | Check search, reorder, keyboard focus, Simple Mode, Pane numbers, Pane History, Peek, Snooze, and drag and drop. Hold the previous frame until the selected Pane draws. Do not let Peek change focus, history, or Terminal size. |
| Editing | Check files, paths, case, symlinks, monitoring, Git, diff, search, Markdown, Tree-sitter, clipboard, IME, fonts, and fractional display scale. |
| Terminals and agents | Launch, resize, share, detach, reattach, revive, and end a Terminal Session. Keep a live shell and Pi through an editor restart. Check agent control, MCP, and a plain shell without Pi extensions. |
| Machines | Run the server and Client in both Windows/Linux directions and on like systems. Check remote paths, credentials, file changes, Terminal handoff, discovery, and the Companion. |
| Desktop and distribution | Test Wayland and X11, native dialogs, file associations, SQL Server, installation, updates, and uninstall. Preserve user data. Document desktop restrictions and test the user action that replaces each unavailable OS operation. |
| Performance | Compare typing, switching, scrolling, live resize, Peek, idle background Projects, many Terminals, and GPU loss. Measure input to display, p95 frame work, maximum frame, Lua heap, CPU, and GPU memory. Require hardware acceleration. Do not accept a Windows regression. |

Use the [shell checks](workspace.md), [Terminal checks](terminal.md), [Machine checks](machines.md), and [performance rules](performance.md). Run shared tests on Windows and Linux in CI. Use native desktops for input, device loss, and presentation checks. WSL2 cannot certify them.

## Design to test

Keep the shell as the owner of native Windows, composition, and input. Keep separate Sidebar and Project processes. Keep Terminal hosts independent of their Views. Reuse the messages in `src/surface_protocol.h`. Share Project selection, focus, routing, close decisions, and recovery rules. Use the existing SDL3 boundary for desktop events where possible.

| Operation | Windows today | Linux candidate |
| --- | --- | --- |
| Window and desktop integration | SDL3 and Win32 | SDL3 with Wayland and X11. Let the compositor control placement and activation where required. |
| Local transport and process lifetime | Named pipes, process handles, job objects | Unix sockets, private endpoints, peer credentials, process descriptors, and explicit child ownership |
| Software frames | File mappings and mutexes | Pass `memfd` descriptors over sockets. Bound outstanding frames and reject old sizes after resize. |
| GPU presentation | D3D11 and DXGI shared textures | Compare Vulkan external images and synchronization against shell-side replay. Evaluate SDL GPU before choosing an API. |
| Terminal | ConPTY and Ghostty | PTY and Ghostty. Use shell integration for Bash and Zsh. |
| Files and secrets | Windows notifications and DPAPI | inotify and a desktop secret service. Define secure behavior without a keyring. |

## Order of work

1. Run isolated experiments before changing the app. Check local transport, shared frames, PTY lifetime, and the GPU choices. Check the current Linux build assumptions. Record results below.
2. Put existing Windows shell behavior under shared tests. Extract one operation at a time from `src/anvil_shell.c` and `src/hosted_surface.c`. Keep Windows implementations and performance baselines.
3. Build the first hosted Linux shell. Show the real Sidebar and two independent Projects. Route input, switch, resize, move, close, and recover a Project. Software frames are sufficient for this checkpoint only.
4. Connect persistent Terminal hosts, Ghostty, shell integration, Pi, agent control, and Machines. Test crash recovery and mixed OS paths before enabling cross-platform connections.
5. Choose the accelerated path from measured results. Test retained frames, dirty regions, transparency, fonts, images, scaling, and device recovery. Keep software fallback for recovery.
6. Run every acceptance task on both platforms. Add release packaging, upgrade tests, and desktop-specific checks. Resolve or explicitly agree on any remaining difference before release.

## Investigation record

Keep experiments outside the application build. For each experiment, record the command, environment, result, limits, and next decision. A passing prototype does not mark a release condition complete.

### First build and GPU checks

The host runs Windows. The test guest runs Ubuntu 24.04 x86-64 under WSL2. It has a Vulkan loader but no C compiler or Meson. Use Zig 0.16 on Windows for the probes. The commands below run from the checkout in Git Bash. They use the existing SDL subproject headers. No system install or app rebuild is necessary.

```sh
mkdir -p build-linux-probes
zig cc -target x86_64-linux-gnu.2.39 -O2 -Wall -Wextra -Werror -Isubprojects/sdl3/src/video/khronos tools/linux-port/gpu.c -ldl -o build-linux-probes/gpu
MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu -- timeout 20 ./build-linux-probes/gpu
```

On Linux, use `cc` without `-target x86_64-linux-gnu.2.39` and run the binary directly. The probe makes no Window. Repeat on native Intel, AMD, and NVIDIA devices. It queries support, not actual transfer or latency.

**Result:** Vulkan exposed only llvmpipe (LLVM 17), a CPU device. It reported import and export for an optimal BGRA8 render target with an opaque file descriptor. It did not expose DMA-BUF, DRM modifiers, or external semaphore descriptors. Memory support alone does not establish a safe GPU handoff. Do not select or reject a hardware path from this guest.

**Decision:** Test same-device Vulkan opaque descriptors first on native Linux. Verify device identity, allocation requirements, queue ownership, and synchronization in both directions. Test a producer exit during reuse. Check DMA-BUF with specific format modifiers separately. Compare against command replay with the same workloads. The bundled SDL configuration disables both `SDL_GPU` and `SDL_VULKAN` in `meson.build`. The checked-in SDL GPU API can request Vulkan extensions but offers no direct external texture import in `SDL_gpu.h`. Do not assume SDL GPU solves this problem.

**Build findings:** A Linux-target syntax check with `zig cc -target x86_64-linux-gnu.2.39 -fsyntax-only` exposed unconditional `windows.h` dependencies in `src/process_exit.h` and `src/sidebar_registry_watch.h`. `src/meson.build` includes both implementations on Linux. `src/hosted_surface.c` also includes the exit header before its Windows guard. Separate those OS operations before trying to link. A successful compile of `src/anvil_shell.c` alone would only check its non-Windows stubs. The Ghostty build copies a `.lib` and links `ntdll` and `kernel32`. Its Linux static library needs a separate build check. This was not a full Meson build.

### Two producers and a retained frame

```sh
zig cc -target x86_64-linux-gnu.2.39 -O2 -Wall -Wextra -Werror -ffunction-sections -Wl,--gc-sections -Isrc -Isubprojects/sdl3/include tools/linux-port/surfaces.c src/surface_protocol.c -o build-linux-probes/surfaces
MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu -- timeout 30 ./build-linux-probes/surfaces
```

Two child processes each send one size-sealed `memfd` through a `SOCK_SEQPACKET` socket with `SCM_RIGHTS`. The parent maps each slot read-only. Each request gives the producer one turn. The parent keeps the last accepted image separately. The experiment uses Anvil's configure and frame types and links the actual `anvil_surface_frame_matches` function. It uses a test slot name and test payloads, not the Windows memory header, an SDL Window, or the real shell loop.

**Result:** Without the frame check, the first stale Pane request replaced the held frame. With the existing check, all runs rejected that frame and a pre-resize frame. The parent then accepted the new frame, detected the second producer's death, kept its image, and continued with the first producer.

The table gives ranges across six WSL2 runs, three before and three after adding the input stall check. Each run used 10 warmups and 100 timed requests per case. Time includes the socket round trip, production, and CPU copy or replay. It excludes setup, GPU upload, presentation, and Lua. The two full-frame cases draw the same grid of solid 16 × 18 rectangles. The single tile changes less content. Bytes refer to the slot payload, not socket traffic.

| Size | Payload | Bytes | p95 ms | Worst ms |
| --- | --- | ---: | ---: | ---: |
| 1920 × 1080 | BGRA | 8,294,400 | 0.71–1.48 | 2.32 |
| 1920 × 1080 | Rectangle commands | 86,400 | 0.33–0.72 | 1.28 |
| 1920 × 1080 | One 60 × 60 tile | 14,400 | 0.032–0.131 | 0.212 |
| 3840 × 2160 | BGRA | 33,177,600 | 6.56–8.94 | 11.35 |
| 3840 × 2160 | Rectangle commands | 345,600 | 2.72–4.78 | 8.16 |
| 3840 × 2160 | One 60 × 60 tile | 14,400 | 0.043–0.107 | 0.152 |

**Decision:** Use descriptor transfer and the existing frame check for the first software shell. Do not copy every 4K frame for a cursor change. Require a complete frame after loss or resize. The blocking measurement loop is not a UI loop.

The command result justifies a second test with text and images, not a renderer change. `src/rencache.c` stores font and canvas pointers. `src/display_packet.h` covers only text, rectangles, and rectangle grids. Raw command buffers cannot cross processes. Compare resource transfer, cache lifetime, and the cost of replay on the shell thread before choosing this path.

### Input when one Project stops reading

The same `surfaces` command now stops one child with `SIGSTOP`. It sends 10,000 synthetic motion events to that child with `MSG_DONTWAIT`. It uses `anvil_surface_translate_input` for the coordinates. With an 8 KiB send buffer request, the socket accepted 22 packets before `EAGAIN` in each of three runs. The other child acknowledged a click before the stopped child resumed.

**Result:** Dropping motion on `EAGAIN` failed the resumed click check. Keeping the last position and adding the relative movement in one pending event passed. The child received the final position and the full distance before the click. This test covers one configuration and one click, not arbitrary event sequences or the Windows queue implementation.

**Decision:** Share the existing Windows rule. Combine only adjacent motion events for the same configuration. Preserve clicks, keys, and focus changes in order. Never wait for one Project on the shell thread. Test queue overflow, large packets, resize during a stall, and reconnect before using the transport in the app.

### A persistent Linux Terminal with Ghostty

Build the repository's patched Ghostty subproject separately. The first command uses the project's Zig 0.17.0. Keep the output and local cache separate from the Windows library. The second command uses the same Zig C compiler as the other probes.

```sh
"$(./scripts/ensure-zig.sh)/zig.exe" build --build-file subprojects/ghostty/build.zig --prefix "$(cygpath -am build-linux-probes/ghostty)" --cache-dir "$(cygpath -am build-linux-probes/zig-cache)" -Demit-lib-vt=true -Dsimd=false -Doptimize=ReleaseFast -Dtarget=x86_64-linux-gnu -Dcpu=baseline -j4
zig cc -target x86_64-linux-gnu.2.39 -O2 -Wall -Wextra -Werror -DGHOSTTY_STATIC -Isubprojects/ghostty/include tools/linux-port/terminal.c build-linux-probes/ghostty/lib/libghostty-vt.a -lutil -o build-linux-probes/terminal
MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu -- timeout 25 ./build-linux-probes/terminal
```

**Result:** Ghostty 1.0.2 built `libghostty-vt.a` for Linux. A host started interactive Bash on a PTY without user profiles or history. Two separate clients connected in sequence. Both ends checked UID and PID with `SO_PEERCRED`. The first client decoded a Ghostty snapshot and exited. The host then supplied input to a waiting Bash command with no client connected.

The second client's snapshot check failed when the host read that output without updating Ghostty. With the host feeding Ghostty throughout detachment, 25 consecutive runs passed. The second client recovered the output, the same Bash PID, and both shell variables. Bash reported 24 × 80 and then 37 × 115 after the host resized the PTY and model. The host detected exit through `pidfd` and reaped Bash.

**Decision:** Keep the host as the sole owner of the PTY and live model. Keep the Ghostty snapshot format. Separate PTY operations from host logic. Replace Windows-specific allocation accounting and process types in `src/terminal_model.c` and `src/terminal_model.h`. Test Linux reflow separately. The current resize rule assumes ConPTY owns the live screen.

The probe uses a known child PID, a test-only abstract socket, one small snapshot per packet, and a live host. It does not test discovery, large snapshots, simultaneous Viewers, process groups, logout, disk revival, Pi, or an actual editor restart. Production needs private endpoints, verified process identity across restarts, bounded chunking, and slow Viewer tests. Keep live reattachment distinct from revival after the host exits.

## Next decisions

1. On a native Linux desktop, run the GPU probe. Test actual image transfer, reuse, and producer loss if both image and synchronization support exist. Record the driver and device. Keep an alternative for systems without descriptor support.
2. Compare that path with shell-side replay of text, canvases, and images. Measure a cold cache, a warm cache, and a Project switch. Include a stalled Project. Choose the simplest path that meets the frame and input targets.
3. Check Window activation, drag and drop, IME, scale changes, and restore on Wayland and X11. Record compositor limits separately from Anvil bugs. Do not promise absolute placement or forced focus on Wayland.
4. Before integration, map each Windows-only operation to its owner and a shared behavior test. Start with launch, process identity, the Sidebar watch, and shutdown. Keep the prototypes out of production targets.
