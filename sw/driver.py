"""High-level solver driver: table loading, milestone segmentation, and checkpointing."""

from __future__ import annotations

from dataclasses import dataclass
import math
from pathlib import Path
import threading
import time
from typing import Callable, Iterable, Sequence

from model.params import SolverConfig
from model.solver_model import ReductionTables

from . import regs
from .checkpoint import (
    Checkpoint,
    canonicalize_limbs,
    make_checkpoint,
    save_checkpoint_atomic,
)
from .transport import Bar0Transport


@dataclass(frozen=True)
class RunResult:
    """Outcome summary returned by Csail2019Driver.run()."""

    completed: bool
    interrupted: bool
    final_iter: int
    canonical_w: int
    limbs: list[int]
    checkpoints: list[Path]
    milestones_hit: list[int]
    spot_checks_passed: int


class Csail2019Driver:
    """High-level controller over a BAR0 transport for the CSAIL 2019 FPGA solver."""

    def __init__(self, transport: Bar0Transport, preset_name: str | None = None) -> None:
        self.transport = transport
        self._info = self.probe()
        self._cfg = self._info.to_solver_config(name=preset_name or "fpga")

    @property
    def info(self) -> regs.BuildInfo:
        return self._info

    @property
    def cfg(self) -> SolverConfig:
        return self._cfg

    def set_preset_name(self, name: str) -> None:
        from dataclasses import replace

        self._cfg = replace(self._cfg, name=name)

    def probe(self) -> regs.BuildInfo:
        """Read and validate BUILD_ID and CLK_CFG registers."""
        build_id = self.transport.peek32(regs.REG_BUILD_ID)
        clk_cfg = self.transport.peek32(regs.REG_CLK_CFG)
        return regs.decode_build_info(build_id, clk_cfg)

    def status(self) -> regs.StatusInfo:
        """Read and decode STATUS register."""
        return regs.decode_status(self.transport.peek32(regs.REG_STATUS))

    def read_curr_iter(self) -> int:
        """Atomically read the 64-bit iteration counter (CURR_ITER_LO then CURR_ITER_HI)."""
        lo = self.transport.peek32(regs.REG_CURR_ITER_LO)
        hi = self.transport.peek32(regs.REG_CURR_ITER_HI)
        return ((hi & 0xFFFF_FFFF) << 32) | (lo & 0xFFFF_FFFF)

    def write_target_iter(self, target_iter: int) -> None:
        self.transport.poke32(regs.REG_TARGET_ITER_LO, target_iter & 0xFFFF_FFFF)
        self.transport.poke32(regs.REG_TARGET_ITER_HI, (target_iter >> 32) & 0xFFFF_FFFF)

    def write_chkpt_interval(self, chkpt_interval: int) -> None:
        self.transport.poke32(regs.REG_CHKPT_INT_LO, chkpt_interval & 0xFFFF_FFFF)
        self.transport.poke32(regs.REG_CHKPT_INT_HI, (chkpt_interval >> 32) & 0xFFFF_FFFF)

    def start(self) -> None:
        self.transport.poke32(regs.REG_CTRL, regs.CTRL_START)

    def request_pause(self) -> None:
        self.transport.poke32(regs.REG_CTRL, regs.CTRL_PAUSE_REQ)

    def resume(self) -> None:
        self.transport.poke32(regs.REG_CTRL, regs.CTRL_RESUME)

    def soft_reset(self) -> None:
        self.transport.poke32(regs.REG_CTRL, regs.CTRL_SOFT_RESET)

    def write_state(self, limbs: Sequence[int]) -> None:
        """Write redundant limbs into STATE_LIMB[0..NUM_LIMBS-1] (requires IDLE)."""
        if len(limbs) != self._cfg.num_limbs:
            raise ValueError(f"Expected {self._cfg.num_limbs} limbs, got {len(limbs)}")
        for j, val in enumerate(limbs):
            if val < 0 or val > self._cfg.limb_max:
                raise ValueError(f"Limb[{j}]={val} out of [0, {self._cfg.limb_max}]")
            self.transport.poke32(regs.state_limb_addr(j), val)

    def read_state(self) -> list[int]:
        """Read STATE_LIMB[0..NUM_LIMBS-1] from hardware."""
        return [self.transport.peek32(regs.state_limb_addr(j)) for j in range(self._cfg.num_limbs)]

    def load_tables(
        self,
        modulus: int,
        use_auto_inc: bool = True,
        progress_cb: Callable[[int, int], None] | None = None,
    ) -> int:
        """Precompute and stream reduction lookup tables into BAR0 while IDLE."""
        st = self.status()
        if st.rom_mode:
            return 0
        if st.state != regs.SolverState.IDLE:
            raise RuntimeError(f"Cannot load tables while solver is in state {st.state.name}")

        tables = ReductionTables(self._cfg, modulus)
        words_per_entry = math.ceil(self._cfg.mod_bits / 32)
        total_tables = self._cfg.reduce_limbs * len(self._cfg.chunk_specs)
        total_words = 0

        w = self._cfg.limb_w
        table_sel = 0
        for limb_tables in tables.tables:
            for entries in limb_tables:
                table_words: list[int] = []
                for entry in entries:
                    val = sum(limb << (j * w) for j, limb in enumerate(entry))
                    for word_idx in range(words_per_entry):
                        table_words.append((val >> (32 * word_idx)) & 0xFFFF_FFFF)

                if use_auto_inc:
                    self.transport.burst_write_table(table_sel, table_words)
                else:
                    self.transport.poke32(regs.REG_TABLE_CMD, 0)
                    self.transport.poke32(regs.REG_TABLE_SEL, table_sel)
                    for addr, entry in enumerate(entries):
                        self.transport.poke32(regs.REG_TABLE_ADDR, addr)
                        base = addr * words_per_entry
                        for word_idx in range(words_per_entry):
                            self.transport.poke32(regs.REG_TABLE_WORD_IDX, word_idx)
                            self.transport.poke32(
                                regs.REG_TABLE_WDATA, table_words[base + word_idx]
                            )
                            self.transport.poke32(regs.REG_TABLE_CMD, regs.TABLE_CMD_WR_STROBE)

                total_words += len(table_words)
                table_sel += 1
                if progress_cb is not None:
                    progress_cb(table_sel, total_tables)

        self.transport.poke32(regs.REG_TABLE_CMD, regs.TABLE_CMD_COMMIT_VALID)
        post = self.status()
        if not post.tables_loaded:
            raise RuntimeError("Hardware failed to latch STATUS.TABLES_LOADED after commit")
        return total_words

    @staticmethod
    def _encode_int_to_limbs(cfg: SolverConfig, value: int) -> list[int]:
        mask = cfg.base_mask
        w = cfg.limb_w
        limbs = [(value >> (j * w)) & mask for j in range(cfg.base_limbs)]
        limbs.append(0)
        return limbs

    def _validate_and_spot_check(
        self,
        limbs: Sequence[int],
        modulus: int,
        global_iter: int,
        prev_iter: int,
        prev_w: int,
        spot_check_max_delta: int,
    ) -> tuple[int, bool]:
        for j, val in enumerate(limbs):
            if val < 0 or val > self._cfg.limb_max:
                raise RuntimeError(
                    f"Hardware limb[{j}]={val} exceeded limb_max={self._cfg.limb_max} "
                    f"at iter={global_iter}"
                )
        curr_w = canonicalize_limbs(limbs, self._cfg.limb_w, modulus)
        delta = global_iter - prev_iter
        checked = False
        if 0 < delta <= spot_check_max_delta:
            expected_w = pow(prev_w, 1 << delta, modulus)
            if curr_w != expected_w:
                raise RuntimeError(
                    f"Spot check mismatch at iter={global_iter} (delta={delta}): "
                    f"got 0x{curr_w:x}, expected 0x{expected_w:x}"
                )
            checked = True
        return curr_w, checked

    def _persist_checkpoint(
        self,
        chkpt_dir: Path | None,
        modulus: int,
        global_iter: int,
        target_iter: int,
        limbs: Sequence[int],
        is_milestone: bool,
        is_synthetic_modulus: bool,
        written: list[Path],
    ) -> None:
        if chkpt_dir is None:
            return
        ckpt = make_checkpoint(
            cfg=self._cfg,
            modulus=modulus,
            iteration=global_iter,
            target_iter=target_iter,
            limbs=limbs,
            milestone=is_milestone,
            is_synthetic_modulus=is_synthetic_modulus,
            preset_name=self._cfg.name,
        )
        ckpt_path = save_checkpoint_atomic(chkpt_dir / f"checkpoint_{global_iter}.json", ckpt)
        written.append(ckpt_path)
        if is_milestone:
            ms_path = save_checkpoint_atomic(chkpt_dir / f"milestone_{global_iter}.json", ckpt)
            written.append(ms_path)
        save_checkpoint_atomic(chkpt_dir / "latest.json", ckpt)

    def run(
        self,
        modulus: int,
        target_iter: int,
        chkpt_interval: int = 0,
        chkpt_dir: str | Path | None = None,
        w0: int = 2,
        resume_from: Checkpoint | None = None,
        milestones: Iterable[int] | None = None,
        spot_check_max_delta: int = 64,
        is_synthetic_modulus: bool = False,
        poll_interval_s: float = 0.0,
        stop_event: threading.Event | None = None,
        skip_table_load: bool = False,
        use_auto_inc: bool = True,
    ) -> RunResult:
        """Execute sequential squaring on hardware with checkpoints and milestone stops.

        Tables for `modulus` are loaded on every run. Set `skip_table_load` only if the card is known to hold
        tables for the same modulus: nothing on the card records which modulus they belong to.
        """
        if target_iter < 0 or chkpt_interval < 0:
            raise ValueError("target_iter and chkpt_interval must be non-negative")
        if modulus < 2 or modulus >= (1 << self._cfg.mod_bits):
            raise ValueError(
                f"Modulus must satisfy 2 <= n < 2^{self._cfg.mod_bits} "
                f"(got {modulus.bit_length()} bits)"
            )

        out_dir = Path(chkpt_dir) if chkpt_dir is not None else None

        if resume_from is not None:
            if (
                resume_from.mod_bits != self._cfg.mod_bits
                or resume_from.limb_w != self._cfg.limb_w
                or resume_from.redundant_bits != self._cfg.redundant_bits
                or resume_from.num_limbs != self._cfg.num_limbs
            ):
                raise ValueError("Checkpoint geometry does not match connected FPGA")
            base_iter = resume_from.iteration
            init_limbs = resume_from.redundant_limbs
            last_verified_w = resume_from.canonical_w
            if canonicalize_limbs(init_limbs, self._cfg.limb_w, modulus) != last_verified_w:
                raise ValueError("Resume checkpoint canonical_w does not match limbs mod n")
        else:
            base_iter = 0
            last_verified_w = int(w0) % modulus
            init_limbs = self._encode_int_to_limbs(self._cfg, last_verified_w)

        if target_iter <= base_iter:
            return RunResult(
                completed=True,
                interrupted=False,
                final_iter=base_iter,
                canonical_w=last_verified_w,
                limbs=init_limbs,
                checkpoints=[],
                milestones_hit=[],
                spot_checks_passed=0,
            )

        # Ensure clean IDLE before loading tables / initial state.
        if self.status().state != regs.SolverState.IDLE:
            self.soft_reset()

        # STATUS.TABLES_LOADED is no reason to skip this: it survives SOFT_RESET, and an earlier run with another
        # modulus or the C self-test may have set it.
        if not skip_table_load:
            self.load_tables(modulus, use_auto_inc=use_auto_inc)

        self.write_state(init_limbs)

        sorted_milestones = sorted({m for m in (milestones or ()) if base_iter < m <= target_iter})
        milestone_set = set(sorted_milestones)
        segment_ends = list(sorted_milestones)
        if not segment_ends or segment_ends[-1] != target_iter:
            segment_ends.append(target_iter)

        written_paths: list[Path] = []
        milestones_hit: list[int] = []
        spot_checks = 0
        last_verified_iter = base_iter
        curr_global_iter = base_iter
        curr_limbs = list(init_limbs)

        for seg_end in segment_ends:
            seg_start = curr_global_iter
            seg_iters = seg_end - seg_start
            if seg_iters <= 0:
                continue

            self.write_chkpt_interval(chkpt_interval)
            self.write_target_iter(seg_iters)
            self.start()

            pause_sent = False
            while True:
                if stop_event is not None and stop_event.is_set() and not pause_sent:
                    self.request_pause()
                    pause_sent = True

                st = self.status()
                if st.state == regs.SolverState.RUN:
                    if poll_interval_s > 0.0:
                        time.sleep(poll_interval_s)
                    continue

                hw_iter = self.read_curr_iter()
                curr_global_iter = seg_start + hw_iter
                curr_limbs = self.read_state()
                curr_w, checked = self._validate_and_spot_check(
                    curr_limbs,
                    modulus,
                    curr_global_iter,
                    last_verified_iter,
                    last_verified_w,
                    spot_check_max_delta,
                )
                last_verified_iter = curr_global_iter
                last_verified_w = curr_w
                if checked:
                    spot_checks += 1

                if st.state == regs.SolverState.PAUSED:
                    is_ms = curr_global_iter in milestone_set
                    if is_ms:
                        milestones_hit.append(curr_global_iter)
                    self._persist_checkpoint(
                        out_dir,
                        modulus,
                        curr_global_iter,
                        target_iter,
                        curr_limbs,
                        is_ms,
                        is_synthetic_modulus,
                        written_paths,
                    )
                    if pause_sent or (stop_event is not None and stop_event.is_set()):
                        return RunResult(
                            completed=False,
                            interrupted=True,
                            final_iter=curr_global_iter,
                            canonical_w=curr_w,
                            limbs=curr_limbs,
                            checkpoints=written_paths,
                            milestones_hit=milestones_hit,
                            spot_checks_passed=spot_checks,
                        )
                    self.resume()
                    continue

                if st.state == regs.SolverState.DONE:
                    if hw_iter != seg_iters:
                        raise RuntimeError(
                            f"Hardware stopped in DONE with hw_iter={hw_iter} != seg_iters={seg_iters}"
                        )
                    is_ms = curr_global_iter in milestone_set
                    if is_ms:
                        milestones_hit.append(curr_global_iter)
                    self._persist_checkpoint(
                        out_dir,
                        modulus,
                        curr_global_iter,
                        target_iter,
                        curr_limbs,
                        is_ms,
                        is_synthetic_modulus,
                        written_paths,
                    )
                    if (
                        curr_global_iter < target_iter
                        and stop_event is not None
                        and stop_event.is_set()
                    ):
                        return RunResult(
                            completed=False,
                            interrupted=True,
                            final_iter=curr_global_iter,
                            canonical_w=curr_w,
                            limbs=curr_limbs,
                            checkpoints=written_paths,
                            milestones_hit=milestones_hit,
                            spot_checks_passed=spot_checks,
                        )
                    break

                raise RuntimeError(f"Unexpected solver state during run: {st.state.name}")

        return RunResult(
            completed=True,
            interrupted=False,
            final_iter=curr_global_iter,
            canonical_w=last_verified_w,
            limbs=curr_limbs,
            checkpoints=written_paths,
            milestones_hit=milestones_hit,
            spot_checks_passed=spot_checks,
        )
