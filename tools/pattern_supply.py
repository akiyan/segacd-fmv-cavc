#!/usr/bin/env python3
"""Plan and materialize the four physical pattern-supply sources.

``Prg`` is the streamed PRG-RAM circular buffer.  ``Wr0`` and ``Wr1`` are
physical 1M Word-RAM banks, selected by frame parity, and ``Dic`` is a
persistent Main-RAM dictionary.  The encoder selects the DicBuf dictionary from
the whole cold trace, then assigns the finite Word-RAM credits to residual
Prg-risk bursts.  The final decision log freezes every source and dictionary
index so simulation, packing, and the player consume the same plan.
"""

from __future__ import annotations

from dataclasses import dataclass
import heapq
from typing import Sequence

import numpy as np

import cavc_routing
import av_config


PATTERN_BYTES = 32

SOURCE_PRG = 0
SOURCE_WR = 1
SOURCE_DIC = 2
SOURCE_RESERVED = 3

SOURCE_SHIFT = 11
SOURCE_MASK = 0x1800
NAME_ENTRY_MASK = 0x67FF

RUN_SOURCE_SHIFT = 14
RUN_SOURCE_MASK = 0xC000
RUN_COUNT_MASK = 0x3FFF

# v12 indexed DicBuf run descriptor, still four bytes total:
#   word0: Dic index bits 7..3 (5 bits) | zero-based VRAM slot (11 bits)
#   word1: source (2 bits) | Dic index bits 2..0 (3 bits) | count (11 bits)
# Non-Dic sources keep all index bits zero.  Dic index bit 8 lives in the
# source field: source 2 = Dic block 0 (index 0..255), source 3 = Dic block 1
# (index 256..511).  A Dic run therefore never crosses a 256-entry block
# boundary; the encoder splits it there.
RUN_V12_SLOT_MASK = 0x07FF
RUN_V12_INDEX_HIGH_SHIFT = 11
RUN_V12_INDEX_LOW_SHIFT = 11
RUN_V12_INDEX_LOW_MASK = 0x3800
RUN_V12_COUNT_MASK = 0x07FF
DIC_RUN_BLOCK = 256

# The specialized player derives its physical 1M Word-RAM map from the packed
# movie. Both parity banks share the compact fixed tail below, while their
# exact O_LOADS peak and therefore their WordBuf start differ. Frame 0 is
# always built in Wr0.
WORD_RAM_BANK_BYTES = 0x20000
SECTOR_BYTES = 2048
OUTPUT_HEADER_BYTES = 4  # O_NRUN + O_NLOAD; O_LOADS starts immediately after.
# BODY control blocks retain their compact four-byte source-run descriptors.
# O_LOADS v2 is a different, expanded handoff object: the Sub CPU writes one
# VDP-ready record per physical transfer run directly into Word RAM.
PACKED_RUN_DESCRIPTOR_BYTES = 4
OUTPUT_RUN_RECORD_BYTES = 22
STATUS_BYTES = 0x100
CTRL_SCR_BYTES = 0x2000
PAD_SCR_BYTES = 0x0800

PALTAB_STAGE_OFFSET = 0x0000
PALTAB_STAGE_BYTES = 0x6000
DIC_STAGE_OFFSET = PALTAB_STAGE_OFFSET + PALTAB_STAGE_BYTES
BOOT_STAGE_END = DIC_STAGE_OFFSET + 0x4000

DIC_BUF_BASE = 0x00FFBA40
DIC_BUF_END = 0x00FFFA40
# The player's physical dictionary. An encode's own DicBuf limit is the
# resource budget's ``dic_patterns`` (av_config.DIC_BUF_PATTERNS).
DIC_BUF_PATTERNS = (DIC_BUF_END - DIC_BUF_BASE) // PATTERN_BYTES

assert DIC_BUF_PATTERNS == av_config.DEFAULT_DIC_BUF_PATTERNS
assert WORD_RAM_BANK_BYTES == av_config.WORD_RAM_BANK_KB * 1024


def word_ram_bank_base() -> int:
    """Return the lowest bank offset the resource budget lets the movie use.

    The budget is the top ``word_ram_bank_kib`` of each physical 1M bank:
    routing keeps the bank end, and the O_LOADS reservation starts at this
    base instead of offset zero. The standalone map's base is zero.
    """
    return WORD_RAM_BANK_BYTES - int(av_config.WORD_RAM_BANK_BUDGET_BYTES)


def frame0_output_split() -> bool:
    """Whether frame 0's O_LOADS passes through Word RAM in several handoffs.

    The standalone map reserves the even bank's O_LOADS span for the complete
    untimed frame-0 output, about 35 KiB for a full 320x224 grid. A reduced
    Word-RAM budget cannot hold that beside the fixed tail, so the encoder
    models frame 0 as consecutive boot handoffs through the timed even-parity
    reservation instead, and that reservation covers timed frames only. The
    assembled player implements only the standalone map.
    """
    return word_ram_bank_base() > 0


# A split frame 0 travels through the even reservation, whose exact timed peak
# can be almost nothing: a movie whose even frames load next to no patterns (a
# still scene) left a 28-byte reservation that holds no record and pattern.
# Under a split the reservation is therefore held at least large enough to pass
# a full-grid frame 0 in this many handoffs, the most any reduced-budget movie
# needed before the floor (6,332..9,372-byte reservations: 4 to 6 handoffs).
FRAME0_MAX_HANDOFFS = 6


