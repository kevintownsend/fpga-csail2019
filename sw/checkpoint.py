"""Atomic SHA-256 verified checkpoint & milestone persistence for fpga-csail2019."""

from __future__ import annotations

from dataclasses import asdict, dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
from typing import Any, Sequence

from model.params import SolverConfig

CSAIL2019_MILESTONES: tuple[int, ...] = tuple(1 << k for k in range(28, 56))
CHECKPOINT_SCHEMA_VERSION = 1


def modulus_sha256_hex(modulus: int) -> str:
    """Return canonical SHA-256 hex digest of an integer modulus."""
    n_bytes = max(1, (modulus.bit_length() + 7) // 8)
    return hashlib.sha256(modulus.to_bytes(n_bytes, "big")).hexdigest()


def canonicalize_limbs(limbs: Sequence[int], limb_w: int, modulus: int) -> int:
    """Evaluate redundant unsigned limbs and reduce modulo n."""
    total = 0
    for j, val in enumerate(limbs):
        total += int(val) << (j * limb_w)
    return total % modulus


def _compute_payload_checksum(payload_without_checksum: dict[str, Any]) -> str:
    canonical = json.dumps(
        payload_without_checksum,
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return hashlib.sha256(canonical).hexdigest()


@dataclass(frozen=True)
class Checkpoint:
    """Persistent solver checkpoint containing both redundant limbs and canonical W(i)."""

    schema_version: int
    created_utc: str
    preset: str
    is_synthetic_modulus: bool
    modulus_sha256: str
    mod_bits: int
    limb_w: int
    redundant_bits: int
    num_limbs: int
    iteration: int
    target_iter: int
    canonical_w_hex: str
    redundant_limbs_hex: list[str]
    milestone: bool
    checksum_sha256: str

    @property
    def canonical_w(self) -> int:
        return int(self.canonical_w_hex, 16)

    @property
    def redundant_limbs(self) -> list[int]:
        return [int(x, 16) for x in self.redundant_limbs_hex]


def make_checkpoint(
    cfg: SolverConfig,
    modulus: int,
    iteration: int,
    target_iter: int,
    limbs: Sequence[int],
    milestone: bool = False,
    is_synthetic_modulus: bool = False,
    preset_name: str | None = None,
) -> Checkpoint:
    """Create a checksummed Checkpoint from redundant FPGA limbs."""
    if len(limbs) != cfg.num_limbs:
        raise ValueError(f"Expected {cfg.num_limbs} limbs, got {len(limbs)}")
    for idx, val in enumerate(limbs):
        if val < 0 or val > cfg.limb_max:
            raise ValueError(f"Limb[{idx}]={val} out of [0, {cfg.limb_max}]")

    hex_w = (cfg.limb_bits + 3) // 4
    w_mod = canonicalize_limbs(limbs, cfg.limb_w, modulus)
    payload: dict[str, Any] = {
        "schema_version": CHECKPOINT_SCHEMA_VERSION,
        "created_utc": datetime.now(timezone.utc).isoformat(),
        "preset": preset_name if preset_name is not None else cfg.name,
        "is_synthetic_modulus": bool(is_synthetic_modulus),
        "modulus_sha256": modulus_sha256_hex(modulus),
        "mod_bits": cfg.mod_bits,
        "limb_w": cfg.limb_w,
        "redundant_bits": cfg.redundant_bits,
        "num_limbs": cfg.num_limbs,
        "iteration": int(iteration),
        "target_iter": int(target_iter),
        "canonical_w_hex": f"0x{w_mod:x}",
        "redundant_limbs_hex": [f"0x{int(x):0{hex_w}x}" for x in limbs],
        "milestone": bool(milestone),
    }
    checksum = _compute_payload_checksum(payload)
    return Checkpoint(checksum_sha256=checksum, **payload)


def save_checkpoint_atomic(path: str | Path, ckpt: Checkpoint) -> Path:
    """Atomically write checkpoint JSON (temp file + fsync + os.replace)."""
    dest = Path(path)
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.tmp.{os.getpid()}")
    data = json.dumps(asdict(ckpt), indent=2) + "\n"
    with tmp.open("w", encoding="utf-8") as fh:
        fh.write(data)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, dest)
    return dest


def load_checkpoint(
    path: str | Path,
    expected_modulus: int | None = None,
    expected_cfg: SolverConfig | None = None,
) -> Checkpoint:
    """Load and cryptographically verify a checkpoint JSON file."""
    src = Path(path)
    raw = json.loads(src.read_text(encoding="utf-8"))
    if raw.get("schema_version") != CHECKPOINT_SCHEMA_VERSION:
        raise ValueError(
            f"Unsupported checkpoint schema_version={raw.get('schema_version')} in {src}"
        )

    expected_checksum = raw.get("checksum_sha256")
    payload = {k: v for k, v in raw.items() if k != "checksum_sha256"}
    actual_checksum = _compute_payload_checksum(payload)
    if expected_checksum != actual_checksum:
        raise ValueError(f"Checkpoint checksum mismatch in {src}")

    ckpt = Checkpoint(**raw)
    if len(ckpt.redundant_limbs_hex) != ckpt.num_limbs:
        raise ValueError(
            f"Checkpoint limb count mismatch: {len(ckpt.redundant_limbs_hex)} != {ckpt.num_limbs}"
        )

    limb_max = (1 << (ckpt.limb_w + ckpt.redundant_bits)) - 1
    limbs = ckpt.redundant_limbs
    for idx, val in enumerate(limbs):
        if val < 0 or val > limb_max:
            raise ValueError(f"Checkpoint limb[{idx}]={val} out of [0, {limb_max}]")

    if expected_cfg is not None:
        if (
            ckpt.mod_bits != expected_cfg.mod_bits
            or ckpt.limb_w != expected_cfg.limb_w
            or ckpt.redundant_bits != expected_cfg.redundant_bits
            or ckpt.num_limbs != expected_cfg.num_limbs
        ):
            raise ValueError(
                f"Checkpoint geometry ({ckpt.mod_bits}b, w={ckpt.limb_w}, r={ckpt.redundant_bits}, "
                f"L={ckpt.num_limbs}) does not match config ({expected_cfg.mod_bits}b, "
                f"w={expected_cfg.limb_w}, r={expected_cfg.redundant_bits}, L={expected_cfg.num_limbs})"
            )

    if expected_modulus is not None:
        exp_hash = modulus_sha256_hex(expected_modulus)
        if ckpt.modulus_sha256 != exp_hash:
            raise ValueError("Checkpoint modulus_sha256 does not match expected modulus")
        recomputed = canonicalize_limbs(limbs, ckpt.limb_w, expected_modulus)
        if recomputed != ckpt.canonical_w:
            raise ValueError("Checkpoint canonical_w_hex does not match redundant limbs mod n")

    return ckpt
