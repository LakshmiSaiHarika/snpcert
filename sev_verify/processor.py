"""Identify the host processor generation and decide which tests it supports.

Certification manifests declare the oldest processor generation that supports
the features they test (``min_processor``), for the whole manifest and
optionally per test. Before anything runs, the harness reads the host CPU and
excludes tests whose feature is newer than the host, listing them in the
console log and the result files rather than letting them fail on hardware
that cannot pass them.

Generation names come from :data:`attestation_report.SUPPORTED_GENERATIONS`, so
the CPUID family/model table lives in one place. This module adds only the
feature ordering between generations.
"""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path

from .attestation_report import ReportUnsupportedCpu, resolve_generation

#: Feature tier of each generation. A generation supports every feature of its
#: own tier and the tiers below it. Generations built on the same core share a
#: tier: Genoa and Bergamo/Siena are all Zen 4.
#:
#: Every name in ``SUPPORTED_GENERATIONS`` needs an entry here. A host whose
#: generation has no tier is treated as unrecognised (see :meth:`HostProcessor.supports`).
GENERATION_TIERS: dict[str, int] = {
    "Milan": 0,
    "Genoa": 1,
    "Bergamo/Siena": 1,
    "Turin": 2,
}


def canonical_generation(name: str) -> str:
    """Return the canonical spelling of a generation name, matched case-insensitively.

    Raises:
        ValueError: *name* is not in :data:`GENERATION_TIERS`.
    """
    wanted = name.strip().lower()
    for known in GENERATION_TIERS:
        if known.lower() == wanted:
            return known
    raise ValueError(
        f"unknown processor generation {name!r}; "
        f"expected one of {list(GENERATION_TIERS)}"
    )


def generation_tier(name: str) -> int:
    """Feature tier of a canonical generation name."""
    return GENERATION_TIERS[name]


@dataclass(frozen=True)
class HostProcessor:
    """The host CPU as far as test selection is concerned."""

    model_name: str | None = None
    family: int | None = None
    model: int | None = None
    #: Canonical generation name, or ``None`` when it could not be determined.
    generation: str | None = None
    #: Why ``generation`` is ``None``, when it is.
    note: str | None = None

    def supports(self, min_processor: str | None) -> bool:
        """True if a test requiring *min_processor* can run on this host.

        An unrecognised host supports everything: excluding a test needs a
        tier to compare against, and running it is what the harness did before
        processor-based selection existed.
        """
        if min_processor is None or self.generation is None:
            return True
        return generation_tier(self.generation) >= generation_tier(min_processor)

    def describe(self) -> str:
        """One-line summary for the console header."""
        name = self.model_name or "unknown CPU"
        if self.generation is None:
            return f"{name} (generation unknown)"
        return f"{name} ({self.generation})"

    def environment(self) -> dict[str, str | None]:
        """Fields merged into the result files' ``environment`` block."""
        return {
            "cpu_model_name": self.model_name,
            "cpu_family": f"0x{self.family:02X}" if self.family is not None else None,
            "cpu_model": f"0x{self.model:02X}" if self.model is not None else None,
            "processor_generation": self.generation,
        }


def detect_host_processor(cpuinfo: Path = Path("/proc/cpuinfo")) -> HostProcessor:
    """Read the first processor block of *cpuinfo* and resolve its generation.

    Never raises: anything that prevents resolving a generation is recorded in
    :attr:`HostProcessor.note`, and the harness then runs every test.
    """
    fields: dict[str, str] = {}
    try:
        with open(cpuinfo, encoding="utf-8") as f:
            for line in f:
                key, sep, value = line.partition(":")
                if not sep:
                    # A blank line ends the first processor's block.
                    if fields:
                        break
                    continue
                key = key.strip()
                if key in ("cpu family", "model", "model name"):
                    fields.setdefault(key, value.strip())
    except OSError as exc:
        return HostProcessor(note=f"could not read {cpuinfo}: {exc}")

    model_name = fields.get("model name")
    try:
        family = int(fields["cpu family"])
        model = int(fields["model"])
    except (KeyError, ValueError):
        return HostProcessor(
            model_name=model_name,
            note=f"could not determine CPU family/model from {cpuinfo}",
        )

    try:
        generation, _ = resolve_generation(family, model)
    except ReportUnsupportedCpu:
        return HostProcessor(
            model_name=model_name, family=family, model=model,
            note=f"CPU family 0x{family:02X} model 0x{model:02X} is not a known "
                 f"AMD EPYC generation",
        )

    if generation not in GENERATION_TIERS:
        return HostProcessor(
            model_name=model_name, family=family, model=model,
            note=f"no feature tier recorded for {generation} "
                 f"(see GENERATION_TIERS in sev_verify/processor.py)",
        )

    return HostProcessor(
        model_name=model_name, family=family, model=model, generation=generation,
    )
