"""CLI entry point (`python3 -m sw.cli`) for the fpga-csail2019 host runner."""

from __future__ import annotations

import argparse
from pathlib import Path
import signal
import sys
import threading
from typing import Sequence

from model.params import PRESETS, get_default_modulus, load_modulus_from_file

from . import regs
from .checkpoint import CSAIL2019_MILESTONES, load_checkpoint
from .driver import Csail2019Driver
from .transport import AwsFpgaPciTransport, Bar0Transport, MockOclTransport


def parse_int_expr(raw: str) -> int:
    """Parse decimal, 0x-hex, or 2**k power expressions without arbitrary eval."""
    text = raw.strip().replace("_", "")
    if text.startswith("2**"):
        exp = int(text[3:], 0)
        if exp < 0 or exp > 128:
            raise ValueError(f"Power exponent out of range: {exp}")
        return 1 << exp
    return int(text, 0)


def parse_milestones(spec: str) -> tuple[int, ...]:
    """Parse --milestones ('none', 'csail2019', or comma-separated integers/2**k)."""
    cleaned = spec.strip().lower()
    if cleaned in ("", "none"):
        return ()
    if cleaned == "csail2019":
        return CSAIL2019_MILESTONES
    return tuple(sorted({parse_int_expr(part) for part in spec.split(",") if part.strip()}))


def _resolve_modulus(
    modulus_file: Path | None,
    preset_name: str | None,
    expected_mod_bits: int | None = None,
) -> tuple[int, bool, str]:
    if modulus_file is not None:
        n = load_modulus_from_file(modulus_file)
        name = preset_name or f"custom_{n.bit_length()}"
        return n, False, name
    if preset_name is not None:
        cfg = PRESETS[preset_name]
        return get_default_modulus(cfg.mod_bits), True, cfg.name
    if expected_mod_bits is not None:
        return get_default_modulus(expected_mod_bits), True, f"synthetic_{expected_mod_bits}"
    raise ValueError("Specify --modulus-file or a synthetic test preset")


def _open_transport(args: argparse.Namespace) -> tuple[Bar0Transport, int | None, bool, str | None]:
    if args.backend == "pci":
        return AwsFpgaPciTransport(slot_id=args.slot, lib_path=args.pci_lib), None, False, None

    cfg = PRESETS[args.mock_preset]
    if args.mock_modulus_file is not None:
        mod = load_modulus_from_file(args.mock_modulus_file)
        is_syn = False
    else:
        mod = get_default_modulus(cfg.mod_bits)
        is_syn = True
    tr = MockOclTransport(
        cfg=cfg,
        modulus=mod,
        read_phases=1,
        rom_mode=args.mock_rom_mode,
    )
    return tr, mod, is_syn, cfg.name


def _cmd_info(args: argparse.Namespace) -> int:
    transport, _, _, preset_hint = _open_transport(args)
    try:
        drv = Csail2019Driver(transport, preset_name=preset_hint)
        info = drv.info
        st = drv.status()
        curr_iter = drv.read_curr_iter()
        freq_mhz = regs.clk_freq_mhz(info.clk_cfg_id)
        est_rate = (freq_mhz * 1_000_000.0) / max(1, info.cyc_per_iter)
        print(
            f"BUILD_ID=0x{info.raw_build_id:08X} (M={info.fold_factor}, "
            f"num_limbs={info.num_limbs}, phases={info.read_phases}, chunk_w={info.table_chunk_w})"
        )
        print(
            f"CLK_CFG =0x{info.raw_clk_cfg:08X} (mod_bits={info.mod_bits}, "
            f"cyc_per_iter={info.cyc_per_iter}, limb_w={info.limb_w}, r={info.redundant_bits}, "
            f"clk_cfg_id={info.clk_cfg_id}, est@{freq_mhz:g}MHz={est_rate / 1e6:.2f} M sq/s)"
        )
        print(
            f"STATUS  =0x{st.raw:08X} (state={st.state.name}, tables_loaded={st.tables_loaded}, "
            f"rom_mode={st.rom_mode}, pause_req={st.pause_req}, curr_iter={curr_iter})"
        )
        return 0
    finally:
        transport.close()


