"""Unit and integration tests for the fpga-csail2019 host software stack (`sw/`)."""

from __future__ import annotations

import json
from pathlib import Path
import tempfile
import threading
import unittest

from model.params import (
    CSAIL2019_3072_M6,
    SMALL_256_M4,
    TINY_128_M4,
    get_default_modulus,
)
from sw import regs
from sw.checkpoint import (
    CSAIL2019_MILESTONES,
    canonicalize_limbs,
    load_checkpoint,
    make_checkpoint,
    save_checkpoint_atomic,
)
from sw.cli import main as cli_main
from sw.driver import Csail2019Driver
from sw.transport import AwsFpgaPciTransport, MockOclTransport


class TestRegs(unittest.TestCase):
    def test_build_id_and_clk_cfg_roundtrip(self) -> None:
        for cfg, phases, exp_cyc in [
            (TINY_128_M4, 1, 41),
            (SMALL_256_M4, 2, 45),
            (CSAIL2019_3072_M6, 3, 69),
            (CSAIL2019_3072_M6, 4, 75),
        ]:
            bid = regs.encode_build_id(cfg, read_phases=phases)
            ccfg = regs.encode_clk_cfg(cfg, read_phases=phases, clk_cfg_id=3)
            info = regs.decode_build_info(bid, ccfg)
            self.assertEqual(info.magic, regs.BUILD_MAGIC)
            self.assertEqual(info.version, regs.REGMAP_VERSION)
            self.assertEqual(info.fold_factor, cfg.fold_factor)
            self.assertEqual(info.num_limbs, cfg.num_limbs)
            self.assertEqual(info.read_phases, phases)
            self.assertEqual(info.table_chunk_w, cfg.table_chunk_w)
            self.assertEqual(info.mod_bits, cfg.mod_bits)
            self.assertEqual(info.cyc_per_iter, exp_cyc)
            self.assertEqual(info.limb_w, cfg.limb_w)
            self.assertEqual(info.redundant_bits, cfg.redundant_bits)
            self.assertEqual(info.clk_cfg_id, 3)
            roundtrip_cfg = info.to_solver_config(name=cfg.name)
            self.assertEqual(roundtrip_cfg, cfg)

    def test_clk_freq_mhz(self) -> None:
        self.assertEqual(regs.clk_freq_mhz(0), 250.0)
        self.assertEqual(regs.clk_freq_mhz(1), 200.0)
        self.assertEqual(regs.clk_freq_mhz(2), 187.5)
        self.assertEqual(regs.clk_freq_mhz(3), 125.0)
        self.assertEqual(regs.clk_freq_mhz(15), 250.0)

    def test_decode_rejects_bad_magic_or_version(self) -> None:
        bid = regs.encode_build_id(TINY_128_M4, read_phases=1)
        ccfg = regs.encode_clk_cfg(TINY_128_M4, read_phases=1)
        with self.assertRaises(ValueError):
            regs.decode_build_info((0xAA << 24) | (bid & 0x00FF_FFFF), ccfg)
        with self.assertRaises(ValueError):
            regs.decode_build_info((bid & 0xFF0F_FFFF) | (0x2 << 20), ccfg)

    def test_decode_status_flags(self) -> None:
        raw = int(regs.SolverState.PAUSED) | regs.STATUS_TABLES_LOADED | regs.STATUS_PAUSE_REQ
        st = regs.decode_status(raw)
        self.assertEqual(st.state, regs.SolverState.PAUSED)
        self.assertTrue(st.tables_loaded)
        self.assertFalse(st.rom_mode)
        self.assertTrue(st.pause_req)


