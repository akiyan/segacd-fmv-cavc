EN / [JP](#jp)

# Tunable settings, throttles, and buffers

This is the numeric-settings reference for the Sega CD Constraint-Aware Video Codec
pipeline:

```text
tools/sim.py -> tools/pack_stream.py -> boot/movieplay_*.s
```

It describes shared defaults, hardware limits, and the per-source TOML schema.
Pure register addresses and fixed memory-map details belong in the source and
[`MOVIE.md`](MOVIE.md). A movie's settings belong in a versioned file under
[`profiles/`](profiles/).

Streaming geometry has one source of truth:
[`tools/av_config.py`](tools/av_config.py). The build checks the player's
assembly constants against it. Do not redefine a derived value elsewhere.

The “Where” column uses these short names:

- **cfg**: `tools/av_config.py`
- **sim**: `tools/sim.py`
- **pack**: `tools/pack_stream.py`
- **sp**: `boot/movieplay_sp.s`, Sub CPU
- **ip**: `boot/movieplay_ip.s`, Main CPU

## Runtime storage

Storage is an execution choice, independent of TOML quality settings and cache
identity. Pass options **before** the Python script, or before `-- COMMAND` in
`tools/runtime.sh`:

| Option | Environment | Default | Purpose |
|---|---|---|---|
| `--workspace-root DIR` | `CAVC_WORKSPACE_ROOT` | checkout `tmp/workspace` | Managed sim/media artifacts and resource locks. |
| `--scratch-root DIR` | `CAVC_SCRATCH_ROOT` | `TMPDIR`, otherwise `WORKSPACE/scratch` | Temporary files and disk-backed numeric arrays. |
| `--array-storage memory\|disk` | `CAVC_ARRAY_STORAGE` | `memory` | RAM arrays or file-backed caches with identical numeric values. |
| — | `CAVC_WORKSPACE_MIN_FREE_GB` | 4 | Free-space margin used when reserving managed artifacts. |

CLI values override their corresponding environment values. The legacy
`SEGACD_TMPFS_ROOT` and `SEGACD_TMPFS_MIN_FREE_GB` remain lower-priority aliases;
`SEGACD_TMPFS_ALLOW_NON_TMPFS` is unnecessary because ordinary filesystems are
accepted. The wrapper exports TMPDIR/TMP/TEMP for child programs. Explicit
relative roots resolve from the caller's working directory. Existing build
staging and disc output paths remain repository-relative.

Use a real disk for scratch to reduce physical RAM demand in disk mode. Array
pages can be reclaimed after flush; pattern histories, Python objects and
GPU allocations still require memory. Workspace eviction removes only inactive
managed entries under `artifacts/`, never arbitrary files in the selected root
or a live leased entry. Select a project-owned workspace, not a shared scratch
root used by unrelated tools. Scratch arrays are removed on normal exit;
a forcibly killed job may leave `cavc-arrays-*` files for manual cleanup.

When jobs use different workspaces but share a GPU/CPU/emulator pool, give them
the same explicit `SEGACD_RESOURCE_ROOT`; locks in separate roots cannot
coordinate. Resource coordination uses POSIX file locks. Linux-specific quota
and memory probes are optional; the storage harness records unavailable fields
as empty. See `harness/runtime_storage/README.md` for measurement semantics.

## Workstation concurrency

Concurrency controls change workstation scheduling, not encoded decisions.
`tools/resource_tokens.py` implements cross-process `flock` tokens and one
exclusive lock per media `<stem>`.

| Name | Default | Meaning |
|---|---:|---|
| `SEGACD_CPU_TOKENS` | affinity CPUs minus 2 | Shared CPU-worker capacity. |
| `CBRSIM_WORKERS` | available CPU tokens | Worker count and exact CPU-token request for one heavy stage. |
| `SEGACD_GPU_TOKENS` | 1 | Concurrent GPU palette/quantization or NVENC stages. |
| `SEGACD_EMU_TOKENS` | 2 | Concurrent `run_headless.sh` emulator instances. |
| `SEGACD_RESOURCE_ROOT` | `WORKSPACE/resources` | Lock-file root. |

Sim acquires CPU/GPU tokens only for Extract, Palette, and Quantize.
`render_analysis.py` and record-preview transcoding use the same token pool.
The `akiyan/blastem` fork runs under the EMU token pool with a private
configuration and save directory for each run. `tools/parallel_run.py` divides CPU workers across
profiles and retains the sim workspace lease between stages. A second process for
the same stem fails immediately; it never shares managed paths or output files.

## Pattern supplies and quality budget

The player has four physical pattern supplies. The encoder also has a
whole-movie quality budget, which is spending permission rather than player
memory.

| Name | Value | Where | Meaning |
|---|---:|---|---|
| `RING_SIZE` / `RING_SIZE_KB` | 420 KiB (`0x69000`) | sp / cfg | Physical PRG-RAM ring backing `PrgBuf`, `0x0D800..0x767FF`; the following 2 KiB is the third Sub-PRG pending destination (`WORD_PENDING3`), not part of the ring. |
| `RING_PHYSICAL_GUARD_KB` | 4 KiB | cfg | Gap between pump back-pressure and the physical ring end. |
| `BACKPRESSURE_KB` | 416 KiB | cfg / sp | Payload draining stops at this occupancy. |
| `RING_DELIVERY_GUARD_KB` | 2 KiB | cfg | One-sector observation boundary below back-pressure; it is not encoder Supply. |
| `scheduled_delivery_cap_kb(fps)` | 374 / 389 / 394 KiB at 15 / 24 / 30 fps | cfg / sim / pack | Hard scheduled occupancy ceiling; equal to the normal PrgBuf ceiling so live jitter remains unspent. |
| `cadence_jitter_reserve_kb(fps)` | 40 / 25 / 20 KiB at 15 / 24 / 30 fps | cfg | `ceil(20 * 30 / fps)` reserve used to derive the normal ceiling. |
| `ring_jitter_headroom_kb(fps)` | 40 / 25 / 20 KiB at 15 / 24 / 30 fps | cfg | Runtime-only arrival headroom from the scheduled ceiling to the 414 KiB observation boundary. |
| `prg_buf_cap_kb(fps)` | 374 / 389 / 394 KiB at 15 / 24 / 30 fps | cfg / sim / pack / sp | Normal PrgBuf, PREBUFFER, and scheduled Supply ceiling: 414 KiB minus the cadence reserve. |
| `quality_budget_kb(fps)` | same as `prg_buf_cap_kb` | cfg / sim | Offline whole-movie quality-accounting capacity. It has no physical meter. |
| `WordBuf0` | build-derived | sp / ip / sim / pack | Boot-preloaded sequence in the even-frame physical bank; its start follows that parity's exact `32*Prg + 22*run` `O_LOADS v2` peak. |
| `WordBuf1` | build-derived | sp / ip / sim / pack | Different boot-preloaded sequence in the odd-frame bank; its start follows that parity's independently computed peak. |
| `DicBuf` | 512 patterns, 16 KiB | ip / sim / pack | Persistent Main-RAM dictionary, reusable by 9-bit index (top bit in the run source field). |
| routing table | `ceil(frames / 2048) * 2 KiB` in each Word-RAM bank | sp / pack | One byte per frame, sector-rounded, maximum 83,520 frames; at most 82 KiB per bank. WordBuf is disabled above 65,535 frames. |
| `APPLY_SIZE` | 34 KiB (`0x8800`) | sp | Circular control-block queue. |
| frame-0 pattern stage | 36 KiB | sp | Boot-only PRG area `0x72000..0x7B000`. |
| boot VRAM sidecar stage | 24 KiB | cfg / pack / sp / ip | Temporary Word-RAM image at bank `+0x0000..+0x6000`; Main consumes it before frame 0 reuses the range. |

`PrgBuf` is the public object; `RING_*` names describe its circular
implementation. `WordBuf0` and `WordBuf1` contain different sequences, not
duplicate caches. `DicBuf` entries are reusable. The analysis labels are Prg,
Wr0, Wr1, and Dic.

`Buf` is an encoder category for an exact cold load funded by saved quality
allowance or a boot-preload credit. It is not a physical buffer.

### Resource budget

The values above are the standalone player's map. A profile's optional
`[resources]` table lowers the physical supplies one encode may use, for
example to plan a movie that a game plays inside the memory it can lend.
Omitted keys keep the standalone value, and a profile that only repeats
defaults keeps the same effective settings and completed-sim identity.

| Key | Default | Range | Effect |
|---|---:|---|---|
| `prg_ring_kib` | 420 | even, above the 6 KiB guards, at most 420 | Physical `PrgBuf` ring. The guards and fps-scaled jitter reserve are unchanged: back-pressure is 4 KiB below it, the observation boundary 2 KiB lower, and the scheduled/normal ceiling is `prg_ring_kib - 6 - ceil(20 * 30 / fps)` KiB, which must stay positive (178 KiB for 224 KiB at 15 fps). |
| `vram_pool_tiles` | 1,743 | above the 12-tile final-VBlank tail, at least the grid's cell count, at most 1,743 | Contiguous resident pool from tile 1; the final-VBlank tail is its last 12 slots. The cold cap may not exceed it. |
| `dic_patterns` | 512 | 0..512 | `DicBuf` dictionary size; 0 disables DicBuf. |
| `word_ram_bank_kib` | 128 | even, 2..128 | Usable top of each 1M Word-RAM bank. Routing keeps the bank end, the fixed tail (`SECT-STG`, `CTRL-SCR`, `DBG-HDR`) follows, and the `O_LOADS` reservation and WordBuf start at the budget base instead of offset 0. The routing table and fixed tail must fit. |
| `apply_kib` | 34 | 12..34 | `APPLY` control queue. Control prefetch keeps its scheduled peak two sectors below it, and pack rejects a stream whose modeled peak exceeds that. |

Below 128 KiB a full-grid frame-0 `O_LOADS` (about 35 KiB at 320x224) no longer
fits beside the fixed tail. The encoder then treats frame 0, which is untimed
boot work, as consecutive boot handoffs through the even bank's timed
reservation: the even reservation covers timed frames only, and the sim
reports the frame-0 bytes and the upper-estimate handoff count. The in-game
player performs those handoffs (PLAYER.md, In-game player).

`tools/encode_config.py` writes only changed values to `CBRSIM_RESOURCE_*`
and `tools/av_config.py` installs them before any capacity is derived, so sim,
the analysis renderer and every `CBRSIM_*`-identified artifact use the same
budget. The decision log records a reduced budget under `config.hardware`.
Pack writes it into `HEADER.DAT` (MOVIE.md, Resource budget). The standalone
disc player implements only the standalone map and refuses such a header; a
reduced budget is played by the in-game player build.

### In-game player build

`make ingame-disc CONFIG=profiles/PROFILE.toml` packs the stream, builds the
two in-game modules and a standalone test disc,
`out/PROFILE_ingame.iso` + `.cue`, which boots a stand-in host game that loads
and calls them (PLAYER.md, In-game player). `make ingame-modules` stops after
the modules. The profile must carry a reduced `[resources]` budget whose maps
fit the in-game player; the module links check that. The outputs are:

| File | Contents |
|---|---|
| `tmp/PROFILE/ingame/MOVIES.BIN` | Sub module, linked for PRG-RAM `0x40000` |
| `tmp/PROFILE/ingame/MOVIEM.BIN` | Main module, linked for `INGAME_MAIN_BASE` |
| `tmp/PROFILE/ingame/player_constants.inc` | in-game player constants (`tools/player_constants.py --ingame`) |

| Make variable | Default | Effect |
|---|---|---|
| `INGAME_MAIN_BASE` | `0x00FF9000` | Main-RAM link base of the Main module; the host loads the image there. |
| `INGAME_MAIN_END` | `0x01000000` | The link fails if the Main module's image plus state would end above this (for example a game's stack bottom). |
| `INGAME_PROFILE` | 0 | 1 builds the diagnostic Main module that reports Main's idle scanlines (`harness/ingame_player`). The disc is `out/PROFILE_ingame_profile.iso`. |
| `INGAME_SUBBUS_LOAD` | 0 | With `INGAME_PROFILE=1`, N holds the Sub bus for about N Main cycles in every VBlank, as a music driver reading PRG-RAM would; the disc name gains `_subbusN`. |
| `INGAME_HOST_LOAD` | 0 | N gives the test host a music-driver stand-in that the movie keeps running: a horizontal interrupt busy for N lines from line 8 of every frame, then holding the Sub bus for about 400 cycles; the disc name gains `_loadN`. |
| `INGAME_HOST_LOAD_TRACE` | empty | A TSV with one `lines` row per VBlank (a measured music interrupt): the same stand-in replays it from line 36, restarting when each play starts; the disc name gains `_trace`. |
| `INGAME_HOST_STALE_ACK` | 0 | 1 makes the test host write 1 to `0xA12012` before each call, as a game that passed a 32-bit LBA through `0xA12012..0xA12015` leaves it; the disc name gains `_staleack`. |
| `PCM_GAIN` | 255 | Playback level of the movie's sound, 255 to 2040: `PCM_GAIN/255` RF5C164 channels play the one wave ring in step, the last at envelope `PCM_GAIN` modulo 255 (255 when that is 0). One channel at 255 reaches 15,182 of the chip's 32,767, and an emulator or console mixes the chip lower still, so a full-scale source plays far quieter than FM music. 765 (three channels) adds 9.5 dB. The chip clips a sum above 32,767: a source peak above -2.9 dBFS clips at 765. Also read by the standalone player and `make movieplay-module`. The stream is unchanged: rebuild the modules only. |
| `INGAME_HOST_PCM` | 0 | In-game Sub module: 1 leaves the game's own RF5C164 channels playing through the movie ([`PLAYER.md`](PLAYER.md)); the default build is byte-identical to one without the option. |
| `INGAME_GAP_DIAG` | 0 | With `INGAME_PROFILE=1 DEBUG=1`, the Sub module records where its last CD sequence gap happened for the profile log. |

