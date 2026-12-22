"""BAR0 OCL AXI4-Lite register definitions matching csail2019_ocl_regs.sv."""

from __future__ import annotations

from dataclasses import dataclass
from enum import IntEnum

from model.params import SolverConfig

BUILD_MAGIC = 0xC5
REGMAP_VERSION = 0x1

# Core clock frequencies (MHz) indexed by CLK_CFG[3:0] (CLK_CFG_ID)
CLK_CFG_FREQ_MHZ: dict[int, float] = {
    0: 250.0,
    1: 200.0,
    2: 187.5,
    3: 125.0,
}


def clk_freq_mhz(clk_cfg_id: int) -> float:
    """Return nominal core clock frequency in MHz for a CLK_CFG_ID value."""
    return CLK_CFG_FREQ_MHZ.get(clk_cfg_id, 250.0)

# Byte offsets inside AppPF BAR0 (OCL AXI4-Lite slave)
REG_CTRL = 0x0000
REG_STATUS = 0x0004
REG_BUILD_ID = 0x0008
REG_CLK_CFG = 0x000C
REG_TARGET_ITER_LO = 0x0010
REG_TARGET_ITER_HI = 0x0014
REG_CURR_ITER_LO = 0x0018
REG_CURR_ITER_HI = 0x001C
REG_CHKPT_INT_LO = 0x0020
REG_CHKPT_INT_HI = 0x0024
REG_TABLE_SEL = 0x0028
REG_TABLE_ADDR = 0x002C
REG_TABLE_WORD_IDX = 0x0030
REG_TABLE_WDATA = 0x0034
REG_TABLE_CMD = 0x0038
REG_STATE_BASE = 0x0400
REG_STATE_END = 0x07FC

# CTRL bits (0x0000)
CTRL_START = 1 << 0
CTRL_PAUSE_REQ = 1 << 1
CTRL_RESUME = 1 << 2
CTRL_SOFT_RESET = 1 << 3

# STATUS bits (0x0004)
STATUS_STATE_MASK = 0x3
STATUS_TABLES_LOADED = 1 << 2
STATUS_ROM_MODE = 1 << 3
STATUS_PAUSE_REQ = 1 << 4

# TABLE_CMD bits (0x0038)
TABLE_CMD_WR_STROBE = 1 << 0
TABLE_CMD_COMMIT_VALID = 1 << 1
TABLE_CMD_AUTO_INC_EN = 1 << 2


def state_limb_addr(idx: int) -> int:
    """Return BAR0 byte offset for STATE_LIMB[idx]."""
    if idx < 0 or idx > 255:
        raise ValueError(f"Limb index out of BAR0 range [0, 255]: {idx}")
    return REG_STATE_BASE + (4 * idx)


class SolverState(IntEnum):
    """Hardware FSM states exposed in STATUS[1:0]."""

    IDLE = 0
    RUN = 1
    PAUSED = 2
    DONE = 3


@dataclass(frozen=True)
class BuildInfo:
    """Decoded BUILD_ID (0x0008) and CLK_CFG (0x000C) hardware metadata."""

    raw_build_id: int
    raw_clk_cfg: int
    magic: int
    version: int
    fold_factor: int
    num_limbs: int
    read_phases: int
    table_chunk_w: int
    mod_bits: int
    cyc_per_iter: int
    limb_w: int
    redundant_bits: int
    clk_cfg_id: int

    def to_solver_config(self, name: str = "fpga") -> SolverConfig:
        """Construct a matching SolverConfig from hardware metadata."""
        cfg = SolverConfig(
            name=name,
            mod_bits=self.mod_bits,
            limb_w=self.limb_w,
            redundant_bits=self.redundant_bits,
            fold_factor=self.fold_factor,
            table_chunk_w=self.table_chunk_w,
        )
        if cfg.num_limbs != self.num_limbs:
            raise ValueError(
                f"Hardware num_limbs={self.num_limbs} does not match derived {cfg.num_limbs}"
            )
        return cfg


@dataclass(frozen=True)
class StatusInfo:
    """Decoded STATUS (0x0004) register snapshot."""

    raw: int
    state: SolverState
    tables_loaded: bool
    rom_mode: bool
    pause_req: bool


def encode_build_id(cfg: SolverConfig, read_phases: int = 1) -> int:
    """Encode BUILD_ID word identically to csail2019_ocl_regs.sv."""
    return (
        ((BUILD_MAGIC & 0xFF) << 24)
        | ((REGMAP_VERSION & 0xF) << 20)
        | ((cfg.fold_factor & 0xF) << 16)
        | ((cfg.num_limbs & 0xFF) << 8)
        | ((read_phases & 0xF) << 4)
        | (cfg.table_chunk_w & 0xF)
    )


def encode_clk_cfg(cfg: SolverConfig, read_phases: int = 1, clk_cfg_id: int = 0) -> int:
    """Encode CLK_CFG word identically to csail2019_ocl_regs.sv."""
    cyc_per_iter = cfg.fold_factor * (read_phases + 7) + 8
    return (
        ((cfg.mod_bits & 0xFFF) << 20)
        | ((cyc_per_iter & 0xFF) << 12)
        | ((cfg.limb_w & 0x1F) << 7)
        | ((cfg.redundant_bits & 0x7) << 4)
        | (clk_cfg_id & 0xF)
    )


def decode_build_info(build_id: int, clk_cfg: int) -> BuildInfo:
    """Decode and validate BUILD_ID and CLK_CFG words."""
    magic = (build_id >> 24) & 0xFF
    version = (build_id >> 20) & 0xF
    if magic != BUILD_MAGIC:
        raise ValueError(
            f"Unexpected BUILD_ID magic 0x{magic:02X} (expected 0x{BUILD_MAGIC:02X})"
        )
    if version != REGMAP_VERSION:
        raise ValueError(
            f"Unsupported register map version {version} (expected {REGMAP_VERSION})"
        )
    return BuildInfo(
        raw_build_id=build_id,
        raw_clk_cfg=clk_cfg,
        magic=magic,
        version=version,
        fold_factor=(build_id >> 16) & 0xF,
        num_limbs=(build_id >> 8) & 0xFF,
        read_phases=(build_id >> 4) & 0xF,
        table_chunk_w=build_id & 0xF,
        mod_bits=(clk_cfg >> 20) & 0xFFF,
        cyc_per_iter=(clk_cfg >> 12) & 0xFF,
        limb_w=(clk_cfg >> 7) & 0x1F,
        redundant_bits=(clk_cfg >> 4) & 0x7,
        clk_cfg_id=clk_cfg & 0xF,
    )


def decode_status(raw: int) -> StatusInfo:
    """Decode a 32-bit STATUS word."""
    return StatusInfo(
        raw=raw,
        state=SolverState(raw & STATUS_STATE_MASK),
        tables_loaded=(raw & STATUS_TABLES_LOADED) != 0,
        rom_mode=(raw & STATUS_ROM_MODE) != 0,
        pause_req=(raw & STATUS_PAUSE_REQ) != 0,
    )
