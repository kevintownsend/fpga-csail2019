#include "mock_fpga_pci.h"
#include "csail2019_regs.h"

#include <errno.h>
#include <stdbool.h>
#include <string.h>

/* Default mock geometry matches the RTL/model tiny128 preset (MOD_BITS=128). */
#define MOCK_MOD_BITS        128U
#define MOCK_LIMB_W          16U
#define MOCK_REDUNDANT_BITS  1U
#define MOCK_FOLD_FACTOR     4U
#define MOCK_NUM_LIMBS       9U
#define MOCK_READ_PHASES     1U
#define MOCK_TABLE_CHUNK_W   8U
#define MOCK_CYC_PER_ITER    41U
#define MOCK_WORDS_PER_ENTRY ((MOCK_MOD_BITS + 31U) / 32U)

typedef struct {
    bool              attached;
    csail2019_state_t state;
    bool              tables_loaded;
    bool              rom_mode;
    bool              pause_req;
    bool              auto_inc_en;
    uint64_t          target_iter;
    uint64_t          curr_iter;
    uint64_t          chkpt_int;
    uint64_t          chkpt_rem;
    uint32_t          curr_iter_hi_shadow;
    bool              curr_iter_shadow_valid;
    uint32_t          tbl_sel;
    uint32_t          tbl_addr;
    uint32_t          tbl_word_idx;
    uint32_t          tbl_wdata;
    uint32_t          state_limbs[MOCK_NUM_LIMBS];
    uint64_t          table_write_count;
    uint32_t          last_table_word;
} mock_bar0_t;

static mock_bar0_t g_bar0;

static void mock_reset_state(void) {
    memset(&g_bar0, 0, sizeof(g_bar0));
    g_bar0.state = CSAIL_STATE_IDLE;
}

static uint32_t mock_build_id(void) {
    return ((uint32_t)CSAIL_BUILD_MAGIC << 24) |
           ((uint32_t)CSAIL_REGMAP_VERSION << 20) |
           ((uint32_t)MOCK_FOLD_FACTOR << 16) |
           ((uint32_t)MOCK_NUM_LIMBS << 8) |
           ((uint32_t)MOCK_READ_PHASES << 4) |
           (uint32_t)MOCK_TABLE_CHUNK_W;
}

static uint32_t mock_clk_cfg(void) {
    return ((uint32_t)MOCK_MOD_BITS << 20) |
           ((uint32_t)MOCK_CYC_PER_ITER << 12) |
           ((uint32_t)MOCK_LIMB_W << 7) |
           ((uint32_t)MOCK_REDUNDANT_BITS << 4);
}

static void mock_run_segment(void) {
    if (g_bar0.state != CSAIL_STATE_RUN) {
        return;
    }
    if (g_bar0.curr_iter >= g_bar0.target_iter) {
        g_bar0.state = CSAIL_STATE_DONE;
        return;
    }
    if (g_bar0.pause_req) {
        g_bar0.curr_iter += 1U;
        if (g_bar0.curr_iter >= g_bar0.target_iter) {
            g_bar0.state = CSAIL_STATE_DONE;
        } else {
            g_bar0.state = CSAIL_STATE_PAUSED;
        }
        return;
    }

    uint64_t rem = g_bar0.target_iter - g_bar0.curr_iter;
    if (g_bar0.chkpt_int > 0U && g_bar0.chkpt_rem == 0U) {
        g_bar0.chkpt_rem = g_bar0.chkpt_int;
    }

    if (g_bar0.chkpt_int > 0U && g_bar0.chkpt_rem < rem) {
        g_bar0.curr_iter += g_bar0.chkpt_rem;
        g_bar0.chkpt_rem = g_bar0.chkpt_int;
        g_bar0.state     = CSAIL_STATE_PAUSED;
    } else {
        g_bar0.curr_iter += rem;
        g_bar0.state      = CSAIL_STATE_DONE;
    }
    /* Simple deterministic limb mutation so state readout differs cleanly from initial */
    g_bar0.state_limbs[0] ^= (uint32_t)(g_bar0.curr_iter & 0xFFFFU);
}

int fpga_mgmt_init(void) {
    return 0;
}

int fpga_pci_init(void) {
    return 0;
}

int fpga_pci_attach(int slot_id, int pf_id, int bar_id, uint32_t flags, pci_bar_handle_t *handle) {
    (void)flags;
    if (!handle || slot_id < 0 || pf_id != FPGA_APP_PF || bar_id != APP_PF_BAR0) {
        return -EINVAL;
    }
    if (!g_bar0.attached) {
        mock_reset_state();
        g_bar0.attached = true;
    }
    *handle = 1;
    return 0;
}

int fpga_pci_detach(pci_bar_handle_t handle) {
    if (handle != 1 || !g_bar0.attached) {
        return -EINVAL;
    }
    g_bar0.attached = false;
    return 0;
}

