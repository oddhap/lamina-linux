# Linux on the Lamina Awon Pro (ECS LIVA QC710 board)

Replace Windows 11 with Xubuntu 26.04 LTS on the **Lamina Awon Pro LTE 114G1**, a small
PC with a Snapdragon 7c (SC7180), 4 GB RAM and 64 GB storage. These scripts build a USB
stick that runs Xubuntu, and can then move it to the internal disk.

> [!WARNING]
> **The machine's own firmware is on the same internal disk as Windows.** Never erase or
> repartition the whole disk, and never run an ordinary Linux installer in "erase disk"
> mode. That can leave the machine permanently dead. Make a full backup first. Everything
> here is at your own risk.

## What works

| Part | Status |
|---|---|
| Display over HDMI, with GPU acceleration | Works, up to 2560 pixels wide. 3440x1440 is [optional](#screen-resolution) |
| USB (high speed only), keyboard, mouse | Works |
| Wired network | Works |
| Wi-Fi | Works, 4-12 MB/s. Very slow while a USB stick was plugged in |
| Bluetooth, including sound in headphones | Works |
| Internal disk | Works |
| Sound over HDMI | Does not work yet, see [the notes](docs/how-it-works.md) |
| Suspend | Turned off, untested |
| Hardware clock | Keeps the time across restarts; after a power cut the last saved time is used until the network corrects it |
| LTE | Untested |
| Hangs | Restarts by itself within about 2 minutes (hardware watchdog) |

## Is it the right machine?

In Windows, run this in PowerShell:

```powershell
Get-CimInstance Win32_BaseBoard | Select-Object Manufacturer, Product
```

`Product` must be `QC710`. Only one machine has been tested, a Lamina with BIOS
`BOOT.XF.QC710.8700.1-LAM`. The original ECS LIVA QC710 uses the same board name, but
nobody has tried this on one. Secure Boot must be off.

## 1. Copy the firmware from your own Windows

The firmware belongs to Qualcomm and cannot be shared here. Connect an external drive or
stick (here `E:`), and run this in PowerShell as administrator:

```powershell
robocopy C:\Windows\System32\DriverStore\FileRepository E:\lamina-firmware *7180*.mbn wlanmdsp.mbn *.jsn ipa_fws.elf /S
```

Do this **before** you erase Windows. This exact command has not been tried: the firmware
used here was copied another way. `build.sh` stops and names the file if one is missing.
If that happens, search for the file elsewhere under `C:\Windows` and copy it too.

## 2. Build the image

You need an arm64 Ubuntu 26.04 machine or virtual machine with 35 GB free. On a Mac with
Apple silicon, a virtual machine in UTM or similar will do.

```bash
sudo LAMINA_LOCALE=en_US.UTF-8 LAMINA_KEYMAP=us LAMINA_TIMEZONE=Etc/UTC ./build.sh /path/to/lamina-firmware
```

For Norwegian, use `nb_NO.UTF-8`, `no` and `Europe/Oslo`. The result is `lamina.img`.
**Do not share it**, since it contains the firmware.

## 3. Write it to a USB stick

Use a stick of 16 GB or more. Everything on it is erased. Check the device name carefully:

```bash
lsblk
sudo dd if=lamina.img of=/dev/sdX bs=4M status=progress conv=fsync
```

## 4. Start from the stick

Start the machine from the stick. If you end up in the UEFI Shell, type `map -r`, then
try `fs0:`, `fs1:` and so on until `ls EFI` shows only `BOOT`. Then:

```text
cd EFI
cd BOOT
BOOTAA64.EFI
```

The screen can be black for a while. The first start asks for a user name and a password.
You can now try everything without touching Windows: the internal disk is read-only.

## 5. Back up the internal disk

Do not skip this. It is the only way back, and it contains modem data that is unique to
your machine. With an external drive mounted at `/media/backup` (not formatted as FAT32):

```bash
lsblk -o NAME,SIZE,PARTLABEL          # find the internal disk, for example mmcblk1
sudo sh -c 'zstd -T0 < /dev/mmcblk1 > /media/backup/emmc.img.zst'
sudo sh -c 'cat /dev/mmcblk1boot0 > /media/backup/boot0.img; cat /dev/mmcblk1boot1 > /media/backup/boot1.img'
sudo sha256sum /dev/mmcblk1
zstd -dc /media/backup/emmc.img.zst | sha256sum
```

The last two lines must print the same number. Keep the backup private: it contains all
your Windows files. Writing such a backup back to the machine has not been tested.

## 6. Install on the internal disk

First look at what would happen. This changes nothing:

```bash
sudo lamina-install-internal
```

If the partitions look right, erase Windows and install:

```bash
sudo lamina-install-internal --erase-windows
```

Your user, settings, paired devices and Wi-Fi networks come along. The script refuses to
run if it does not recognise the board or the disk layout. It locks all firmware
partitions, and compares them before and after. Wait for `DONE`, shut down, and remove
the stick. Keep the stick as a rescue stick.

## Afterwards

- Normal system updates are fine, Firefox included. The tested kernel stays the default,
  and other kernels show up in the start menu as "other kernel". See `/etc/default/lamina`.
- If the screen stays black, choose "safe display" in the start menu.
- The processor and GPU are kept at a higher speed, since windows otherwise stutter. This
  uses a little more power. To undo it, run `sudo systemctl disable lamina-speed` and restart.

## Screen resolution

Tested with one monitor, a BenQ EX3501R (3440x1440). Others may behave differently.

| Resolution | Result |
|---|---|
| 1920x1080, 60 and 100 Hz | Works |
| 2560x1080, 60 Hz | Works |
| 2560x1080, 75 to 95 Hz | Works with [custom modes](docs/how-it-works.md#screen-modes) |
| 2560x1080, 100 Hz | **Black screen.** If you choose it by accident, unplug the HDMI cable and plug it in again |
| 3440x1440, 50 Hz | Works after the step below |

Linux hides everything wider than 2560 pixels on this chip. To allow 3440x1440:

```bash
sudo lamina-wide on
```

Restart, and choose the resolution in the display settings. This uses a changed, unsigned
copy of the display driver, so it is off by default. It is made again for each new kernel.
If a start with it does not finish, or a new kernel's driver looks different, the normal
driver is used. `sudo lamina-wide off` turns it off.

## How well is this tested?

The device tree, drivers, settings and `lamina-wide` run on a real Lamina. `build.sh` and
`install-internal.sh` are generalised versions of the scripts used there. They were tested
from start to finish in an emulator, using a copy of a real Lamina disk, but not yet on
real hardware. The changes of 2026-12-15 (boot hang fix, clock, watchdog, kernel
7.0.0-48) run on a real Lamina (91 of 91 test starts OK), but the full build with them was
not repeated in the emulator. Reports are welcome. Please do not post firmware, disk images or logs with
private details.

## Licence

The scripts are under the [MIT licence](LICENSE). `dts/lamina.dts` comes from the Linux
kernel (Qualcomm SC7180 and ECS LIVA QC710 device trees) and is under [BSD-3-Clause](dts/LICENSE).
Much of this was worked out with help from Claude, an AI assistant.
