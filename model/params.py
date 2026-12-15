"""Configuration presets, parameter validation, and modulus loaders."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import json
from pathlib import Path


@dataclass(frozen=True)
class SolverConfig:
    """Architectural configuration for the redundant-limb multi-cycle solver."""

    name: str
    mod_bits: int
    limb_w: int = 16
    redundant_bits: int = 1
    fold_factor: int = 6
    table_chunk_w: int = 9

    def __post_init__(self) -> None:
        if self.mod_bits <= 0 or self.mod_bits % self.limb_w != 0:
            raise ValueError(
                f"mod_bits ({self.mod_bits}) must be a positive multiple of limb_w ({self.limb_w})"
            )
        if self.limb_w < 4:
            raise ValueError(f"limb_w ({self.limb_w}) must be >= 4")
        if self.redundant_bits < 1:
            raise ValueError(f"redundant_bits ({self.redundant_bits}) must be >= 1")
        if self.fold_factor < 1 or self.base_limbs % self.fold_factor != 0:
            raise ValueError(
                f"base_limbs ({self.base_limbs}) must be divisible by fold_factor ({self.fold_factor})"
            )
        if self.window_limbs < 2:
            raise ValueError(
                f"window_limbs ({self.window_limbs}) must be >= 2 so lower-window spill stays isolated to m=0"
            )
        if self.table_chunk_w < 1 or self.table_chunk_w > self.limb_bits:
            raise ValueError(
                f"table_chunk_w ({self.table_chunk_w}) must be in [1, {self.limb_bits}]"
            )

    @property
    def base_limbs(self) -> int:
        return self.mod_bits // self.limb_w

    @property
    def num_limbs(self) -> int:
        """Total limbs including 1 guard limb above mod_bits."""
        return self.base_limbs + 1

    @property
    def window_limbs(self) -> int:
        """Number of columns K_L processed per squarer cycle per half."""
        return self.base_limbs // self.fold_factor

    @property
    def reduce_limbs(self) -> int:
        """Number of redundant limbs reduced per Horner window step (K_L + 3)."""
        return self.window_limbs + 3

    @property
    def limb_bits(self) -> int:
        """Physical bit width of a redundant unsigned limb (w + r)."""
        return self.limb_w + self.redundant_bits

    @property
    def limb_max(self) -> int:
        return (1 << self.limb_bits) - 1

    @property
    def base_mask(self) -> int:
        return (1 << self.limb_w) - 1

    @property
    def chunk_specs(self) -> tuple[tuple[int, int], ...]:
        """Partition a limb_bits-wide value into (bit_offset, bit_width) lookup chunks."""
        specs: list[tuple[int, int]] = []
        offset = 0
        remaining = self.limb_bits
        while remaining > 0:
            width = min(self.table_chunk_w, remaining)
            specs.append((offset, width))
            offset += width
            remaining -= width
        return tuple(specs)


def _make_synthetic_odd_modulus(bits: int, tag: bytes) -> int:
    """Deterministically derive an odd composite test modulus with MSB set.

    NOTE: This produces synthetic test moduli ONLY for model/RTL verification,
    never the official MIT CSAIL 2019 modulus.
    """
    digest_chunks: list[bytes] = []
    counter = 0
    needed_bytes = (bits + 7) // 8
    while sum(len(c) for c in digest_chunks) < needed_bytes:
        h = hashlib.sha256(tag + counter.to_bytes(4, "big")).digest()
        digest_chunks.append(h)
        counter += 1
    raw = int.from_bytes(b"".join(digest_chunks)[:needed_bytes], "big")
    mask = (1 << bits) - 1
    n = (raw & mask) | (1 << (bits - 1)) | 1
    # Ensure non-trivial composite-looking structure with high and low entropy.
    if n % 3 == 0:
        n += 2
    return n


# Deterministic synthetic odd test moduli (NOT the official CSAIL 2019 modulus).
TEST_MODULUS_128: int = _make_synthetic_odd_modulus(128, b"fpga-csail2019-test-128")
TEST_MODULUS_256: int = _make_synthetic_odd_modulus(256, b"fpga-csail2019-test-256")
TEST_MODULUS_3072: int = _make_synthetic_odd_modulus(3072, b"fpga-csail2019-test-3072")


TINY_128_M4 = SolverConfig(
    name="tiny128",
    mod_bits=128,
    limb_w=16,
    redundant_bits=1,
    fold_factor=4,
    table_chunk_w=8,
)

SMALL_256_M4 = SolverConfig(
    name="small256",
    mod_bits=256,
    limb_w=16,
    redundant_bits=1,
    fold_factor=4,
    table_chunk_w=9,
)

CSAIL2019_3072_M6 = SolverConfig(
    name="csail3072_m6",
    mod_bits=3072,
    limb_w=16,
    redundant_bits=1,
    fold_factor=6,
    table_chunk_w=9,
)

CSAIL2019_3072_M4 = SolverConfig(
    name="csail3072_m4",
    mod_bits=3072,
    limb_w=16,
    redundant_bits=1,
    fold_factor=4,
    table_chunk_w=9,
)

PRESETS: dict[str, SolverConfig] = {
    TINY_128_M4.name: TINY_128_M4,
    SMALL_256_M4.name: SMALL_256_M4,
    CSAIL2019_3072_M6.name: CSAIL2019_3072_M6,
    CSAIL2019_3072_M4.name: CSAIL2019_3072_M4,
}


def get_default_modulus(mod_bits: int) -> int:
    """Return the built-in synthetic test modulus for a preset bit width."""
    mapping = {
        128: TEST_MODULUS_128,
        256: TEST_MODULUS_256,
        3072: TEST_MODULUS_3072,
    }
    if mod_bits not in mapping:
        raise ValueError(f"No built-in synthetic test modulus for {mod_bits} bits")
    return mapping[mod_bits]


def load_modulus_from_file(path: str | Path) -> int:
    """Load an integer modulus from decimal text, 0x-hex text, or JSON ({'n': ...})."""
    p = Path(path)
    text = p.read_text(encoding="utf-8").strip()
    if p.suffix.lower() == ".json" or text.startswith("{"):
        payload = json.loads(text)
        if "n" not in payload:
            raise ValueError(f"JSON modulus file {p} must contain an 'n' field")
        raw = payload["n"]
        if isinstance(raw, int):
            return raw
        if isinstance(raw, str):
            text = raw.strip()
        else:
            raise ValueError(f"Unsupported type for 'n' in {p}: {type(raw).__name__}")
    # Strip optional whitespace or underscores inside multi-line numbers.
    compact = "".join(text.split()).replace("_", "")
    if compact.lower().startswith("0x"):
        return int(compact, 16)
    return int(compact, 10)