class TestMockTransportInvariants(unittest.TestCase):
    def setUp(self) -> None:
        self.cfg = TINY_128_M4
        self.mod = get_default_modulus(self.cfg.mod_bits)
        self.tr = MockOclTransport(self.cfg, self.mod, read_phases=1, rom_mode=False)

    def test_start_gated_and_soft_reset_preserves_tables(self) -> None:
        self.tr.poke32(regs.REG_TARGET_ITER_LO, 3)
        self.tr.poke32(regs.REG_CTRL, regs.CTRL_START)
        st = regs.decode_status(self.tr.peek32(regs.REG_STATUS))
        self.assertEqual(st.state, regs.SolverState.IDLE)
        self.assertFalse(st.tables_loaded)

        # Commit tables and verify SOFT_RESET preserves tables_loaded
        self.tr.poke32(regs.REG_TABLE_CMD, regs.TABLE_CMD_COMMIT_VALID)
        st = regs.decode_status(self.tr.peek32(regs.REG_STATUS))
        self.assertTrue(st.tables_loaded)

        self.tr.poke32(regs.REG_CTRL, regs.CTRL_SOFT_RESET)
        st = regs.decode_status(self.tr.peek32(regs.REG_STATUS))
        self.assertEqual(st.state, regs.SolverState.IDLE)
        self.assertTrue(st.tables_loaded)

    def test_atomic_curr_iter_shadow_and_protections(self) -> None:
        self.tr._curr_iter = (0x1234_5678 << 32) | 0xAABB_CCDD
        lo = self.tr.peek32(regs.REG_CURR_ITER_LO)
        # Simulate counter roll across 32-bit boundary before _HI is read
        self.tr._curr_iter = (0x1234_5679 << 32) | 0x0000_0001
        hi = self.tr.peek32(regs.REG_CURR_ITER_HI)
        self.assertEqual(lo, 0xAABB_CCDD)
        self.assertEqual(hi, 0x1234_5678)

        # TARGET_ITER protected in PAUSED and PAUSE_REQ cleared on RESUME
        self.tr._state = regs.SolverState.PAUSED
        self.tr._pause_req = True
        self.tr.poke32(regs.REG_TARGET_ITER_LO, 99)
        self.tr.poke32(regs.REG_TARGET_ITER_LO, 0xDEAD_BEEF)
        self.assertEqual(self.tr.peek32(regs.REG_TARGET_ITER_LO), 0)
        self.tr.poke32(regs.REG_CTRL, regs.CTRL_RESUME)
        self.assertEqual(self.tr.peek32(regs.REG_CTRL) & regs.CTRL_PAUSE_REQ, 0)


class TestDriverAndCheckpoints(unittest.TestCase):
    def test_tiny128_and_small256_runs_with_milestones(self) -> None:
        for cfg, auto_inc, rom_mode in [
            (TINY_128_M4, True, False),
            (TINY_128_M4, False, False),
            (SMALL_256_M4, True, True),
        ]:
            mod = get_default_modulus(cfg.mod_bits)
            with tempfile.TemporaryDirectory() as tmpdir:
                tr = MockOclTransport(cfg, mod, read_phases=2, rom_mode=rom_mode)
                drv = Csail2019Driver(tr, preset_name=cfg.name)
                if not rom_mode:
                    written_words = drv.load_tables(mod, use_auto_inc=auto_inc)
                    self.assertGreater(written_words, 0)
                res = drv.run(
                    modulus=mod,
                    target_iter=16,
                    chkpt_interval=3,
                    chkpt_dir=tmpdir,
                    milestones=(4, 8, 16),
                    is_synthetic_modulus=True,
                )
                self.assertTrue(res.completed)
                self.assertFalse(res.interrupted)
                self.assertEqual(res.final_iter, 16)
                self.assertEqual(res.milestones_hit, [4, 8, 16])
                self.assertEqual(res.canonical_w, pow(2, 1 << 16, mod))

                for ms in (4, 8, 16):
                    ms_path = Path(tmpdir) / f"milestone_{ms}.json"
                    self.assertTrue(ms_path.exists())
                    ckpt = load_checkpoint(ms_path, expected_modulus=mod, expected_cfg=cfg)
                    self.assertTrue(ckpt.milestone)
                    self.assertEqual(ckpt.iteration, ms)
                    self.assertEqual(ckpt.canonical_w, pow(2, 1 << ms, mod))

    def test_interrupt_save_and_resume_continuity(self) -> None:
        cfg = TINY_128_M4
        mod = get_default_modulus(cfg.mod_bits)
        stop_event = threading.Event()

        class InterruptingMock(MockOclTransport):
            def __init__(self) -> None:
                super().__init__(cfg, mod, read_phases=1, step_on_status_poll=True)
                self._status_polls = 0

            def peek32(self, offset: int) -> int:
                val = super().peek32(offset)
                if offset == regs.REG_STATUS and self._state == regs.SolverState.RUN:
                    self._status_polls += 1
                    if self._status_polls == 3:
                        stop_event.set()
                return val

        with tempfile.TemporaryDirectory() as tmpdir:
            tr1 = InterruptingMock()
            drv1 = Csail2019Driver(tr1, preset_name=cfg.name)
            res1 = drv1.run(
                modulus=mod,
                target_iter=12,
                chkpt_interval=0,
                chkpt_dir=tmpdir,
                milestones=(6, 12),
                stop_event=stop_event,
                is_synthetic_modulus=True,
            )
            self.assertFalse(res1.completed)
            self.assertTrue(res1.interrupted)
            self.assertGreater(res1.final_iter, 0)
            self.assertLess(res1.final_iter, 6)

            latest = load_checkpoint(
                Path(tmpdir) / "latest.json", expected_modulus=mod, expected_cfg=cfg
            )
            self.assertEqual(latest.iteration, res1.final_iter)

            # Reset/fresh session and resume from saved checkpoint to iter 12
            tr2 = MockOclTransport(cfg, mod, read_phases=1)
            drv2 = Csail2019Driver(tr2, preset_name=cfg.name)
            res2 = drv2.run(
                modulus=mod,
                target_iter=12,
                chkpt_interval=4,
                chkpt_dir=tmpdir,
                resume_from=latest,
                milestones=(6, 12),
                is_synthetic_modulus=True,
            )
            self.assertTrue(res2.completed)
            self.assertEqual(res2.final_iter, 12)
            self.assertEqual(res2.milestones_hit, [6, 12])
            self.assertEqual(res2.canonical_w, pow(2, 1 << 12, mod))
            self.assertEqual(canonicalize_limbs(res2.limbs, cfg.limb_w, mod), pow(2, 1 << 12, mod))

    def test_checkpoint_tamper_and_modulus_mismatch_detection(self) -> None:
        cfg = TINY_128_M4
        mod = get_default_modulus(cfg.mod_bits)
        limbs = [2] + [0] * (cfg.num_limbs - 1)
        ckpt = make_checkpoint(cfg, mod, iteration=0, target_iter=10, limbs=limbs)

        with tempfile.TemporaryDirectory() as tmpdir:
            p = save_checkpoint_atomic(Path(tmpdir) / "ckpt.json", ckpt)
            loaded = load_checkpoint(p, expected_modulus=mod, expected_cfg=cfg)
            self.assertEqual(loaded.canonical_w, 2)

            with self.assertRaises(ValueError):
                load_checkpoint(p, expected_modulus=mod + 2, expected_cfg=cfg)

            tampered = json.loads(p.read_text(encoding="utf-8"))
            tampered["iteration"] = 99
            p.write_text(json.dumps(tampered), encoding="utf-8")
            with self.assertRaises(ValueError):
                load_checkpoint(p, expected_modulus=mod, expected_cfg=cfg)

    def test_csail2019_milestones_constant(self) -> None:
        self.assertEqual(len(CSAIL2019_MILESTONES), 28)
        self.assertEqual(CSAIL2019_MILESTONES[0], 1 << 28)
        self.assertEqual(CSAIL2019_MILESTONES[-1], 1 << 55)