def _cmd_reset(args: argparse.Namespace) -> int:
    transport, _, _, preset_hint = _open_transport(args)
    try:
        drv = Csail2019Driver(transport, preset_name=preset_hint)
        if args.pause:
            drv.request_pause()
            print("Requested PAUSE_REQ.")
        else:
            drv.soft_reset()
            print("Issued SOFT_RESET.")
        st = drv.status()
        print(f"STATUS: state={st.state.name}, tables_loaded={st.tables_loaded}")
        return 0
    finally:
        transport.close()


def _cmd_run(args: argparse.Namespace) -> int:
    transport, mock_mod, mock_syn, preset_hint = _open_transport(args)
    stop_event = threading.Event()
    prev_sigint = signal.getsignal(signal.SIGINT)
    prev_sigterm = signal.getsignal(signal.SIGTERM)

    def _on_signal(signum: int, _frame: object) -> None:
        print(f"\n[sw.cli] Signal {signum} received; requesting clean pause...", file=sys.stderr)
        stop_event.set()

    signal.signal(signal.SIGINT, _on_signal)
    signal.signal(signal.SIGTERM, _on_signal)

    try:
        drv = Csail2019Driver(transport, preset_name=preset_hint)
        if args.modulus_file is not None:
            modulus, is_synthetic, mod_label = _resolve_modulus(
                args.modulus_file, args.preset, drv.cfg.mod_bits
            )
        elif args.preset is not None:
            modulus, is_synthetic, mod_label = _resolve_modulus(None, args.preset, drv.cfg.mod_bits)
        elif mock_mod is not None:
            modulus, is_synthetic, mod_label = mock_mod, mock_syn, (preset_hint or "mock")
        else:
            modulus, is_synthetic, mod_label = _resolve_modulus(None, None, drv.cfg.mod_bits)

        if is_synthetic:
            print(
                f"[sw.cli] WARNING: Using built-in synthetic test modulus ({mod_label}) "
                "— NOT the official CSAIL 2019 modulus.",
                file=sys.stderr,
            )

        drv.set_preset_name(mod_label)
        target_iter = parse_int_expr(args.target_iter)
        chkpt_interval = parse_int_expr(args.chkpt_interval)
        w0 = parse_int_expr(args.w0)
        milestones = parse_milestones(args.milestones)

        resume_ckpt = None
        if args.resume is not None:
            resume_ckpt = load_checkpoint(
                args.resume, expected_modulus=modulus, expected_cfg=drv.cfg
            )
            print(f"[sw.cli] Resuming from checkpoint iter={resume_ckpt.iteration}")

        if args.reload_tables:
            if drv.status().state != regs.SolverState.IDLE:
                drv.soft_reset()
            drv.load_tables(modulus)

        poll_s = (
            args.poll_interval_ms / 1000.0
            if args.poll_interval_ms is not None
            else (0.01 if args.backend == "pci" else 0.0)
        )

        res = drv.run(
            modulus=modulus,
            target_iter=target_iter,
            chkpt_interval=chkpt_interval,
            chkpt_dir=args.chkpt_dir,
            w0=w0,
            resume_from=resume_ckpt,
            milestones=milestones,
            spot_check_max_delta=args.spot_check_max,
            is_synthetic_modulus=is_synthetic,
            poll_interval_s=poll_s,
            stop_event=stop_event,
            skip_table_load=args.skip_tables,
        )
        print(
            f"Run {'COMPLETED' if res.completed else 'PAUSED'}: "
            f"iter={res.final_iter}, milestones_hit={res.milestones_hit}, "
            f"checkpoints_written={len(res.checkpoints)}, "
            f"spot_checks_passed={res.spot_checks_passed}"
        )
        print(f"W({res.final_iter}) mod n = 0x{res.canonical_w:x}")
        return 0
    finally:
        signal.signal(signal.SIGINT, prev_sigint)
        signal.signal(signal.SIGTERM, prev_sigterm)
        transport.close()


