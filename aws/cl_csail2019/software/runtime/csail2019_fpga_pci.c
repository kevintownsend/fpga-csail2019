#include "csail2019_fpga_pci.h"

#ifdef CSAIL2019_MOCK_PCI
#include "mock_fpga_pci.h"
#else
#include <fpga_mgmt.h>
#include <fpga_pci.h>
#endif

#include <errno.h>
#include <string.h>

_Static_assert(
    sizeof(pci_bar_handle_t) == sizeof(int),
    "AWS pci_bar_handle_t size must match int in csail2019_dev_t"
);

static int check_open(const csail2019_dev_t *dev) {
    if (!dev || !dev->is_open) {
        return -EINVAL;
    }
    return 0;
}

int csail2019_open(int slot_id, csail2019_dev_t *dev) {
    pci_bar_handle_t bar = PCI_BAR_HANDLE_INIT;
    uint32_t build_id = 0U;
    uint32_t clk_cfg  = 0U;
    int rc;

    if (!dev || slot_id < 0) {
        return -EINVAL;
    }

    memset(dev, 0, sizeof(*dev));
    dev->slot_id    = slot_id;
    dev->bar_handle = (int)PCI_BAR_HANDLE_INIT;

    rc = fpga_mgmt_init();
    if (rc != 0) {
        return rc;
    }

    rc = fpga_pci_init();
    if (rc != 0) {
        return rc;
    }

    rc = fpga_pci_attach(slot_id, FPGA_APP_PF, APP_PF_BAR0, 0U, &bar);
    if (rc != 0) {
        return rc;
    }

    rc = fpga_pci_peek(bar, CSAIL_REG_BUILD_ID, &build_id);
    if (rc != 0) {
        (void)fpga_pci_detach(bar);
        return rc;
    }

    rc = fpga_pci_peek(bar, CSAIL_REG_CLK_CFG, &clk_cfg);
    if (rc != 0) {
        (void)fpga_pci_detach(bar);
        return rc;
    }

    csail2019_decode_build_info(build_id, clk_cfg, &dev->info);
    if (dev->info.magic != CSAIL_BUILD_MAGIC || dev->info.version != CSAIL_REGMAP_VERSION) {
        (void)fpga_pci_detach(bar);
        memset(dev, 0, sizeof(*dev));
        dev->bar_handle = (int)PCI_BAR_HANDLE_INIT;
        return -EPROTO;
    }

    dev->bar_handle = (int)bar;
    dev->is_open    = 1;
    return 0;
}

void csail2019_close(csail2019_dev_t *dev) {
    if (!dev || !dev->is_open) {
        return;
    }
    (void)fpga_pci_detach((pci_bar_handle_t)dev->bar_handle);
    dev->bar_handle = (int)PCI_BAR_HANDLE_INIT;
    dev->is_open    = 0;
}

int csail2019_peek32(csail2019_dev_t *dev, uint32_t offset, uint32_t *val) {
    int rc = check_open(dev);
    if (rc != 0 || !val) {
        return -EINVAL;
    }
    return fpga_pci_peek((pci_bar_handle_t)dev->bar_handle, (uint64_t)offset, val);
}

int csail2019_poke32(csail2019_dev_t *dev, uint32_t offset, uint32_t val) {
    int rc = check_open(dev);
    if (rc != 0) {
        return rc;
    }
    return fpga_pci_poke((pci_bar_handle_t)dev->bar_handle, (uint64_t)offset, val);
}

int csail2019_read_status(csail2019_dev_t *dev, csail2019_status_t *out) {
    uint32_t raw = 0U;
    int rc;

    if (!out) {
        return -EINVAL;
    }
    rc = csail2019_peek32(dev, CSAIL_REG_STATUS, &raw);
    if (rc != 0) {
        return rc;
    }
    csail2019_decode_status(raw, out);
    return 0;
}

int csail2019_read_curr_iter(csail2019_dev_t *dev, uint64_t *out) {
    uint32_t lo = 0U;
    uint32_t hi = 0U;
    int rc;

    if (!out) {
        return -EINVAL;
    }
    rc = csail2019_peek32(dev, CSAIL_REG_CURR_ITER_LO, &lo);
    if (rc != 0) {
        return rc;
    }
    rc = csail2019_peek32(dev, CSAIL_REG_CURR_ITER_HI, &hi);
    if (rc != 0) {
        return rc;
    }
    *out = ((uint64_t)hi << 32) | (uint64_t)lo;
    return 0;
}