`DEBUG=1` has no HUD effect on the in-game modules.

## Palette table

All ordinary segment palettes and their switch schedule are player-embedded build
inputs: pack writes `paltab.bin` / `palidx.bin` beside the split stream, the
Main-IP image incbins both, and the player copies them to Main RAM at entry.
The PALIDX table lists every switch as `(frame, segment)` and the player
advances through it while `next_switch <= frame_no`. `HEADER.DAT` carries no
palette bytes, and an ordinary PALIDX switch consumes no same-frame stream
payload. An automatically detected black-fade frame is the exception: its
timed control carries one exact 128-byte CRAM image.

| Name | Value | Where | Meaning |
|---|---:|---|---|
| `PALTAB_MAX_SEG` | 64 | cfg / ip | Fixed palette-segment capacity; the encoder merges detected ranges down to it. |
| PALTAB size | 8 KiB | ip | Main RAM `0xFF9940..0xFFB93F`. |
| `PALIDX_ENTRIES` | 64 (63 switches + sentinel) | cfg / ip | Player-embedded switch table at Main RAM `0xFFB940..0xFFBA3F`. |
| `PALTAB_STAGE_KB` | 24 KiB / 12 sectors | cfg / pack | BOOT_STAGE size (boot-VRAM sidecar records only). |
| inline fade CRAM | 128 B | sim / pack / sp / ip | Full CRAM replacement carried by each selected fade control and copied to `M-FCRAM` before the Word-RAM handoff. |
| P0/index1 | darkest usable RGB333 colour | sim / pack / ip | Opaque DEBUG HUD background. |
| P0/index15 | brightest usable RGB333 colour | sim / pack / ip | DEBUG HUD text. |

The encoder reorders only existing colours before quantisation. It does not
change the 60-colour multiset, and transparent index 0 remains zero in all four
palette lines.

Black-fade detection is fixed encoder behavior and has no profile option or
source-time input. A black run may bound the static shot on the fade-in side,
the fade-out side, or both. In addition to fitting the colour and brightness
progression to one reference image, the detector requires the tile-grid edge
positions to stay correlated. A frame counts as black only when, besides its
whole-frame darkness, no tile sample carries bright evidence; a faint title
card on black is therefore content beside the black runs, not part of one.
Camera or object motion, hard cuts, merely dark
scenes, and transient black frames remain on the ordinary path.

The encoder loads the exact indexed reference at the black anchor and then
changes only CRAM on the selected fade frames. A fade-out that starts in
ordinary video reserves quality, control, cold, and Prg capacity across an
automatically sized earlier window and prefetches its bright reference into
one contiguous block at the less-live edge of the VRAM pool. Already-resident
reference keys remain in place instead of becoming redundant cold transfers;
new keys prefer the block and may spill only to another safe slot while every
block destination is still live. Every distinct reference key is included in
the advance plan because the exact anchor-frame Prg ceiling depends on earlier
physical control blocks. The block does not redirect ordinary visible
allocation into its future destinations. Prefetch never replaces a
slot referenced by either the current or preceding display, because a pattern
transfer may span multiple VBlanks before the final single-name-table DMA
publishes the prepared frame. During ordinary frame selection, the encoder
likewise reserves the preceding display's distinct pattern slots and accepts
new or cache-only identities only while the temporary old-plus-new union fits
the resident pool.
Visible updates may reclaim a prefetched slot when the pool is temporarily
full; the automatically sized preparation window includes retry room for both
display protection and reclaimed entries. The derived catch-up schedule
restores them before the anchor or rejects the fade as infeasible.
Feasibility is proved by the decision replay itself. When a preparation
deadline cannot complete — typically a fade-out whose reference sits at the
end of a detailed moving shot, where visible updates keep reclaiming the
advance pins — the encoder demotes that shot to ordinary frames and re-plans
the encode without it. The palette tables keep the demoted shot's segment
boundaries with an unscaled entry palette, and every fade whose preparation
completes is unchanged.
Connected shots similarly use the earlier static interval when a one-frame
black gap is too short. Audio, prefetch/refill work, APPLY flow, physical
pattern delivery, and the cold-run suffix continue on the update-free fade
controls.

## Cold cap

Cold means a 32-byte pattern written to VRAM in the current timed frame,
regardless of whether its source is Prg, WordBuf, or DicBuf. Every profile must
set `[encoder].cold_cap`; there is no fps-derived fallback or diagnostic
override. The value is either one positive integer applied to every frame, or
a per-VBlank-interval spec string such as `"2:170,3:250"` for a
multi-interval display cadence (24 fps alternates 2- and 3-VBlank slots; frame
1 uses cadence element zero, so it is a 2-VBlank frame). A spec must name
exactly the intervals its cadence uses. Each frame receives the cap of its own
display slot, while layout and reservation envelopes use the largest cap. No
cap may exceed the resident pool (1,743 tiles unless `[resources]` lowers it).

The checked-in profile records the source's qualified playback ceiling.
Temporary comparison profiles use the same key, so artifact identity, workspace
handoff, sim, pack, and analysis all receive one value. Lowering a qualified
profile is conservative; raising it requires a new full-length playback
qualification with the complete encoder, stream, Sub-CPU, Main-CPU, audio, and
CD-pump path.

An adopted scroll frame (horizontal or vertical) additionally clamps its
cold/Prg ceiling to
`SCROLL_SINGLETON_COLD_FRACTION` (0.30, `tools/av_config.py`) of the frame's
qualified cap, never below the mandatory incoming guard column or row. The rolling
plane keeps long-lived world tiles resident, so the shared slot pool
fragments and nearly every scroll-frame cold transfers as its own run; the
per-run setup time (measured about 30 to 45 microseconds) would otherwise
exceed the blank-time budget the ordinary caps were qualified against.

The sim and packer share `tools/tile_alloc.py`. The packer replays the frozen
allocation and requires realized cold to remain within each frame's own cap.
Frame 0 is exempt because the untimed BODY arm installs it before timed
playback.

## Scroll adoption

Set `scroll = false` under `[encoder]` to disable hardware scroll for the
whole movie, including every multipart segment. `scroll = true` (the default)
allows automatic selection; it does not force scroll or specify a time range.
An explicit Boolean overrides `CBRSIM_SCROLL`. With the key omitted, you can
set `CBRSIM_SCROLL=0` for an A/B test. Use the same setting for sim and pack:
the two modes have separate cache entries.

The encoder detects sustained axis-only camera scrolls,
adopts only the windows that are measurably cheaper than the fixed grid, and
emits frame type 3 scroll controls (see [`MOVIE.md`](MOVIE.md)). Eligibility
requires the full-width 40-column grid and pattern supply; vertical
windows additionally require the full-screen 28-row grid. Window anchors
avoid palette-segment boundaries, fade frames, and fade-preparation frames.

| Stage | Name | Default | Meaning |
|---|---|---:|---|
| detection (`tools/scroll_frames.py`) | `max_shift` / `block_size` / `sample_stride` | 24 / 16 / 4 | Per-frame-pair block-vote motion search range and sampling. |
| detection | `minimum_texture` / `minimum_blocks` | 10.0 / 20 | Block eligibility: enough texture, enough voting blocks. |
| detection | `minimum_support` / `minimum_gain` | 0.32 / 1.35 | Winning shift must carry this vote share and beat the zero shift by this factor. |
| detection | `maximum_residual` / `cut_zero_residual` / `cut_best_residual` | 34.0 / 58.0 / 42.0 | Residual ceilings; the cut pair marks a scene cut instead of motion. |
| grouping | `minimum_transitions` / `maximum_gap` / `delta_tolerance` / `minimum_displacement` | 8 / 2 / 1 / 16 | Segment assembly from consistent per-frame deltas. |
| validation | `maximum_error` / `minimum_support` / `max_shift` | 1 / 0.60 / 48 | Two-frame estimates must agree with adjacent displacement sums. |
| adoption measurement | `tile_rmse_threshold` | 8.0 | 8x8 tiles above this RMSE still need updates under scroll. |
| window gate (`tools/scroll_plan.py`) | `minimum_movements` / `minimum_gain` / `minimum_beneficial_fraction` | 16 / 2.0 / 0.80 | A window must move enough, save enough updates, and benefit most frames. |
| window gate | `minimum_support` / `maximum_overlap_rmse_p95` | 0.85 / 28.0 | Quality gate: high detector support and bounded overlap error. |
| rolling plane | `PLANE_COLUMNS` x `PLANE_ROWS` | 64 x 32 | Physical plane; 2,048 cells (`SCROLL_PLANE_CELLS`). |

Each window's world-mosaic guard edge is quantized from the first window
frame where that edge is fully inside the source viewport, so the guard
pattern key is independent of runtime plane state and reveal phase. Decide
reserves each scroll frame's guard-edge cold, WordBuf, and Prg supply, and
applies the single-run cold/Prg clamp described under Cold cap.
WordBuf edge reservations start at the first scroll control and each later
world-edge crossing. The ordinary anchor has a geometry state but does not
prepare its hidden guard; only a preceding scroll control can carry that edge.
At fractional tile offsets both edges remain visible. The incoming edge stays
in the guard until fully visible, and gets a fresh name on re-entry even if its
pattern is unchanged. A window stays on the ordinary grid if its first move
would promote a full tile or a later move would promote more than one at once.

## Audio

The on-disc CAVC layout uses checkpointed 22.05 kHz mono IMA ADPCM only. Sub decodes each
chunk to RF5C164 sign-magnitude samples and writes them to the wave-RAM ring.

| Name | Value | Where | Meaning |
|---|---:|---|---|
| decoded `AUDIO_BYTES` | normally 1472 / 920 / 736 at 15 / 24 / 30 fps | cfg / pack / sp | Even decoded samples per effective playback frame. |
| control audio size | `4 + AUDIO_BYTES / 2` | pack / sp | Predictor, step index, reserved byte, and packed IMA codes. |
| `audio_fd` | header offset 56 | cfg / pack / sp | RF5C164 frequency delta derived from chunk size and playback cadence. |
| long-movie PCM clock | specialized, more than 16,384 frames | cfg / sp | Alternates adjacent FD values with a 16-bit phase accumulator using the physical NTSC crystal/scan clock; no extra header or audio bytes. Phase resets on replay. Short movies retain fixed FD. |
| ADPCM table image | 8,800 B in five sectors | pack / sp | Unchanged lookup bytes copied once to Sub PRG: next-index at `0x07400`, output LUT at `0x09600`, and signed deltas at `0x0C000`. No Word-RAM copy remains. |
| PCM work buffer | 1,536 B at Sub PRG `0x08000..0x085FF` | sp | Reconstructed chunk; no matching Word-RAM reservation remains. |
| Sub preload extension | 1,108 B staged at Sub PRG `0x7D260` | make / pack / sp | Position-fixed boot table install, PCM initialization, routing preparation, and queue initialization in existing five-sector padding. The qualified first 88 B execute at `0x76800`; the PCM entry runs at `0x7D560`; with routing up to 8 KiB the second entry executes in place at `0x7D2B8` after prebuffer, while longer-route builds copy the complete extension and use `0x76858`. Size/address/hash and overlap are checked before assembly. |
| `SYNC_LEAD` | `0x3000`, 12,288 B | sp | Initial write-ahead lead. |
| startup prefetch request | 30 frames | cfg / pack / sp | Decoded PCM prefix, clamped by wave-RAM capacity and chunk size. |
| `SYNC_MIN` | `0` | sp | Lower accepted lead. |
| `SYNC_MAX` | `0x6800`, 26,624 B | sp | Upper accepted lead; crossing it triggers re-sync. |
| `WAVE_RING_END` | `0x8000`, 32 KiB | sp | Wave-RAM ring size. |

At 20 fps or below, long ADPCM decode loops poll the CDC after at most 512
packed bytes. The 24–30 fps specialized path omits that counter and call.

## CD pump

Startup reads static HEADER through PREBUFFER, reads the finite untimed BODY
arm, expands frame 0, and hands it to Main while the timed reader remains
stopped. After Main displays frame 0, the original `CMD_STREAM` clear edge
starts one continuous timed BODY read at frame 1. PCM remains stopped through
the first `ROM_READN` latency, starts on the first frame-1 control sector, and
Main remains blocked until Sub finishes that physical slot. This keeps the CD
startup interval out of the audio clock while preserving the ordinary
frame-0-to-frame-1 slot/VBlank phase. Timed BODY delivers 75 sectors per
second, so Sub drains ready sectors throughout timed frame expansion and idle
time.

Back-pressure depends on the next sector's destination:

- control checks APPLY space;
- payload checks PrgBuf space;
- pad checks neither.

| Name | Value | Where | Meaning |
|---|---:|---|---|
| low-rate pump interval | every 64 entries or four run descriptors | sp | CDC service during expansion at 20 fps or below. |
| high-rate pump interval | one end poll for a non-empty descriptor frame | sp | Specialized 24–30 fps path. |
| `CMD_SWAP` priority | handshake before opportunistic pump | sp | A pending display handoff takes priority over future-data work. |
| payload full threshold | 416 KiB | sp | Blocks only payload draining. |
| APPLY full threshold | 30 KiB | sp | Blocks only control draining. |
| `FRAME_SECTORS` | 5 useful sectors | pack / sp | Maximum control + payload represented by one routing byte. |
| `HEADER_SECTORS` | 1 metadata sector | pack / sp | Fixed header sector before BOOT_STAGE and other boot regions. |
| boot-stage read boundary | after metadata + BOOT_STAGE + DicBuf | sp | Stop before the Main handoff; restart `HEADER.DAT` at the exact first unread sector. |
| BODY arm boundary | audio preload + frame-0 control + frame-0 patterns | pack / sp | Read exactly this untimed prefix and stop before frame-0 expansion; start the continuous timed suffix only after frame 0 is visible. |
| Word-RAM swap completion | DMNA bit 1 | sp | Hardware busy flag is polled until the 1M bank switch completes. |

