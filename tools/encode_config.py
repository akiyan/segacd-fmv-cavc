#!/usr/bin/env python3
"""Load one reproducible per-source encode profile from TOML.

The encoder still has mature ``CBRSIM_*`` internals.  This module is the only
translation layer from the public TOML profile to those internals. Explicit
values replace inherited per-source environment variables. If encoder.scroll
is omitted, CBRSIM_SCROLL=0 is honored by both sim and pack.
"""
from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import os
import re
import sys
import tomllib
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Any, MutableMapping

import av_config
from disc_region import suffix as _region_suffix


SCHEMA_VERSION = 5
MAX_MULTIPART_PARTS = 64
ARTIFACT_ROOT = Path("out")
TEMP_ROOT = Path("tmp")
_ARTIFACT_STEM_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")

# Compatibility names for player/tooling imports.  The fixed values live in
# av_config with the other shared hardware resources.
VRAM_PATTERN_BASE_TILE = av_config.VRAM_PATTERN_BASE_TILE
VRAM_FIRST_MOVIE_NT_TILE = av_config.VRAM_FIRST_MOVIE_NT_TILE
HUD_FONT_TILES = 16
VRAM_HUD_FONT_TILE = av_config.VRAM_HUD_FONT_TILE
MAX_RESIDENT_VRAM_TILES = av_config.DEFAULT_VRAM_PATTERN_POOL_TILES

# (section, key): legacy internal variable.  Keeping this table in one place is
# deliberate: TOML is the user interface; CBRSIM_* is an implementation detail.
ENV_MAP = {
    ("source", "path"): "CBRSIM_SRC",
    ("source", "fps"): "CBRSIM_FPS",
    ("source", "duration"): "CBRSIM_DURATION",
    ("source", "start_frame"): "CBRSIM_START_FRAME",
    ("source", "end_frame"): "CBRSIM_END_FRAME",
    ("source", "sar"): "CBRSIM_SOURCE_SAR",
    ("source", "audio_filter"): "CBRSIM_AUDIO_AF",
    ("video", "width"): "CBRSIM_W",
    ("video", "height"): "CBRSIM_H",
    ("video", "active_tiles"): "CBRSIM_ACTIVE_TILES",
    ("video", "fit"): "CBRSIM_GEOMETRY_FIT",
    ("video", "resize_filter"): "CBRSIM_RESIZE_FILTER",
    ("video", "master_denoise"): "CBRSIM_MASTER_DENOISE",
    ("video", "output_dither"): "CBRSIM_OUTPUT_DITHER",
    ("video", "master_filter"): "CBRSIM_MASTER_VF",
    ("video", "raw_filter"): "CBRSIM_RAW_VF",
    ("output", "directory"): "CBRSIM_OUT",
    ("output", "reuse"): "CBRSIM_REUSE",
    ("output", "emit_decisions"): "CBRSIM_EMIT_DEC",
    ("encoder", "scroll"): "CBRSIM_SCROLL",
    ("encoder", "raw_prefetch"): "CBRSIM_RAW_PREFETCH",
    ("encoder", "cold_cap"): "CBRSIM_COLD_CAP",
    ("encoder", "cram_quality_priority_search_frames"):
        "CBRSIM_CRAM_QUALITY_PRIORITY_SEARCH_FRAMES",
    ("palette", "algorithm"): "CBRSIM_PAL_ALGO",
}
PROFILE_ENV_DEFAULTS = {
    # An empty audio filter chain means "extract the source audio as-is".
    # Always overwritten so an inherited shell value cannot leak between
    # profiles.
    "CBRSIM_AUDIO_AF": "",
    "CBRSIM_PREPROCESS_ENDPOINT_SNAP_BLACK_MAX": "-1",
    "CBRSIM_PREPROCESS_ENDPOINT_SNAP_WHITE_MIN": "256",
    "CBRSIM_PREPROCESS_AUTO_RANGE": "0",
    "CBRSIM_RESIZE_FILTER": "lanczos",
    "CBRSIM_MASTER_DENOISE": "1",
    "CBRSIM_OUTPUT_DITHER": "bayer",
    "CBRSIM_GPU": "1",
    # Identity mirror of the resident pool; apply_profile_env() replaces it
    # with a [resources] pool. av_config reads CBRSIM_RESOURCE_VRAM_TILES.
    "CBRSIM_VRAM_TILES": str(av_config.DEFAULT_VRAM_PATTERN_POOL_TILES),
    "CBRSIM_SEGPAL": "1",
    "CBRSIM_NEAR": "1",
    "CBRSIM_BOOT_VRAM_PREFETCH": "1",
    "CBRSIM_RAW_PREFETCH": "1",
    "CBRSIM_CRAM_QUALITY_PRIORITY_SEARCH_FRAMES": str(
        av_config.CRAM_QUALITY_PRIORITY_SEARCH_FRAMES),
    "CBRSIM_PAL_MAP_WEIGHT": str(av_config.PALETTE_MAP_WEIGHT),
    "CBRSIM_PAL_SEAM_WEIGHT": str(av_config.PALETTE_SEAM_WEIGHT),
    "CBRSIM_PAL_SEAM_ITERATIONS": str(av_config.PALETTE_SEAM_ITERATIONS),
    "CBRSIM_PAL_SAMPLE_COUNTS": ",".join(
        str(value) for value in av_config.PALETTE_SAMPLE_COUNTS),
    "CBRSIM_PAL_VALIDATE_FRAMES": str(
        av_config.PALETTE_VALIDATE_FRAMES),
    "CBRSIM_PAL_SEG_TRAIN_FRAMES": str(
        av_config.PALETTE_SEGMENT_TRAIN_FRAMES),
    "CBRSIM_PAL_SEG_VALIDATE_FRAMES": str(
        av_config.PALETTE_SEGMENT_VALIDATE_FRAMES),
    "CBRSIM_PAL_SEG_GAIN_REL": str(
        av_config.PALETTE_SEGMENT_GAIN_RELATIVE),
    "CBRSIM_PAL_SEG_GAIN_ABS": str(
        av_config.PALETTE_SEGMENT_GAIN_PER_PIXEL),
}