def frame0_reservation_floor(cells: int) -> int:
    """Return the O_LOADS bytes the even reservation keeps for frame 0.

    Zero unless frame 0 is split (:func:`frame0_output_split`). Otherwise
    enough that frame 0 as one Prg run over every cell, plus one continuation
    record per handoff, goes through in :data:`FRAME0_MAX_HANDOFFS` handoffs.
    """
    if not frame0_output_split():
        return 0
    full = output_load_bytes(int(cells), 1)
    return -(-full // FRAME0_MAX_HANDOFFS) + OUTPUT_RUN_RECORD_BYTES


def frame0_output_handoffs(frame0_load_bytes: int, reservation_bytes: int) -> int:
    """Return the boot handoffs that pass frame 0 through one reservation.

    Each handoff may end inside a run, so one 22-byte continuation record is
    kept free in every handoff. The count is an upper estimate for planning;
    no player consumes it yet.
    """
    frame0_load_bytes = int(frame0_load_bytes)
    usable = int(reservation_bytes) - OUTPUT_RUN_RECORD_BYTES
    if usable < PATTERN_BYTES:
        raise ValueError(
            "Word-RAM O_LOADS reservation cannot carry one frame-0 pattern: "
            f"{reservation_bytes} bytes")
    return max(1, -(-frame0_load_bytes // usable))


def _align_up(value: int, alignment: int) -> int:
    return (int(value) + int(alignment) - 1) // int(alignment) * int(alignment)


@dataclass(frozen=True)
class WordRamLayout:
    """One packed movie's complete per-bank Word-RAM allocation."""

    frames: int
    cells: int
    cold_cap: int
    routing_bytes: int
    routing_offset: int
    pad_scr_offset: int
    ctrl_scr_offset: int
    status_offset: int
    wr0_offset: int
    wr0_end: int
    wr0_patterns: int
    wr1_offset: int
    wr1_end: int
    wr1_patterns: int
    wr0_load_bytes: int
    wr1_load_bytes: int

    @property
    def routing_copy_longs(self) -> int:
        return self.routing_bytes // 4

    @property
    def load_capacities(self) -> tuple[int, int]:
        """Return the bytes each parity's ``[O_LOADS, WordBuf)`` span holds.

        At least that parity's exact peak (``wr0_load_bytes``/``wr1_load_bytes``);
        the even span also carries a split frame 0, so it is at least
        :func:`frame0_reservation_floor`.
        """
        start = word_ram_bank_base() + OUTPUT_HEADER_BYTES
        return self.wr0_offset - start, self.wr1_offset - start


@dataclass(frozen=True)
class OutputLoadPeak:
    """Largest O_LOADS v2 body for one physical Word-RAM parity."""

    parity: int
    frame: int
    bytes: int


def output_load_bytes(prg_patterns: int, runs: int) -> int:
    """Return one frame's O_LOADS v2 bytes after the four-byte output header.

    Every transfer run contributes one 22-byte pre-swizzled record. Only Prg
    runs carry inline 32-byte pattern payloads; Wr and Dic records point at
    persistent storage.
    """
    prg_patterns = int(prg_patterns)
    runs = int(runs)
    if prg_patterns < 0 or runs < 0:
        raise ValueError(
            "O_LOADS counts must be non-negative: "
            f"Prg={prg_patterns} runs={runs}")
    if bool(prg_patterns) and not runs:
        raise ValueError("O_LOADS cannot carry Prg patterns without a run")
    return (
        prg_patterns * PATTERN_BYTES
        + runs * OUTPUT_RUN_RECORD_BYTES
    )


def output_load_peaks(
    prg_patterns: Sequence[int],
    runs: Sequence[int],
    *,
    include_frame0: bool = True,
) -> tuple[OutputLoadPeak, OutputLoadPeak]:
    """Return independently recomputed Wr0/even and Wr1/odd O_LOADS peaks.

    ``include_frame0=False`` leaves the untimed frame 0 out of the even peak;
    see :func:`frame0_output_split`.
    """
    if len(prg_patterns) != len(runs):
        raise ValueError("O_LOADS Prg/run traces have different frame counts")
    if len(prg_patterns) == 0:
        raise ValueError("O_LOADS peak trace is empty")
    peaks: list[OutputLoadPeak] = []
    for parity in (0, 1):
        first = parity if parity or include_frame0 else 2
        candidates = [
            (output_load_bytes(prg_patterns[frame], runs[frame]), frame)
            for frame in range(first, len(prg_patterns), 2)
        ]
        if not candidates:
            # A one-frame movie has no timed odd-parity output. Keep its Wr1
            # reservation explicit and empty rather than borrowing Wr0's peak.
            peaks.append(OutputLoadPeak(parity=parity, frame=-1, bytes=0))
            continue
        peak_bytes, peak_frame = max(candidates, key=lambda item: (item[0], -item[1]))
        peaks.append(
            OutputLoadPeak(
                parity=parity,
                frame=peak_frame,
                bytes=peak_bytes,
            )
        )
    return peaks[0], peaks[1]


def word_ram_layout(
    frames: int,
    cells: int,
    cold_cap: int,
    *,
    wr0_load_bytes: int | None = None,
    wr1_load_bytes: int | None = None,
) -> WordRamLayout:
    """Pack the common tail and parity-specific output/WordBuf spans.

    Before the final source grouping exists, callers may omit the two O_LOADS
    peaks. The conservative envelope then treats frame 0 as one Prg run over
    the whole grid and every timed cold pattern as an independent Prg run.
    Once grouping is final, the encoder passes the independently recomputed
    even/odd peaks so sector-rounded residual space becomes WordBuf capacity.

    Everything stays inside the resource budget's top of each bank. Under a
    reduced budget frame 0 is split (:func:`frame0_output_split`), so the
    conservative even envelope is the timed one, like the odd envelope, and the
    even span is at least :func:`frame0_reservation_floor`.
    """
    frames = int(frames)
    cells = int(cells)
    cold_cap = int(cold_cap)
    if not 0 < frames <= cavc_routing.MAX_FRAMES:
        raise ValueError(
            f"frame count must be within 1..{cavc_routing.MAX_FRAMES}, got {frames}")
    if cells <= 0:
        raise ValueError(f"cell count must be positive, got {cells}")
    if cold_cap < 0:
        raise ValueError(f"cold cap must be non-negative, got {cold_cap}")

    bank_base = word_ram_bank_base()
    routing_bytes = _align_up(frames, SECTOR_BYTES)
    routing_offset = WORD_RAM_BANK_BYTES - routing_bytes
    pad_scr_offset = routing_offset - PAD_SCR_BYTES
    ctrl_scr_offset = pad_scr_offset - CTRL_SCR_BYTES
    status_offset = ctrl_scr_offset - STATUS_BYTES
    if status_offset < bank_base:
        raise ValueError(
            "Word-RAM routing and fixed tail "
            f"({WORD_RAM_BANK_BYTES - status_offset} bytes) exceed the "
            f"{WORD_RAM_BANK_BYTES - bank_base}-byte bank budget")

    timed_patterns = cold_cap if cold_cap else cells
    timed_envelope = output_load_bytes(timed_patterns, timed_patterns)
    if wr0_load_bytes is None:
        wr0_load_bytes = (
            timed_envelope if frame0_output_split()
            else output_load_bytes(cells, 1))
    if wr1_load_bytes is None:
        wr1_load_bytes = timed_envelope
    wr0_load_bytes = int(wr0_load_bytes)
    wr1_load_bytes = int(wr1_load_bytes)
    if wr0_load_bytes < 0 or wr1_load_bytes < 0:
        raise ValueError(
            "Word-RAM O_LOADS peaks must be non-negative: "
            f"Wr0={wr0_load_bytes} Wr1={wr1_load_bytes}")
    # The even span also carries a split frame 0; ``wr0_load_bytes`` stays the
    # exact timed peak, which pack recomputes and compares.
    wr0_offset = bank_base + _align_up(
        OUTPUT_HEADER_BYTES + max(wr0_load_bytes, frame0_reservation_floor(cells)),
        PATTERN_BYTES)
    wr1_offset = bank_base + _align_up(
        OUTPUT_HEADER_BYTES + wr1_load_bytes, PATTERN_BYTES)
    if max(wr0_offset, wr1_offset) > status_offset:
        raise ValueError(
            "Word-RAM output envelope leaves no WordBuf capacity: "
            f"Wr0={wr0_offset:#x} Wr1={wr1_offset:#x} "
            f"tail={status_offset:#x}")
    if any(offset % PATTERN_BYTES for offset in (
            routing_offset, pad_scr_offset, ctrl_scr_offset, status_offset,
            wr0_offset, wr1_offset)):
        raise AssertionError("Word-RAM layout lost 32-byte alignment")

    wr0_patterns = (status_offset - wr0_offset) // SECTOR_BYTES * (
        SECTOR_BYTES // PATTERN_BYTES)
    wr1_patterns = (status_offset - wr1_offset) // SECTOR_BYTES * (
        SECTOR_BYTES // PATTERN_BYTES)
    if frames > cavc_routing.WORDBUF_MAX_FRAMES:
        wr0_patterns = wr1_patterns = 0
    wr0_end = wr0_offset + wr0_patterns * PATTERN_BYTES
    wr1_end = wr1_offset + wr1_patterns * PATTERN_BYTES

    return WordRamLayout(
        frames=frames,
        cells=cells,
        cold_cap=cold_cap,
        routing_bytes=routing_bytes,
        routing_offset=routing_offset,
        pad_scr_offset=pad_scr_offset,
        ctrl_scr_offset=ctrl_scr_offset,
        status_offset=status_offset,
        wr0_offset=wr0_offset,
        wr0_end=wr0_end,
        wr0_patterns=wr0_patterns,
        wr1_offset=wr1_offset,
        wr1_end=wr1_end,
        wr1_patterns=wr1_patterns,
        wr0_load_bytes=wr0_load_bytes,
        wr1_load_bytes=wr1_load_bytes,
    )


def pack_pattern_key(key: bytes) -> bytes:
    """Pack one 8x8 nibble-per-byte simulator key into a 32-byte VDP tile."""
    raw = bytes(key)
    if len(raw) != 64 or any(value > 0x0F for value in raw):
        raise ValueError("pattern key must contain 64 palette nibbles")
    return bytes(
        (raw[offset] << 4) | raw[offset + 1]
        for offset in range(0, 64, 2)
    )


def encode_entry_source(entry: int, source: int) -> int:
    """Put a cold-pattern source in the two unused VDP-entry bits."""
    if source not in (SOURCE_PRG, SOURCE_WR, SOURCE_DIC):
        raise ValueError(f"invalid pattern source: {source}")
    if entry & SOURCE_MASK:
        raise ValueError(f"entry already uses source/flip bits: 0x{entry:04X}")
    return int(entry) | (int(source) << SOURCE_SHIFT)


def decode_entry_source(entry: int) -> int:
    return (int(entry) & SOURCE_MASK) >> SOURCE_SHIFT


def encode_run_count(count: int, source: int) -> int:
    if not 0 < int(count) <= RUN_COUNT_MASK:
        raise ValueError(f"invalid run count: {count}")
    if source not in (SOURCE_PRG, SOURCE_WR, SOURCE_DIC):
        raise ValueError(f"invalid pattern source: {source}")
    return int(count) | (int(source) << RUN_SOURCE_SHIFT)


def decode_run_count(value: int) -> tuple[int, int]:
    return int(value) & RUN_COUNT_MASK, (int(value) & RUN_SOURCE_MASK) >> RUN_SOURCE_SHIFT


def encode_run_descriptor(
    slot: int,
    count: int,
    source: int,
    dic_index: int = 0,
) -> tuple[int, int]:
    """Pack one v12 source run, including its DicBuf starting index."""
    slot = int(slot)
    count = int(count)
    source = int(source)
    dic_index = int(dic_index)
    if not 0 <= slot <= RUN_V12_SLOT_MASK:
        raise ValueError(f"invalid run slot: {slot}")
    if not 0 < count <= RUN_V12_COUNT_MASK:
        raise ValueError(f"invalid run count: {count}")
    if source not in (SOURCE_PRG, SOURCE_WR, SOURCE_DIC):
        raise ValueError(f"invalid pattern source: {source}")
    if source == SOURCE_DIC:
        if not 0 <= dic_index < DIC_BUF_PATTERNS:
            raise ValueError(f"invalid DicBuf index: {dic_index}")
        if (dic_index % DIC_RUN_BLOCK) + count > DIC_RUN_BLOCK:
            raise ValueError("DicBuf run crosses a 256-entry block boundary")
        source += dic_index // DIC_RUN_BLOCK
        dic_index %= DIC_RUN_BLOCK
    elif dic_index:
        raise ValueError("non-Dic run cannot carry a dictionary index")
    word0 = slot | ((dic_index >> 3) << RUN_V12_INDEX_HIGH_SHIFT)
    word1 = (
        (source << RUN_SOURCE_SHIFT)
        | ((dic_index & 7) << RUN_V12_INDEX_LOW_SHIFT)
        | count
    )
    return word0, word1


def decode_run_descriptor(word0: int, word1: int) -> tuple[int, int, int, int]:
    """Decode one v12 run as ``(slot, count, source, dic_index)``."""
    word0 = int(word0)
    word1 = int(word1)
    slot = word0 & RUN_V12_SLOT_MASK
    count = word1 & RUN_V12_COUNT_MASK
    source = (word1 & RUN_SOURCE_MASK) >> RUN_SOURCE_SHIFT
    dic_index = (
        ((word0 >> RUN_V12_INDEX_HIGH_SHIFT) << 3)
        | ((word1 & RUN_V12_INDEX_LOW_MASK) >> RUN_V12_INDEX_LOW_SHIFT)
    )
    if not count:
        raise ValueError("run count is zero")
    if source >= SOURCE_DIC:
        if dic_index + count > DIC_RUN_BLOCK:
            raise ValueError("DicBuf run crosses a 256-entry block boundary")
        dic_index += (source - SOURCE_DIC) * DIC_RUN_BLOCK
        source = SOURCE_DIC
        if dic_index + count > DIC_BUF_PATTERNS:
            raise ValueError("DicBuf run exceeds dictionary capacity")
    elif dic_index:
        raise ValueError("non-Dic run carries dictionary index bits")
    return slot, count, source, dic_index


def count_source_runs(
    slots: Sequence[int],
    sources: Sequence[int],
    dic_indices: Sequence[int] | None = None,
) -> int:
    """Count runs split by slot, physical source, or DicBuf index gap."""
    return len(source_runs(slots, sources, dic_indices))


def source_runs(
    slots: Sequence[int],
    sources: Sequence[int],
    dic_indices: Sequence[int] | None = None,
) -> tuple[tuple[int, int, int, int], ...]:
    """Return ``(slot, count, source, Dic index)`` runs in transfer order."""
    if len(slots) != len(sources):
        raise ValueError("slot and source counts differ")
    if dic_indices is None:
        dic_indices = (-1,) * len(slots)
    if len(dic_indices) != len(slots):
        raise ValueError("slot and DicBuf index counts differ")
    runs: list[tuple[int, int, int, int]] = []
    previous_slot: int | None = None
    previous_source: int | None = None
    previous_dic = -1
    start_slot = 0
    start_dic = 0
    count = 0
    for raw_slot, raw_source, raw_dic in zip(slots, sources, dic_indices):
        slot = int(raw_slot)
        source = int(raw_source)
        dic_index = int(raw_dic)
        if source not in (SOURCE_PRG, SOURCE_WR, SOURCE_DIC):
            raise ValueError(f"invalid pattern source: {source}")
        if (previous_slot is None or slot != previous_slot + 1
                or slot == av_config.FINAL_VBLANK_SLOT
                or source != previous_source
                or (source == SOURCE_DIC
                    and (dic_index != previous_dic + 1
                         or dic_index % DIC_RUN_BLOCK == 0))):
            if count:
                runs.append((
                    start_slot,
                    count,
                    int(previous_source),
                    start_dic,
                ))
            start_slot = slot
            start_dic = dic_index if source == SOURCE_DIC else 0
            count = 0
        count += 1
        previous_slot = slot
        previous_source = source
        previous_dic = dic_index
    if count:
        runs.append((
            start_slot,
            count,
            int(previous_source),
            start_dic,
        ))
    return tuple(runs)


def source_run_lengths(
    slots: Sequence[int],
    sources: Sequence[int],
    dic_indices: Sequence[int] | None = None,
) -> tuple[int, ...]:
    """Return source-aware physical run lengths in transfer order."""
    return tuple(
        count for _slot, count, _source, _dic_index
        in source_runs(slots, sources, dic_indices)
    )


def split_word_ring_runs(
    runs: Sequence[tuple[int, int, int, int]],
    *,
    capacity: int,
    cursor: int,
) -> tuple[tuple[tuple[int, int, int, int], ...], int]:
    """Split WordBuf runs at the physical ring end and return the next cursor.

    A VDP DMA source is linear, so one WordBuf descriptor cannot cross the
    generated parity-specific ring end. Splitting preserves destination order
    and exposes the extra control/O_LOADS record to every byte/work model
    before the stream is written. A disabled, zero-capacity bank accepts only
    non-WordBuf runs and keeps its cursor at zero.
    """
    capacity = int(capacity)
    cursor = int(cursor)
    if capacity < 0:
        raise ValueError("WordBuf ring capacity must be nonnegative")
    if not (cursor == 0 if capacity == 0 else 0 <= cursor < capacity):
        raise ValueError(
            f"WordBuf ring cursor {cursor} is outside capacity {capacity}")
    split: list[tuple[int, int, int, int]] = []
    for raw_slot, raw_count, raw_source, raw_dic_index in runs:
        slot = int(raw_slot)
        remaining = int(raw_count)
        source = int(raw_source)
        dic_index = int(raw_dic_index)
        if remaining <= 0:
            raise ValueError(f"invalid source run count: {remaining}")
        if source != SOURCE_WR:
            split.append((slot, remaining, source, dic_index))
            continue
        if capacity == 0:
            raise ValueError("WordBuf run requires positive ring capacity")
        while remaining:
            count = min(remaining, capacity - cursor)
            split.append((slot, count, source, 0))
            slot += count
            remaining -= count
            cursor += count
            if cursor == capacity:
                cursor = 0
    return tuple(split), cursor


@dataclass(frozen=True)
class SupplyPlan:
    """Per-update sources and source-local pattern streams in use order."""

    sources: tuple[tuple[int, ...], ...]
    prg_patterns: tuple[bytes, ...]
    wr0_patterns: tuple[bytes, ...]
    wr1_patterns: tuple[bytes, ...]
    dic_patterns: tuple[bytes, ...]
    prg_loads: np.ndarray
    wr0_loads: np.ndarray
    wr1_loads: np.ndarray
    dic_loads: np.ndarray
    # Per-update DicBuf indices. Non-Dic entries use -1.
    dic_indices: tuple[tuple[int, ...], ...] = ()
    # Timed refill streams appended to the initial parity-specific WordBuf
    # contents. Legacy plans leave both empty.
    wr0_refill_patterns: tuple[bytes, ...] = ()
    wr1_refill_patterns: tuple[bytes, ...] = ()
    word_stage_sectors: tuple[int, ...] = ()

    @property
    def enabled(self) -> bool:
        return bool(
            self.wr0_patterns
            or self.wr1_patterns
            or self.wr0_refill_patterns
            or self.wr1_refill_patterns
            or self.dic_patterns
        )


@dataclass(frozen=True)
class FrameSupplyBudget:
    """Maximum boot-preloaded cold patterns available to each frame."""

    wr: np.ndarray
    dic: np.ndarray
    dic_dictionary: tuple[bytes, ...] = ()
    prg_pressure_start: int = -1

    @property
    def total(self) -> np.ndarray:
        return self.wr + self.dic

    @property
    def wr0_patterns(self) -> int:
        return int(self.wr[::2].sum())

    @property
    def wr1_patterns(self) -> int:
        return int(self.wr[1::2].sum())

    @property
    def dic_patterns(self) -> int:
        return (len(self.dic_dictionary) if self.dic_dictionary
                else int(self.dic.sum()))

    @property
    def dic_dictionary_packed(self) -> tuple[bytes, ...]:
        return tuple(pack_pattern_key(key) for key in self.dic_dictionary)


def select_dic_dictionary(prediction, capacity: int) -> tuple[bytes, ...]:
    """Select persistent DicBuf entries from the complete predicted cold trace.

    Reuse count is the primary value. Protected/Miss-risk occurrences break
    ties, followed by first occurrence for deterministic output. Word-RAM is
    deliberately not consumed here; its finite credits are allocated after
    dictionary hits have been removed from provisional Prg demand.
    """
    cold_frames = tuple(getattr(prediction, "cold_keys", ()) or ())
    protected_frames = tuple(
        getattr(prediction, "protected_keys", ()) or ())
    if capacity <= 0 or not cold_frames:
        return ()
    from collections import Counter
    uses: Counter[bytes] = Counter()
    protected: Counter[bytes] = Counter()
    first: dict[bytes, int] = {}
    ordinal = 0
    if protected_frames and len(protected_frames) != len(cold_frames):
        raise ValueError("protected-key frame count differs")
    for frame, frame_keys in enumerate(cold_frames):
        risk_keys = protected_frames[frame] if protected_frames else ()
        risk = set(risk_keys)
        for key in frame_keys:
            key = bytes(key)
            uses[key] += 1
            protected[key] += int(key in risk)
            first.setdefault(key, ordinal)
            ordinal += 1
    ranked = heapq.nsmallest(
        int(capacity), uses,
        key=lambda key: (-uses[key], -protected[key], first[key], key),
    )
    return tuple(ranked[:int(capacity)])


def _credit_priority(
    frame: int,
    allocated: np.ndarray,
    exact_bytes: np.ndarray,
    protected_bytes: np.ndarray,
    exact_cold: np.ndarray,
    protected_cold: np.ndarray,
) -> tuple[int, int, int, int]:
    """Return the marginal priority of one more preload credit.

    Credits first flatten frames whose protected changes are predicted to need
    a new pattern.  Once those are covered, remaining capacity flattens the
    complete exact demand.  Recomputing the residual after every 32-byte credit
    avoids concentrating a whole buffer in one frame merely because it started
    as the largest burst.
    """
    used = int(allocated[frame])
    exact_left = max(0, int(exact_bytes[frame]) - used * PATTERN_BYTES)
    cold_left = max(0, int(exact_cold[frame]) - used)
    if used < int(protected_cold[frame]):
        protected_left = max(
            0, int(protected_bytes[frame]) - used * PATTERN_BYTES)
        return (2, protected_left, exact_left, cold_left)
    return (1, exact_left, cold_left, 0)


def _allocate_credits(
    target: np.ndarray,
    available: np.ndarray,
    allocated: np.ndarray,
    frames: Sequence[int],
    capacity: int,
    exact_bytes: np.ndarray,
    protected_bytes: np.ndarray,
    exact_cold: np.ndarray,
    protected_cold: np.ndarray,
) -> None:
    """Water-fill one physical source over its eligible frames."""
    if capacity <= 0:
        return

    heap: list[tuple[int, int, int, int, int, int]] = []

    def push(frame: int) -> None:
        if int(available[frame]) <= 0:
            return
        priority = _credit_priority(
            frame, allocated, exact_bytes, protected_bytes,
            exact_cold, protected_cold)
        # heapq is a min-heap.  Negate the priority fields and retain the frame
        # plus allocation generation for deterministic ordering/stale checks.
        heapq.heappush(
            heap,
            (-priority[0], -priority[1], -priority[2], -priority[3],
             int(frame), int(allocated[frame])),
        )

    for frame in frames:
        push(int(frame))

    remaining = max(0, int(capacity))
    while remaining and heap:
        *_priority, frame, generation = heapq.heappop(heap)
        if generation != int(allocated[frame]):
            continue
        if int(available[frame]) <= 0:
            continue
        target[frame] += 1
        available[frame] -= 1
        allocated[frame] += 1
        remaining -= 1
        push(frame)


def estimate_prg_pressure_start(
    demand_patterns: Sequence[int] | np.ndarray,
    supply_patterns: int | Sequence[int] | np.ndarray,
    capacity_patterns: int,
) -> int:
    """Estimate the first frame where PrgBuf has no pattern balance left."""

    demand = np.asarray(demand_patterns, dtype=np.int64)
    if demand.ndim != 1:
        raise ValueError("Prg demand must be one-dimensional")
    if np.any(demand < 0):
        raise ValueError("Prg demand must be non-negative")
    if capacity_patterns < 0:
        raise ValueError("Prg capacity must be non-negative")
    if np.isscalar(supply_patterns):
        supply = np.full(len(demand), int(supply_patterns), np.int64)
    else:
        supply = np.asarray(supply_patterns, dtype=np.int64)
        if supply.shape != demand.shape:
            raise ValueError("Prg supply must be scalar or match demand")
    if np.any(supply < 0):
        raise ValueError("Prg supply must be non-negative")

    balance = int(capacity_patterns)
    for frame, (frame_demand, frame_supply) in enumerate(
            zip(demand, supply)):
        balance = min(
            int(capacity_patterns),
            balance + int(frame_supply) - int(frame_demand),
        )
        if balance <= 0:
            return frame
    return len(demand)


def plan_frame_budgets(
    prediction,
    *,
    enabled: bool = True,
    wr0_patterns: int = 0,
    wr1_patterns: int | None = None,
    dic_patterns: int = DIC_BUF_PATTERNS,
    prg_supply_patterns: int | Sequence[int] | np.ndarray | None = None,
    prg_capacity_patterns: int = 0,
) -> FrameSupplyBudget:
    """Select DicBuf hits, then allocate residual parity-specific Wr credits.

    Current predictions expose the cold keys for the complete movie. DicBuf is
    selected first as a persistent dictionary. Its hits are removed from the
    provisional Prg demand. When a Prg supply trace is present, a lightweight
    balance forecast finds the first frame that would exhaust PrgBuf without
    Word RAM, then each parity bank water-fills only that pressure suffix.
    Older count-only callers without a supply trace retain whole-movie
    water-fill behavior.
    """
    exact_bytes = np.asarray(prediction.exact_bytes, dtype=np.int64)
    protected_bytes = np.asarray(prediction.protected_bytes, dtype=np.int64)
    exact_cold = np.asarray(prediction.exact_cold, dtype=np.int64)
    protected_cold = np.asarray(prediction.protected_cold, dtype=np.int64)
    shape = exact_bytes.shape
    if exact_bytes.ndim != 1 or any(
            values.shape != shape for values in (
                protected_bytes, exact_cold, protected_cold)):
        raise ValueError("pattern-supply demand arrays must be matching vectors")
    if any(np.any(values < 0) for values in (
            exact_bytes, protected_bytes, exact_cold, protected_cold)):
        raise ValueError("pattern-supply demand must be non-negative")
    if np.any(protected_cold > exact_cold):
        raise ValueError("protected cold demand exceeds complete exact demand")
    if wr1_patterns is None:
        wr1_patterns = wr0_patterns
    wr_capacities = (int(wr0_patterns), int(wr1_patterns))
    if len(exact_bytes) > cavc_routing.WORDBUF_MAX_FRAMES:
        wr_capacities = (0, 0)
    if any(capacity < 0 for capacity in wr_capacities):
        raise ValueError("WordBuf capacities must be non-negative")

    wr = np.zeros(shape, np.int64)
    dic = np.zeros(shape, np.int64)
    if not enabled or not len(exact_bytes):
        return FrameSupplyBudget(wr=wr, dic=dic)

    cold_frames = tuple(getattr(prediction, "cold_keys", ()) or ())
    protected_frames = tuple(
        getattr(prediction, "protected_keys", ()) or ())
    if cold_frames:
        if len(cold_frames) != len(exact_bytes):
            raise ValueError("pattern-supply cold-key frame count differs")
        dictionary = select_dic_dictionary(prediction, dic_patterns)
        dictionary_set = set(dictionary)
        protected_hits = np.zeros(shape, np.int64)
        for frame, keys in enumerate(cold_frames):
            dic[frame] = sum(bytes(key) in dictionary_set for key in keys)
            risk = protected_frames[frame] if protected_frames else ()
            protected_hits[frame] = sum(
                bytes(key) in dictionary_set for key in risk)
        dic[0] = 0
        protected_hits[0] = 0

        residual_exact_cold = np.maximum(exact_cold - dic, 0)
        residual_protected_cold = np.maximum(
            protected_cold - protected_hits, 0)
        residual_exact_bytes = np.maximum(
            exact_bytes - dic * PATTERN_BYTES, 0)
        residual_protected_bytes = np.maximum(
            protected_bytes - protected_hits * PATTERN_BYTES, 0)
        available = residual_exact_cold.copy()
        available[0] = 0
        allocated = np.zeros(shape, np.int64)
        pressure_start = -1
        if prg_supply_patterns is not None:
            pressure_start = estimate_prg_pressure_start(
                residual_exact_cold,
                prg_supply_patterns,
                prg_capacity_patterns,
            )
            for parity in (0, 1):
                _allocate_credits(
                    wr,
                    available,
                    allocated,
                    (
                        frame for frame in range(1, len(exact_bytes))
                        if frame >= pressure_start and frame % 2 == parity
                    ),
                    wr_capacities[parity],
                    residual_exact_bytes,
                    residual_protected_bytes,
                    residual_exact_cold,
                    residual_protected_cold,
                )
            return FrameSupplyBudget(
                wr=wr,
                dic=dic,
                dic_dictionary=dictionary,
                prg_pressure_start=pressure_start,
            )
        for parity in (0, 1):
            _allocate_credits(
                wr, available, allocated,
                range(2 if parity == 0 else 1, len(exact_bytes), 2),
                wr_capacities[parity],
                residual_exact_bytes, residual_protected_bytes,
                residual_exact_cold, residual_protected_cold)
        return FrameSupplyBudget(
            wr=wr, dic=dic, dic_dictionary=dictionary)

    available = exact_cold.copy()
    available[0] = 0
    allocated = np.zeros(shape, np.int64)
    pressure_start = -1
    if prg_supply_patterns is not None:
        pressure_start = estimate_prg_pressure_start(
            exact_cold,
            prg_supply_patterns,
            prg_capacity_patterns,
        )
        for parity in (0, 1):
            _allocate_credits(
                wr,
                available,
                allocated,
                (
                    frame for frame in range(1, len(exact_bytes))
                    if frame >= pressure_start and frame % 2 == parity
                ),
                wr_capacities[parity],
                exact_bytes,
                protected_bytes,
                exact_cold,
                protected_cold,
            )
        return FrameSupplyBudget(
            wr=wr,
            dic=dic,
            prg_pressure_start=pressure_start,
        )
    for parity in (0, 1):
        _allocate_credits(
            wr, available, allocated,
            range(2 if parity == 0 else 1, len(exact_bytes), 2),
            wr_capacities[parity], exact_bytes, protected_bytes,
            exact_cold, protected_cold)
    _allocate_credits(
        dic, available, allocated, range(1, len(exact_bytes)),
        dic_patterns, exact_bytes, protected_bytes,
        exact_cold, protected_cold)

    if int(wr[::2].sum()) > wr_capacities[0]:
        raise AssertionError("Wr0 preload planner exceeded capacity")
    if int(wr[1::2].sum()) > wr_capacities[1]:
        raise AssertionError("Wr1 preload planner exceeded capacity")
    if int(dic.sum()) > int(dic_patterns):
        raise AssertionError("DicBuf preload planner exceeded capacity")
    if np.any(wr + dic > exact_cold):
        raise AssertionError("preload planner exceeded predicted frame cold demand")
    return FrameSupplyBudget(wr=wr, dic=dic)


def _cold_runs(entries: Sequence[int], colds: Sequence[bool]) -> list[tuple[int, ...]]:
    """Return update-index runs whose allocated slots are consecutive."""
    runs: list[list[int]] = []
    previous_slot: int | None = None
    for update_index, (entry, cold) in enumerate(zip(entries, colds)):
        if not cold:
            continue
        slot = (int(entry) & 0x07FF) - 1
        if previous_slot is None or slot != previous_slot + 1:
            runs.append([])
        runs[-1].append(update_index)
        previous_slot = slot
    return [tuple(run) for run in runs]


def _frame_risk(log: dict, frame_count: int) -> list[tuple[int, int, int]]:
    """Rank legacy logs by Miss, then by low PrgBuf occupancy."""
    miss = np.asarray(log.get("miss", np.zeros(frame_count)), np.int64)
    if miss.shape != (frame_count,):
        miss = np.zeros(frame_count, np.int64)
    frozen = log.get("stream_schedule") or {}
    ring = np.asarray(
        frozen.get("ring_occupancy", np.full(frame_count, 1 << 30)), np.int64)
    if ring.shape != (frame_count,):
        ring = np.full(frame_count, 1 << 30, np.int64)
    return sorted(
        ((-int(miss[i]), int(ring[i]), i) for i in range(1, frame_count)),
        key=lambda item: item,
    )


def _frozen_sources(
    log: dict,
    per: Sequence[tuple[Sequence[int], Sequence[int], Sequence[bool]]],
) -> list[list[int]] | None:
    """Validate and return source assignments frozen by a current sim."""
    frozen = log.get("pattern_supply")
    if frozen is None:
        return None
    if int(frozen.get("schema_version", 0)) not in (1, 2, 3, 4, 5):
        raise ValueError(
            f"unsupported frozen pattern-supply schema: "
            f"{frozen.get('schema_version')!r}")
    raw_sources = frozen.get("sources")
    if raw_sources is None or len(raw_sources) != len(per):
        raise ValueError("frozen pattern-supply frame count differs from decisions")

    sources: list[list[int]] = []
    for frame, ((_, entries, colds), raw_frame) in enumerate(zip(per, raw_sources)):
        frame_sources = [int(source) for source in raw_frame]
        if len(frame_sources) != len(entries):
            raise ValueError(
                f"frozen pattern-supply update count differs at frame {frame}")
        for update, (cold, source) in enumerate(zip(colds, frame_sources)):
            if source not in (SOURCE_PRG, SOURCE_WR, SOURCE_DIC):
                raise ValueError(
                    f"invalid frozen pattern source {source} at frame "
                    f"{frame}, update {update}")
            if not cold and source != SOURCE_PRG:
                raise ValueError(
                    f"non-cold update has a preload source at frame "
                    f"{frame}, update {update}")
            if len(per) > cavc_routing.WORDBUF_MAX_FRAMES and source == SOURCE_WR:
                raise ValueError("WordBuf is disabled above 65535 frames")
            if frame == 0 and source != SOURCE_PRG:
                raise ValueError("frame zero cannot consume a boot preload")
        sources.append(frame_sources)
    return sources


def plan_supply(
    log: dict,
    per: Sequence[tuple[Sequence[int], Sequence[int], Sequence[bool]]],
    patterns: Sequence[bytes],
    *,
    prefetch_per: Sequence[Sequence[tuple]] | None = None,
    transfer_orders: Sequence[Sequence[int]] | None = None,
    enabled: bool = True,
    wr0_patterns: int = 0,
    wr1_patterns: int | None = None,
    dic_patterns: int = DIC_BUF_PATTERNS,
) -> SupplyPlan:
    """Materialize cold patterns into their frozen physical sources.

    Current decision logs carry the exact per-update sources selected during
    simulation.  Older logs fall back to the hardware-proof planner, which
    moves complete runs without changing their control length.  Blobs are
    always emitted in chronological consumption order.
    """
    frame_count = len(per)
    if wr1_patterns is None:
        wr1_patterns = wr0_patterns
    wr_capacities = (int(wr0_patterns), int(wr1_patterns))
    if frame_count > cavc_routing.WORDBUF_MAX_FRAMES:
        wr_capacities = (0, 0)
    if any(capacity < 0 for capacity in wr_capacities):
        raise ValueError("WordBuf capacities must be non-negative")
    if prefetch_per is None:
        prefetch_per = tuple(() for _ in per)
    if len(prefetch_per) != frame_count:
        raise ValueError("prefetch frame count differs from decisions")
    if transfer_orders is None:
        transfer_orders = tuple(
            tuple(index for index, cold in enumerate(colds) if cold)
            for _cells, _entries, colds in per)
    if len(transfer_orders) != frame_count:
        raise ValueError("transfer-order frame count differs from decisions")
    normalized_orders: list[tuple[int, ...]] = []
    for frame, ((_cells, entries, colds), raw_order) in enumerate(
            zip(per, transfer_orders)):
        order = tuple(int(index) for index in raw_order)
        expected = {index for index, cold in enumerate(colds) if cold}
        if (len(order) != len(expected) or set(order) != expected
                or any(not 0 <= index < len(entries) for index in order)):
            raise ValueError(
                f"transfer order does not cover each cold update at frame {frame}")
        normalized_orders.append(order)
    transfer_orders = tuple(normalized_orders)
    sources = [[SOURCE_PRG] * len(entries) for _cells, entries, _colds in per]
    run_map = [_cold_runs(entries, colds) for _cells, entries, colds in per]

    expected_patterns = (
        sum(sum(bool(cold) for cold in colds) for _c, _e, colds in per)
        + sum(sum(bool(item[1]) for item in frame) for frame in prefetch_per)
    )
    if expected_patterns != len(patterns):
        raise ValueError(
            f"cold pattern stream mismatch: updates={expected_patterns} patterns={len(patterns)}")

    frozen_sources = _frozen_sources(log, per) if enabled else None
    if frozen_sources is not None:
        sources = frozen_sources
    elif enabled:
        ranked = _frame_risk(log, frame_count)
        dic_left = int(dic_patterns)
        wr_left = [wr_capacities[0], wr_capacities[1]]

        # Legacy DicBuf can serve either parity, so reserve it for the globally riskiest
        # complete runs before the parity-constrained Word-RAM passes.
        for _neg_miss, _ring, frame in ranked:
            for run in run_map[frame]:
                count = len(run)
                if count <= dic_left:
                    for update_index in run:
                        sources[frame][update_index] = SOURCE_DIC
                    dic_left -= count

        for parity in (0, 1):
            for _neg_miss, _ring, frame in ranked:
                if frame & 1 != parity:
                    continue
                for run in run_map[frame]:
                    if sources[frame][run[0]] != SOURCE_PRG:
                        continue
                    count = len(run)
                    if count <= wr_left[parity]:
                        for update_index in run:
                            sources[frame][update_index] = SOURCE_WR
                        wr_left[parity] -= count

    frozen_supply = log.get("pattern_supply") or {}
    dictionary_mode = int(frozen_supply.get("schema_version", 0)) >= 2
    dictionary = tuple(
        bytes(pattern) for pattern in frozen_supply.get("dic_dictionary", ()))
    if dictionary_mode:
        if len(dictionary) > dic_patterns or len(set(dictionary)) != len(dictionary):
            raise ValueError("invalid DicBuf dictionary size or duplicate entry")
        if any(len(pattern) != PATTERN_BYTES for pattern in dictionary):
            raise ValueError("DicBuf dictionary entry is not 32 bytes")
    dictionary_index = {pattern: index for index, pattern in enumerate(dictionary)}

    prg: list[bytes] = []
    wr0_all: list[bytes] = []
    wr1_all: list[bytes] = []
    dic: list[bytes] = list(dictionary)
    prg_loads = np.zeros(frame_count, np.int64)
    wr0_loads = np.zeros(frame_count, np.int64)
    wr1_loads = np.zeros(frame_count, np.int64)
    dic_loads = np.zeros(frame_count, np.int64)
    dic_indices = [[-1] * len(entries) for _cells, entries, _colds in per]
    pattern_index = 0
    def consume_pattern(frame: int, update_index: int | None, source: int) -> None:
        nonlocal pattern_index
        pattern = bytes(patterns[pattern_index])
        pattern_index += 1
        if len(pattern) != PATTERN_BYTES:
            raise ValueError(
                f"pattern is {len(pattern)} bytes, expected {PATTERN_BYTES}")
        if frame == 0 or source == SOURCE_PRG:
            prg.append(pattern)
            prg_loads[frame] += 1
        elif source == SOURCE_WR:
            (wr1_all if frame & 1 else wr0_all).append(pattern)
            (wr1_loads if frame & 1 else wr0_loads)[frame] += 1
        elif source == SOURCE_DIC:
            if dictionary_mode:
                index = dictionary_index.get(pattern)
                if index is None:
                    raise ValueError(
                        f"frame {frame}: Dic source pattern is absent from dictionary")
                if update_index is None:
                    raise AssertionError("prefetch cannot use DicBuf dictionary")
                dic_indices[frame][update_index] = index
            else:
                dic.append(pattern)
            dic_loads[frame] += 1
        else:  # pragma: no cover - guarded by construction
            raise AssertionError(source)

    for frame, ((_cells, _entries, colds), frame_sources, frame_prefetch,
                transfer_order) in enumerate(
            zip(per, sources, prefetch_per, transfer_orders)):
        for update_index in transfer_order:
            if not colds[update_index]:
                raise AssertionError("transfer order selected a reuse update")
            consume_pattern(
                frame, update_index, frame_sources[update_index])
        for item in frame_prefetch:
            if bool(item[1]):
                consume_pattern(frame, None, SOURCE_PRG)

    ring_meta = frozen_supply.get("word_ring") or {}
    ring_enabled = (
        int(frozen_supply.get("schema_version", 0)) >= 4
        and bool(ring_meta.get("enabled", False))
    )
    if ring_enabled:
        raw_boot = tuple(int(value) for value in ring_meta.get(
            "boot_patterns", ()))
        if len(raw_boot) != 2:
            raise ValueError(
                "frozen WordBuf ring plan lacks two boot counts")
        boot_counts = raw_boot
        raw_stage = tuple(int(value) for value in ring_meta.get(
            "stage_sectors", ()))
        if len(raw_stage) != frame_count or any(
                value < 0 for value in raw_stage):
            raise ValueError(
                "frozen WordBuf stage-sector trace is invalid")
    else:
        boot_counts = (len(wr0_all), len(wr1_all))
        raw_stage = (0,) * frame_count

    if (
        boot_counts[0] > wr_capacities[0]
        or boot_counts[1] > wr_capacities[1]
        or boot_counts[0] > len(wr0_all)
        or boot_counts[1] > len(wr1_all)
        or len(dic) > dic_patterns
    ):
        raise AssertionError("pattern supply planner exceeded a physical preload capacity")
    wr0 = wr0_all[:boot_counts[0]]
    wr1 = wr1_all[:boot_counts[1]]
    wr0_refill = wr0_all[boot_counts[0]:]
    wr1_refill = wr1_all[boot_counts[1]:]
    if ring_enabled:
        staged = (
            sum(raw_stage[::2]) * (SECTOR_BYTES // PATTERN_BYTES),
            sum(raw_stage[1::2]) * (SECTOR_BYTES // PATTERN_BYTES),
        )
        if staged != (len(wr0_refill), len(wr1_refill)):
            raise ValueError(
                "frozen WordBuf refill stream differs from stage sectors: "
                f"stream={(len(wr0_refill), len(wr1_refill))} "
                f"staged={staged}")
    occurrence_count = (
        len(prg) + len(wr0_all) + len(wr1_all)
        + int(dic_loads.sum()))
    if occurrence_count != len(patterns):
        raise AssertionError("pattern supply planner lost or duplicated pattern occurrences")

    return SupplyPlan(
        sources=tuple(tuple(frame) for frame in sources),
        prg_patterns=tuple(prg),
        wr0_patterns=tuple(wr0),
        wr1_patterns=tuple(wr1),
        dic_patterns=tuple(dic),
        prg_loads=prg_loads,
        wr0_loads=wr0_loads,
        wr1_loads=wr1_loads,
        dic_loads=dic_loads,
        dic_indices=tuple(tuple(frame) for frame in dic_indices),
        wr0_refill_patterns=tuple(wr0_refill),
        wr1_refill_patterns=tuple(wr1_refill),
        word_stage_sectors=raw_stage,
    )
