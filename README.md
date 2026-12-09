# Archer TX50UH Wi-Fi for macOS

An experimental, unofficial macOS app and user-space driver for the **TP-Link Archer TX50UH**. It uses the Realtek RTL8852CU family driver from `rtw89` to bring up the adapter and a SwiftUI app to scan and connect to Wi-Fi networks.

> **Known issue:** Unplugging and reconnecting has left the adapter in virtual CD mode (`0bda:1a2b`) in prior tests. The app needs Wi-Fi mode (`35bc:0101`) before it can scan or connect. See [USB troubleshooting](#usb-troubleshooting).

## Requirements

- Apple silicon Mac running macOS 26.0 or later. Hardware verification was performed on macOS 26.7.3.
- Archer TX50UH that enumerates as `35bc:0101` in Wi-Fi mode. Other models, hardware IDs and Intel Macs are outside the tested configuration.
- A local administrator to authorize mode switching and connection setup. The driver runs in user space and creates a macOS `utun` interface.

## Build from source

Clone the repository or download its source ZIP. Install Xcode or the Command Line Tools with the macOS 26 SDK or newer. With Homebrew, run these commands from the project root:

```sh
brew install pkg-config libusb
make -j4 gui
```

The first build downloads a pinned Realtek firmware image from [linux-firmware](https://gitlab.com/kernel-firmware/linux-firmware/-/blob/6f20b31f588e12d58e21da8065bb5802611a6274/rtw89/rtw8852c_fw-2.bin) and verifies its SHA-256 digest. Run `make` for the command-line tools alone or `make gui` to also produce `TX50UH Wi-Fi.app` in the project root. The app bundles the tools, firmware and libusb. The build uses a local ad hoc signature and requires no Apple Developer account.

When building libusb 1.0.30 from source with the macOS 27 SDK, run `ac_cv_func_pipe2=no ./configure` so the library also works on macOS 26. The app build checks the bundled library for this compatibility issue.

## Connect

1. Open the locally built **TX50UH Wi-Fi.app** and plug in the adapter.
2. Select **Enable Wi-Fi Mode** if the adapter shows up in virtual CD mode. Confirm the macOS administrator prompt if shown.
3. Select **Scan**, then choose a network. Enter its password when prompted. **Save password** stores the credential in macOS Keychain after a successful connection.
4. Keep the app running during the connection. Use **Disconnect** to end the session. **Prefer TX50UH** makes the adapter the primary route for IPv4 traffic. **Connect automatically** tries the last successfully connected network if it can be scanned and credentials are available.

## Command-line use

From the project root, with the GUI disconnected:

```sh
./bin/tx50uh-usb status
sudo ./bin/tx50uh-usb switch     # Only when the adapter is in virtual CD mode
./bin/tx50uh probe
./bin/tx50uh scan
sudo ./bin/tx50uh connect 'Your Wi-Fi network'
```

Enter the Wi-Fi password at the prompt and press **Control-C** to disconnect. Use `--open` for an open network or `--default-route` to prefer the adapter for IPv4. For mode switching, connect only one matching Realtek virtual CD device.

## USB troubleshooting

On macOS 26.7.3, virtual CD mode switching, scanning, WPA authentication, DHCP and HTTPS through the TX50UH interface succeeded in an initial hardware session. Later unplug/replug attempts failed before the driver could initialize. The issue was reproduced through a hub and with a direct USB connection.

1. Unplug and reconnect the Archer TX50UH. Select **Refresh Device** or **Enable Wi-Fi Mode**, then authorize the operation if macOS asks.
2. Check **Diagnostics** in the app, or run `./bin/tx50uh-usb detect`. A usable adapter reports `wifi <registry-id> <location-id>`. The earlier failure reported `storage <registry-id> <location-id>` even after an authorized switch attempt.
3. Relevant observations include USB endpoint `0x84` returning `0xe00002e8` (babble), a libusb interface claim failure, and IOUSBHost returning `0xe00002c9` when opening the virtual CD interface. An experimental IOUSBLib path returned `0xe00002be`. The root cause is open.

The driver has logic to remove its preferred routes and re-enable built-in Wi-Fi on unplug. Verify the full cycle by unplugging and reconnecting several times, reconnecting to a saved network and passing traffic through the TX50UH `utun` interface. Unplugging the adapter during the test should remove its routes and restore built-in Wi-Fi.

When opening a GitHub issue, include the adapter hardware revision, macOS version, USB IDs before and after the attempt, and the relevant diagnostics. Redact network names, addresses and credentials.

## Repository layout

| Path | Role |
| --- | --- |
| [`gui/`](gui/) | SwiftUI app, Keychain integration, driver session and app build script |
| [`tools/tx50uh-usb.m`](tools/tx50uh-usb.m) | USB detection and virtual CD mode switching |
| [`port/`](port/) | macOS compatibility layer, USB and network integration, standalone driver |
| [`rtw89/src/`](rtw89/src/) | Realtek Wi-Fi driver source |
| [`firmware/`](firmware/) | Realtek firmware license and local download destination |

## License

The original macOS GUI and project documentation are available under the **MIT License**. The `tx50uh` driver builds under **GPL-2.0-only**. The USB helper, libusb and firmware retain their respective licenses. See [Licensing](LICENSE.md) and [Third-party sources](THIRD_PARTY.md) for exact scope and notices.

TP-Link and Realtek product names identify the supported hardware. This project is independent of both companies.
