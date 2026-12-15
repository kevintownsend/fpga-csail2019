#ifndef CSAIL2019_FPGA_PCI_H
#define CSAIL2019_FPGA_PCI_H

#include <stddef.h>
#include <stdint.h>

#include "csail2019_regs.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct csail2019_dev {
    int                    slot_id;
    int                    bar_handle;
    int                    is_open;
    csail2019_build_info_t info;
} csail2019_dev_t;

int csail2019_open(int slot_id, csail2019_dev_t *dev);
void csail2019_close(csail2019_dev_t *dev);

int csail2019_peek32(csail2019_dev_t *dev, uint32_t offset, uint32_t *val);
int csail2019_poke32(csail2019_dev_t *dev, uint32_t offset, uint32_t val);

int csail2019_read_status(csail2019_dev_t *dev, csail2019_status_t *out);
int csail2019_read_curr_iter(csail2019_dev_t *dev, uint64_t *out);
int csail2019_write_target_iter(csail2019_dev_t *dev, uint64_t target_iter);
int csail2019_write_chkpt_interval(csail2019_dev_t *dev, uint64_t chkpt_interval);

int csail2019_write_state_limbs(
    csail2019_dev_t *dev,
    const uint32_t *limbs,
    size_t num_limbs
);
int csail2019_read_state_limbs(
    csail2019_dev_t *dev,
    uint32_t *limbs,
    size_t num_limbs
);

int csail2019_load_table_burst(
    csail2019_dev_t *dev,
    uint32_t table_sel,
    const uint32_t *words,
    size_t num_words
);
int csail2019_commit_tables(csail2019_dev_t *dev);

int csail2019_start(csail2019_dev_t *dev);
int csail2019_request_pause(csail2019_dev_t *dev);
int csail2019_resume(csail2019_dev_t *dev);
int csail2019_soft_reset(csail2019_dev_t *dev);

#ifdef __cplusplus
}
#endif

#endif /* CSAIL2019_FPGA_PCI_H */
