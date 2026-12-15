#ifndef MOCK_FPGA_PCI_H
#define MOCK_FPGA_PCI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Minimal AWS FPGA SDK compatible definitions for local MOCK=1 builds/tests. */
typedef int pci_bar_handle_t;

#define PCI_BAR_HANDLE_INIT (-1)
#define FPGA_APP_PF         0
#define APP_PF_BAR0         0

int fpga_mgmt_init(void);
int fpga_pci_init(void);
int fpga_pci_attach(int slot_id, int pf_id, int bar_id, uint32_t flags, pci_bar_handle_t *handle);
int fpga_pci_detach(pci_bar_handle_t handle);
int fpga_pci_peek(pci_bar_handle_t handle, uint64_t offset, uint32_t *value);
int fpga_pci_poke(pci_bar_handle_t handle, uint64_t offset, uint32_t value);

/* Test inspection helpers exposed only in MOCK=1 builds */
uint64_t mock_fpga_get_table_write_count(void);
uint32_t mock_fpga_get_last_table_word(void);

#ifdef __cplusplus
}
#endif

#endif /* MOCK_FPGA_PCI_H */
