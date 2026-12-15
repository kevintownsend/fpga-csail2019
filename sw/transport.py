"""BAR0 MMIO transport backends: AWS fpga_pci ctypes wrapper and bit-exact mock."""

from __future__ import annotations

from abc import ABC, abstractmethod
import ctypes
import math
from pathlib import Path
from typing import Sequence

from model.params import SolverConfig
from model.solver_model import RedundantSquarerModel

from . import regs


class Bar0Transport(ABC):
    """Abstract 32-bit MMIO transport for AppPF BAR0 OCL registers."""

    @abstractmethod
    def peek32(self, offset: int) -> int:
        """Read a 32-bit word at a 4-byte aligned BAR0 offset."""

    @abstractmethod
    def poke32(self, offset: int, value: int) -> None:
        """Write a 32-bit word at a 4-byte aligned BAR0 offset."""

    def burst_write_table(self, table_sel: int, words: Sequence[int]) -> None:
        """Load one full lookup table using TABLE_CMD.AUTO_INC_EN=1."""
        self.poke32(regs.REG_TABLE_CMD, regs.TABLE_CMD_AUTO_INC_EN)
        self.poke32(regs.REG_TABLE_SEL, table_sel)
        self.poke32(regs.REG_TABLE_ADDR, 0)
        self.poke32(regs.REG_TABLE_WORD_IDX, 0)
        for word in words:
            self.poke32(regs.REG_TABLE_WDATA, int(word) & 0xFFFF_FFFF)

    def close(self) -> None:
        """Release any underlying device resources."""

    def __enter__(self) -> "Bar0Transport":
        return self

    def __exit__(self, exc_type: object, exc: object, tb: object) -> None:
        self.close()


class _CsailBuildInfoC(ctypes.Structure):
    _fields_ = [
        ("raw_build_id", ctypes.c_uint32),
        ("raw_clk_cfg", ctypes.c_uint32),
        ("magic", ctypes.c_uint8),
        ("version", ctypes.c_uint8),
        ("fold_factor", ctypes.c_uint8),
        ("num_limbs", ctypes.c_uint16),
        ("read_phases", ctypes.c_uint8),
        ("table_chunk_w", ctypes.c_uint8),
        ("mod_bits", ctypes.c_uint16),
        ("cyc_per_iter", ctypes.c_uint16),
        ("limb_w", ctypes.c_uint8),
        ("redundant_bits", ctypes.c_uint8),
        ("clk_cfg_id", ctypes.c_uint8),
    ]


class _CsailDevC(ctypes.Structure):
    _fields_ = [
        ("slot_id", ctypes.c_int),
        ("bar_handle", ctypes.c_int),
        ("is_open", ctypes.c_int),
        ("info", _CsailBuildInfoC),
    ]