ALLOWED = {
    "source": ({key for section, key in ENV_MAP if section == "source"}
               | {"preprocess"}),
    "video": {key for section, key in ENV_MAP if section == "video"},
    "output": {key for section, key in ENV_MAP if section == "output"},
    "encoder": {key for section, key in ENV_MAP if section == "encoder"},
    "palette": {key for section, key in ENV_MAP if section == "palette"},
    # Physical resource budget. Translated by apply_profile_env() into the
    # CBRSIM_RESOURCE_* handoff read by av_config; absent keys keep the
    # standalone player's map.
    "resources": {
        field.name for field in dataclasses.fields(av_config.ResourceBudget)},
    "analysis": {"source_canvas", "source_par", "source_spec",
                 "tail_seconds"},
    # Orchestration only: the multipart CLI resolves this default and writes
    # independent source ranges into the generated per-part profiles.
    "multipart": {"parts"},
    # Publication metadata only. Deliberately outside ENV_MAP so a title edit
    # cannot change the encode identity or invalidate a cached sim artifact.
    "youtube": {"analysis_title", "playback_title", "source_label",
                "source_label_ja", "source_url", "source_license",
                "source_license_ja", "source_license_url"},
    # Disc-image release metadata, for the same reason as [youtube]: naming a
    # release must not change the encode identity.
    "release": {"title", "title_ja"},
    # Comparison-video composition: which footage fills each panel, how the
    # panels are synchronised, and the text drawn on the frame. Also outside
    # ENV_MAP, for the same reason as [youtube] - retiming a panel or editing a
    # label must not change the encode identity. The nested [comparison.panels]
    # tables are validated by tools/comparison_layout.py, which owns their
    # meaning.
    "comparison": {"badge", "title", "audio_panel", "audio_intro_panel",
                   "audio_note", "output", "duration", "tail_seconds",
                   "panels", "youtube"},
}
REQUIRED = {
    "source": {"path", "fps", "duration"},
    "video": {"width", "height", "fit"},
    "output": {"directory", "emit_decisions"},
    "encoder": {"cold_cap"},
    "palette": {"algorithm"},
}