`FEATURE_VBLANK_CADENCE` makes the header cadence authoritative. A one-step
schedule displays every N VBlanks and uses the matching reduced `1001*N/800`
sector accumulator:

- N=2: 199 two-sector and 201 three-sector slots per 400 frames;
- N=4: 199 five-sector and one six-sector slot per 200 frames;
- N=6 (10 fps) and N=8 (7.5 fps), in-game player only: about 7.5 and 10
  physical sectors per frame, of which at most five carry data; the rest is
  pad. The standalone player paces at most N=4.

The N=4 sixth sector is physical pad only because the routing byte still caps
useful data at five sectors. At 24 fps, frame 1 starts after two VBlanks and
the player repeats `(2, 3)`; Sub uses matching `2002/800` and `3003/800` CD
steps in that phase. The two-frame average is 24000/1001 fps. Rates without an
authoritative cadence use the delivery-paced `75 / fps_int` accumulator.

Main keeps the 24 fps display phase locked when work misses one target. Each
whole late VBlank becomes recovery debt. A later nominal three-VBlank step may
be shortened to two to repay one unit; a two-VBlank step is never shortened to
one. Sub's physical sector accumulator does not change phase during recovery,
because the late display already created the reader lead consumed by the
shortened display step.

`FEATURE_COLD_RUNS` appends four-byte source-aware run descriptors after one
`n_runs` word. Sub validates and expands them into interleaved 22-byte
`O_LOADS v2` records while keeping the CDC poll points. Main consumes those
records in place against the remaining weighted VBlank budget and splits a DMA
run at a residual boundary; the stream carries no encoded VBlank boundaries.
Allocator slots are physical VRAM slots; pattern loads are emitted in ascending
slot order while name updates remain in cell order.

## Main-CPU transfer budget

| Name | Value | Where | Meaning |
|---|---:|---|---|
| `VB_WORDS` | 3,200 DMA-word equivalents/VBlank | ip | Conservative VBlank work budget. |
| `VB_BUDGET_TICKS` | 76 stopwatch ticks | ip | Conservative remaining-time admission from a physical blank budget's saved origin; also requires the residual word reserve. |
| `ACTIVE_PREFIX_WORDS` | at most 672 charged words per active period | ip | Each EAT/LAT may start at line 0..207, at six units per remaining active line; one allowance per physical period, with no additional VBlank budget. |
| `FINAL_VBLANK_TILES` / `FINAL_PATTERN_SLOTS` | 12 resident slots | allocator / ip | Final-only VRAM tail. Per-frame cold admission is `min(12, floor((3200 - display reserve) / 112))`, reserving 16 transfer plus 96 setup units per pattern against any later source fragmentation. Warm references remain usable; the movie cold cap is unchanged. |
| `CPU_VDP_WORD_COST` | 4 DMA-word equivalents/word | ip | Cost charged for every CPU-written VDP data word, including DMA first-word repair and CRAM. |
| runtime transfer windows | cadence N | ip | Up to N fixed-cadence VBlanks; a fifth transfer blank at N=4 or a third at N=2 is reported as a warning. |
| `MAIN_CODEGEN_BASE..LIMIT` | 17.25 KiB, `0xFF2200..0xFF66FF` | ip | Generated Main-CPU bitmap handlers; checked generated end is `0xFF4B00`. |
| movie name-table DMA | `(rows - 1) * 64 + cols` words/frame | ip / analysis | One statically trimmed 64-pitch band into the single table at `0xE000`. |
| scroll-frame name-table DMA | `rows * 64` words (horizontal) or `32 * 64` = 2,048 words (vertical), plus the HScroll/VScroll pair at CPU word cost | ip / analysis | A scroll build publishes the full 64-column rolling-plane band instead of the trimmed grid band. |
| DEBUG HUD DMA | 52 words/frame | ip / analysis | One Window-row word per screen column (40) plus one four-word sprite record per spill digit (3). |
| `O_LOADS v2` records | at most the grid cell count; a scroll frame is bounded by the 2,048-cell 64x32 plane instead; exact parity peaks in PSUP | sp / ip / sim / pack | Sub-built source-aware physical transfer plan consumed by Main in place. |
| run record size | 22 bytes | sp / ip | Pre-swizzled VDP length/source registers, command, raw destination, and raw source. |

Every pattern run uses DMA. A Word-RAM DMA performs the required CPU
first-word repair. Any run that crosses the current residual budget is split
at that boundary and continues at the next fresh VBlank head.
Prg/WordBuf/DicBuf source boundaries also split runs. A compact WordBuf
descriptor is additionally split at its parity ring end before packing, so
the resulting extra control bytes, `O_LOADS v2` record, and first-word repair
are all charged before playback. Each parity's Word-RAM reservation is sized
from the exact whole-encode record and inline-Prg peak, so there is no separate
Main-RAM record limit.

Every generic and specialized player publishes the movie table in the
cadence-final VBlank; frame cadence does not change this workload. A 40x19
grid transfers 1,192 movie words and a full-height 40x28 grid transfers
1,768. DEBUG then transfers its Window row and spill
sprites separately. These physical words are included in the R2V analysis
value and in the final-VBlank reserve. Release builds omit the HUD words.

## Physical delivery allowance

| Name | Value | Where | Meaning |
|---|---:|---|---|
| `CD_BYTES_PER_SECOND` | 153,600 B/s | cfg / sim / pack | SEGA-CD 1x ceiling. |
| `SECTOR` | 2,048 B | cfg / pack | One Mode-1 sector. |
| `PAT` | 32 B | pack | One 8x8 4bpp pattern. |
| `PAT_PER_SEC` | 64 | pack | Patterns per sector. |
| BODY gross supply | exact cadence sectors × 2,048 | sim / pack | Physical slot allowance; frame 0 has none. |
| fixed BODY control | header + updates container + audio | sim / pack | Reserved before optional image decisions. |
| provisional run reserve | four bytes per tentative cold choice | sim | Exact run bytes replace this reserve once allocation is known. |

Before each frame decides optional image work, the shared-sector planner knows
the exact cumulative control size through the preceding frame. It rounds
control and Prg payload independently to physical sectors, reserves every CRAM
switch and run descriptor, and computes both a Prg ceiling and a control-byte
ceiling for the current frame.
If the worst-case control reservation alone misses the finite-route deadline,
the planner reduces that reservation at sector boundaries before calculating
pattern capacity. An infeasible control estimate must not erase a feasible
Prg transfer. Both returned limits still obey the same prefix and finite-buffer
checks.

The prefix ledger and exact delivery schedule use the normal 374/389/394 KiB
PrgBuf capacity at 15/24/30 fps. The corresponding 40/25/20 KiB interval up to
the 414 KiB observation boundary is runtime-only sector-arrival headroom, not
encoder Supply. Every BODY prefix must fit both the five-useful-sector route
and the fps-derived cumulative CD-1x time available at that point. The exact
finite-PrgBuf route must keep `rate_lead_peak` at zero; later pad cannot repay
elapsed display delay. Sim applies the constraint before image decisions,
freezes the resulting proof, and packer requires exact schedule equality.

`buffer_remaining.npz` schema 8 stores:

- Prg/Wr0/Wr1/Dic remaining capacities and per-frame loads;
- whole-movie quality-budget traces;
- physical BODY useful payload, useful control, pad, and total bytes;
- complete-exact and protected Miss-risk demand/reserve traces; and
- the frozen physical schedule and evaluation boundary.

Useful payload + useful control + pad must equal physical bytes in every BODY
slot. Analysis Band divides useful payload and control by that slot's physical
read time. See [`BUEFFERING.md`](BUEFFERING.md) for the planning flow.

## Encoder quality controls

The sim classifies each cell as Raw, Same, Near, Flbk, Buf, Scrl, or Miss.
Raw and Buf describe funding; Scrl marks an unfunded want carried by an
active scroll window; Prg/Wr0/Wr1/Dic describe the physical source.

| Name | Default | Meaning |
|---|---:|---|
| resident VRAM pool | 1,743 tiles | Tiles 1–1,743, ending before the fixed HUD font at `0xDA00`; the single movie name table starts at `0xE000`. `[resources].vram_pool_tiles` may lower it. |
| HUD font | 16 tiles at tile 1,744 (`0xDA00`) | Shared by DEBUG and release startup. |
| `CBRSIM_RESIDENT_K` / `RESIDENT_BW` | 24 / 24 | Candidate search depth and rendered mean-colour bucket width. |
| `CBRSIM_NEAR_YM` / `_YP` / `_C` | 10 / 28 / 24 | Near mean/max luma and mean chroma bounds. |
| `CBRSIM_FLBK_IMPROVE_ONLY` / `_MIN_IMPROVE` | 1 / 0 | Flbk is accepted only when it improves the displayed tile. |
| `CBRSIM_TFLBK_YM` / `_YP` / `_C` | 120 / 252 / 200 | Loose Flbk match bounds. |
| `CBRSIM_DETAIL_ALPHA` | 0.0 | Additional detail priority; zero disables it. |
| `AGING_ALPHA` / `WAIT_CAP` | 0.6 / 10 | Distance-weighted waiting pressure, capped at 7×. |
| `CBRSIM_AGING_DIST_REF` / `_STEP_CAP` | 24 / 2.0 | Error reference and maximum pressure increase per frame. |
| `CBRSIM_GHOST_ESCALATE_SEC` | 0.2 s | Continuous approximation duration before Miss severity. |
| `video.output_dither` | `bayer` | Profile option. `bayer` uses the standard position-fixed 8x8 pattern. `edge-attenuated-bayer` preserves that pattern through gentle gradients, expands strong-edge influence one pixel into the resampled fringe, then fades its strength to nearest-colour rounding across a 3x3 luma range of 32 to 96. `none` disables dithering entirely and rounds every pixel to its nearest RGB333 level. |
| segmented palettes | on | Fixed encoder behavior. |
| Near reuse | on | Fixed encoder behavior. |
| boot VRAM prefetch | on | Fixed encoder behavior; `CBRSIM_BOOT_VRAM_PREFETCH=0` disables it for diagnosis only. |
| timed `raw_prefetch` | on | Optional `[encoder]` setting; set `raw_prefetch = false` to disable it. |
| `encoder.cram_quality_priority_search_frames` | 4 | Frames inspected from each CRAM switch. At most one positive-risk frame is selected, and its reserve is reduced only by the predicted protected-demand shortage. Zero disables this priority. |

The allocator commits free/Same/Near results, selects cold exact loads while
reserving two name-entry bytes for every deferred cell, then fills the
remainder with improving Flbk residents.

### Diagnostic environment overrides

These are workstation isolation and comparison knobs, not profile inputs.
Leave them unset for a qualified encode.

| Env | Default | Meaning |
|---|---:|---|
| `CBRSIM_SCROLL` | 1 | `0` disables hardware scroll only when `[encoder].scroll` is omitted. |
| `CBRSIM_BOOT_VRAM_PREFETCH` | 1 | `0` disables boot VRAM prefetch for diagnosis. |
| `CBRSIM_RAW_PREFETCH` | 1 | Env mirror of the `[encoder].raw_prefetch` profile key. |
| `CBRSIM_GPU` | 1 | `0`/`off`/`false`/`no` forces the CPU quantization path. |
| `CBRSIM_ALLOC_TRACE` / `_DUMP` | unset | Append per-frame allocator digests to a trace file; `_DUMP=N` dumps the full state. |
| `CBRSIM_CENTERTIE` | 1 | Tie-break preferring cells nearer the screen centre. |
| `CBRSIM_MIDFAR` | 1 | Merge the Near/Flbk searches into one best-match VRAM lookup. |
| `CBRSIM_NEAR_ACCURATE_ONLY` | 1 | Keep only accurate Near candidates. |
| `CBRSIM_UPGRADE` | 1 | `0` disables the Raw/Buf upgrade pass for comparison. |
| `CBRSIM_L3` / `CBRSIM_PRG_PRELOAD` | 0 / unset | Legacy experiments: PRG-RAM victim-cache tile count and a static PRG preload set. |
| `CBRSIM_SEG_GAP` / `_MIN` / `_DARK` / `_UNIFORM` / `_UNIFORM_TOL` / `_UNIFORM_NEAR` | 24 / 2 / 0.90 / 0.88 / 24 / 8 | Palette-segment detection thresholds. |
| `CBRSIM_EDGE_WEIGHT` / `CBRSIM_PAL_SAT` | 3.0 / 0 | Palette-training edge weight and perceptual saturation weight. |

### Palette controls

| Name | Default | Meaning |
|---|---:|---|
| `palette.algorithm` | `stl4` | Segmented four-line Tile-Lloyd selector. `mosaic-gm` is also available. |
| `PALETTE_MAP_WEIGHT` | 1.0 | Cost for mapping one RGB333 source colour differently across lines. |
| `PALETTE_SEAM_WEIGHT` | 8.0 | Cost for a quantisation discontinuity introduced at an 8x8 boundary. |
| `PALETTE_SEAM_ITERATIONS` | 2 | Deterministic checkerboard assignment passes. |
| palette sample counts | 120, 240, 480 | Whole-movie training candidates. |
| palette validation count | 120 | Separate validation sample. |
| segment train / validation | 240 / 60 frames | Maximum local-segment samples. |
| segment gain | 0.005 relative / 0.002 per pixel | Minimum improvement for a local segment palette. |
| `CBRSIM_PAL_GROW_REL` / `_ABS` / `_MIN_USAGE` | 0.005 / 0.002 / 0.002 | MOSAIC-GM line-growth thresholds. |
| `CBRSIM_PAL_CORE_SIZES` | 4, 6, 8, 10, 12, 14 | Shared-colour counts tested by MOSAIC-GM. |

