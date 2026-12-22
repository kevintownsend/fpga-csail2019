#ifndef CSAIL2019_REGS_H
#define CSAIL2019_REGS_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Expected BUILD_ID metadata constants matching csail2019_ocl_regs.sv */
#define CSAIL_BUILD_MAGIC       0xC5U
#define CSAIL_REGMAP_VERSION    0x1U

/* BAR0 OCL byte offsets */
#define CSAIL_REG_CTRL          0x0000U
#define CSAIL_REG_STATUS        0x0004U
#define CSAIL_REG_BUILD_ID      0x0008U
#define CSAIL_REG_CLK_CFG       0x000CU
#define CSAIL_REG_TARGET_ITER_LO 0x0010U
#define CSAIL_REG_TARGET_ITER_HI 0x0014U
#define CSAIL_REG_CURR_ITER_LO  0x0018U
#define CSAIL_REG_CURR_ITER_HI  0x001CU
#define CSAIL_REG_CHKPT_INT_LO  0x0020U
#define CSAIL_REG_CHKPT_INT_HI  0x0024U
#define CSAIL_REG_TABLE_SEL     0x0028U
#define CSAIL_REG_TABLE_ADDR    0x002CU
#define CSAIL_REG_TABLE_WORD_IDX 0x0030U
#define CSAIL_REG_TABLE_WDATA   0x0034U
#define CSAIL_REG_TABLE_CMD     0x0038U
#define CSAIL_REG_STATE_BASE    0x0400U
#define CSAIL_REG_STATE_END     0x07FCU

#define CSAIL_STATE_LIMB_ADDR(j) (CSAIL_REG_STATE_BASE + (4U * (uint32_t)(j)))

/* CTRL register bits (0x0000) */
#define CSAIL_CTRL_START        (1U << 0)
#define CSAIL_CTRL_PAUSE_REQ    (1U << 1)
#define CSAIL_CTRL_RESUME       (1U << 2)
#define CSAIL_CTRL_SOFT_RESET   (1U << 3)

/* STATUS register bits (0x0004) */
#define CSAIL_STATUS_STATE_MASK     0x03U
#define CSAIL_STATUS_TABLES_LOADED  (1U << 2)
#define CSAIL_STATUS_ROM_MODE       (1U << 3)
#define CSAIL_STATUS_PAUSE_REQ      (1U << 4)

/* TABLE_CMD register bits (0x0038) */
#define CSAIL_TABLE_CMD_WR_STROBE   (1U << 0)
#define CSAIL_TABLE_CMD_COMMIT_VALID (1U << 1)
#define CSAIL_TABLE_CMD_AUTO_INC_EN (1U << 2)

typedef enum {
    CSAIL_STATE_IDLE   = 0,
    CSAIL_STATE_RUN    = 1,
    CSAIL_STATE_PAUSED = 2,
    CSAIL_STATE_DONE   = 3
} csail2019_state_t;

typedef struct {
    uint32_t raw_build_id;
    uint32_t raw_clk_cfg;
    uint8_t  magic;
    uint8_t  version;
    uint8_t  fold_factor;
    uint16_t num_limbs;
    uint8_t  read_phases;
    uint8_t  table_chunk_w;
    uint16_t mod_bits;
    uint16_t cyc_per_iter;
    uint8_t  limb_w;
    uint8_t  redundant_bits;
    uint8_t  clk_cfg_id;
} csail2019_build_info_t;

typedef struct {
    uint32_t          raw;
    csail2019_state_t state;
    bool              tables_loaded;
    bool              rom_mode;
    bool              pause_req;
} csail2019_status_t;

static inline void csail2019_decode_build_info(
    uint32_t build_id,
    uint32_t clk_cfg,
    csail2019_build_info_t *out
) {
    out->raw_build_id   = build_id;
    out->raw_clk_cfg    = clk_cfg;
    out->magic          = (uint8_t)((build_id >> 24) & 0xFFU);
    out->version        = (uint8_t)((build_id >> 20) & 0x0FU);
    out->fold_factor    = (uint8_t)((build_id >> 16) & 0x0FU);
    out->num_limbs      = (uint16_t)((build_id >> 8) & 0xFFU);
    out->read_phases    = (uint8_t)((build_id >> 4) & 0x0FU);
    out->table_chunk_w  = (uint8_t)(build_id & 0x0FU);
    out->mod_bits       = (uint16_t)((clk_cfg >> 20) & 0xFFFU);
    out->cyc_per_iter   = (uint16_t)((clk_cfg >> 12) & 0xFFU);
    out->limb_w         = (uint8_t)((clk_cfg >> 7) & 0x1FU);
    out->redundant_bits = (uint8_t)((clk_cfg >> 4) & 0x07U);
    out->clk_cfg_id     = (uint8_t)(clk_cfg & 0x0FU);
}

static inline double csail2019_clk_freq_mhz(uint8_t clk_cfg_id) {
    switch (clk_cfg_id) {
        case 0U: return 250.0;
        case 1U: return 200.0;
        case 2U: return 187.5;
        case 3U: return 125.0;
        default: return 250.0;
    }
}

static inline void csail2019_decode_status(uint32_t raw, csail2019_status_t *out) {
    out->raw           = raw;
    out->state         = (csail2019_state_t)(raw & CSAIL_STATUS_STATE_MASK);
    out->tables_loaded = (raw & CSAIL_STATUS_TABLES_LOADED) != 0U;
    out->rom_mode      = (raw & CSAIL_STATUS_ROM_MODE) != 0U;
    out->pause_req     = (raw & CSAIL_STATUS_PAUSE_REQ) != 0U;
}

#ifdef __cplusplus
}
#endif

#endif /* CSAIL2019_REGS_H */