def _toml_scalar(value: Any) -> str:
    if isinstance(value, bool):
        return "1" if value else "0"
    if isinstance(value, list):
        return ",".join(_toml_scalar(item) for item in value)
    return str(value)


@dataclass(frozen=True)
class EncodeProfile:
    path: Path
    data: dict[str, Any]
    sha256: str

    def section(self, name: str) -> dict[str, Any]:
        return dict(self.data.get(name, {}))

    @property
    def resource_budget(self) -> av_config.ResourceBudget:
        """Physical supplies for this encode; defaults without [resources]."""
        return av_config.ResourceBudget(**self.section("resources"))

    def effective_env(self) -> dict[str, str]:
        """Reconstruct sim settings without importing unrelated shell knobs."""
        return apply_profile_env(self, {"CBRSIM_SCROLL": os.getenv("CBRSIM_SCROLL", "1")})

    @property
    def output_dir(self) -> Path:
        """Direct managed path for this profile's disposable sim output."""

        from cbr_paths import sim_work_dir

        return sim_work_dir(self.effective_env())

    @property
    def requested_output_dir(self) -> Path:
        """Profile spelling retained only as a human-readable artifact name."""

        return Path(self.data["output"]["directory"])

    @property
    def decision_log(self) -> Path:
        return self.output_dir / "decisions.pkl"

    @contextmanager
    def pack_decision_input(self):
        """Lease a complete encode whose decision format this packer accepts."""
        from cbr_paths import sim_cache_identity, sim_cache_key
        from sim_artifact_cache import (
            CACHE_SCHEMA_VERSION, CacheValidationError, identity_sha256,
        )
        from tmpfs_workspace import lease_managed_path, managed_directory_path

        env = self.effective_env()
        current = sim_cache_identity(env)
        identities = [current]
        # e203 and e204 change only post-verification packing.
        if current["encoder_version"] == "e204":
            identities.extend(dict(current, encoder_version=version)
                              for version in ("e203", "e202"))
        for identity in identities:
            key = sim_cache_key(env, identity=identity)
            data = managed_directory_path(kind="sim", key=key)
            decision = data / "decisions.pkl"
            lease = lease_managed_path(decision)
            if lease is None:
                continue
            try:
                completion = lease.entry / ".complete.json"
                if not completion.is_file():
                    continue
                marker = json.loads(completion.read_text(encoding="utf-8"))
                managed = json.loads(
                    (lease.entry / ".managed.json").read_text(encoding="utf-8"))
                digest = identity_sha256(identity)
                if (marker.get("schema_version") != CACHE_SCHEMA_VERSION
                        or marker.get("identity") != identity
                        or marker.get("identity_sha256") != digest
                        or marker.get("reuse_token") != digest
                        or not isinstance(marker.get("frames"), int)
                        or marker["frames"] < 1
                        or managed.get("kind") != "sim" or managed.get("key") != key):
                    raise CacheValidationError(f"completed sim identity mismatch: {data}")
                print(f"  pack input: completed {identity['encoder_version']} encode at {data}")
                yield decision
                return
            finally:
                lease.release()
        raise FileNotFoundError(f"no matching complete encode for {self.path}")

    @property
    def artifact_stem(self) -> str:
        """Stable build name derived only from the TOML filename."""
        stem = self.path.stem
        if not _ARTIFACT_STEM_RE.fullmatch(stem):
            raise ValueError(
                f"{self.path}: TOML filename stem must match "
                "[A-Za-z0-9][A-Za-z0-9._-]*")
        return stem

    @property
    def sim_stem(self) -> str:
        """Shared media stem used as the parallel-run isolation key."""
        from cbr_paths import sim_stem
        return sim_stem(
            self.data["source"]["path"],
            self.data["video"]["width"],
            self.data["video"]["height"],
        )

    @property
    def artifact_dir(self) -> Path:
        return ARTIFACT_ROOT / self.artifact_stem

    @property
    def pack_output(self) -> Path:
        return self.artifact_dir / "MOVIE.DAT"

    @property
    def temp_dir(self) -> Path:
        return TEMP_ROOT / self.artifact_stem

    @property
    def build_dir(self) -> Path:
        return self.temp_dir / "build"

    @property
    def disc_staging_dir(self) -> Path:
        return self.temp_dir / "disc"

    @property
    def disc_iso(self) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}.iso"

    @property
    def disc_cue(self) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}.cue"

    # A release build (DEBUG=0) writes its own disc so it never overwrites the
    # DEBUG disc built from the same packed stream.
    @property
    def release_disc_iso(self) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}_release.iso"

    @property
    def release_disc_cue(self) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}_release.cue"

    # Japan keeps the plain release name, matching the Makefile, so the paths
    # every other tool already uses stay valid. Another region gets its own
    # pair rather than overwriting it.
    def region_release_disc_iso(self, region: str) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}{_region_suffix(region)}_release.iso"

    def region_release_disc_cue(self, region: str) -> Path:
        return ARTIFACT_ROOT / f"{self.artifact_stem}{_region_suffix(region)}_release.cue"

    @property
    def analysis_title(self) -> str | None:
        """Profile-authored YouTube title for the analysis render."""
        return self.data.get("youtube", {}).get("analysis_title")

    @property
    def playback_title(self) -> str | None:
        """Profile-authored YouTube title for the playback recording."""
        return self.data.get("youtube", {}).get("playback_title")

    @property
    def source_label(self) -> str | None:
        """One-line English source credit used by the description templates."""
        return self.data.get("youtube", {}).get("source_label")

    @property
    def source_label_ja(self) -> str | None:
        return self.data.get("youtube", {}).get("source_label_ja")

    @property
    def source_url(self) -> str | None:
        """Where the master came from. Optional; not every source has one."""
        return self.data.get("youtube", {}).get("source_url")

    @property
    def source_license(self) -> str | None:
        """One-line English licence notice for a freely licensed master.

        Optional: a source used under a licence that asks for a credit needs
        one, and a source that does not stays silent rather than carrying an
        empty line.
        """
        return self.data.get("youtube", {}).get("source_license")

    @property
    def source_license_ja(self) -> str | None:
        return self.data.get("youtube", {}).get("source_license_ja")

    @property
    def source_license_url(self) -> str | None:
        """Where the licence's own terms are published."""
        return self.data.get("youtube", {}).get("source_license_url")

    @property
    def release_title(self) -> str:
        """Human name for the disc-image release. Falls back to the stem."""
        return self.data.get("release", {}).get("title") or self.artifact_stem

    @property
    def release_title_ja(self) -> str:
        return (self.data.get("release", {}).get("title_ja")
                or self.release_title)