int fpga_pci_peek(pci_bar_handle_t handle, uint64_t offset, uint32_t *value) {
    if (handle != 1 || !g_bar0.attached || !value || (offset & 0x3ULL) != 0ULL) {
        return -EINVAL;
    }

    mock_run_segment();

    if (offset >= CSAIL_REG_STATE_BASE && offset <= CSAIL_REG_STATE_END) {
        uint32_t idx = (uint32_t)((offset - CSAIL_REG_STATE_BASE) / 4U);
        *value = (idx < MOCK_NUM_LIMBS) ? g_bar0.state_limbs[idx] : 0U;
        return 0;
    }

    switch ((uint32_t)offset) {
        case CSAIL_REG_CTRL:
            *value = g_bar0.pause_req ? CSAIL_CTRL_PAUSE_REQ : 0U;
            return 0;
        case CSAIL_REG_STATUS:
            *value = ((uint32_t)g_bar0.state & CSAIL_STATUS_STATE_MASK) |
                     (g_bar0.tables_loaded ? CSAIL_STATUS_TABLES_LOADED : 0U) |
                     (g_bar0.rom_mode ? CSAIL_STATUS_ROM_MODE : 0U) |
                     (g_bar0.pause_req ? CSAIL_STATUS_PAUSE_REQ : 0U);
            return 0;
        case CSAIL_REG_BUILD_ID:
            *value = mock_build_id();
            return 0;
        case CSAIL_REG_CLK_CFG:
            *value = mock_clk_cfg();
            return 0;
        case CSAIL_REG_TARGET_ITER_LO:
            *value = (uint32_t)(g_bar0.target_iter & 0xFFFFFFFFULL);
            return 0;
        case CSAIL_REG_TARGET_ITER_HI:
            *value = (uint32_t)(g_bar0.target_iter >> 32);
            return 0;
        case CSAIL_REG_CURR_ITER_LO:
            g_bar0.curr_iter_hi_shadow    = (uint32_t)(g_bar0.curr_iter >> 32);
            g_bar0.curr_iter_shadow_valid = true;
            *value = (uint32_t)(g_bar0.curr_iter & 0xFFFFFFFFULL);
            return 0;
        case CSAIL_REG_CURR_ITER_HI:
            *value = g_bar0.curr_iter_shadow_valid
                         ? g_bar0.curr_iter_hi_shadow
                         : (uint32_t)(g_bar0.curr_iter >> 32);
            g_bar0.curr_iter_shadow_valid = false;
            return 0;
        case CSAIL_REG_CHKPT_INT_LO:
            *value = (uint32_t)(g_bar0.chkpt_int & 0xFFFFFFFFULL);
            return 0;
        case CSAIL_REG_CHKPT_INT_HI:
            *value = (uint32_t)(g_bar0.chkpt_int >> 32);
            return 0;
        case CSAIL_REG_TABLE_SEL:
            *value = g_bar0.tbl_sel;
            return 0;
        case CSAIL_REG_TABLE_ADDR:
            *value = g_bar0.tbl_addr;
            return 0;
        case CSAIL_REG_TABLE_WORD_IDX:
            *value = g_bar0.tbl_word_idx;
            return 0;
        case CSAIL_REG_TABLE_WDATA:
            *value = g_bar0.tbl_wdata;
            return 0;
        case CSAIL_REG_TABLE_CMD:
            *value = g_bar0.auto_inc_en ? CSAIL_TABLE_CMD_AUTO_INC_EN : 0U;
            return 0;
        default:
            *value = 0U;
            return 0;
    }
}

