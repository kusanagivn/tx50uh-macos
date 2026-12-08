# Build the TX50UH rtw89 port against the macOS compatibility layer.
SRC := ../rtw89/src
CFLAGS := -MMD -MP -O2 -g -w -DCONFIG_RTW89_DEBUGMSG -fno-strict-aliasing -fms-extensions -DKBUILD_MODNAME='"rtw89"' -Icompat -Icompat/uapi -I$(SRC) -Ihost
RTW := core fw mac phy chan efuse cam ps sar regd ser util rtw8852c rtw8852c_rfk rtw8852c_rfk_table rtw8852c_table rtw8852cu usb coex mac80211
HOST := ksupport debug_macos mm_core mlme datapath supplicant sae acpi_stub main
SYSHOST := usb_shim crypto net net6 ecp256
OBJ := $(addprefix build/rtw_,$(addsuffix .o,$(RTW))) $(addprefix build/host_,$(addsuffix .o,$(HOST))) $(addprefix build/sys_,$(addsuffix .o,$(SYSHOST)))

all: ../bin/tx50uh
../bin/tx50uh: $(OBJ) | ../bin
	clang -o $@.new $(OBJ) -lpthread -framework CoreFoundation -framework IOKit -framework SystemConfiguration
	mv "$@.new" "$@"
build/rtw_regd.o: $(SRC)/regd.c patches/regd_null.sed | build
	sed -f patches/regd_null.sed $(SRC)/regd.c > build/regd_patched.c
	clang $(CFLAGS) -I$(SRC) -c build/regd_patched.c -o $@
build/rtw_%.o: $(SRC)/%.c | build
	clang $(CFLAGS) -c $< -o $@
build/host_%.o: host/%.c | build
	clang $(CFLAGS) -c $< -o $@
build/sys_%.o: host/%.c | build
	clang $(CFLAGS) -c $< -o $@
build ../bin:
	mkdir -p "$@"

.PHONY: all clean
clean:
	rm -f build/*.o build/*.d build/regd_patched.c

-include $(wildcard build/*.d)