int csail2019_write_target_iter(csail2019_dev_t *dev, uint64_t target_iter) {
    int rc = csail2019_poke32(dev, CSAIL_REG_TARGET_ITER_LO, (uint32_t)(target_iter & 0xFFFFFFFFULL));
    if (rc != 0) {
        return rc;
    }
    return csail2019_poke32(dev, CSAIL_REG_TARGET_ITER_HI, (uint32_t)(target_iter >> 32));
}

int csail2019_write_chkpt_interval(csail2019_dev_t *dev, uint64_t chkpt_interval) {
    int rc = csail2019_poke32(
        dev, CSAIL_REG_CHKPT_INT_LO, (uint32_t)(chkpt_interval & 0xFFFFFFFFULL)
    );
    if (rc != 0) {
        return rc;
    }
    return csail2019_poke32(dev, CSAIL_REG_CHKPT_INT_HI, (uint32_t)(chkpt_interval >> 32));
}

int csail2019_write_state_limbs(
    csail2019_dev_t *dev,
    const uint32_t *limbs,
    size_t num_limbs
) {
    int rc = check_open(dev);
    if (rc != 0 || (!limbs && num_limbs > 0U)) {
        return -EINVAL;
    }
    if (num_limbs > (size_t)dev->info.num_limbs) {
        return -EINVAL;
    }
    for (size_t j = 0U; j < num_limbs; ++j) {
        rc = fpga_pci_poke((pci_bar_handle_t)dev->bar_handle, CSAIL_STATE_LIMB_ADDR(j), limbs[j]);
        if (rc != 0) {
            return rc;
        }
    }
    return 0;
}

int csail2019_read_state_limbs(
    csail2019_dev_t *dev,
    uint32_t *limbs,
    size_t num_limbs
) {
    int rc = check_open(dev);
    if (rc != 0 || (!limbs && num_limbs > 0U)) {
        return -EINVAL;
    }
    if (num_limbs > (size_t)dev->info.num_limbs) {
        return -EINVAL;
    }
    for (size_t j = 0U; j < num_limbs; ++j) {
        rc = fpga_pci_peek((pci_bar_handle_t)dev->bar_handle, CSAIL_STATE_LIMB_ADDR(j), &limbs[j]);
        if (rc != 0) {
            return rc;
        }
    }
    return 0;
}

int csail2019_load_table_burst(
    csail2019_dev_t *dev,
    uint32_t table_sel,
    const uint32_t *words,
    size_t num_words
) {
    pci_bar_handle_t bar;
    int rc = check_open(dev);
    if (rc != 0 || (!words && num_words > 0U)) {
        return -EINVAL;
    }

    bar = (pci_bar_handle_t)dev->bar_handle;

    rc = fpga_pci_poke(bar, CSAIL_REG_TABLE_CMD, CSAIL_TABLE_CMD_AUTO_INC_EN);
    if (rc != 0) {
        return rc;
    }
    rc = fpga_pci_poke(bar, CSAIL_REG_TABLE_SEL, table_sel);
    if (rc != 0) {
        return rc;
    }
    rc = fpga_pci_poke(bar, CSAIL_REG_TABLE_ADDR, 0U);
    if (rc != 0) {
        return rc;
    }
    rc = fpga_pci_poke(bar, CSAIL_REG_TABLE_WORD_IDX, 0U);
    if (rc != 0) {
        return rc;
    }

    for (size_t i = 0U; i < num_words; ++i) {
        rc = fpga_pci_poke(bar, CSAIL_REG_TABLE_WDATA, words[i]);
        if (rc != 0) {
            return rc;
        }
    }
    return 0;
}

int csail2019_commit_tables(csail2019_dev_t *dev) {
    csail2019_status_t st;
    int rc = csail2019_poke32(dev, CSAIL_REG_TABLE_CMD, CSAIL_TABLE_CMD_COMMIT_VALID);
    if (rc != 0) {
        return rc;
    }
    rc = csail2019_read_status(dev, &st);
    if (rc != 0) {
        return rc;
    }
    if (!st.tables_loaded && !st.rom_mode) {
        return -EIO;
    }
    return 0;
}

int csail2019_start(csail2019_dev_t *dev) {
    return csail2019_poke32(dev, CSAIL_REG_CTRL, CSAIL_CTRL_START);
}

int csail2019_request_pause(csail2019_dev_t *dev) {
    return csail2019_poke32(dev, CSAIL_REG_CTRL, CSAIL_CTRL_PAUSE_REQ);
}

int csail2019_resume(csail2019_dev_t *dev) {
    return csail2019_poke32(dev, CSAIL_REG_CTRL, CSAIL_CTRL_RESUME);
}

int csail2019_soft_reset(csail2019_dev_t *dev) {
    return csail2019_poke32(dev, CSAIL_REG_CTRL, CSAIL_CTRL_SOFT_RESET);
}