def _cmd_verify_checkpoint(args: argparse.Namespace) -> int:
    modulus, _, _ = _resolve_modulus(args.modulus_file, args.preset)
    expected_cfg = PRESETS[args.preset] if args.preset is not None else None
    ckpt = load_checkpoint(args.checkpoint, expected_modulus=modulus, expected_cfg=expected_cfg)

    chain_msg = ""
    if args.prev_checkpoint is not None:
        prev = load_checkpoint(
            args.prev_checkpoint, expected_modulus=modulus, expected_cfg=expected_cfg
        )
        delta = ckpt.iteration - prev.iteration
        if delta < 0:
            raise ValueError(
                f"prev_checkpoint iter ({prev.iteration}) > checkpoint iter ({ckpt.iteration})"
            )
        if delta <= args.max_delta:
            expected_w = pow(prev.canonical_w, 1 << delta, modulus)
            if expected_w != ckpt.canonical_w:
                raise RuntimeError(
                    f"Chain verification failed across delta={delta}: "
                    f"got 0x{ckpt.canonical_w:x}, expected 0x{expected_w:x}"
                )
            chain_msg = f", chain_verified(delta={delta})=OK"
        else:
            chain_msg = f", chain_skipped(delta={delta} > max_delta={args.max_delta})"

    print(
        f"Checkpoint OK: iter={ckpt.iteration}/{ckpt.target_iter}, "
        f"mod_bits={ckpt.mod_bits}, milestone={ckpt.milestone}, "
        f"checksum={ckpt.checksum_sha256[:12]}...{chain_msg}"
    )
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="python3 -m sw.cli",
        description="Host runtime CLI for the fpga-csail2019 AWS EC2 F2 solver.",
    )
    parser.add_argument("--backend", choices=["pci", "mock"], default="pci")
    parser.add_argument("--slot", type=int, default=0, help="AWS FPGA slot id (default: 0)")
    parser.add_argument("--pci-lib", type=Path, default=None, help="Override libcsail2019_pci.so path")
    parser.add_argument(
        "--mock-preset",
        choices=sorted(PRESETS.keys()),
        default="tiny128",
        help="Preset geometry for --backend mock (default: tiny128)",
    )
    parser.add_argument(
        "--mock-modulus-file",
        type=Path,
        default=None,
        help="Modulus file for --backend mock (default: synthetic preset modulus)",
    )
    parser.add_argument("--mock-rom-mode", action="store_true", help="Simulate TABLE_ROM_MODE=1")

    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("info", help="Query BUILD_ID, CLK_CFG, and STATUS registers")

    p_reset = sub.add_parser("reset", help="Issue SOFT_RESET or PAUSE_REQ")
    p_reset.add_argument("--pause", action="store_true", help="Send PAUSE_REQ instead of SOFT_RESET")

    p_run = sub.add_parser("run", help="Run modular squaring with checkpoints and milestones")
    p_run.add_argument("--modulus-file", type=Path, default=None, help="Path to modulus file")
    p_run.add_argument(
        "--preset",
        choices=sorted(PRESETS.keys()),
        default=None,
        help="Use synthetic test modulus from named preset",
    )
    p_run.add_argument("--target-iter", required=True, help="Target iteration count (int or 2**k)")
    p_run.add_argument("--chkpt-interval", default="0", help="Hardware auto-pause interval (default: 0)")
    p_run.add_argument("--chkpt-dir", type=Path, default=None, help="Checkpoint output directory")
    p_run.add_argument("--resume", type=Path, default=None, help="Resume from checkpoint JSON")
    p_run.add_argument(
        "--milestones",
        default="csail2019",
        help="Milestones: 'none', 'csail2019', or comma-separated list",
    )
    p_run.add_argument("--w0", default="2", help="Initial value W(0) (default: 2)")
    p_run.add_argument("--spot-check-max", type=int, default=64, help="Max delta for SW spot-check")
    p_run.add_argument("--skip-tables", action="store_true", help="Skip BAR0 table loading")
    p_run.add_argument("--reload-tables", action="store_true", help="Force table reload before run")
    p_run.add_argument("--poll-interval-ms", type=float, default=None, help="Status poll interval ms")

    p_ver = sub.add_parser("verify-checkpoint", help="Verify a saved checkpoint JSON")
    p_ver.add_argument("checkpoint", type=Path, help="Checkpoint JSON path")
    p_ver.add_argument("--modulus-file", type=Path, default=None, help="Path to modulus file")
    p_ver.add_argument(
        "--preset",
        choices=sorted(PRESETS.keys()),
        default=None,
        help="Use synthetic test modulus from named preset",
    )
    p_ver.add_argument("--prev-checkpoint", type=Path, default=None, help="Earlier checkpoint for chain check")
    p_ver.add_argument("--max-delta", type=int, default=64, help="Max delta for pow(W, 2**d, n) check")

    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.command == "info":
        return _cmd_info(args)
    if args.command == "reset":
        return _cmd_reset(args)
    if args.command == "run":
        return _cmd_run(args)
    if args.command == "verify-checkpoint":
        return _cmd_verify_checkpoint(args)
    parser.error(f"Unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
