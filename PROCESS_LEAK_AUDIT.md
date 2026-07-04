# psmux process-leak audit (2026-07-04)

Investigation trigger: autonomous Claude sessions in Tabby kept "crashing." Root
cause was **not** Claude, Tabby, the GPU, or Windows — it was psmux leaking
server/shell/console processes until a shared Windows resource (desktop heap /
handles) was exhausted, which tears down every session at once with **no**
Windows Application-error event (Electron/ConPTY failures don't log Event 1000).

Observed live sprawl: **62 pwsh / 28 tmux(=psmux server) / 93 conhost, 18 orphaned**.
Manually reaped to 3 / 0 / 12. This doc tabulates every bug found and its status.

## Architecture recap (so the bugs make sense)
- `psmux` ships a copy of its own binary named `tmux.exe`; a "server" is
  `psmux server -s <NAME>` — **one OS process per session name**, each on its own
  loopback TCP port. Identity lives in `~/.psmux/<NAME>.{port,key,sid}`.
- A **warm pool** (`__warm__`) pre-spawns a standby server+shell so `new-session`
  is instant. Claiming a warm server renames it to the real session name.
- Panes are ConPTY → each pane shell gets a `conhost.exe`.

## Bug table

Status legend: **FIXED** = patched in this branch; **REC** = recommended (left
for review, higher risk / needs design knowledge); **NOTE** = documented behavior.

| # | Bug | Location | Mechanism → leak/impact | Sev | Status |
|---|-----|----------|-------------------------|-----|--------|
| 1 | Warm check→spawn **TOCTOU race** | `server/mod.rs` spawn_warm_server (~170→227) | No lock between "is there a warm?" and spawn. A freshly-spawned warm hasn't written its `.port` yet, so concurrent callers each spawn one; only the last is tracked, the rest orphan forever. **Primary source of the 18 duplicate `__warm__`.** | Critical | **FIXED** — file-lock (`__warm__.spawnlock`) serializes the window; held off-thread until the new warm registers its port. |
| 2 | "Stale" branch deletes port file but **never kills the process** | `server/mod.rs` (~219-225) | When the warm port looks stale it `remove_file`s the pointer and spawns a replacement without terminating the old server tree → self-amplifying under load (more servers → slower probes → more false-stale → more servers). | Critical | **REC** — should `kill_process_tree` the discarded server before replacing. Mitigated in practice by #1. |
| 3 | **No reaper for live orphaned servers** | `session.rs` cleanup_stale_port_files (131-236, probe 315-359) | Startup "cleanup" only deletes registry files of **provably dead** servers; a live orphan (duplicate warm, or a server whose client crashed) is kept running. Only manual `kill-server` reaps live servers. | High | **REC** — add a startup reaper that terminates duplicate/orphaned server trees. See `scripts/reap-orphan-psmux.ps1` as an interim external reaper. |
| 4 | **One process per session name** (not one-server-many-sessions) | `main.rs` (1057-1130), `server/connection.rs` (~2729), `server/mod.rs` (229) | Each `-s <NAME>` forks a whole server on its own port; nested `new-session` also forks. N names = N processes/ports/file-triples. Multiplies every other leak. | High (design) | **NOTE** — architectural divergence from tmux; document/bound. |
| 5 | Registry stores **no PID**, only the TCP port | `session.rs` (362-365) | A hung server that stopped listening but hasn't exited can't be targeted by identity → unkillable by name. | Med | **REC** — also write `<base>.pid`. |
| 6 | Detached sessions **never auto-reaped** | `server/option_catalog.rs` (55, `destroy-unattached` off), `server/mod.rs` (5141, `exit-empty` needs all panes dead) | Any detached session with a live-but-idle shell keeps its whole process resident indefinitely; nothing bounds count or age. | Med | **REC** — idle/age reaper or a max-session cap. |
| 7 | Warm **claim renames `__warm__.port` away** | `main.rs` (~3654) | During claim the slot has no port file, widening the window in #1 for a concurrent spawn to duplicate. | Med | **REC** — partly mitigated by #1's lock. |
| 8 | **Resize respawns the warm pane** every dimension change | `warm_pane_sync.rs` (116-121), `server/mod.rs` (~1969) | Tabby emits constant "Resizing to WxH"; each kills+respawns the warm pane's pwsh+conhost (~470ms shell init each). Inflates transient pwsh/conhost churn. No debounce. | Med | **REC** — debounce/coalesce resize-driven re-warm. |
| 9 | **Inverted `TerminateProcess` return** | `crates/portable-pty-psmux/src/win/mod.rs` do_kill (41-50), WinChildKiller::kill (70-79) | Win32 returns nonzero on **success**; code returned `Err` on success / `Ok` on failure. `WinChild::kill` masked it with `.ok()`, but `WinChildKiller::kill` (from `clone_killer`) returned the inverted result to callers. | Med | **FIXED** — condition flipped to `if res == 0 { Err } else { Ok }` in both. |
| 10 | `prune_exited` drops a **self-exited** pane **without sweeping its tree** | `tree.rs` (420-427) | When a shell exits on its own (`try_wait()==Some`, `remain_on_exit=false`) the pane is dropped — only the ConPTY closes. Backgrounded grandchildren of that shell leak. Only explicit kill-pane/window/session swept the tree. | High (latent) | **FIXED** — now calls `kill_process_tree(&mut p.child)` on that path. |
| 11 | `kill_process_tree` **TOCTOU / PID reuse** | `platform.rs` (1612-1657, 1713-1758) | Descendants from a one-shot snapshot, then `OpenProcess` by PID: a PID that exited between snapshot and open may be reused → kills an unrelated process; processes spawned after the snapshot aren't swept. | Med | **REC** — reconcile by full image path/create-time before terminate. |
| 12 | **Mutex-poison panic** in every teardown op | `win/mod.rs` (28,42,60,82,96,110,119 — `.lock().unwrap()`) | A panic while holding `WinChild.proc` poisons the mutex → all later `kill`/`wait`/`try_wait`/`process_id` panic → un-killable panes (leak). | Med | **REC** — use `lock().unwrap_or_else(\|e\| e.into_inner())`. |
| 13 | `process::exit` skips `Drop` on shutdown | `server/mod.rs` (2686-2707 et al.) | Live-pane ConPTYs (`PsuedoCon::Drop`→`ClosePseudoConsole`) abandoned unless `kill_all_children_batch` ran first; any pane not in `app.windows` (in-flight/warm/transplant) isn't killed. | Med | **REC** — sweep all trees before exit. |
| 14 | ConPTY forced via `expect()` | `win/psuedocon.rs` (52-55) | Unconditional process-wide panic if ConPTY missing (pre-Win10-1809). | Low | **REC** |

## What was shipped in this branch — BUILT, TESTED, INSTALLED (2026-07-04)
- #1 warm-spawn serialization (the leak's primary source)
- #9 inverted TerminateProcess return
- #10 prune_exited now sweeps the process tree on self-exit

Validation against the fixed release build:
- `tests/repro_warm_server_leak.ps1`: warm servers stayed **bounded at 1** across
  4/8/12 rapid create-kill cycles (previously accumulated to 18+); baseline
  restored after kill-server. **3/3 pass.**
- `tests/test_issue120_warm_server_leak.ps1`: **3/3 pass** (kill-server reaps
  `__warm__`; only a harmless leftover `.sid` metadata nit).
- `tests/test_kill_tree.ps1`: **4/4 pass** (kill-pane/window/session reap subtrees).

Installed the fixed binaries (6,403,072 bytes, 2026-07-04 16:09) to BOTH
`~/.cargo/bin` (wins on PATH) and the winget package dir, so every launch path
uses the fix. Toolchain restored via VS Build Tools `repair` (VCTools + Win11 SDK
26100). The `psmux-warm-reaper` scheduled task is now redundant belt-and-suspenders
— remove with `Unregister-ScheduledTask -TaskName psmux-warm-reaper -Confirm:$false`.

## Existing regression tests that cover this area
`tests/repro_warm_server_leak.ps1`, `tests/test_issue120_warm_server_leak.ps1`,
`tests/test_issue129_dangling_process.ps1`, `tests/test_kill_tree.ps1`,
`tests/test_new_session_no_orphan.ps1`, `tests/test_warm_selfheal_startup.ps1`.

## Interim safety net
`scripts/reap-orphan-psmux.ps1` — enumerates running psmux servers, keeps the
ones on tracked ports / hosting a live claude, and tree-kills the rest. Safe to
run or schedule while the deeper reaper (#3) is designed.