class AwsFpgaPciTransport(Bar0Transport):
    """BAR0 transport backed by libcsail2019_pci.so (AWS F2 fpga_pci / fpga_mgmt)."""

    _DEFAULT_LIB = (
        Path(__file__).resolve().parents[1]
        / "aws"
        / "cl_csail2019"
        / "software"
        / "runtime"
        / "libcsail2019_pci.so"
    )

    def __init__(self, slot_id: int = 0, lib_path: str | Path | None = None) -> None:
        resolved = Path(lib_path) if lib_path is not None else self._DEFAULT_LIB
        if not resolved.exists():
            raise FileNotFoundError(
                f"C runtime shared library not found at {resolved}. "
                "Build it via `make -C aws/cl_csail2019/software/runtime`."
            )
        self._lib = ctypes.CDLL(str(resolved))
        self._bind_symbols()
        self._dev = _CsailDevC()
        self._closed = True
        rc = self._lib.csail2019_open(int(slot_id), ctypes.byref(self._dev))
        if rc != 0:
            raise RuntimeError(f"csail2019_open(slot_id={slot_id}) failed with code {rc}")
        self._closed = False

    def _bind_symbols(self) -> None:
        dev_p = ctypes.POINTER(_CsailDevC)
        u32_p = ctypes.POINTER(ctypes.c_uint32)

        self._lib.csail2019_open.argtypes = [ctypes.c_int, dev_p]
        self._lib.csail2019_open.restype = ctypes.c_int

        self._lib.csail2019_close.argtypes = [dev_p]
        self._lib.csail2019_close.restype = None

        self._lib.csail2019_peek32.argtypes = [dev_p, ctypes.c_uint32, u32_p]
        self._lib.csail2019_peek32.restype = ctypes.c_int

        self._lib.csail2019_poke32.argtypes = [dev_p, ctypes.c_uint32, ctypes.c_uint32]
        self._lib.csail2019_poke32.restype = ctypes.c_int

        self._lib.csail2019_load_table_burst.argtypes = [
            dev_p,
            ctypes.c_uint32,
            u32_p,
            ctypes.c_size_t,
        ]
        self._lib.csail2019_load_table_burst.restype = ctypes.c_int

    def peek32(self, offset: int) -> int:
        val = ctypes.c_uint32(0)
        rc = self._lib.csail2019_peek32(
            ctypes.byref(self._dev), int(offset) & 0xFFFF_FFFF, ctypes.byref(val)
        )
        if rc != 0:
            raise RuntimeError(f"csail2019_peek32(0x{offset:04X}) failed with code {rc}")
        return int(val.value)

    def poke32(self, offset: int, value: int) -> None:
        rc = self._lib.csail2019_poke32(
            ctypes.byref(self._dev), int(offset) & 0xFFFF_FFFF, int(value) & 0xFFFF_FFFF
        )
        if rc != 0:
            raise RuntimeError(f"csail2019_poke32(0x{offset:04X}) failed with code {rc}")

    def burst_write_table(self, table_sel: int, words: Sequence[int]) -> None:
        arr_type = ctypes.c_uint32 * len(words)
        buf = arr_type(*(int(w) & 0xFFFF_FFFF for w in words))
        rc = self._lib.csail2019_load_table_burst(
            ctypes.byref(self._dev), int(table_sel) & 0xFFFF_FFFF, buf, len(words)
        )
        if rc != 0:
            raise RuntimeError(
                f"csail2019_load_table_burst(table_sel={table_sel}) failed with code {rc}"
            )

    def close(self) -> None:
        if not self._closed:
            self._lib.csail2019_close(ctypes.byref(self._dev))
            self._closed = True


