"""Golden reference model for the fpga-csail2019 modular squaring solver."""

from .params import (
    CSAIL2019_3072_M4,
    CSAIL2019_3072_M6,
    PRESETS,
    SMALL_256_M4,
    TEST_MODULUS_128,
    TEST_MODULUS_256,
    TEST_MODULUS_3072,
    TINY_128_M4,
    SolverConfig,
    get_default_modulus,
    load_modulus_from_file,
)
from .solver_model import (
    BoundProof,
    RedundantSquarerModel,
    ReductionTables,
    SquarerSliceResult,
    TableStats,
)

__all__ = [
    "BoundProof",
    "CSAIL2019_3072_M4",
    "CSAIL2019_3072_M6",
    "PRESETS",
    "RedundantSquarerModel",
    "ReductionTables",
    "SMALL_256_M4",
    "SolverConfig",
    "SquarerSliceResult",
    "TEST_MODULUS_128",
    "TEST_MODULUS_256",
    "TEST_MODULUS_3072",
    "TINY_128_M4",
    "TableStats",
    "get_default_modulus",
    "load_modulus_from_file",
]