def load_profile(path: str | os.PathLike[str]) -> EncodeProfile:
    profile_path = Path(path).expanduser().resolve()
    raw = profile_path.read_bytes()
    data = tomllib.loads(raw.decode("utf-8"))
    version = data.pop("schema_version", None)
    if version != SCHEMA_VERSION:
        raise ValueError(
            f"{profile_path}: schema_version must be {SCHEMA_VERSION}, got {version!r}")
    unknown_sections = set(data) - set(ALLOWED)
    if unknown_sections:
        raise ValueError(
            f"{profile_path}: unknown sections: {', '.join(sorted(unknown_sections))}")
    for section, values in data.items():
        if not isinstance(values, dict):
            raise ValueError(f"{profile_path}: [{section}] must be a table")
        unknown = set(values) - ALLOWED[section]
        if unknown:
            raise ValueError(
                f"{profile_path}: unknown [{section}] keys: {', '.join(sorted(unknown))}")
    for section, keys in REQUIRED.items():
        missing = keys - set(data.get(section, {}))
        if missing:
            raise ValueError(
                f"{profile_path}: missing [{section}] keys: {', '.join(sorted(missing))}")
    from source_range import frame_range
    frame_range(data["source"])
    parts = data.get("multipart", {}).get("parts")
    if parts is not None and (type(parts) is not int or not 1 <= parts <= MAX_MULTIPART_PARTS):
        raise ValueError(
            f"{profile_path}: multipart.parts must be an integer within 1..{MAX_MULTIPART_PARTS}")
    if int(data["video"]["width"]) % 8 or int(data["video"]["height"]) % 8:
        raise ValueError(f"{profile_path}: video width and height must be multiples of 8")
    if (int(data["video"]["width"]) > av_config.SCREEN_WIDTH
            or int(data["video"]["height"]) > av_config.SCREEN_HEIGHT):
        raise ValueError(
            f"{profile_path}: video {data['video']['width']}x"
            f"{data['video']['height']} exceeds the H40 "
            f"{av_config.SCREEN_WIDTH}x{av_config.SCREEN_HEIGHT} aperture")
    total_tiles = int(data["video"]["width"]) * int(data["video"]["height"]) // 64
    active_tiles = int(data["video"].get("active_tiles", total_tiles))
    if not 1 <= active_tiles <= total_tiles:
        raise ValueError(
            f"{profile_path}: video.active_tiles must be within 1..{total_tiles}")
    if not isinstance(data["encoder"].get("scroll", True), bool):
        raise ValueError(f"{profile_path}: encoder.scroll must be a boolean")
    requested_cold_cap = data["encoder"]["cold_cap"]
    if isinstance(requested_cold_cap, bool) or not isinstance(
            requested_cold_cap, (int, str)):
        raise ValueError(
            f"{profile_path}: encoder.cold_cap must be an integer or a "
            "'vblanks:cap' spec string")
    try:
        cold_ceiling = av_config.cold_cap(requested_cold_cap)
        # A per-interval spec must match the profile's VBlank cadence; fail
        # at profile load instead of deep inside sim/pack.
        av_config.frame_cold_caps(
            2, str(data["source"]["fps"]), requested_cold_cap)
    except ValueError as exc:
        raise ValueError(f"{profile_path}: encoder.cold_cap: {exc}") from exc
    try:
        resources = av_config.ResourceBudget(**data.get("resources", {}))
    except ValueError as exc:
        raise ValueError(f"{profile_path}: {exc}") from exc
    fps_text = str(data["source"]["fps"])
    profile_fps = (
        float(fps_text.split("/")[0]) / float(fps_text.split("/")[1])
        if "/" in fps_text else float(fps_text))
    scheduled_prg_kb = (
        resources.prg_ring_kib
        - av_config.RING_PHYSICAL_GUARD_KB
        - av_config.RING_DELIVERY_GUARD_KB
        - av_config.cadence_jitter_reserve_kb(profile_fps))
    if scheduled_prg_kb <= 0:
        raise ValueError(
            f"{profile_path}: resources.prg_ring_kib "
            f"{resources.prg_ring_kib} leaves no scheduled PrgBuf at "
            f"{fps_text} fps after the guards and jitter reserve")
    if resources.vram_pool_tiles < total_tiles:
        raise ValueError(
            f"{profile_path}: resources.vram_pool_tiles "
            f"{resources.vram_pool_tiles} cannot hold the {total_tiles}-cell "
            "grid's frame 0")
    if cold_ceiling > resources.vram_pool_tiles:
        raise ValueError(
            f"{profile_path}: encoder.cold_cap {cold_ceiling} exceeds "
            f"the {resources.vram_pool_tiles}-tile resident pool")
    cram_priority_search_frames = data.get(
        "encoder", {}).get("cram_quality_priority_search_frames")
    if cram_priority_search_frames is not None:
        if isinstance(cram_priority_search_frames, bool) or not isinstance(
                cram_priority_search_frames, int):
            raise ValueError(
                f"{profile_path}: encoder.cram_quality_priority_search_frames "
                "must be an integer")
        if cram_priority_search_frames < 0:
            raise ValueError(
                f"{profile_path}: encoder.cram_quality_priority_search_frames "
                "must be non-negative")
    if str(data["video"]["fit"]).lower() not in {"pad", "crop"}:
        raise ValueError(f"{profile_path}: video.fit must be 'pad' or 'crop'")
    resize_filter = str(data["video"].get("resize_filter", "lanczos")).lower()
    if resize_filter not in {"area", "bicubic", "bilinear", "lanczos", "neighbor"}:
        raise ValueError(
            f"{profile_path}: video.resize_filter must be area, bicubic, "
            "bilinear, lanczos, or neighbor")
    output_dither = str(
        data["video"].get("output_dither", "bayer")).lower()
    if output_dither not in {
            "bayer", "edge-attenuated-bayer", "none"}:
        raise ValueError(
            f"{profile_path}: video.output_dither must be bayer, "
            "edge-attenuated-bayer, or none")
    youtube = data.get("youtube", {})
    if not isinstance(youtube, dict):
        raise ValueError(f"{profile_path}: [youtube] must be a table")
    for key in ("analysis_title", "playback_title", "source_label",
                "source_label_ja", "source_license", "source_license_ja",
                "source_license_url"):
        if key not in youtube:
            continue
        title = youtube[key]
        if not isinstance(title, str) or not title.strip():
            raise ValueError(
                f"{profile_path}: youtube.{key} must be a non-empty string")
        if "\n" in title:
            raise ValueError(
                f"{profile_path}: youtube.{key} must be a single line")
        if key.endswith("title") and len(title) > 100:
            raise ValueError(
                f"{profile_path}: youtube.{key} is {len(title)} characters; "
                "YouTube truncates a title at 100")
    # A licence notice is only a notice if it says who to credit, under which
    # licence, and where those terms are: the three keys stand or fall
    # together. The English notice carries the licence URL, so a profile that
    # names one must give both languages and the link.
    licence_keys = {"source_license", "source_license_ja", "source_license_url"}
    present = licence_keys & set(youtube)
    if present and present != licence_keys:
        raise ValueError(
            f"{profile_path}: [youtube] has {', '.join(sorted(present))} but "
            f"not {', '.join(sorted(licence_keys - present))}; a source "
            "licence notice needs the credit in both languages and the "
            "licence URL")
    release = data.get("release", {})
    if not isinstance(release, dict):
        raise ValueError(f"{profile_path}: [release] must be a table")
    for key in ("title", "title_ja"):
        if key not in release:
            continue
        title = release[key]
        if not isinstance(title, str) or not title.strip():
            raise ValueError(
                f"{profile_path}: release.{key} must be a non-empty string")
        if "\n" in title:
            raise ValueError(
                f"{profile_path}: release.{key} must be a single line")
    preprocess = data["source"].get("preprocess", {})
    if not isinstance(preprocess, dict):
        raise ValueError(f"{profile_path}: [source.preprocess] must be a table")
    unknown_preprocess = set(preprocess) - {"endpoint_snap", "auto_range"}
    if unknown_preprocess:
        raise ValueError(
            f"{profile_path}: unknown [source.preprocess] keys: "
            f"{', '.join(sorted(unknown_preprocess))}")
    if "endpoint_snap" in preprocess:
        endpoint_snap = preprocess["endpoint_snap"]
        if not isinstance(endpoint_snap, dict):
            raise ValueError(
                f"{profile_path}: [source.preprocess.endpoint_snap] must be a table")
        unknown_snap = set(endpoint_snap) - {"black_max", "white_min"}
        if unknown_snap:
            raise ValueError(
                f"{profile_path}: unknown [source.preprocess.endpoint_snap] keys: "
                f"{', '.join(sorted(unknown_snap))}")
        missing_snap = {"black_max", "white_min"} - set(endpoint_snap)
        if missing_snap:
            raise ValueError(
                f"{profile_path}: missing [source.preprocess.endpoint_snap] keys: "
                f"{', '.join(sorted(missing_snap))}")
        black_max = int(endpoint_snap["black_max"])
        white_min = int(endpoint_snap["white_min"])
        if not 0 <= black_max <= 255 or not 0 <= white_min <= 255:
            raise ValueError(
                f"{profile_path}: endpoint snap limits must be within 0..255")
        if black_max >= white_min:
            raise ValueError(
                f"{profile_path}: endpoint snap black_max must be below white_min")
    if "auto_range" in preprocess and not isinstance(
            preprocess["auto_range"], bool):
        raise ValueError(
            f"{profile_path}: source.preprocess.auto_range must be a boolean")
    source_canvas = data.get("analysis", {}).get("source_canvas")
    if source_canvas is not None:
        if (not isinstance(source_canvas, list) or len(source_canvas) != 2
                or any(isinstance(value, bool) or not isinstance(value, int)
                       or value <= 0 for value in source_canvas)):
            raise ValueError(
                f"{profile_path}: analysis.source_canvas must be "
                "[positive_width, positive_height]")
    profile = EncodeProfile(profile_path, data, hashlib.sha256(raw).hexdigest())
    # Validate the filename while loading so every consumer agrees on paths.
    profile.artifact_stem
    return profile