class TestCFfiAndCli(unittest.TestCase):
    def test_ctypes_c_runtime_mock_library(self) -> None:
        lib_path = (
            Path(__file__).resolve().parents[1]
            / "aws"
            / "cl_csail2019"
            / "software"
            / "runtime"
            / "libcsail2019_pci_mock.so"
        )
        self.assertTrue(
            lib_path.exists(),
            f"Expected mock C shared library at {lib_path}; run `make -C aws/cl_csail2019/software/runtime MOCK=1`",
        )
        mod = get_default_modulus(TINY_128_M4.mod_bits)
        with AwsFpgaPciTransport(slot_id=0, lib_path=lib_path) as tr:
            drv = Csail2019Driver(tr, preset_name=TINY_128_M4.name)
            self.assertEqual(drv.info.mod_bits, 128)
            self.assertEqual(drv.info.num_limbs, 9)
            drv.soft_reset()
            words_written = drv.load_tables(mod, use_auto_inc=True)
            self.assertGreater(words_written, 0)
            drv.write_state([2] + [0] * 8)
            drv.write_chkpt_interval(2)
            drv.write_target_iter(5)
            drv.start()
            while True:
                st = drv.status()
                if st.state == regs.SolverState.PAUSED:
                    drv.resume()
                elif st.state == regs.SolverState.DONE:
                    break
            self.assertEqual(drv.read_curr_iter(), 5)
            drv.soft_reset()

    def test_cli_smoke_info_run_verify_reset(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            self.assertEqual(
                cli_main(["--backend", "mock", "--mock-preset", "tiny128", "info"]), 0
            )
            self.assertEqual(
                cli_main(
                    [
                        "--backend",
                        "mock",
                        "--mock-preset",
                        "tiny128",
                        "run",
                        "--target-iter",
                        "10",
                        "--chkpt-interval",
                        "3",
                        "--milestones",
                        "4,10",
                        "--chkpt-dir",
                        tmpdir,
                    ]
                ),
                0,
            )
            self.assertEqual(
                cli_main(
                    [
                        "verify-checkpoint",
                        str(Path(tmpdir) / "latest.json"),
                        "--preset",
                        "tiny128",
                        "--prev-checkpoint",
                        str(Path(tmpdir) / "milestone_4.json"),
                    ]
                ),
                0,
            )
            self.assertEqual(
                cli_main(["--backend", "mock", "--mock-preset", "tiny128", "reset"]), 0
            )


if __name__ == "__main__":
    unittest.main()