int fpga_pci_poke(pci_bar_handle_t handle, uint64_t offset, uint32_t value) {
    if (handle != 1 || !g_bar0.attached || (offset & 0x3ULL) != 0ULL) {
        return -EINVAL;
    }

    if (offset >= CSAIL_REG_STATE_BASE && offset <= CSAIL_REG_STATE_END) {
        uint32_t idx = (uint32_t)((offset - CSAIL_REG_STATE_BASE) / 4U);
        if (g_bar0.state == CSAIL_STATE_IDLE && idx < MOCK_NUM_LIMBS) {
            g_bar0.state_limbs[idx] = value & ((1U << (MOCK_LIMB_W + MOCK_REDUNDANT_BITS)) - 1U);
        }
        return 0;
    }

    switch ((uint32_t)offset) {
        case CSAIL_REG_CTRL:
            if (value & CSAIL_CTRL_SOFT_RESET) {
                g_bar0.state                  = CSAIL_STATE_IDLE;
                g_bar0.curr_iter              = 0U;
                g_bar0.chkpt_rem              = 0U;
                g_bar0.pause_req              = false;
                g_bar0.curr_iter_shadow_valid = false;
            } else if ((value & CSAIL_CTRL_START) &&
                       (g_bar0.tables_loaded || g_bar0.rom_mode) &&
                       (g_bar0.state == CSAIL_STATE_IDLE || g_bar0.state == CSAIL_STATE_DONE)) {
                g_bar0.curr_iter              = 0U;
                g_bar0.chkpt_rem              = g_bar0.chkpt_int;
                g_bar0.pause_req              = false;
                g_bar0.curr_iter_shadow_valid = false;
                g_bar0.state = (g_bar0.target_iter == 0U) ? CSAIL_STATE_DONE : CSAIL_STATE_RUN;
            } else if ((value & CSAIL_CTRL_RESUME) && g_bar0.state == CSAIL_STATE_PAUSED) {
                g_bar0.pause_req = false;
                g_bar0.chkpt_rem = g_bar0.chkpt_int;
                g_bar0.state     = CSAIL_STATE_RUN;
            } else {
                g_bar0.pause_req = (value & CSAIL_CTRL_PAUSE_REQ) != 0U;
            }
            return 0;
        case CSAIL_REG_TARGET_ITER_LO:
            if (g_bar0.state == CSAIL_STATE_IDLE || g_bar0.state == CSAIL_STATE_DONE) {
                g_bar0.target_iter = (g_bar0.target_iter & 0xFFFFFFFF00000000ULL) | (uint64_t)value;
            }
            return 0;
        case CSAIL_REG_TARGET_ITER_HI:
            if (g_bar0.state == CSAIL_STATE_IDLE || g_bar0.state == CSAIL_STATE_DONE) {
                g_bar0.target_iter = (g_bar0.target_iter & 0x00000000FFFFFFFFULL) | ((uint64_t)value << 32);
            }
            return 0;
        case CSAIL_REG_CHKPT_INT_LO:
            if (g_bar0.state != CSAIL_STATE_RUN) {
                g_bar0.chkpt_int = (g_bar0.chkpt_int & 0xFFFFFFFF00000000ULL) | (uint64_t)value;
            }
            return 0;
        case CSAIL_REG_CHKPT_INT_HI:
            if (g_bar0.state != CSAIL_STATE_RUN) {
                g_bar0.chkpt_int = (g_bar0.chkpt_int & 0x00000000FFFFFFFFULL) | ((uint64_t)value << 32);
            }
            return 0;
        case CSAIL_REG_TABLE_SEL:
            if (!g_bar0.rom_mode && g_bar0.state == CSAIL_STATE_IDLE) {
                g_bar0.tbl_sel = value & 0x0FU;
            }
            return 0;
        case CSAIL_REG_TABLE_ADDR:
            if (!g_bar0.rom_mode && g_bar0.state == CSAIL_STATE_IDLE) {
                g_bar0.tbl_addr = value & ((1U << MOCK_TABLE_CHUNK_W) - 1U);
            }
            return 0;
        case CSAIL_REG_TABLE_WORD_IDX:
            if (!g_bar0.rom_mode && g_bar0.state == CSAIL_STATE_IDLE) {
                g_bar0.tbl_word_idx = value & 0x03U;
            }
            return 0;
        case CSAIL_REG_TABLE_WDATA:
            if (!g_bar0.rom_mode && g_bar0.state == CSAIL_STATE_IDLE) {
                g_bar0.tbl_wdata = value;
                if (g_bar0.auto_inc_en) {
                    g_bar0.tables_loaded = false;
                    g_bar0.table_write_count += 1U;
                    g_bar0.last_table_word = value;
                    if (g_bar0.tbl_word_idx == (MOCK_WORDS_PER_ENTRY - 1U)) {
                        g_bar0.tbl_word_idx = 0U;
                        g_bar0.tbl_addr = (g_bar0.tbl_addr + 1U) & ((1U << MOCK_TABLE_CHUNK_W) - 1U);
                    } else {
                        g_bar0.tbl_word_idx += 1U;
                    }
                }
            }
            return 0;
        case CSAIL_REG_TABLE_CMD:
            if (!g_bar0.rom_mode) {
                g_bar0.auto_inc_en = (value & CSAIL_TABLE_CMD_AUTO_INC_EN) != 0U;
                if (value & CSAIL_TABLE_CMD_COMMIT_VALID) {
                    g_bar0.tables_loaded = true;
                } else if (g_bar0.state == CSAIL_STATE_IDLE && (value & CSAIL_TABLE_CMD_WR_STROBE)) {
                    g_bar0.tables_loaded = false;
                    g_bar0.table_write_count += 1U;
                    g_bar0.last_table_word = g_bar0.tbl_wdata;
                }
            }
            return 0;
        default:
            return 0;
    }
}

uint64_t mock_fpga_get_table_write_count(void) {
    return g_bar0.table_write_count;
}

uint32_t mock_fpga_get_last_table_word(void) {
    return g_bar0.last_table_word;
}