def apply_profile_env(
        profile: EncodeProfile,
        environ: MutableMapping[str, str] | None = None) -> dict[str, str]:
    """Apply TOML settings; explicit values always override the environment."""
    env = os.environ if environ is None else environ
    # PrgBuf, delivery jitter, and the matching quality capacity are derived
    # from content fps in av_config. Remove retired overrides so a parent shell
    # cannot turn them back into profile/session knobs.
    for retired in (
            "CBRSIM_DITHER",
            "CBRSIM_QUALITY_BUDGET_KB",
            "CBRSIM_RING_CAP_KB",
            "CBRSIM_TANK_KB"):
        env.pop(retired, None)
    applied: dict[str, str] = {}
    # A single-movie profile must not inherit another part's extraction range.
    env.pop("CBRSIM_START_FRAME", None)
    env.pop("CBRSIM_END_FRAME", None)
    # Only the profile's own [resources] may change the physical budget. The
    # default fields stay absent so existing profiles keep their identity.
    for name in av_config.RESOURCE_ENV.values():
        env.pop(name, None)
    resources = profile.resource_budget
    for name, value in av_config.resource_budget_env(resources).items():
        env[name] = value
        applied[name] = value
    if resources.vram_pool_tiles != av_config.DEFAULT_VRAM_PATTERN_POOL_TILES:
        applied["CBRSIM_VRAM_TILES"] = env["CBRSIM_VRAM_TILES"] = str(
            resources.vram_pool_tiles)
    for (section, key), name in ENV_MAP.items():
        values = profile.data.get(section, {})
        if key not in values:
            continue
        value = _toml_scalar(values[key])
        env[name] = value
        applied[name] = value
    # Preserve the diagnostic switch only when TOML leaves scroll unspecified.
    # As in sim, only a literal zero disables it. Key the cache by the result.
    if "CBRSIM_SCROLL" not in applied:
        value = _toml_scalar(env.get("CBRSIM_SCROLL") != "0")
        env["CBRSIM_SCROLL"] = applied["CBRSIM_SCROLL"] = value
    # Profiles without confirmed black-only tiles conservatively use the full
    # output grid. Always overwrite an inherited value so one source cannot
    # silently lend its smaller active area to the next encode.
    if "CBRSIM_ACTIVE_TILES" not in applied:
        video = profile.data["video"]
        value = str(int(video["width"]) * int(video["height"]) // 64)
        env["CBRSIM_ACTIVE_TILES"] = value
        applied["CBRSIM_ACTIVE_TILES"] = value
    for name, value in PROFILE_ENV_DEFAULTS.items():
        if name not in applied:
            env[name] = value
            applied[name] = value
    endpoint_snap = (profile.data["source"].get("preprocess", {})
                     .get("endpoint_snap"))
    if endpoint_snap is not None:
        snap_env = {
            "CBRSIM_PREPROCESS_ENDPOINT_SNAP_BLACK_MAX": endpoint_snap["black_max"],
            "CBRSIM_PREPROCESS_ENDPOINT_SNAP_WHITE_MIN": endpoint_snap["white_min"],
        }
        for name, value in snap_env.items():
            scalar = _toml_scalar(value)
            env[name] = scalar
            applied[name] = scalar
    auto_range = (profile.data["source"].get("preprocess", {})
                  .get("auto_range"))
    if auto_range is not None:
        scalar = _toml_scalar(auto_range)
        env["CBRSIM_PREPROCESS_AUTO_RANGE"] = scalar
        applied["CBRSIM_PREPROCESS_AUTO_RANGE"] = scalar
    env["CBRSIM_CONFIG"] = str(profile.path)
    applied["CBRSIM_CONFIG"] = str(profile.path)
    return applied


def consume_config_arg(
    argv: list[str] | None = None,
    *,
    required: bool = False,
) -> EncodeProfile | None:
    """Consume a required first positional profile and apply it immediately.

    ``sim.py`` and ``render_analysis.py`` evaluate settings at import time, so
    this small pre-parser must run before their other local imports. Import-only
    callers pass ``required=False`` and retain the historical no-profile test
    defaults; executable entry points pass ``required=True``.
    """
    args = sys.argv if argv is None else argv
    if not required:
        return None
    if len(args) < 2:
        raise SystemExit(
            "encode profile is required as the first positional argument: "
            f"{Path(args[0]).name} PROFILE.toml")
    config = args[1]
    if config == "--config" or config.startswith("--config="):
        raise SystemExit(
            "encode profile is positional; do not use --config: "
            f"{Path(args[0]).name} PROFILE.toml")
    if config.startswith("-"):
        raise SystemExit(
            "encode profile must be the first positional argument: "
            f"{Path(args[0]).name} PROFILE.toml")
    del args[1]
    try:
        profile = load_profile(config)
    except (OSError, ValueError, tomllib.TOMLDecodeError) as exc:
        raise SystemExit(f"invalid encode profile: {exc}") from exc
    apply_profile_env(profile)
    # av_config was imported (with this module) before the handoff above.
    # Install the profile's budget before the caller imports any module that
    # derives capacities from it; spawned children read the same environment.
    av_config.apply_resource_budget(av_config.resource_budget_from_env())
    return profile


def profile_identity(profile: EncodeProfile | None) -> dict[str, Any] | None:
    if profile is None:
        return None
    return {"path": str(profile.path), "sha256": profile.sha256,
            "schema_version": SCHEMA_VERSION}


def matches_pack_profile(profile: EncodeProfile, recorded_sha256: str | None) -> bool:
    if recorded_sha256 == profile.sha256:
        return True
    # Authenticate the exact pre-migration spelling of playback metadata so
    # existing decisions remain usable after the change of emulator.
    raw = profile.path.read_bytes()
    if hashlib.sha256(raw).hexdigest() != profile.sha256:
        return False
    previous = raw.decode("utf-8").replace(
        'label = "Custom FMV Codec Playback — SEGA-CD Emulator (BlastEm fork)"',
        'label = "Custom FMV Codec Playback — SEGA-CD Emulator (Genesis Plus GX)"',
    )
    previous = re.sub(
        r'(?m)^(playback_title = "[^"\r\n]+) in the BlastEm fork"(\r?)$',
        r'\1 in Genesis Plus GX"\2', previous,
    )
    return hashlib.sha256(previous.encode("utf-8")).hexdigest() == recorded_sha256


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config")
    output = parser.add_mutually_exclusive_group()
    output.add_argument("--print-env", action="store_true")
    output.add_argument("--print-stem", action="store_true")
    output.add_argument("--print-sim-output", action="store_true")
    output.add_argument("--print-artifacts", action="store_true")
    args = parser.parse_args()
    try:
        profile = load_profile(args.config)
    except (OSError, ValueError, tomllib.TOMLDecodeError) as exc:
        raise SystemExit(str(exc)) from exc
    if args.print_env:
        print(json.dumps(profile.effective_env(), indent=2, sort_keys=True))
    elif args.print_stem:
        print(profile.artifact_stem)
    elif args.print_sim_output:
        print(profile.output_dir)
    elif args.print_artifacts:
        print(json.dumps({
            "stem": profile.artifact_stem,
            "sim": str(profile.output_dir),
            "directory": str(profile.artifact_dir),
            "pack": str(profile.pack_output),
            "temporary": str(profile.temp_dir),
            "build": str(profile.build_dir),
            "disc_staging": str(profile.disc_staging_dir),
            "iso": str(profile.disc_iso),
            "cue": str(profile.disc_cue),
            "release_iso": str(profile.release_disc_iso),
            "release_cue": str(profile.release_disc_cue),
            "analysis_title": profile.analysis_title,
            "playback_title": profile.playback_title,
        }, indent=2, sort_keys=True))
    else:
        print(json.dumps({"path": str(profile.path), "sha256": profile.sha256,
                          "output": str(profile.output_dir),
                          "artifacts": str(profile.artifact_dir)}, indent=2))


if __name__ == "__main__":
    main()
