# In-game player captures

Diagnostics for the in-game player test disc (`make ingame-disc`,
[`PLAYER.md`](../../PLAYER.md#in-game-player)). Both read the BlastEm VDP
trace of a capture made with `tools/record_movie.sh --vdp-event-log`; neither
reimplements player assembly.

## Playback check

```sh
tools/python.sh harness/ingame_player/check_capture.py "$VDP_EVENT_LOG" \
  --header out/PROFILE/HEADER.DAT --profile profiles/PROFILE.toml \
  --json logs/STEM_check.json
```

For every play it reports one publication per frame, every displayed field
from frame 0 to the end compared with the SIM picture of the latest
publication, VDP writes outside the blank (more than 38 lines after the
movie's VBlank hook entry) or outside the movie's VRAM budget, the VBlank
gaps between publications, each frame's lateness against frame 1's
publication (count, largest, mean), and the test host's result rows drawn
after the play. With `make ingame-disc INGAME_HOST_LOAD=N` the host's third
row holds the music-driver stand-in's runs, runs that ended in the vertical
blank, preempted runs, the latest end line and the largest extra lines. It
also counts the VBlanks of each play that show the host's sprite 0 (the
digit its flag-bit-3 routine showed while its screen stayed up; `--sprites`
gives the sprite table). `PASS` needs exact pictures, no write outside the
blank or budget and no such sprite in every complete play. Add `--profile-log` for a diagnostic build, whose VSRAM
log is otherwise counted as outside the budget.

## Main idle time

```sh
make ingame-disc CONFIG=profiles/PROFILE.toml INGAME_PROFILE=1
tools/record_movie.sh --disc out/PROFILE_ingame_profile.cue --no-build \
  --seconds N --tag STEM_profile --vdp-event-log
tools/python.sh harness/ingame_player/idle_report.py "$VDP_EVENT_LOG" \
  --json logs/STEM_idle.json
```

The diagnostic Main module counts the scanlines Main spends in its playback
wait loops (active-display and VBlank lines separately) and writes them to
VSRAM at each VBlank hook entry. The report gives their distribution per
VBlank interval and per movie frame over timed playback, and the worst
intervals and frames. `INGAME_SUBBUS_LOAD=N` also holds the Sub bus for about
N Main cycles in every VBlank, to see whether a music driver's PRG-RAM reads
disturb the Sub side; check such a capture with `check_capture.py`. Built
with `DEBUG=1 INGAME_GAP_DIAG=1` as well, the log's last words carry the Sub's
most recent CD sequence gap (expected and received sector, slot and sector in
the slot) instead of its pump statistics.

`load_table.py` turns a measured music-interrupt trace (a TSV with one
`lines` row per VBlank) into the test host's load table; `make ingame-disc
INGAME_HOST_LOAD_TRACE=FILE.tsv` calls it.

Both tools find the plays by the test host's horizontal-interrupt line
setting (register 10) and the movie's plane-B write. A publication is the
write of the movie's top-left name-table entry; give `idle_report.py` the
stream's `--header` for a window smaller than 40x28.
