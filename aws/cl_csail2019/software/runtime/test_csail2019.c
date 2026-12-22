#include "csail2019_fpga_pci.h"

#ifdef CSAIL2019_MOCK_PCI
#include "mock_fpga_pci.h"
#endif

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *state_name(csail2019_state_t st) {
    switch (st) {
        case CSAIL_STATE_IDLE:   return "IDLE";
        case CSAIL_STATE_RUN:    return "RUN";
        case CSAIL_STATE_PAUSED: return "PAUSED";
        case CSAIL_STATE_DONE:   return "DONE";
        default:                 return "UNKNOWN";
    }
}

static void print_info(const csail2019_dev_t *dev) {
    const csail2019_build_info_t *b = &dev->info;
    double freq_mhz = csail2019_clk_freq_mhz(b->clk_cfg_id);
    printf("CSAIL2019 FPGA Slot %d:\n", dev->slot_id);
    printf("  BUILD_ID  : 0x%08X (magic=0x%02X ver=%u M=%u num_limbs=%u phases=%u chunk_w=%u)\n",
           b->raw_build_id, b->magic, b->version, b->fold_factor, b->num_limbs,
           b->read_phases, b->table_chunk_w);
    printf("  CLK_CFG   : 0x%08X (mod_bits=%u cyc_per_iter=%u limb_w=%u r=%u clk_cfg_id=%u %.1fMHz)\n",
           b->raw_clk_cfg, b->mod_bits, b->cyc_per_iter, b->limb_w, b->redundant_bits,
           b->clk_cfg_id, freq_mhz);
}

static int run_selftest(csail2019_dev_t *dev) {
    csail2019_status_t st;
    uint32_t limbs[256];
    uint32_t readback[256];
    uint64_t iter = 0U;
    size_t n = (size_t)dev->info.num_limbs;
    int rc;

    if (n == 0U || n > 256U) {
        fprintf(stderr, "Invalid num_limbs=%zu\n", n);
        return 1;
    }

    rc = csail2019_soft_reset(dev);
    if (rc != 0) {
        fprintf(stderr, "csail2019_soft_reset failed: %d\n", rc);
        return 1;
    }

    rc = csail2019_read_status(dev, &st);
    if (rc != 0 || st.state != CSAIL_STATE_IDLE) {
        fprintf(stderr, "Expected IDLE after soft_reset (rc=%d state=%d)\n", rc, (int)st.state);
        return 1;
    }

    for (size_t j = 0U; j < n; ++j) {
        limbs[j] = (uint32_t)(0x100U + j);
    }
    rc = csail2019_write_state_limbs(dev, limbs, n);
    if (rc != 0) {
        fprintf(stderr, "write_state_limbs failed: %d\n", rc);
        return 1;
    }
    rc = csail2019_read_state_limbs(dev, readback, n);
    if (rc != 0) {
        fprintf(stderr, "read_state_limbs failed: %d\n", rc);
        return 1;
    }
    for (size_t j = 0U; j < n; ++j) {
        if (readback[j] != limbs[j]) {
            fprintf(stderr, "Limb mismatch at %zu: got 0x%X exp 0x%X\n", j, readback[j], limbs[j]);
            return 1;
        }
    }

    if (!st.rom_mode) {
        uint32_t sample_words[8] = {
            0x11223344U, 0x55667788U, 0x99AABBCCU, 0xDDEEFF00U,
            0x01020304U, 0x05060708U, 0x090A0B0CU, 0x0D0E0F10U
        };
        rc = csail2019_load_table_burst(dev, 0U, sample_words, 8U);
        if (rc != 0) {
            fprintf(stderr, "load_table_burst failed: %d\n", rc);
            return 1;
        }
        rc = csail2019_commit_tables(dev);
        if (rc != 0) {
            fprintf(stderr, "commit_tables failed: %d\n", rc);
            return 1;
        }
#ifdef CSAIL2019_MOCK_PCI
        if (mock_fpga_get_table_write_count() < 8U ||
            mock_fpga_get_last_table_word() != sample_words[7]) {
            fprintf(stderr, "Mock table burst counter mismatch\n");
            return 1;
        }
#endif
    }

    rc = csail2019_write_chkpt_interval(dev, 3ULL);
    if (rc != 0) {
        fprintf(stderr, "write_chkpt_interval failed: %d\n", rc);
        return 1;
    }
    rc = csail2019_write_target_iter(dev, 7ULL);
    if (rc != 0) {
        fprintf(stderr, "write_target_iter failed: %d\n", rc);
        return 1;
    }
    rc = csail2019_start(dev);
    if (rc != 0) {
        fprintf(stderr, "start failed: %d\n", rc);
        return 1;
    }

    for (int poll = 0; poll < 10000; ++poll) {
        rc = csail2019_read_status(dev, &st);
        if (rc != 0) {
            fprintf(stderr, "read_status failed: %d\n", rc);
            return 1;
        }
        if (st.state == CSAIL_STATE_PAUSED) {
            rc = csail2019_resume(dev);
            if (rc != 0) {
                fprintf(stderr, "resume failed: %d\n", rc);
                return 1;
            }
        } else if (st.state == CSAIL_STATE_DONE) {
            break;
        }
    }

    if (st.state != CSAIL_STATE_DONE) {
        fprintf(stderr, "Did not reach DONE during selftest (state=%s)\n", state_name(st.state));
        return 1;
    }
    rc = csail2019_read_curr_iter(dev, &iter);
    if (rc != 0 || iter != 7ULL) {
        fprintf(stderr, "Unexpected curr_iter=%" PRIu64 " (expected 7, rc=%d)\n", iter, rc);
        return 1;
    }

    rc = csail2019_soft_reset(dev);
    if (rc != 0) {
        fprintf(stderr, "Final soft_reset failed: %d\n", rc);
        return 1;
    }

    printf("ALL C RUNTIME TESTS PASSED\n");
    return 0;
}

