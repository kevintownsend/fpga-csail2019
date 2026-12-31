CC      ?= gcc
MOCK    ?= 0
# Not named SDK_DIR: AWS's sdk_setup.sh exports that, and it points one folder higher.
SDK_USERSPACE_DIR ?= $(AWS_FPGA_REPO_DIR)/sdk/userspace

CFLAGS  := -std=c11 -O2 -Wall -Wextra -Werror -fPIC

ifeq ($(MOCK),1)
LIB_NAME := libcsail2019_pci_mock.so
BIN_NAME := test_csail2019_mock
CPPFLAGS := -DCSAIL2019_MOCK_PCI -I.
SRCS     := csail2019_fpga_pci.c mock_fpga_pci.c
LDFLAGS  :=
LDLIBS   :=
else
LIB_NAME := libcsail2019_pci.so
BIN_NAME := test_csail2019
CPPFLAGS := -I. $(if $(AWS_FPGA_REPO_DIR),-I$(SDK_USERSPACE_DIR)/include,)
SRCS     := csail2019_fpga_pci.c
LDFLAGS  := $(if $(AWS_FPGA_REPO_DIR),-L$(SDK_USERSPACE_DIR)/lib/so,)
LDLIBS   := -lfpga_mgmt
endif

.PHONY: all test clean

all: $(LIB_NAME) $(BIN_NAME)

$(LIB_NAME): $(SRCS) csail2019_fpga_pci.h csail2019_regs.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -shared -o $@ $(SRCS) $(LDFLAGS) $(LDLIBS)

$(BIN_NAME): test_csail2019.c $(LIB_NAME) csail2019_fpga_pci.h csail2019_regs.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ test_csail2019.c -L. -Wl,-rpath,'$$ORIGIN' -l:$(LIB_NAME) $(LDFLAGS) $(LDLIBS)

test: all
ifeq ($(MOCK),1)
	./$(BIN_NAME) --slot 0 --info --selftest
else
	@echo "Live hardware test must be run on an EC2 F2 instance: ./$(BIN_NAME) --slot 0 --info --selftest"
endif

clean:
	rm -f libcsail2019_pci.so libcsail2019_pci_mock.so test_csail2019 test_csail2019_mock *.o
