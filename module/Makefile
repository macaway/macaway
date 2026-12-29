obj-m := hello.o

# KDIR comes from `nix develop .#kernel`.
all:
	$(MAKE) -C $(KDIR) M=$(CURDIR) modules

clean:
	$(MAKE) -C $(KDIR) M=$(CURDIR) clean