int main(int argc, char **argv) {
    int slot_id     = 0;
    int do_info     = 0;
    int do_status   = 0;
    int do_reset    = 0;
    int do_selftest = 0;
    csail2019_dev_t dev;
    int rc;

    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--slot") == 0 && (i + 1) < argc) {
            slot_id = atoi(argv[++i]);
        } else if (strcmp(argv[i], "--info") == 0) {
            do_info = 1;
        } else if (strcmp(argv[i], "--status") == 0) {
            do_status = 1;
        } else if (strcmp(argv[i], "--soft-reset") == 0) {
            do_reset = 1;
        } else if (strcmp(argv[i], "--selftest") == 0) {
            do_selftest = 1;
        } else {
            fprintf(
                stderr,
                "Usage: %s [--slot N] [--info] [--status] [--soft-reset] [--selftest]\n",
                argv[0]
            );
            return 1;
        }
    }

    if (!do_info && !do_status && !do_reset && !do_selftest) {
        do_info   = 1;
        do_status = 1;
    }

    rc = csail2019_open(slot_id, &dev);
    if (rc != 0) {
        fprintf(stderr, "csail2019_open(slot=%d) failed: %d\n", slot_id, rc);
        return 1;
    }

    if (do_info) {
        print_info(&dev);
    }

    if (do_reset) {
        rc = csail2019_soft_reset(&dev);
        if (rc != 0) {
            fprintf(stderr, "csail2019_soft_reset failed: %d\n", rc);
            csail2019_close(&dev);
            return 1;
        }
        printf("Soft reset complete.\n");
    }

    if (do_status) {
        csail2019_status_t st;
        uint64_t curr_iter = 0U;
        if (csail2019_read_status(&dev, &st) != 0 ||
            csail2019_read_curr_iter(&dev, &curr_iter) != 0) {
            fprintf(stderr, "Failed to read status/curr_iter\n");
            csail2019_close(&dev);
            return 1;
        }
        printf("Status: state=%s tables_loaded=%d rom_mode=%d pause_req=%d curr_iter=%" PRIu64 "\n",
               state_name(st.state), (int)st.tables_loaded, (int)st.rom_mode,
               (int)st.pause_req, curr_iter);
    }

    if (do_selftest) {
        rc = run_selftest(&dev);
        csail2019_close(&dev);
        return rc;
    }

    csail2019_close(&dev);
    return 0;
}