`CBRSIM_LOOP_PROFILE=1` reports decision-loop timings and candidate-search
counts without changing decisions. Preview and category PNG generation runs in
`tools/render_analysis.py`, not in the required sim path.

## Quality planning

After palette selection, the encoder dry-runs the exact target through the
shared allocator. It builds two future-demand traces:

- **complete exact**: all exact changed cells and cold patterns;
- **protected Miss-risk**: changes outside Near bounds that can become Flbk or
  Miss.

A CRAM segment switch reserves a full name-table refresh in both traces before
optional earlier updates may spend quality allowance. The planner selects
reusable DicBuf entries, predicts the first PrgBuf pressure frame from
cumulative exact cold demand and provisional payload supply, assigns finite
WordBuf credits by water-filling only the suffix from that frame under parity
constraints, and computes backwards reserve curves. This pressure forecast is
lightweight; the one-pass physical sector planner remains the final proof.
Optional Raw/Buf upgrades use complete-exact demand; normal exact work
protects Miss-risk demand.

For each CRAM switch, the encoder inspects the configured number of frames
starting at the switch and selects at most one frame with the largest positive
protected-demand shortage. Only that shortage is subtracted from the selected
frame's reserve target. The remaining future reserve and all physical sector,
cold, PrgBuf, and jitter limits stay unchanged.

The final reserve is zero, so a light suffix releases saved allowance
naturally. The first suffix whose strict reserve stays zero also exposes its
surplus fresh allowance as a terminal-drain credit. Earlier Raw/Buf upgrades
may borrow that credit; it tapers to zero and the signed quality balance must
be non-negative again at the final frame. Demand beyond the complete capacity
is handled by the normal priority, approximation, carry, and Miss rules. The
physical Prg schedule is constructed in `tools/physical_budget.py` and
materialized by `tools/stream_schedule.py`.

## Per-source TOML profiles

Use one `schema_version = 5` file per source.

```sh
tools/python.sh tools/sim.py profiles/<profile>.toml
tools/python.sh tools/render_analysis.py profiles/<profile>.toml
make disc CONFIG=profiles/<profile>.toml DEBUG=1
```

`sim.py` resolves the profile once and stores the effective settings and TOML
SHA-256 in `decisions.pkl`. `pack_stream.py` uses that frozen configuration and
authenticates the supplied TOML against the recorded hash. The playback label
and title spelling from the emulator migration also authenticate against the
previous TOML hash. An encode setting change requires a new sim run.

The TOML filename is the artifact identity:

```text
out/<profile>/HEADER.DAT
out/<profile>/BODY.DAT
out/<profile>.iso
out/<profile>.cue
tmp/<profile>/
```

