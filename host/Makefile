# Builds wulkan-host from virglrenderer with the patches in ../patches and from venus-protocol
# (needs Python's mako).
VIRGLRENDERER  ?= ../../virglrenderer
VENUS_PROTOCOL ?= ../../venus-protocol
WULKAN         ?= ../../wulkand
V    := $(VIRGLRENDERER)/src
B    := build
INC  := -I. -I$(WULKAN) -include config.h -I$(B)/gen -I$(VENUS_PROTOCOL)/include -I$(V) -I$(V)/mesa -I$(V)/mesa/compat -I$(V)/mesa/pipe -I$(V)/venus
CFLAGS := -O2 -g -std=gnu11 -fno-strict-aliasing $(INC) -MMD -MP \
          -Wall -Wno-unused-function -Werror=implicit-function-declaration -Werror=incompatible-pointer-types
LIBS := -lvulkan -lpthread -lm -ldl
ifeq ($(shell uname),Darwin)
LIBS += -lobjc -framework Foundation -framework Metal -framework IOSurface
SURFACE := wk_surface.o
endif

# without the parts for Linux and Android that VKR_POOL replaces
VSRC := $(filter-out %/vkr_allocator.c %/vkr_android.c %/vkr_device_memory.c,$(wildcard $(V)/venus/*.c)) \
        $(V)/virgl_util.c \
        $(addprefix $(V)/mesa/util/,bitscan.c hash_table.c os_file.c os_misc.c ralloc.c u_cpu_detect.c u_debug.c u_math.c)
SRC  := main.c wk_pool.c
OBJ  := $(patsubst $(V)/%.c,$(B)/v/%.o,$(VSRC)) $(SRC:%.c=$(B)/%.o) $(SURFACE:%=$(B)/%)

all: $(B)/wulkan-host
$(B)/wulkan-host: $(OBJ)
	$(CC) -o $@ $^ $(LIBS)

$(OBJ): $(B)/gen/stamp
$(B)/gen/stamp: $(V)/venus/vkr_device_object.py $(V)/venus/vkr_device_object.json
	mkdir -p $(@D)
	python3 $< -o $(@D) $(word 2,$^)
	python3 $(VENUS_PROTOCOL)/vn_protocol.py --renderer --outdir $(@D)
	touch $@
$(B)/v/%.o: $(V)/%.c
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -c -o $@ $<
$(B)/%.o: %.c
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -c -o $@ $<
$(B)/%.o: %.m
	@mkdir -p $(@D)
	$(CC) -O2 -g -Wall -MMD -MP -c -o $@ $<

test: $(B)/pool_test
	$(B)/pool_test
$(B)/pool_test: wk_pool.c wk_pool.h
	@mkdir -p $(@D)
	$(CC) -O2 -g -Wall -DWK_POOL_TEST -o $@ $< -lpthread

clean:
	rm -rf $(B)
-include $(OBJ:.o=.d)
.PHONY: all test clean
