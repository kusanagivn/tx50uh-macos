#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project"
staging="$(mktemp -d "$project/.tx50uh-gui.XXXXXXXX")"
trap 'rm -rf "$staging"' EXIT
app="$staging/TX50UH Wi-Fi.app"

mkdir -p "$app/Contents/"{MacOS,bin,firmware,Frameworks,Resources}
cp gui/Info.plist "$app/Contents/Info.plist"
cp bin/tx50uh bin/tx50uh-usb "$app/Contents/bin/"
cp firmware/rtw8852c_fw-2.bin firmware/LICENCE.rtlwifi_firmware.txt "$app/Contents/firmware/"
cp COPYING THIRD_PARTY.md LICENSE.md gui/Resources/AppIcon.icns "$app/Contents/Resources/"
cp -R LICENSES "$app/Contents/Resources/"

libusb="$(otool -L bin/tx50uh-usb | awk '/libusb-1[.]0.*dylib/ {print $1; exit}')"
if [[ "$libusb" != /* || ! -f "$libusb" ]]; then
    printf 'Cannot locate the libusb dylib used by tx50uh-usb.\n' >&2
    exit 1
fi
cp "$libusb" "$app/Contents/Frameworks/libusb.dylib"
if nm -u "$app/Contents/Frameworks/libusb.dylib" | grep -Fx '_pipe2' >/dev/null; then
    printf 'Bundled libusb requires pipe2, which is unavailable on macOS 26. Rebuild libusb with ac_cv_func_pipe2=no.\n' >&2
    exit 1
fi
libusb_root="$(pkg-config --variable=prefix libusb-1.0)"
if [[ ! -f "$libusb_root/COPYING" ]]; then
    printf 'Cannot locate the libusb license at %s/COPYING.\n' "$libusb_root" >&2
    exit 1
fi
cp "$libusb_root/COPYING" "$app/Contents/Resources/COPYING.libusb"
pkg-config --modversion libusb-1.0 > "$app/Contents/Resources/LIBUSB-VERSION.txt"
chmod u+w "$app/Contents/Frameworks/libusb.dylib"
install_name_tool -id '@rpath/libusb.dylib' "$app/Contents/Frameworks/libusb.dylib"
install_name_tool -change "$libusb" '@loader_path/../Frameworks/libusb.dylib' "$app/Contents/bin/tx50uh-usb"
strip -S -x "$app/Contents/bin/tx50uh"

xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macosx26.0 \
    gui/TX50UHApp.swift gui/AdapterModel.swift gui/DriverSession.swift gui/WiFiKeychain.swift -o "$app/Contents/MacOS/TX50UH"
for binary in "$app/Contents/Frameworks/libusb.dylib" "$app/Contents/bin/tx50uh-usb" "$app/Contents/bin/tx50uh"; do
    codesign --force --sign - "$binary"
done
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if ! "$app/Contents/bin/tx50uh-usb" check-libusb; then
    printf 'Bundled libusb could not initialize on this Mac.\n' >&2
    exit 1
fi

destination="$project/TX50UH Wi-Fi.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$staging/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$staging/previous.app" ]]; then mv "$staging/previous.app" "$destination"; fi
    exit 1
fi
printf '%s\n' "$destination"
