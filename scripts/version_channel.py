#!/usr/bin/env python3
"""Classify the release channel a store's app-version string names.

App versions come from unrelated publishers, so there is no fixed position for a
channel marker: Twitter writes ``12.58.0-alpha.01`` / ``12.54.4-prod.01``, Discord
writes ``349.9 - Stable``, and Instagram writes bare ``460.0.0.45.74``. Detection is
therefore a delimited token search anywhere in the version string, never a raw
substring (``alphabet``/``arch``/``device``/``express`` must not classify) and never
over the whole page title (an app named "Alpha ..." is not a prerelease).

``scripts/utils.sh`` keeps the same vocabulary and delimiter rule in shell for the
watcher/build filters; ``.github/traces/test_version_channels.sh`` asserts both sides
classify the same table identically.
"""
import re

PRE_RELEASE_MARKERS = (
    "dev",
    "alpha",
    "beta",
    "rc",
    "pre",
    "preview",
    "experimental",
    "exp",
    "secondary",
)
STABLE_MARKERS = ("stable", "prod", "production", "release", "final", "ga")

# Longest alternative first so `experimental` wins over `exp` and `preview` over `pre`.
_ALL_MARKERS = tuple(
    sorted(set(PRE_RELEASE_MARKERS + STABLE_MARKERS), key=len, reverse=True)
)

# A marker is its own component: opened by start/separator/paren and closed by a
# non-letter (digit, dot, separator, paren, end), matching the guarded-token rule used
# for patch-source tags in `.github/scripts/channels.py`.
CHANNEL_PATTERN = (
    r"(?:^|[-._\s(])(" + "|".join(_ALL_MARKERS) + r")(?=[^a-zA-Z]|$)"
)
_CHANNEL_RE = re.compile(CHANNEL_PATTERN, re.IGNORECASE)

CHANNEL_RANK = {
    "dev": 0,
    "exp": 0,
    "experimental": 0,
    "alpha": 1,
    "secondary": 1,
    "beta": 2,
    "pre": 3,
    "preview": 3,
    "rc": 4,
    "stable": 5,
    "prod": 5,
    "production": 5,
    "release": 5,
    "final": 5,
    "ga": 5,
}
STABLE_RANK = 5


def channel_of(version: str) -> str | None:
    """The lowercase channel token in `version`, or None when it names none."""
    m = _CHANNEL_RE.search(version or "")
    return m.group(1).lower() if m else None


def is_prerelease(version: str) -> bool:
    """True when `version` carries a prerelease channel token as its own component."""
    return channel_of(version) in PRE_RELEASE_MARKERS


def channel_rank(version: str) -> int:
    """Ordering rank for the channel: lower is earlier, 5 is stable/no marker."""
    return CHANNEL_RANK.get(channel_of(version), STABLE_RANK)