| TOML table | Keys | Meaning |
|---|---|---|
| `[source]` | `path`, `fps`, `duration`, optional `sar`, `audio_filter` | Input and native timing. `sar` repairs source metadata. `audio_filter` is an ffmpeg `-af` chain applied to the source audio before the mono 22.05 kHz conversion (e.g. `loudnorm=I=-8:TP=-1:LRA=7` to raise a quiet master's loudness); omission extracts the audio as-is. A source without an audio stream encodes digital silence for `duration`; the stream still carries every frame's ADPCM chunk. |
| `[source.preprocess.endpoint_snap]` | `black_max`, `white_min` | Optional RGB888 endpoint snapping before geometry conversion. |
| `[source.preprocess]` | optional `auto_range` | Whole-movie automatic black/white dynamic-range expansion after extraction. |
| `[video]` | `width`, `height`, `fit`, optional `active_tiles`, `resize_filter`, `master_denoise`, `output_dither`, `master_filter`, `raw_filter` | Sega raster and aspect-aware preprocessing. |
| `[output]` | `directory`, `emit_decisions`, optional `reuse` | Human-readable requested sim identity, decision-log output, and decoded-input reuse. Sim bytes use a deterministic direct workspace path. |
| `[encoder]` | required `cold_cap`; optional `scroll`, `raw_prefetch`, `cram_quality_priority_search_frames` | Qualified cold cap, automatic hardware scroll, timed raw prefetch, and the non-negative CRAM-risk search length. |
| `[palette]` | `algorithm` | Palette selector. |
| `[resources]` | optional `prg_ring_kib`, `vram_pool_tiles`, `dic_patterns`, `word_ram_bank_kib`, `apply_kib` | Reduced physical resource budget; see [Resource budget](#resource-budget). Played by the in-game player build only. |
| `[multipart]` | optional `parts` | Default part count (integer 1..64) for `tools/multipart.py`; CLI `--parts N` takes precedence. |
| `[analysis]` | optional `source_canvas = [width, height]` | Analysis-only source-panel canvas. |

`fit = "pad"` preserves all source pixels and adds bars. `fit = "crop"` fills
the output raster while preserving displayed aspect and may discard outer
source pixels. `resize_filter` defaults to `lanczos`; `master_denoise` defaults
to true. Deep-black palette entries (RGB333 level sum 2 or less) are lent to
colour reproduction only in segments whose own Bayer-view pixels are actually
black at 3% or more; elsewhere the quantizer treats them as nonexistent while
they stay in CRAM. `output_dither` defaults to `bayer`; set it to
`edge-attenuated-bayer` only for sources whose strong boundaries need the
local 3x3 luma-based attenuation, or to `none` for dither-free
nearest-colour rounding. The H40 pixel aspect is 32:35.

`active_tiles` is the number of tiles ever non-black after conversion. Omission
uses the full grid. A smaller value is verified against every master frame.
It affects accounting, not the profile's cold cap.

`auto_range = true` scans one combined RGB histogram over every extracted
master frame. A dominant level spike just above black (level 1..16) or just
below white (level 239..254) — carrying at least 1% of all samples and standing
well clear of the rest of its window and the first level beyond it — marks a
source whose effective black or white sits slightly off the endpoint and
therefore dithers between the lowest or highest MD levels. Both the master and
raw sequences are then rewritten through one linear LUT shared by all channels
(so hue stays stable) that stretches the detected points exactly to 0 and 255.
Sources whose histogram already touches the endpoints, or whose near-endpoint
region is a smooth ramp rather than a spike, stay unchanged. Default off.

The loader rejects unknown keys, a raster larger than the H40 320x224
aperture, unknown output-dither names, non-tile-aligned dimensions,
unsafe profile names, a
missing/non-positive/malformed cold cap, a cold cap above the resident-pool
size, an interval cold-cap spec that does not match the profile fps cadence,
a negative or non-integer CRAM-risk search length, and a `[resources]` value
outside its range, a pool smaller than the grid, or a PrgBuf ring with no
scheduled ceiling at the profile fps. GPU, segmented palettes, Near, boot
prefetch, and the four physical supplies are fixed behavior; only the
diagnostic-only environment overrides listed above can switch them off for
isolation. Their sizes follow `[resources]`.

### Independent source ranges

Optional `[source]` keys `start_frame` and `end_frame` select a half-open range
after the profile's video filters and `fps` conversion. Both must be integers
with `0 <= start_frame < end_frame`; omission selects the whole input. The
internal environment equivalents are `CBRSIM_START_FRAME`/`CBRSIM_END_FRAME`.
`duration` still bounds the original input, not the part's running time.
Filtered mono PCM is cut at `floor(frame * sample_rate / fps)` on the same
source clock, with silence padding when the original audio ends early.

`tools/multipart.py` generates these ranges and profiles from `--parts N`, or
`[multipart] parts = N` when the CLI count is omitted. One of them is required;
the count must be an integer in 1..64. The optional CLI-only `--part K` selects
one part, numbered from 1 through the resolved count; omission completes all
parts. This is orchestration configuration for the multipart entry point, and
is omitted from generated per-part profiles. Equal resolved counts reuse the
same plan and completed parts regardless of whether TOML or CLI supplied them.
The other source/quality settings are retained.
Independent parts have separate palette training, whole-movie quality budgets,
boot preloads and delivery schedules. `--build-only`, `--debug`, and
`--security-region jp|us` control assembly after all parts are complete.
`MULTIPART=1` is the internal player-module build switch; the CLI supplies its
dispatcher address and uses `PLAYER_SPECIALIZE=1`.

## Build switches

| Name | Default | Meaning |
|---|---:|---|
| `MAIN_CODEGEN` | 1 | Generate specialized bitmap handlers. Zero selects the reference bit loop. |
| `PLAYER_SPECIALIZE` | 1 | Bake generated header/profile constants into both player objects. Zero selects runtime header reads. |
| `DEBUG` | 1 in recording tools | Display the values-only HUD. Set release explicitly when required. |
| `SECURITY_REGION` | `jp` | Release region: the security code a console validates, the disc-header hardware type and region field, the Main IP entry offset, and the disc's own name. `jp` and `us` are release targets and both are NTSC; `eu` assembles for diagnostics only. `jp` keeps the unsuffixed `out/<profile>_release.iso`, another region adds `_<region>`. |

Specialized builds compare the CRC-32 header-contract signature before playback.
The identifying magic bytes are excluded from that signature. The
disc system area reserves `0x6000..0x73FF` for an at-most-5-KiB SP, which the
BIOS loads contiguously at Sub PRG `0x6000`. Boot-only 64-KiB ISO directory
scratch uses `0x67000..0x76FFF` before the timed ring or frame-0 stage owns that
range. This boot arrangement does not consume PrgBuf or change timed CD
delivery. The checked extension occupies
otherwise-unused padding after the ADPCM lookup data in HEADER.DAT; startup
copies its qualified 88-byte entry from the five-sector stage to the unused
timed-ring tail and runs its wave-RAM initializer from staged offset `+0x300`.
The routing entry executes after prebuffer from the protected stage tail when
the route is at most 8 KiB; longer-route builds copy the complete extension
before staging routing. Tables above 16 KiB load directly into the frame-0 Word bank and are mirrored
after HEADER EOF through one 2 KiB PRG scratch sector. No full-size PRG stage
is needed. That entry also initializes the ring, APPLY, and frame-0 queue state. Standard specialized DEBUG keeps
its G state and measurement inline in the resident SP. Startup shows four hexadecimal digits containing safe PrgBuf
preload KiB; a failure shows `BADx`.

## DEBUG HUD limits

[`HUD.md`](HUD.md) is the complete field and OCR reference. The configuration
relevant limits are:

| Field | Healthy meaning |
|---|---|
| S | zero CD re-seeks is ideal |
| D | zero residual stream desync |
| R | zero audio re-sync |
| L | audio lead remains within `SYNC_MIN..SYNC_MAX` |
| C | zero blocking pumps is ideal |
| M | below 2 avoids an extra VBlank spill |
| N | at most the grid cell count (the 2,048-cell 64x32 plane on a scroll frame); cadence spill is reported by the transfer-window fields |
| J | at most 45 / 30 / 25 KiB above normal PrgBuf at 15 / 24 / 30 fps |

Frame 0 is excluded from HUD values and scale maxima because it is boot work,
not timed playback.

<a id="jp"></a>

# 調整可能な設定、throttle、buffer

Sega CD Constraint-Aware Video Codec pipelineの数値設定リファレンスです。

```text
tools/sim.py -> tools/pack_stream.py -> boot/movieplay_*.s
```

共通default、hardware limit、sourceごとのTOML schemaを扱います。純粋なregister
addressと固定memory mapの詳細はsource codeと [`MOVIE.md`](MOVIE.md) に置きます。
movie固有の設定は [`profiles/`](profiles/) 以下のversion管理されたfileに置きます。

streaming geometryの正本は [`tools/av_config.py`](tools/av_config.py) だけです。
buildがplayer assembly constantとの一致を確認します。導出値を別の場所で再定義しては
いけません。

「場所」列の短縮名は次の通りです。

- **cfg**: `tools/av_config.py`
- **sim**: `tools/sim.py`
- **pack**: `tools/pack_stream.py`
- **sp**: `boot/movieplay_sp.s`、Sub CPU
- **ip**: `boot/movieplay_ip.s`、Main CPU

## 実行時の保存先

保存先は実行時の選択で、TOMLの画質設定やcache identityとは独立です。
Python scriptの**前**、または `tools/runtime.sh` の `-- COMMAND` の前に指定します。

| Option | 環境変数 | 既定値 | 用途 |
|---|---|---|---|
| `--workspace-root DIR` | `CAVC_WORKSPACE_ROOT` | checkoutの `tmp/workspace` | 管理対象sim/media成果物とresource lock。 |
| `--scratch-root DIR` | `CAVC_SCRATCH_ROOT` | `TMPDIR`、なければ `WORKSPACE/scratch` | 一時fileとdisk上の数値配列。 |
| `--array-storage memory\|disk` | `CAVC_ARRAY_STORAGE` | `memory` | RAM配列、または同じ数値を保持するfile-backed cache。 |
| — | `CAVC_WORKSPACE_MIN_FREE_GB` | 4 | 管理対象成果物の容量予約時に確保する空き容量。 |

CLI値が対応する環境変数より優先されます。`SEGACD_TMPFS_ROOT` と
`SEGACD_TMPFS_MIN_FREE_GB` は優先度の低い互換aliasです。通常のfilesystemを
受け入れるため `SEGACD_TMPFS_ALLOW_NON_TMPFS` は不要です。wrapperは子program向けに
TMPDIR/TMP/TEMPも設定します。明示した相対rootは呼び出し元のworking directoryから
解決します。build stagingとdiscの出力先はrepositoryからの相対pathを維持します。

disk modeで物理RAMを節約するにはscratchに実ディスクを指定してください。flush済みの
配列pageは回収できますが、pattern履歴、Python object、GPU割り当てはメモリを使います。
workspaceの自動削除対象は `artifacts/` 内の非使用managed entryだけです。root内の任意fileや
使用中のleaseを持つentryは削除しません。他toolと共有するscratch rootではなく、project専用の
workspaceを指定してください。数値配列は正常終了時に削除します。強制終了したjobの
`cavc-arrays-*` fileは手動での片付けが必要な場合があります。

異なるworkspaceのjobが同じGPU/CPU/emulator poolを使うときは、共通の
`SEGACD_RESOURCE_ROOT` を明示してください。別rootのlock同士は協調できません。
resource制御はPOSIX file lockを使用します。Linux専用のquota・memory probeは任意で、
storage harnessは取得できない項目を空欄にします。計測値の意味は
`harness/runtime_storage/README.md` を参照してください。

## Workstation concurrency

concurrency controlはworkstation上のscheduleだけを変え、encode decisionは変えません。
`tools/resource_tokens.py` はprocess間 `flock` tokenと
media `<stem>` ごとのexclusive lockを実装します。

| Name | default | 意味 |
|---|---:|---|
| `SEGACD_CPU_TOKENS` | affinity CPU数 - 2 | 共有CPU worker容量。 |
| `CBRSIM_WORKERS` | 使用可能なCPU token数 | 1つのheavy stageのworker数かつ正確なCPU token要求数。 |
| `SEGACD_GPU_TOKENS` | 1 | 同時GPU palette/quantizationまたはNVENC stage数。 |
| `SEGACD_EMU_TOKENS` | 2 | 同時 `run_headless.sh` emulator instance数。 |
| `SEGACD_RESOURCE_ROOT` | `WORKSPACE/resources` | lock file root。 |

simはExtract、Palette、Quantizeの間だけCPU/GPU tokenを取得します。
`render_analysis.py` とrecord preview transcodeも同じtoken poolを使います。
`akiyan/blastem` フォークはEMU token poolを使い、実行ごとに設定とセーブ先を
分離します。
`tools/parallel_run.py` はprofile間でCPU workerを分配し、stage間もsimの
workspace leaseを保持します。同じstemの2つ目のprocessは即時FAILし、managed pathや
output fileを共有しません。

## Pattern供給とquality budget

playerには4つの物理pattern供給があります。encoderにはmovie全体のquality budgetも
ありますが、これはplayer memoryではなく支出許可です。

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| `RING_SIZE` / `RING_SIZE_KB` | 420 KiB (`0x69000`) | sp / cfg | PrgBuf物理PRG-RAM ring `0x0D800..0x767FF`。直後2 KiBは3本目のSub-PRG pending destination（`WORD_PENDING3`）でring外。 |
| `RING_PHYSICAL_GUARD_KB` | 4 KiB | cfg | pump back-pressureと物理ring末尾の間隔。 |
| `BACKPRESSURE_KB` | 416 KiB | cfg / sp | このoccupancyでpayload drainを止める。 |
| `RING_DELIVERY_GUARD_KB` | 2 KiB | cfg | back-pressureより1 sector手前の観測境界。encoder Supplyではない。 |
| `scheduled_delivery_cap_kb(fps)` | 15 / 24 / 30 fpsで374 / 389 / 394 KiB | cfg / sim / pack | schedule上のhard occupancy上限。live jitterを未使用で残すため通常PrgBuf上限と同じ。 |
| `cadence_jitter_reserve_kb(fps)` | 15 / 24 / 30 fpsで40 / 25 / 20 KiB | cfg | 通常上限の導出に使う `ceil(20 * 30 / fps)` reserve。 |
| `ring_jitter_headroom_kb(fps)` | 15 / 24 / 30 fpsで40 / 25 / 20 KiB | cfg | scheduled上限から414 KiB観測境界までのruntime専用到着headroom。 |
| `prg_buf_cap_kb(fps)` | 15 / 24 / 30 fpsで374 / 389 / 394 KiB | cfg / sim / pack / sp | 通常PrgBuf、PREBUFFER、scheduled Supply上限。414 KiBからcadence reserveを引く。 |
| `quality_budget_kb(fps)` | `prg_buf_cap_kb` と同じ | cfg / sim | offlineのmovie全体quality accounting容量。物理meterはない。 |
| `WordBuf0` | buildから導出 | sp / ip / sim / pack | 偶数frame physical bankのboot preload sequence。開始位置はそのparityの正確な`32*Prg + 22*run` `O_LOADS v2`ピーク直後。 |
| `WordBuf1` | buildから導出 | sp / ip / sim / pack | 奇数frame bankの異なるboot preload sequence。開始位置は独立計算したそのparityピーク直後。 |
| `DicBuf` | 512 patterns、16 KiB | ip / sim / pack | 9-bit index（最上位bitはrun source field）で再利用するpersistent Main-RAM dictionary。 |
| routing table | 各Word-RAM bankに `ceil(frames / 2048) * 2 KiB` | sp / pack | frame当たり1 byte、sector丸め、最大83,520 frame、bank当たり最大82 KiB。65,535 frame超ではWordBufを無効化。 |
| `APPLY_SIZE` | 34 KiB (`0x8800`) | sp | control blockのcircular queue。 |
| frame-0 pattern stage | 36 KiB | sp | boot専用PRG領域 `0x72000..0x7B000`。 |
| boot VRAM sidecar stage | 24 KiB | cfg / pack / sp / ip | bank `+0x0000..+0x6000` のtemporary Word-RAM image。Mainが消費した後にframe 0が同じrangeを再利用する。 |

`PrgBuf` が公開名で、`RING_*` はcircular実装を示します。`WordBuf0` と
`WordBuf1` は異なるsequenceで、duplicate cacheではありません。`DicBuf` entryは
再利用できます。解析上の短縮名はPrg、Wr0、Wr1、Dicです。

`Buf` は保存済みquality allowanceまたはboot-preload creditで正確なcold loadを
賄うencoder categoryです。物理bufferではありません。

### Resource budget

上の値はstandalone playerのmapです。profileの省略可能な`[resources]` tableは、
1回のencodeが使える物理供給を減らします。たとえば、gameが貸せるmemoryの中で
movieを再生する計画に使います。省略したkeyはstandaloneの値のままで、defaultを
書き並べただけのprofileは実効設定もcompleted-sim identityも変わりません。

| Key | Default | 範囲 | 効果 |
|---|---:|---|---|
| `prg_ring_kib` | 420 | 偶数、6 KiBのguardより大きく420以下 | 物理`PrgBuf` ring。guardとfps比例のjitter reserveは変えない。back-pressureはその4 KiB下、観測境界はさらに2 KiB下で、scheduled/normal ceilingは`prg_ring_kib - 6 - ceil(20 * 30 / fps)` KiB。正の値でなければならない（224 KiB、15 fpsなら178 KiB）。 |
| `vram_pool_tiles` | 1,743 | 12-tileのfinal-VBlank tailより大きく、grid cell数以上、1,743以下 | tile 1から連続するresident pool。final-VBlank tailはその最後の12 slot。cold capはこれを超えられない。 |
| `dic_patterns` | 512 | 0..512 | `DicBuf` dictionaryの大きさ。0でDicBufを使わない。 |
| `word_ram_bank_kib` | 128 | 偶数、2..128 | 各1M Word-RAM bankで使える上端部分。routingはbank末尾のままで、固定tail（`SECT-STG`、`CTRL-SCR`、`DBG-HDR`）が続き、`O_LOADS`予約とWordBufはoffset 0ではなくbudgetの底から始まる。routing tableと固定tailが収まらなければならない。 |
| `apply_kib` | 34 | 12..34 | `APPLY` control queue。control prefetchは予定上のpeakをその2 sector下に保ち、packはmodel上のpeakがそれを超えるstreamを拒否する。 |

128 KiB未満では、full-gridのframe-0 `O_LOADS`（320x224で約35 KiB）が固定tailと
並んで入りません。そのときencoderは、非計時のboot処理であるframe 0を、even bankの
timed予約を通る連続したboot handoffとして扱います。even予約はtimed frameだけを
覆い、simはframe-0のbyte数とhandoff回数の上限見積もりを報告します。そのhandoffは
in-game playerが行います（PLAYER.md、In-game player）。

`tools/encode_config.py`は変更された値だけを`CBRSIM_RESOURCE_*`へ書き、
`tools/av_config.py`がcapacityの導出前にそれを組み込みます。sim、analysis renderer、
`CBRSIM_*`で識別されるすべてのartifactが同じbudgetを使います。decision logは
減らしたbudgetを`config.hardware`に記録し、packはそれを`HEADER.DAT`に書きます
（MOVIE.md、Resource budget）。standaloneのdisc playerはstandalone mapしか実装して
おらず、そのheaderを拒否します。減らしたbudgetはin-game player buildが再生します。

### In-game player build

`make ingame-disc CONFIG=profiles/PROFILE.toml`はstreamをpackし、2つのin-game
moduleと、それを読み込んで呼ぶ代役のhost gameを起動する単体のtest disc
`out/PROFILE_ingame.iso` + `.cue`をbuildします（PLAYER.md、In-game player）。
`make ingame-modules`はmoduleまでで止まります。profileは、in-game playerのmapに
収まる減らした`[resources]` budgetを持たなければならず、moduleのlinkがそれを
確かめます。出力は次のとおりです。

| File | 内容 |
|---|---|
| `tmp/PROFILE/ingame/MOVIES.BIN` | Sub module。PRG-RAM `0x40000`向けにlink |
| `tmp/PROFILE/ingame/MOVIEM.BIN` | Main module。`INGAME_MAIN_BASE`向けにlink |
| `tmp/PROFILE/ingame/player_constants.inc` | in-game player定数（`tools/player_constants.py --ingame`） |

| Make変数 | Default | 効果 |
|---|---|---|
| `INGAME_MAIN_BASE` | `0x00FF9000` | Main moduleのMain-RAM link base。hostはimageをそこへ読み込む。 |
| `INGAME_MAIN_END` | `0x01000000` | Main moduleのimageと状態がこれを超えて終わるならlinkが失敗する（たとえばgameのstackの底）。 |
| `INGAME_PROFILE` | 0 | 1でMainのidle scanlineを報告する診断用Main moduleをbuildする（`harness/ingame_player`）。discは`out/PROFILE_ingame_profile.iso`。 |
| `INGAME_SUBBUS_LOAD` | 0 | `INGAME_PROFILE=1`と併用し、N で毎VBlank約N Main cycleのあいだSub busを保持する（PRG-RAMを読むmusic driverの代わり）。disc名に`_subbusN`が付く。 |
| `INGAME_HOST_LOAD` | 0 | Nでtest hostに、movie中も動き続けるmusic driverの代わりを持たせる: 毎frameのline 8からN line忙しく、続けて約400 cycle Sub busを保持するhorizontal interrupt。disc名に`_loadN`が付く。 |
| `INGAME_HOST_LOAD_TRACE` | 空 | VBlankごとに`lines`を1行持つTSV（測ったmusic interrupt）。同じ代役がline 36からそれを再生し、再生のたびに先頭へ戻る。disc名に`_trace`が付く。 |
| `INGAME_HOST_STALE_ACK` | 0 | 1でtest hostが呼び出しのたびに前もって`0xA12012`へ1を書く。`0xA12012..0xA12015`で32-bitのLBAを渡したgameが残す値。disc名に`_staleack`が付く。 |
| `PCM_GAIN` | 255 | movieの音の再生音量。255〜2040。`PCM_GAIN/255`個のRF5C164 channelが同じwave ringを同時に鳴らし、最後のchannelのenvelopeは`PCM_GAIN`を255で割った余り（余り0なら255）。1 channelの255はchipの32,767のうち15,182までで、emulatorや本体はchipをさらに小さく混ぜるため、full scaleのsourceでもFMの曲よりかなり小さい。765（3 channel）で9.5 dB大きくなる。chipは合計が32,767を超えるとclipする。765ではsourceのpeakが-2.9 dBFSを超えるとclipする。standalone playerと`make movieplay-module`にも効く。streamは変わらず、moduleだけを作り直せばよい。 |
| `INGAME_HOST_PCM` | 0 | in-gameのSub module: 1で、gameのRF5C164 channelをmovieの間も鳴らし続ける（[`PLAYER.md`](PLAYER.md)）。既定のbuildは、この指定がないときと1 byteも変わらない。 |
| `INGAME_GAP_DIAG` | 0 | `INGAME_PROFILE=1 DEBUG=1`と併用し、Sub moduleが最後のCD連番の飛びの位置をprofile logに残す。 |

`DEBUG=1`はin-game moduleのHUDに影響しません（HUDがない）。

## Palette table

通常の全segment paletteとその切替scheduleはplayer内蔵のbuild入力です: packが
split streamの隣に `paltab.bin` / `palidx.bin` を書き、Main-IP imageが両方を
incbinし、playerがentry直後にMain RAMへcopyします。PALIDX表が全切替を
`(frame, segment)` で列挙し、playerは `next_switch <= frame_no` の間advance
します。`HEADER.DAT` はpalette byteを持たず、通常のPALIDX switchは同frameの
stream payloadを消費しません。自動検出した黒fade frameだけが例外で、
timed controlが正確な128-byte CRAM imageを1個持ちます。

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| `PALTAB_MAX_SEG` | 64 | cfg / ip | 固定palette segment上限。encoderは検出rangeをここまでmergeする。 |
| PALTAB size | 8 KiB | ip | Main RAM `0xFF9940..0xFFB93F`。 |
| `PALIDX_ENTRIES` | 64（63切替+番兵） | cfg / ip | player内蔵切替表。Main RAM `0xFFB940..0xFFBA3F`。 |
| `PALTAB_STAGE_KB` | 24 KiB / 12 sectors | cfg / pack | BOOT_STAGE size（boot-VRAM sidecar record専用）。 |
| inline fade CRAM | 128 B | sim / pack / sp / ip | 選択した各fade controlが運ぶCRAM総入替。Word-RAM handoff前に`M-FCRAM`へcopyする。 |
| P0/index1 | 使用可能な最暗RGB333色 | sim / pack / ip | 不透明DEBUG HUD background。 |
| P0/index15 | 使用可能な最明RGB333色 | sim / pack / ip | DEBUG HUD text。 |

encoderは量子化前に既存色の順序だけを変えます。60色の集合は変えず、4本すべての
palette lineでtransparent index 0をzeroのままにします。

黒fade検出は固定encoder behaviorで、profile optionやsourceのtime指定を持ちません。
黒runは静止shotのfade-in側、fade-out側、または両側にあれば対象になります。色と明るさの
変化が1枚のreference imageに当てはまることに加え、tile grid上のedge位置が高い相関を
保つことも必須です。frameが黒と数えられるのは、全体の暗さに加えて、明るい証拠を持つ
tile sampleが1つも無いときだけです。黒地の薄いtitle cardは黒runの一部ではなく、
黒runに挟まれたcontentになります。cameraやobjectの動き、hard cut、単に暗いscene、
一時的な黒frameは通常経路のままです。

encoderは黒anchorで正確なindexed referenceをloadし、選択したfade frameではCRAMだけを
変えます。通常映像から始まるfade-outは、自動算出した先行windowにquality、control、cold、
Prg容量を予約します。明るいreferenceのうち既にresidentのkeyは不要なcold転送をせずその場に
維持し、新しいkeyはVRAM poolのうち表示中slotが少ない端の連続blockを優先します。block内の
全destinationがまだ表示中の場合だけ、別の安全なslotへ退避します。anchor自身に保守的な
exact-load量を仮定せず、異なるreference keyをすべて先行planへ含めます。anchor frameの正確な
Prg上限は、それ以前の物理control blockが確定して初めて決まるためです。このblockの将来destinationへ
通常の表示allocationを誘導しません。pattern transferは準備したframeを公開する最後の単一name-table
DMAより前に複数VBlankへまたがる場合があるため、prefetchは現在または直前の表示が参照するslotを
置き換えません。通常frameの選択でもencoderは直前表示の異なるpattern slotを予約し、一時的な
旧表示と新表示の和集合がresident poolへ収まる間だけ、新規またはcache-only identityを採用します。
poolが一時的に満杯なら表示updateがprefetch済みslotを回収できますが、自動算出する準備windowは
表示保護とentry回収の両方にretry容量を持ちます。catch-up scheduleがanchorまでに復元し、
間に合わないfadeは不成立として退けます。
実現可能性はdecision replay自体で証明します。準備deadlineが完了できない場合
（典型的には、fade直前まで動き続ける細部の多いshotの末尾に参照があり、可視updateが
事前搬入のpinを回収し続けるfade-out）、encoderはそのshotを通常frameへ降格し、
そのfadeを除いて再計画します。palette表は降格shotのsegment境界を無scaleの
entry paletteのまま保持し、準備が完了するfadeは一切変わりません。
1-frameの黒gapが短すぎる連続shotも同様に、前のstatic intervalを使って次のreferenceを
prefetchします。このupdate-free fade controlでもaudio、prefetch/refill、
APPLY flow、物理pattern delivery、cold-run suffixは継続します。

## Cold cap

Coldは、sourceがPrg、WordBuf、DicBufのどれでも、現在のtimed frameでVRAMへ書く
32-byte patternです。すべてのprofileが `[encoder].cold_cap` を必ず指定し、
fps由来fallbackや診断overrideは使いません。値は全フレーム共通の正のinteger 1つか、
複数間隔のdisplay cadence用のVBlank間隔別スペック文字列（例 `"2:170,3:250"`。
24 fpsは2/3 VBlank slotが交互で、frame 1がcadence要素0=2 VBlank frame）です。
スペックはそのcadenceが使う間隔をちょうど全部指定します。各フレームは自分の
display slotのcapを受け取り、layoutと予約envelopeは最大capを使います。どのcapも
resident pool（`[resources]`で減らさない限り1,743 tile）以下にします。

checked-in profileは、そのsourceでqualificationした再生上限を記録します。一時的な比較
profileも同じkeyを使うため、artifact identity、workspace handoff、sim、pack、analysisへ
1つの値がそのまま流れます。Qualification済みprofileから値を下げるのは保守的な変更
です。引き上げる場合はencoder、stream、Sub CPU、Main CPU、audio、CD pumpを含む
完全な経路で新しい全編再生qualificationが必要です。

採用scroll frame（横・縦とも）はさらに、cold/Prg上限をそのframeの認定済みcapの
`SCROLL_SINGLETON_COLD_FRACTION`（0.30、`tools/av_config.py`）にclampします。
必須の進入guard列/行を下回ることはありません。rolling planeは長寿命のworld tileを
residentに保つため共有slot poolが断片化し、scroll frameのcoldはほぼすべて単独run
として転送されます。run毎のsetup時間（実測で約30〜45マイクロ秒）は、通常capの
qualificationが前提としたblank時間予算をそのままでは超過します。

simとpackerは `tools/tile_alloc.py` を共有します。packerは固定済みallocationを再生し、
realized coldが各フレーム自身のcap内にあることを要求します。frame 0はtimed playback前に
untimed BODY armが構築するため対象外です。

## Scroll採用

`[encoder]` に `scroll = false` を指定すると、multipartの全パートを含む動画全体で
ハードウェアスクロールを無効にします。`scroll = true`（既定）は自動判定を有効にするだけで、
採用を強制したり区間を指定したりするものではありません。明示した真偽値は `CBRSIM_SCROLL`
より優先されます。キーを省略した場合は、A/B比較用に `CBRSIM_SCROLL=0` を使えます。
有効時と無効時でキャッシュが別になるため、simとpackには同じ設定を使ってください。

Encoderは持続する単一軸のcamera scrollを検出し、固定gridより実測で安くなるwindow
だけを採用してframe type 3のscroll controlを出力します（[`MOVIE.md`](MOVIE.md)参照）。
採用条件は全幅40列gridとpattern supplyで、vertical windowは全画面28行gridが
追加で必要です。Window anchorはpalette segment境界、fade frame、fade準備frameを
避けます。

| Stage | Name | Default | 意味 |
|---|---|---:|---|
| detection（`tools/scroll_frames.py`） | `max_shift` / `block_size` / `sample_stride` | 24 / 16 / 4 | frame pairごとのblock投票motion探索範囲とsampling。 |
| detection | `minimum_texture` / `minimum_blocks` | 10.0 / 20 | block適格性: 十分なtextureと投票block数。 |
| detection | `minimum_support` / `minimum_gain` | 0.32 / 1.35 | 勝者shiftはこの得票率を持ち、zero shiftをこの倍率で上回ること。 |
| detection | `maximum_residual` / `cut_zero_residual` / `cut_best_residual` | 34.0 / 58.0 / 42.0 | residual上限。cut対はmotionではなくscene cutと判定。 |
| grouping | `minimum_transitions` / `maximum_gap` / `delta_tolerance` / `minimum_displacement` | 8 / 2 / 1 / 16 | 一貫したframe deltaからのsegment組み立て。 |
| validation | `maximum_error` / `minimum_support` / `max_shift` | 1 / 0.60 / 48 | 2-frame推定が隣接displacement和と一致すること。 |
| adoption measurement | `tile_rmse_threshold` | 8.0 | このRMSEを超える8x8 tileはscroll下でも更新が必要。 |
| window gate（`tools/scroll_plan.py`） | `minimum_movements` / `minimum_gain` / `minimum_beneficial_fraction` | 16 / 2.0 / 0.80 | windowは十分動き、十分更新を節約し、大半のframeが得をすること。 |
| window gate | `minimum_support` / `maximum_overlap_rmse_p95` | 0.85 / 28.0 | 品質gate: 高いdetector supportと有界のoverlap誤差。 |
| rolling plane | `PLANE_COLUMNS` x `PLANE_ROWS` | 64 x 32 | 物理plane。2,048 cell（`SCROLL_PLANE_CELLS`）。 |

各windowのworld-mosaic guard辺は、その辺がsource viewportへ完全に入る最初の
window frameから量子化します。これによりguardのpattern keyはruntimeのplane状態や
reveal位相に依存しません。Decideは各scroll frameのguard辺cold・WordBuf・Prg供給を
予約し、Cold capの節で述べた単独run前提のcold/Prg clampを適用します。
WordBufの辺予約は最初のscroll controlと、それ以降にworld上の辺が切り替わるframeへ
割り当てます。通常frameであるanchorにもgeometry状態はありますが、画面外のguardは
準備しません。直前のscroll controlだけが同じ辺を準備済みとして引き継げます。
タイル境界の途中では両端のタイルが見えます。入ってくる辺は全体が見えるまでguardとし、
再び画面に入るときは同じパターンでも名前テーブルを更新します。最初の移動で1タイル以上、
または以後の1回の移動で2タイル以上が完全に入る区間は、通常のgridで処理します。

## Audio

On-disc CAVC layoutのaudioはcheckpointed 22.05 kHz mono IMA ADPCMだけです。Subが各chunkを
RF5C164 sign-magnitude sampleへdecodeし、wave-RAM ringへ書きます。

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| decoded `AUDIO_BYTES` | 15 / 24 / 30 fpsで通常1472 / 920 / 736 | cfg / pack / sp | 実効playback frameごとの偶数decoded sample数。 |
| control audio size | `4 + AUDIO_BYTES / 2` | pack / sp | predictor、step index、reserved byte、packed IMA code。 |
| `audio_fd` | header offset 56 | cfg / pack / sp | chunk sizeとplayback cadenceから導出するRF5C164 frequency delta。 |
| 長尺PCM clock | specialized、16,384 frame超 | cfg / sp | 物理NTSCのcrystal/scan clockを使い、16-bit phase accumulatorで隣接FD値を選ぶ。headerとaudio byteの追加はない。再開時にphaseをresetし、短編は固定FDを維持する。 |
| ADPCM table image | 5 sectors内の8,800 B | pack / sp | 変更しないlookup byteをSub PRGへ1回copyする。next-indexは`0x07400`、output LUTは`0x09600`、signed deltaは`0x0C000`。Word-RAM copyはない。 |
| PCM work buffer | Sub PRG `0x08000..0x085FF`の1,536 B | sp | 再構築chunk。対応するWord-RAM予約はない。 |
| Sub preload extension | Sub PRG `0x7D260`へstageする1,108 B | make / pack / sp | 既存5-sector padding内のposition-fixed boot table install・PCM initialization・routing preparation・queue initialization。Qualified済み先頭88 Bは`0x76800`、PCM入口は`0x7D560`で実行する。routingが8 KiB以下ならprebuffer後に第2入口を`0x7D2B8`でそのまま実行し、長いroutingのbuildはextension全体をcopyして`0x76858`を使う。assemble前にsize/address/hashとoverlapを検査する。 |
| `SYNC_LEAD` | `0x3000`、12,288 B | sp | 初期write-ahead lead。 |
| startup prefetch request | 30 frames | cfg / pack / sp | wave-RAM容量とchunk sizeでclampするdecoded PCM prefix。 |
| `SYNC_MIN` | `0` | sp | 許容lead下限。 |
| `SYNC_MAX` | `0x6800`、26,624 B | sp | 許容lead上限。超えるとre-sync。 |
| `WAVE_RING_END` | `0x8000`、32 KiB | sp | wave-RAM ring size。 |

20 fps以下では長いADPCM decode loopが最大512 packed byteごとにCDCをpollします。
24〜30 fpsのspecialized pathはこのcounterとcallを省きます。

## CD pump

startupはstatic HEADERからPREBUFFERまでを読み、有限でuntimedなBODY armを読んで
frame 0を展開し、timed readerを停止したままMainへ渡します。Mainがframe 0を表示した
後、元の `CMD_STREAM` をclearするedgeでframe 1を起点とするtimed BODYの連続readを
開始します。最初の `ROM_READN` latency中はPCMを停止し、最初のframe-1 control sectorで
PCMを開始し、そのphysical slotが完了するまでMainを待たせます。これによりCD起動待ちは
audio clockへ入らず、通常のframe-0-to-frame-1 slot/VBlank位相を維持します。Timed
BODYは毎秒75 sectorを届けるため、Subはtimed frame展開中とidle中の両方でready
sectorをdrainします。

back-pressureは次sectorの行き先で決まります。

- controlはAPPLY空きを確認する
- payloadはPrgBuf空きを確認する
- padはどちらも確認しない

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| low-rate pump interval | 64 entriesまたは4 run descriptorsごと | sp | 20 fps以下の展開中CDC service。 |
| high-rate pump interval | non-empty descriptor frame末尾に1回 | sp | specialized 24〜30 fps path。 |
| `CMD_SWAP` priority | opportunistic pumpよりhandshake優先 | sp | pending display handoffを将来data workより先に処理する。 |
| payload full threshold | 416 KiB | sp | payload drainだけを止める。 |
| APPLY full threshold | 30 KiB | sp | control drainだけを止める。 |
| `FRAME_SECTORS` | 有効5 sectors | pack / sp | 1 routing byteが表すcontrol + payload上限。 |
| `HEADER_SECTORS` | metadata 1 sector | pack / sp | BOOT_STAGEなどのboot領域より前にある固定header sector。 |
| boot-stage read境界 | metadata + BOOT_STAGE + DicBufの直後 | sp | Main handoff前に停止し、正確な最初の未読sectorから `HEADER.DAT` を再開する。 |
| BODY arm境界 | audio preload + frame-0 control + frame-0 patterns | pack / sp | このuntimed prefixだけを読み、frame-0展開前に停止する。連続timed suffixはframe 0表示後にだけ開始する。 |
| Word-RAM swap completion | DMNA bit 1 | sp | 1M bank switch完了までhardware busy flagをpollする。 |

`FEATURE_VBLANK_CADENCE` はheader cadenceを正式なものにします。1-step scheduleでは
MainがN VBlankごとに表示し、Subが対応する`1001*N/800`の約分sector accumulatorを
使います。

- N=2: 400 frame当たり2-sector slotが199個、3-sector slotが201個
- N=4: 200 frame当たり5-sector slotが199個、6-sector slotが1個
- N=6（10 fps）とN=8（7.5 fps）、in-game player専用: frameごとに約7.5と10の
  physical sector。dataを運ぶのは最大5つで、残りはpad。standalone playerの
  pacingはN=4まで。

N=4の6個目はphysical padだけです。routing byteの有効data上限は5 sectorのままです。
24 fpsではframe 1を2 VBlank後に表示して`(2, 3)`を反復し、Subも同じ位相の
`2002/800`と`3003/800` CD stepを使います。2 frame平均は24000/1001 fpsです。
正式なcadenceを持たないrateはdelivery-paced `75 / fps_int` accumulatorを使います。

Mainはworkがtargetを1回外しても24 fps displayの位相を維持します。VBlank単位の遅れを
recovery debtにし、後の名目3 VBlank stepを2へ短縮する場合だけ1単位を返済します。
2 VBlank stepを1へ短縮することはありません。Recovery中もSubの物理sector accumulator
の位相は変えません。遅れたdisplayが、短縮stepで消費するreader leadをすでに作って
いるためです。

`FEATURE_COLD_RUNS` は各controlへ1個の`n_runs` wordと、それに続く4-byte
source-aware run descriptorを追加します。SubはCDC poll位置を保ちながら
descriptorを検証し、interleaveした22-byte `O_LOADS v2` recordへ展開します。
Mainはそのrecordをin-placeでweighted VBlank budgetの残量に対してscheduleし、
DMA runを残budget境界で分割します。Streamはencoded VBlank boundaryを持ちません。
Allocator slotは物理VRAM slotで、pattern loadはslot昇順、name updateはcell順です。

## Main-CPU transfer budget

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| `VB_WORDS` | 3,200 DMA-word相当/VBlank | ip | 安全側のVBlank work budget。 |
| `VB_BUDGET_TICKS` | 76 stopwatch tick | ip | Physical blank budgetの保存済み起点から残り時間を安全側に判定する。残word reserveも必要。 |
| `ACTIVE_PREFIX_WORDS` | 各active期間で最大672 charged word | ip | 各EAT/LATはline 0..207で開始し、残active lineごとに6 unitを使う。物理期間ごとに1回だけ予算を与え、VBlank budgetは増やさない。 |
| `FINAL_VBLANK_TILES` / `FINAL_PATTERN_SLOTS` | resident slot 12個 | allocator / ip | 最終VBlank専用のVRAM末尾領域。frameごとのcold admissionは`min(12, floor((3200 - display reserve) / 112))`。後段のsource分割に備えてpatternごとに転送16＋開始処理96 unitを予約する。warm参照は維持し、動画のcold capは変更しない。 |
| `CPU_VDP_WORD_COST` | 4 DMA-word相当/word | ip | DMA先頭word補修とCRAMを含む、CPUがVDP dataへ書く各wordのcharge。 |
| runtime transfer windows | cadence N | ip | fixed cadenceの最大N VBlank。N=4の5本目、N=2の3本目はwarningとして報告する。 |
| `MAIN_CODEGEN_BASE..LIMIT` | 17.25 KiB、`0xFF2200..0xFF66FF` | ip | 生成するMain-CPU bitmap handler。検査する生成終端は`0xFF4B00`。 |
| movie name-table DMA | `(rows - 1) * 64 + cols` word/frame | ip / analysis | `0xE000`の単一tableへ送る、静的にtrimした1本の64-pitch band。 |
| scroll-frame name-table DMA | horizontalは`rows * 64` word、verticalは`32 * 64` = 2,048 word。加えてHScroll/VScroll対をCPU word costで送る | ip / analysis | scroll buildはtrim済みgrid bandの代わりに64列rolling plane band全体を送る。 |
| DEBUG HUD DMA | 52 word/frame | ip / analysis | screen columnごとのWindow-row word（40）と、spill digitごとの4-word sprite record（3）。 |
| `O_LOADS v2` records | grid cell数以下。scroll frameは代わりに2,048 cellの64x32 planeが上限。正確なparityピークはPSUP | sp / ip / sim / pack | Subが構築しMainがin-placeで消費するsource-aware physical transfer計画。 |
| run record size | 22 bytes | sp / ip | 事前変換済みVDP length/source register、command、raw destination、raw source。 |

全pattern runがDMAを使います。Word-RAM DMAは必須のCPU first-word repairを
行います。Current残budget境界を越えるrunはそこで分割し、次のfresh VBlank headから
続きを行います。Prg/WordBuf/DicBufのsource境界もrunを分けます。CompactなWordBuf
descriptorはpack前にparity ring末尾でも分割するため、追加control bytes、
`O_LOADS v2` record、first-word repairをplayback前にすべてchargeします。各parityの
Word-RAM予約はencode全体の正確なrecordとinline Prgピークから決めるため、独立した
Main-RAM record上限はありません。

すべてのgeneric / specialized playerはcadence-final VBlankでmovie tableを
publishし、frame cadenceによってこのworkloadは変わりません。40x19 gridはmovie
wordを1,192、full-height 40x28 gridは1,768転送します。DEBUGは
続けてWindow rowとspill spriteを別DMAします。これらの物理wordはR2V解析値と
final-VBlank reserveに含まれます。Release buildはHUD wordを省きます。

## 物理delivery allowance

| Name | 値 | 場所 | 意味 |
|---|---:|---|---|
| `CD_BYTES_PER_SECOND` | 153,600 B/s | cfg / sim / pack | SEGA-CD 1x上限。 |
| `SECTOR` | 2,048 B | cfg / pack | Mode-1 sector 1個。 |
| `PAT` | 32 B | pack | 8x8 4bpp pattern 1個。 |
| `PAT_PER_SEC` | 64 | pack | sector当たりpattern数。 |
| BODY gross supply | 正確なcadence sector数 × 2,048 | sim / pack | 物理slot allowance。frame 0にはない。 |
| fixed BODY control | header + update container + audio | sim / pack | optional image decisionより先に予約する。 |
| provisional run reserve | tentative cold choice当たり4 byte | sim | allocation判明後に正確なrun byteで置き換える。 |

各frameがoptional image workを決める前に、shared-sector plannerは直前frameまでの正確な
累積control sizeを知っています。controlとPrg payloadを独立に物理sectorへ丸め、全CRAM
switchとrun descriptorを予約し、current frameのPrg ceilingとcontrol-byte ceilingを
計算します。
最大control予約だけでも有限routeのdeadlineに収まらない場合、plannerはsector境界で
その予約を減らしてからpattern容量を計算します。成立しないcontrol見積りを理由に、
成立するPrg転送まで禁止しません。返される両上限には同じprefixと有限bufferの検査を
適用します。

prefix ledgerと正確なdelivery scheduleは、15/24/30 fpsで通常PrgBuf容量
374/389/394 KiBを使います。414 KiB観測境界までの40/25/20 KiBはruntime専用の
sector到着headroomで、encoder Supplyではありません。各BODY prefixはこの容量の下で、
有効5-sector routeと、その時点までにfpsから導出した累積CD-1x時間の両方へ収まる必要が
あります。有限PrgBufを含む正確なrouteは `rate_lead_peak` をzeroに保ち、後のpadで
経過済み表示遅延を返済することは認めません。simは画像決定前に制約を適用してproofを
固定し、packerがscheduleの完全一致を要求します。

`buffer_remaining.npz` schema 8は次を保存します。

- Prg/Wr0/Wr1/Dicの残量、容量、frame別load
- movie全体quality-budget trace
- 物理BODYの有効payload、有効control、pad、総byte
- complete-exactとprotected Miss-riskのdemand/reserve trace
- 固定済みphysical scheduleとevaluation boundary

各BODY slotで有効payload + 有効control + padがphysical byteと一致しなければなりません。
解析Bandは有効payloadとcontrolをそのslotの物理read時間で割ります。planning flowは
[`BUEFFERING.md`](BUEFFERING.md) を参照してください。

## Encoder quality control

simは各cellをRaw、Same、Near、Flbk、Buf、Scrl、Missに分類します。RawとBufはfundingを示し、
Scrlはactiveなscroll windowが運ぶ未供給wantを示し、
Prg/Wr0/Wr1/Dicは物理sourceを示します。

| Name | Default | 意味 |
|---|---:|---|
| resident VRAM pool | 1,743 tiles | tile 1〜1,743。固定HUD font `0xDA00`の直前までで、単一movie name tableは`0xE000`から。`[resources].vram_pool_tiles`で減らせる。 |
| HUD font | tile 1,744（`0xDA00`）から16 tiles | DEBUGとrelease startupで共有。 |
| `CBRSIM_RESIDENT_K` / `RESIDENT_BW` | 24 / 24 | candidate search深さとrendered mean-colour bucket幅。 |
| `CBRSIM_NEAR_YM` / `_YP` / `_C` | 10 / 28 / 24 | Nearのmean/max luma、mean chroma境界。 |
| `CBRSIM_FLBK_IMPROVE_ONLY` / `_MIN_IMPROVE` | 1 / 0 | 表示tileを改善するときだけFlbkを採用。 |
| `CBRSIM_TFLBK_YM` / `_YP` / `_C` | 120 / 252 / 200 | 緩いFlbk match境界。 |
| `CBRSIM_DETAIL_ALPHA` | 0.0 | detail追加priority。zeroで無効。 |
| `AGING_ALPHA` / `WAIT_CAP` | 0.6 / 10 | distance-weighted waiting pressure、最大7倍。 |
| `CBRSIM_AGING_DIST_REF` / `_STEP_CAP` | 24 / 2.0 | error基準とframeごとのpressure増加上限。 |
| `CBRSIM_GHOST_ESCALATE_SEC` | 0.2 s | 連続近似をMiss severityへ上げるまでの時間。 |
| `video.output_dither` | `bayer` | profile option。`bayer` は画面位置固定の標準8x8 patternを使います。`edge-attenuated-bayer` は強い境界の影響をresize後のfringeへ1px広げ、なだらかな階調ではpatternを保ちながら、3x3近傍の輝度差が32から96へ強くなる間にディザ量を最も近い色への丸めまで連続的に絞ります。`none` はディザを完全に無効化し、全画素を最も近いRGB333レベルへ丸めます。 |
| segmented palettes | on | 固定encoder behavior。 |
| Near reuse | on | 固定encoder behavior。 |
| boot VRAM prefetch | on | 固定encoder behavior。診断時のみ`CBRSIM_BOOT_VRAM_PREFETCH=0`で無効化。 |
| timed `raw_prefetch` | on | optional `[encoder]` setting。`raw_prefetch = false`で無効化。 |
| `encoder.cram_quality_priority_search_frames` | 4 | 各CRAM switchから調べるframe数。positive riskが最大の1 frameだけを選び、予測protected-demand不足分だけreserveを減らします。0で無効です。 |

allocatorはfree/Same/Near結果を確定し、全deferred cellの2-byte name entryを予約しながら
cold exact loadを選び、残りを改善するFlbk residentで埋めます。

### 診断用environment override

これらはworkstationでの分離・比較用knobで、profile inputではありません。
qualified encodeでは未設定にしてください。

| Env | Default | 意味 |
|---|---:|---|
| `CBRSIM_SCROLL` | 1 | `[encoder].scroll` を省略した場合に限り、`0` でハードウェアスクロールを無効化。 |
| `CBRSIM_BOOT_VRAM_PREFETCH` | 1 | `0`でboot VRAM prefetchを診断用に無効化。 |
| `CBRSIM_RAW_PREFETCH` | 1 | profile key `[encoder].raw_prefetch` のenv mirror。 |
| `CBRSIM_GPU` | 1 | `0`/`off`/`false`/`no`でCPU quantization pathを強制。 |
| `CBRSIM_ALLOC_TRACE` / `_DUMP` | unset | frameごとのallocator digestをtrace fileへ追記。`_DUMP=N`で全状態をdump。 |
| `CBRSIM_CENTERTIE` | 1 | 同点時に画面中央に近いcellを優先。 |
| `CBRSIM_MIDFAR` | 1 | Near/Flbk探索を1つのbest-match VRAM探索へ統合。 |
| `CBRSIM_NEAR_ACCURATE_ONLY` | 1 | 正確なNear候補だけを残す。 |
| `CBRSIM_UPGRADE` | 1 | `0`で比較用にRaw/Buf格上げパスを無効化。 |
| `CBRSIM_L3` / `CBRSIM_PRG_PRELOAD` | 0 / unset | legacy実験: PRG-RAM victim-cache tile数と静的PRG preload set。 |
| `CBRSIM_SEG_GAP` / `_MIN` / `_DARK` / `_UNIFORM` / `_UNIFORM_TOL` / `_UNIFORM_NEAR` | 24 / 2 / 0.90 / 0.88 / 24 / 8 | palette segment検出しきい値。 |
| `CBRSIM_EDGE_WEIGHT` / `CBRSIM_PAL_SAT` | 3.0 / 0 | palette学習のedge重みと知覚saturation重み。 |

### Palette control

| Name | Default | 意味 |
|---|---:|---|
| `palette.algorithm` | `stl4` | segmented four-line Tile-Lloyd selector。`mosaic-gm` も選択可能。 |
| `PALETTE_MAP_WEIGHT` | 1.0 | 1つのRGB333 source colourをline間で別mappingするcost。 |
| `PALETTE_SEAM_WEIGHT` | 8.0 | 8x8境界に量子化不連続を作るcost。 |
| `PALETTE_SEAM_ITERATIONS` | 2 | deterministic checkerboard assignment pass数。 |
| palette sample counts | 120, 240, 480 | movie全体training候補。 |
| palette validation count | 120 | 独立validation sample。 |
| segment train / validation | 240 / 60 frames | local segment sample上限。 |
| segment gain | 0.005 relative / 0.002 per pixel | local segment palette採用の最小改善量。 |
| `CBRSIM_PAL_GROW_REL` / `_ABS` / `_MIN_USAGE` | 0.005 / 0.002 / 0.002 | MOSAIC-GM line growth境界。 |
| `CBRSIM_PAL_CORE_SIZES` | 4, 6, 8, 10, 12, 14 | MOSAIC-GMが試すshared-colour数。 |

`CBRSIM_LOOP_PROFILE=1` はdecision loop timingとcandidate search数を報告し、decisionは
変えません。previewとcategory PNG生成は必須sim pathではなく
`tools/render_analysis.py` で実行します。

## Quality planning

palette選択後、encoderは正確なtargetをshared allocatorでdry-runします。2つの将来
demand traceを作ります。

- **complete exact**: 全exact changed cellとcold pattern
- **protected Miss-risk**: Near境界外でFlbkまたはMissになり得るchange

CRAM segment switchは、先行するoptional updateがquality allowanceを使う前に、両trace
へfull name-table refreshを予約します。plannerは再利用可能なDicBuf entryを選び、
exact cold demandと暫定payload供給の累積から最初のPrgBuf pressure frameを予測し、その
frame以降のsuffix内だけをparity制約付きでwater-fillして有限WordBuf creditを割り当て、
後ろ向きreserve curveを計算します。このpressure予測は軽量で、one-pass physical sector
plannerが最終proofのままです。Optional Raw/Buf upgradeはcomplete-exact demand、通常
exact workはMiss-risk demandを保護します。

各CRAM switchについて、encoderはswitch frameから設定frame数を調べ、positiveな
protected-demand不足が最大の1 frameだけを選びます。選択frameのreserve targetから
その不足分だけを引きます。残りの将来reserveと、物理sector、cold、PrgBuf、jitterの
全limitは変えません。

最終reserveはzeroなので、軽い末尾では保存済みallowanceが自然に解放されます。Strict
reserveが継続してzeroになる最初のsuffixは、余るfresh allowanceをterminal-drain
creditとして公開します。前のRaw/Buf格上げはこのcreditを借りられますが、creditは最終
frameでzeroになり、signed quality balanceもnon-negativeへ戻る必要があります。全容量を
超えるdemandは通常のpriority、approximation、carry、Miss ruleで処理します。物理Prg
scheduleは `tools/physical_budget.py` が構築し、`tools/stream_schedule.py` が具体化します。

## SourceごとのTOML profile

sourceごとに `schema_version = 5` のfileを1つ使います。

```sh
tools/python.sh tools/sim.py profiles/<profile>.toml
tools/python.sh tools/render_analysis.py profiles/<profile>.toml
make disc CONFIG=profiles/<profile>.toml DEBUG=1
```

`sim.py` はprofileを1回解決し、effective settingとTOML SHA-256を `decisions.pkl` に
保存します。`pack_stream.py` はその固定済みconfigurationを使い、指定TOMLのhash一致を
確認します。エミュレータ移行時の再生ラベルとタイトルの表記は、移行前のTOML hashでも
照合できます。エンコード設定を変えた場合は新しいsim runが必要です。

TOML filenameがartifact identityです。

```text
out/<profile>/HEADER.DAT
out/<profile>/BODY.DAT
out/<profile>.iso
out/<profile>.cue
tmp/<profile>/
```

| TOML table | Keys | 意味 |
|---|---|---|
| `[source]` | `path`, `fps`, `duration`, optional `sar`, `audio_filter` | inputとnative timing。`sar` はsource metadataを補正する。`audio_filter` はmono 22.05kHz変換前のsource audioへ適用するffmpeg `-af` chain（例: 音圧の低いmasterを持ち上げる `loudnorm=I=-8:TP=-1:LRA=7`）。省略時は無加工で抽出する。audio streamの無いsourceは`duration`分のdigital silenceをencodeし、streamは各frameのADPCM chunkを従来どおり運ぶ。 |
| `[source.preprocess.endpoint_snap]` | `black_max`, `white_min` | geometry変換前のoptional RGB888 endpoint snapping。 |
| `[source.preprocess]` | optional `auto_range` | 展開後に動画全編で判定する黒/白dynamic-range自動拡張。 |
| `[video]` | `width`, `height`, `fit`, optional `active_tiles`, `resize_filter`, `master_denoise`, `output_dither`, `master_filter`, `raw_filter` | Sega rasterとaspect-aware preprocessing。 |
| `[output]` | `directory`, `emit_decisions`, optional `reuse` | human-readableなsim要求identity、decision-log output、decoded-input reuse。sim byteはdeterministicなworkspace実体pathを直接使う。 |
| `[encoder]` | 必須`cold_cap`、optional `scroll`、`raw_prefetch`、`cram_quality_priority_search_frames` | 認定済みcold cap、ハードウェアスクロールの自動判定、timed raw prefetch、非負のCRAM-risk search長。 |
| `[palette]` | `algorithm` | palette selector。 |
| `[resources]` | optional `prg_ring_kib`、`vram_pool_tiles`、`dic_patterns`、`word_ram_bank_kib`、`apply_kib` | 減らした物理resource budget。[Resource budget](#resource-budget-1)を参照。in-game player buildだけが再生する。 |
| `[multipart]` | optional `parts` | `tools/multipart.py`の分割数の既定値（1..64の整数）。CLIの`--parts N`を優先する。 |
| `[analysis]` | optional `source_canvas = [width, height]` | 解析専用Source panel canvas。 |

`fit = "pad"` は全source pixelを保持し、barを追加します。`fit = "crop"` は表示aspectを
保ってoutput rasterを埋めるため、source外周を捨てる場合があります。
`resize_filter` defaultは `lanczos`、`master_denoise` defaultはtrueです。
深い黒のpalette entry (RGB333 level和が2以下)は、そのsegment自身のBayer視点の
画素が3%以上実際に黒であるsegmentでのみ色再現に使われます。それ以外の
segmentでは、CRAMに残したまま量子化の候補から外れます。
`output_dither` defaultは `bayer` です。強い境界で局所3x3輝度差による減衰が必要な
sourceだけ `edge-attenuated-bayer` を、ディザ無しの最近色丸めには `none` を
指定します。H40 pixel aspectは32:35です。

`active_tiles` は変換後に一度でもnon-blackになるtile数です。省略時はfull gridを使い、
小さい値は全master frameに対して検証します。accountingには影響しますがprofileの
cold capには影響しません。

`auto_range = true` は展開済み全master frameの結合RGB histogramを1本走査します。
黒のすぐ上(level 1..16)または白のすぐ下(level 239..254)にある支配的なlevel spike
(全sampleの1%以上を占め、window内の他levelとwindow直外のlevelを明確に上回るもの)
は、事実上の黒/白が端から少しずれていて最下位/最上位MD level間でditherになる
sourceを示します。検出時はmasterとrawの両sequenceを全channel共通の線形LUTで
書き換え、検出pointをちょうど0と255まで引き伸ばします(共通LUTなので色相は
変わりません)。histogramが既に端へ達しているsourceや、端付近がspikeではなく
滑らかな勾配のsourceは変更しません。defaultはoffです。

loaderは未知key、H40 320x224 apertureを超えるraster、未知のoutput-dither名、
tile境界に揃わないdimension、
安全でないprofile名、未指定・非positive・不正形式のcold cap、resident-pool sizeを
超えるcold cap、profileのfps cadenceと一致しない間隔別cold capスペック、
負または非integerのCRAM-risk search長、範囲外の`[resources]`値、gridより小さいpool、
profileのfpsでscheduled ceilingが残らないPrgBuf ringを拒否します。GPU、
segmented palette、Near、boot prefetch、4つの物理供給は固定behaviorです。
上に挙げた診断専用environment overrideだけが分離用にこれらを無効化できます。
その大きさは`[resources]`に従います。

### 独立したsource範囲

`[source]`の省略可能な`start_frame`と`end_frame`は、profileのvideo filterと`fps`
変換を適用した後の半開区間を指定します。両方とも整数で、
`0 <= start_frame < end_frame`が必要です。省略時は入力全体を使います。
内部の対応環境変数は`CBRSIM_START_FRAME`/`CBRSIM_END_FRAME`です。
`duration`はpartの再生時間ではなく、元の入力を読む時間の上限です。
filter適用後のmono PCMを同じsource clockの`floor(frame * sample_rate / fps)`で
切り出し、元音声が先に終わる場合は無音で埋めます。

`tools/multipart.py`は`--parts N`から、CLIで分割数を省略した場合は
`[multipart] parts = N`から範囲とprofileを生成します。どちらかで1..64の整数を
指定する必要があります。CLI専用の`--part K`で、解決した分割数の範囲内の1始まりの
part番号を選びます。省略時は全partを完成させます。この設定はmultipartの実行入口で
使い、生成する各partのprofileには含めません。解決した分割数が同じなら、TOMLとCLIの
どちらで指定しても同じ計画と完成済みpartを再利用します。
それ以外のsource/画質設定は維持します。各partのpalette学習、
whole-movie quality budget、boot preload、配送スケジュールは独立します。
`--build-only`、`--debug`、`--security-region jp|us`で全part完成後の組み立てを制御します。
`MULTIPART=1`は内部のplayer moduleビルド用switchです。CLIがdispatcherの戻り先を
渡し、`PLAYER_SPECIALIZE=1`でビルドします。

## Build switch

| Name | Default | 意味 |
|---|---:|---|
| `MAIN_CODEGEN` | 1 | specialized bitmap handlerを生成する。zeroはreference bit loop。 |
| `PLAYER_SPECIALIZE` | 1 | 生成済みheader/profile constantを両player objectへ埋め込む。zeroはruntime header read。 |
| `DEBUG` | recording toolでは1 | values-only HUDを表示する。必要なときだけreleaseを明示する。 |
| `SECURITY_REGION` | `jp` | Release region。本体が検証するsecurity code、disc headerのhardware typeとregion field、Main IPのentry offset、discの名前を決める。`jp` と `us` がrelease対象でどちらもNTSC。`eu` は診断用にassembleできるだけ。`jp` はsuffix無しの `out/<profile>_release.iso` を使い、他のregionは `_<region>` を付ける。 |

specialized buildはplayback前にCRC-32 header contract signatureを比較します。
識別用magic byteはsignatureの対象外です。Resident Subの
disc system areaは`0x6000..0x73FF`を最大5 KiBのSP用に予約し、BIOSがSub PRG
`0x6000`へ連続loadします。Boot専用64 KiB ISO directory scratchは、timed ringや
frame-0 stageがそのrangeを所有する前に`0x67000..0x76FFF`を使います。このboot配置は
PrgBufを消費せず、timed CD deliveryも変えません。検査済みextensionはHEADER.DAT内の
ADPCM lookup data直後にある未使用padding
へ配置し、startupがqualified済み88-byte入口を5-sector stageから未使用timed-ring
tailへcopyし、staged offset `+0x300`からwave-RAM initializerを実行します。
routingが8 KiB以下ならrouting入口はprebuffer後に保護済みstage tailから実行し、
長いroutingのbuildはrouting stage前にextension全体をcopyします。16 KiBを超える表は
frame-0 Word bankへ直接loadし、HEADER EOF後に2 KiBのPRG scratch sectorを経由して
他方へ複写します。表全体のPRG stageは不要です。同じ入口がtimed playback前に
ring、APPLY、frame-0 queue stateを初期化します。
Standard specialized DEBUGのG stateとmeasurementはresident SP内にinlineで保持します。
startupは安全に受信済みのPrgBuf preload
KiBを4桁hexで表示し、failureは`BADx`を表示します。

## DEBUG HUD limit

fieldとOCRの完全な説明は [`HUD.md`](HUD.md) にあります。設定に関係するlimitは次の
通りです。

| Field | 健全な意味 |
|---|---|
| S | CD re-seekはzeroが理想 |
| D | residual stream desyncがzero |
| R | audio re-syncがzero |
| L | audio leadが `SYNC_MIN..SYNC_MAX` 内 |
| C | blocking pumpはzeroが理想 |
| M | 2未満ならextra VBlank spillなし |
| N | grid cell数以下（scroll frameは2,048 cellの64x32 plane）。cadence spillはtransfer-window fieldで報告 |
| J | 通常PrgBuf超過が15 / 24 / 30 fpsで45 / 30 / 25 KiB以下 |

frame 0はboot workでtimed playbackではないため、HUD valueとscale maximumから除外します。
