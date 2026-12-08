export MACOSX_DEPLOYMENT_TARGET ?= 26.0

FIRMWARE := firmware/rtw8852c_fw-2.bin
FIRMWARE_URL := https://gitlab.com/kernel-firmware/linux-firmware/-/raw/6f20b31f588e12d58e21da8065bb5802611a6274/rtw89/rtw8852c_fw-2.bin
FIRMWARE_SHA256 := b370e235c09816cde0ef466729a2c7b89fd8056a2a3fad8d1c1261026a57425f

.PHONY: all clean
all: bin/tx50uh-usb $(FIRMWARE)
	$(MAKE) -C port

bin/tx50uh-usb: tools/tx50uh-usb.m
	mkdir -p bin
	clang -fobjc-arc -O2 -Wall -Wextra -Werror $$(pkg-config --cflags libusb-1.0) "$<" $$(pkg-config --libs libusb-1.0) -framework IOKit -framework CoreFoundation -framework Foundation -framework IOUSBHost -o "$@.new"
	mv "$@.new" "$@"

$(FIRMWARE):
	@set -eu; \
	temporary=$$(mktemp "$@.XXXXXXXX"); \
	trap 'rm -f "$$temporary"' EXIT; \
	curl --fail --location --silent --show-error --retry 2 --connect-timeout 15 \
		--max-time 120 "$(FIRMWARE_URL)" --output "$$temporary"; \
	printf '%s  %s\n' "$(FIRMWARE_SHA256)" "$$temporary" | shasum -a 256 -c -; \
	mv "$$temporary" "$@"

clean:
	$(MAKE) -C port clean
	rm -f bin/tx50uh-usb bin/tx50uh

.PHONY: gui
gui: all
	./gui/build.sh
