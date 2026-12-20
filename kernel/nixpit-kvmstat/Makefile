# Out-of-tree Linux kbuild Makefile for nixpit_kvmstat.ko.
# Kbuild reads obj-m to compile nixpit_kvmstat.c into nixpit_kvmstat.ko against KERNELDIR.
obj-m += nixpit_kvmstat.o

KERNELDIR ?= /lib/modules/$(shell uname -r)/build
PWD := $(shell pwd)

# Build nixpit_kvmstat.ko using the target kernel's build system.
all:
	$(MAKE) -C $(KERNELDIR) M=$(PWD) modules

# Install the compiled .ko under $(INSTALL_MOD_PATH)/lib/modules/<ver>/extra/.
modules_install:
	$(MAKE) -C $(KERNELDIR) M=$(PWD) INSTALL_MOD_DIR=extra modules_install

# Remove kbuild intermediate artifacts.
clean:
	$(MAKE) -C $(KERNELDIR) M=$(PWD) clean