class MockOclTransport(Bar0Transport):
    """Bit-exact behavioral BAR0 register & squaring model for offline tests/CLI.

    When `rom_mode=False`, loaded lookup words are stored directly into raw table RAM
    via TABLE_* registers and decoded back into limbs before execution, ensuring the host
    driver's BAR0 table serialization matches RTL expectations end-to-end.
    """

    def __init__(
        self,
        cfg: SolverConfig,
        modulus: int,
        read_phases: int = 1,
        rom_mode: bool = False,
        clk_cfg_id: int = 0,
        step_on_status_poll: bool = False,
    ) -> None:
        self.cfg = cfg
        self.modulus = modulus
        self.read_phases = read_phases
        self.rom_mode = rom_mode
        self.clk_cfg_id = clk_cfg_id
        self.step_on_status_poll = step_on_status_poll

        self._model = RedundantSquarerModel(cfg, modulus)
        self._build_id = regs.encode_build_id(cfg, read_phases=read_phases)
        self._clk_cfg = regs.encode_clk_cfg(cfg, read_phases=read_phases, clk_cfg_id=clk_cfg_id)

        self._words_per_entry = math.ceil(cfg.mod_bits / 32)
        self._num_chunks = len(cfg.chunk_specs)
        self._num_tables = cfg.reduce_limbs * self._num_chunks
        self._raw_tables: list[list[list[int]]] = []
        for _u in range(cfg.reduce_limbs):
            for _offset, width in cfg.chunk_specs:
                depth = 1 << width
                self._raw_tables.append([[0] * self._words_per_entry for _ in range(depth)])

        self._state = regs.SolverState.IDLE
        self._tables_loaded = bool(rom_mode)
        self._pause_req = False
        self._auto_inc_en = False
        self._target_iter = 0
        self._curr_iter = 0
        self._chkpt_int = 0
        self._chkpt_rem = 0
        self._curr_iter_hi_shadow = 0
        self._curr_iter_shadow_valid = False

        self._tbl_sel = 0
        self._tbl_addr = 0
        self._tbl_word_idx = 0
        self._tbl_wdata = 0
        self._limbs = [0] * cfg.num_limbs

    def _sync_tables_to_model(self) -> None:
        """Reconstruct ReductionTables from raw BAR0-written words when rom_mode=False."""
        if self.rom_mode:
            return
        w = self.cfg.limb_w
        mask = self.cfg.base_mask
        tsel = 0
        for u in range(self.cfg.reduce_limbs):
            for p, (_offset, width) in enumerate(self.cfg.chunk_specs):
                depth = 1 << width
                decoded_entries: list[tuple[int, ...]] = []
                for addr in range(depth):
                    words = self._raw_tables[tsel][addr]
                    val = 0
                    for w_idx, word in enumerate(words):
                        val |= (word & 0xFFFF_FFFF) << (32 * w_idx)
                    decoded_entries.append(
                        tuple((val >> (j * w)) & mask for j in range(self.cfg.base_limbs))
                    )
                self._model.tables.tables[u][p] = decoded_entries
                tsel += 1

    def _write_current_table_word(self, data: int) -> None:
        if self._tbl_sel < self._num_tables:
            entries = self._raw_tables[self._tbl_sel]
            if self._tbl_addr < len(entries) and self._tbl_word_idx < self._words_per_entry:
                entries[self._tbl_addr][self._tbl_word_idx] = data & 0xFFFF_FFFF

    def _advance_solver(self) -> None:
        if self._state != regs.SolverState.RUN:
            return
        if self._curr_iter >= self._target_iter:
            self._state = regs.SolverState.DONE
            return

        if self.step_on_status_poll:
            steps_to_run = 1
        elif self._pause_req:
            steps_to_run = 1
        else:
            rem = self._target_iter - self._curr_iter
            if self._chkpt_int > 0:
                if self._chkpt_rem <= 0:
                    self._chkpt_rem = self._chkpt_int
                steps_to_run = min(rem, self._chkpt_rem)
            else:
                steps_to_run = rem

        for _ in range(steps_to_run):
            res = self._model.square_mod(self._limbs)
            assert isinstance(res, list)
            self._limbs = res
            self._curr_iter += 1
            if self._curr_iter >= self._target_iter:
                self._state = regs.SolverState.DONE
                return
            if self._pause_req:
                self._state = regs.SolverState.PAUSED
                self._chkpt_rem = self._chkpt_int
                return
            if self._chkpt_int > 0:
                if self._chkpt_rem <= 1:
                    self._state = regs.SolverState.PAUSED
                    self._chkpt_rem = self._chkpt_int
                    return
                self._chkpt_rem -= 1

    def peek32(self, offset: int) -> int:
        if offset & 0x3:
            raise ValueError(f"Unaligned BAR0 read offset 0x{offset:08X}")
        word_addr = (offset >> 2) & 0x3FF

        if offset == regs.REG_STATUS:
            self._advance_solver()

        if (word_addr >> 8) == 0x1:
            idx = word_addr & 0xFF
            return self._limbs[idx] if idx < self.cfg.num_limbs else 0

        if offset == regs.REG_CTRL:
            return regs.CTRL_PAUSE_REQ if self._pause_req else 0
        if offset == regs.REG_STATUS:
            loaded = True if self.rom_mode else self._tables_loaded
            return (
                (int(self._state) & regs.STATUS_STATE_MASK)
                | (regs.STATUS_TABLES_LOADED if loaded else 0)
                | (regs.STATUS_ROM_MODE if self.rom_mode else 0)
                | (regs.STATUS_PAUSE_REQ if self._pause_req else 0)
            )
        if offset == regs.REG_BUILD_ID:
            return self._build_id
        if offset == regs.REG_CLK_CFG:
            return self._clk_cfg
        if offset == regs.REG_TARGET_ITER_LO:
            return self._target_iter & 0xFFFF_FFFF
        if offset == regs.REG_TARGET_ITER_HI:
            return (self._target_iter >> 32) & 0xFFFF_FFFF
        if offset == regs.REG_CURR_ITER_LO:
            self._curr_iter_hi_shadow = (self._curr_iter >> 32) & 0xFFFF_FFFF
            self._curr_iter_shadow_valid = True
            return self._curr_iter & 0xFFFF_FFFF
        if offset == regs.REG_CURR_ITER_HI:
            val = (
                self._curr_iter_hi_shadow
                if self._curr_iter_shadow_valid
                else ((self._curr_iter >> 32) & 0xFFFF_FFFF)
            )
            self._curr_iter_shadow_valid = False
            return val
        if offset == regs.REG_CHKPT_INT_LO:
            return self._chkpt_int & 0xFFFF_FFFF
        if offset == regs.REG_CHKPT_INT_HI:
            return (self._chkpt_int >> 32) & 0xFFFF_FFFF
        if offset == regs.REG_TABLE_SEL:
            return self._tbl_sel
        if offset == regs.REG_TABLE_ADDR:
            return self._tbl_addr
        if offset == regs.REG_TABLE_WORD_IDX:
            return self._tbl_word_idx
        if offset == regs.REG_TABLE_WDATA:
            return self._tbl_wdata
        if offset == regs.REG_TABLE_CMD:
            return regs.TABLE_CMD_AUTO_INC_EN if self._auto_inc_en else 0
        return 0

    def poke32(self, offset: int, value: int) -> None:
        if offset & 0x3:
            raise ValueError(f"Unaligned BAR0 write offset 0x{offset:08X}")
        value &= 0xFFFF_FFFF
        word_addr = (offset >> 2) & 0x3FF

        if (word_addr >> 8) == 0x1:
            idx = word_addr & 0xFF
            if self._state == regs.SolverState.IDLE and idx < self.cfg.num_limbs:
                self._limbs[idx] = value & self.cfg.limb_max
            return

        if offset == regs.REG_CTRL:
            if value & regs.CTRL_SOFT_RESET:
                self._state = regs.SolverState.IDLE
                self._curr_iter = 0
                self._chkpt_rem = 0
                self._pause_req = False
                self._curr_iter_shadow_valid = False
            elif (
                (value & regs.CTRL_START)
                and (self._tables_loaded or self.rom_mode)
                and self._state in (regs.SolverState.IDLE, regs.SolverState.DONE)
            ):
                self._sync_tables_to_model()
                self._curr_iter = 0
                self._chkpt_rem = self._chkpt_int
                self._pause_req = False
                self._curr_iter_shadow_valid = False
                self._state = (
                    regs.SolverState.DONE if self._target_iter == 0 else regs.SolverState.RUN
                )
            elif (value & regs.CTRL_RESUME) and self._state == regs.SolverState.PAUSED:
                self._pause_req = False
                self._chkpt_rem = self._chkpt_int
                self._state = regs.SolverState.RUN
            else:
                self._pause_req = (value & regs.CTRL_PAUSE_REQ) != 0
            return

        if offset == regs.REG_TARGET_ITER_LO:
            if self._state in (regs.SolverState.IDLE, regs.SolverState.DONE):
                self._target_iter = (self._target_iter & 0xFFFF_FFFF_0000_0000) | value
            return
        if offset == regs.REG_TARGET_ITER_HI:
            if self._state in (regs.SolverState.IDLE, regs.SolverState.DONE):
                self._target_iter = (self._target_iter & 0x0000_0000_FFFF_FFFF) | (value << 32)
            return
        if offset == regs.REG_CHKPT_INT_LO:
            if self._state != regs.SolverState.RUN:
                self._chkpt_int = (self._chkpt_int & 0xFFFF_FFFF_0000_0000) | value
            return
        if offset == regs.REG_CHKPT_INT_HI:
            if self._state != regs.SolverState.RUN:
                self._chkpt_int = (self._chkpt_int & 0x0000_0000_FFFF_FFFF) | (value << 32)
            return
        if offset == regs.REG_TABLE_SEL:
            if not self.rom_mode and self._state == regs.SolverState.IDLE:
                sel_mask = (1 << max(1, (self._num_tables - 1).bit_length())) - 1
                self._tbl_sel = value & sel_mask
            return
        if offset == regs.REG_TABLE_ADDR:
            if not self.rom_mode and self._state == regs.SolverState.IDLE:
                self._tbl_addr = value & ((1 << self.cfg.table_chunk_w) - 1)
            return
        if offset == regs.REG_TABLE_WORD_IDX:
            if not self.rom_mode and self._state == regs.SolverState.IDLE:
                widx_mask = (1 << max(1, (self._words_per_entry - 1).bit_length())) - 1
                self._tbl_word_idx = value & widx_mask
            return
        if offset == regs.REG_TABLE_WDATA:
            if not self.rom_mode and self._state == regs.SolverState.IDLE:
                self._tbl_wdata = value
                if self._auto_inc_en:
                    self._tables_loaded = False
                    self._write_current_table_word(value)
                    if self._tbl_word_idx == self._words_per_entry - 1:
                        self._tbl_word_idx = 0
                        self._tbl_addr = (self._tbl_addr + 1) & ((1 << self.cfg.table_chunk_w) - 1)
                    else:
                        self._tbl_word_idx += 1
            return
        if offset == regs.REG_TABLE_CMD:
            if not self.rom_mode:
                self._auto_inc_en = (value & regs.TABLE_CMD_AUTO_INC_EN) != 0
                if value & regs.TABLE_CMD_COMMIT_VALID:
                    self._tables_loaded = True
                elif self._state == regs.SolverState.IDLE and (value & regs.TABLE_CMD_WR_STROBE):
                    self._tables_loaded = False
                    self._write_current_table_word(self._tbl_wdata)
            return
