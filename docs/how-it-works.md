# How it works

What was needed to get Linux 7.0 running on the Lamina Awon Pro (ECS QC710 board,
Snapdragon 7c / SC7180, 4 GB RAM, 64 GB eMMC), and why.

## Device tree

`dts/lamina.dts` is the decompiled, tested device tree. It is based on
`sc7180-ecs-liva-qc710.dts` from Linux. It is loaded by GRUB. Ubuntu's automatic
selection does not recognise the Lamina, because its SMBIOS vendor and product
strings differ from the original LIVA QC710. Differences from the original:

| Change | Reason |
|---|---|
| `crypto@1d90000` (inline crypto engine) disabled | **Starting it freezes the machine.** The block belongs to UFS, but this board has eMMC. |
| USB described in the newer combined `snps,dwc3` style, limited to high speed, forced to host mode, regulators and the QFPROM calibration removed | Makes USB come up early and reliably. USB 3 speed is not used. |
| `vdda-phy` / `vdda-pll` swapped on the USB/DP PHY | They were the wrong way round. |
| `qcom,uefi-rtc-info` removed from `rtc@6000` | The clock driver otherwise waits forever for UEFI variables. See [Clock](#clock-watchdog-and-crashes). |

## Display

There are three separate problems, all handled by `lamina-display`:

1. **Black screen.** The GPU's IOMMU (`5040000.iommu`) needs clocks from
   `gpucc_sc7180`. If that module loads late, the kernel gives up on the IOMMU
   (`-110`, deferred probe timeout), `adreno` then fails with `-19`, and the whole
   `msm` display driver goes with it. `gpucc_sc7180` is therefore in the initramfs,
   and the IOMMU is probed again before the display driver is loaded.
2. **Endless IOMMU faults.** The UEFI leaves a display pipe running that keeps reading
   memory. The display block is turned off first: its clocks (`DISP_CC_MDSS_*_CBCR`,
   pixel clock first, then a pause), then its power (`MDSS_GDSC`, `0xaf03000`). `msm` turns
   it on again. An earlier version reset the block (`DISP_CC_MDSS_CORE_BCR`,
   `0xaf02000`) instead. That locked up the whole machine in about 1 of 20 starts, even
   with the pixel clock stopped first (3 of 64 test starts, all in the reset). With the
   power-off: 91 of 91. Do not read the display block's own registers (`0xae0xxxx`)
   before `msm` has taken over: that hung the machine every time.
3. **Order.** `phy_qcom_qmp_combo`, `dispcc_sc7180` and `msm` are blacklisted for
   automatic loading and started in that order.

Do not run `modprobe -r msm` after a failed start: the kernel crashes in `adreno_remove`.

### Screen modes

The screen output is DisplayPort with two lanes at 5.4 Gbit/s, and a converter to HDMI.
Seen with a BenQ EX3501R:

| Mode | Pixel clock | Colour | Result |
|---|---|---|---|
| 3440x1440, 50 Hz | 271.75 MHz | 24 bit | Works, see below |
| 2560x1080, 90 Hz, short blanking | 275.75 MHz | 24 bit | Works |
| 2560x1080, 95 Hz, short blanking | 292 MHz | 24 bit | Works |
| 1920x1080, 100 Hz | 302 MHz | 24 bit | Works |
| 2560x1080, 100 Hz, short blanking | 299 and 308 MHz | 24 bit | Black |
| 2560x1080, 100 Hz, the monitor's own | 371.25 MHz | 18 bit | Black |

The last one does not fit with 24 bit colour, so `msm` goes down to 18 bit without saying
so. That is not the whole explanation, since the 24 bit variants are black too. The link
reports no error in any of the cases. The cause is unknown.

To add 95 and 90 Hz, put this in `/etc/X11/xorg.conf.d/50-monitor.conf` and log in again:

```text
Section "Monitor"
    Identifier "HDMI-1"
    Modeline "2560x1080_95" 292.00 2560 2608 2640 2720 1080 1083 1093 1130 +hsync -vsync
    Modeline "2560x1080_90" 275.75 2560 2608 2640 2720 1080 1083 1093 1127 +hsync -vsync
EndSection
```

### 3440x1440

Windows ran this machine at 3440x1440, 50 Hz. Linux refuses for two reasons:

1. `sc7180_dpu_caps.max_mixer_width` is 2560, and wider modes are hidden. One mixer handles
   3440 in practice. No underruns were seen, but this is beyond the limit set in Linux.
2. A plane wider than 2560 must be split over two pipes. With SmartDMA off for SC7180, that
   only works with the module option `dpu_use_virtual_planes=1`.

`lamina-wide` copies `msm.ko`, changes that one number, and removes the signature, which no
longer matches. This only works while the kernel accepts unsigned modules (Secure Boot off).
`lamina-display` then loads the copy with the option above. A marker file is written before
loading and removed afterwards, so a start that hangs leads to the normal driver next time.

### Smoothness

With the default governors, about one frame in twenty was late when a window was moved at
100 Hz (95th percentile 20 ms between frames). With `performance` for the processor and at
least 430 MHz for the GPU it was 10.2 ms. `lamina-speed` sets this. With all eight cores
busy for 90 seconds, the hottest sensor reached 84.5 degrees, and the fast cores kept
their speed.

## Kernel

Ubuntu's arm64 kernel image is wrapped in a stub that picks its own device tree.
`09_lamina` extracts the inner kernel with `objcopy` each time `update-grub` runs, and
starts it with our device tree. The tested kernel (7.0.0-48; 7.0.0-14 if the archive no
longer has it) stays the default; others appear in the menu as "other kernel". Change
`/etc/default/lamina` to switch.

## Clock, watchdog and crashes

- **Clock.** The PMIC clock (`rtc@6000`) counts seconds but cannot be set from Linux. With
  `qcom,uefi-rtc-info` the driver waits for UEFI variables Linux cannot reach, so that
  property is removed from the device tree. `lamina-clock` keeps the time that belongs to
  a counter value in `/var/lib/lamina/clock` (saved hourly, only after a network time
  sync) and sets the time early in each start. The counter starts again from zero after a
  power cut; then the saved time is used.
- **Watchdog.** Ubuntu blacklists all watchdog drivers. An initramfs hook puts an
  unpacked `qcom-wdt.ko` (busybox `insmod` cannot read `.zst`) in the startup image, and
  systemd uses it (`RuntimeWatchdogSec=30s`). With `panic=10` and `softlockup_panic=1`,
  a crash or a full hang ends in a restart. Tested: back after 83 s (crash) and 103 s (hang).
- **No crash logs.** `ramoops` does not survive a restart: this machine clears its RAM.
- **Modem and sound processor.** `qcom_q6v5_pas` is blacklisted and loaded by
  `lamina-remoteproc.service`. When it ended up in the initramfs, the sound processor
  started before its firmware could be read and stayed off, and Wi-Fi came up to 50 s late.

## Wi-Fi, modem and Bluetooth

- The Wi-Fi firmware runs on the modem processor. It needs `qcom_pd_mapper`,
  `tqftpserv`, `rmtfs` and the firmware from Windows. `rmtfs` runs with `-r`, so it
  **never writes to the modem partitions**.
- The modem firmware selected by the device tree is `qcmpss7180_nm.mbn`, which probably
  has no LTE support.
- With a USB stick plugged in, Wi-Fi was nearly unusable (about 3 kB/s on 5 GHz). Running from
  the internal disk without the stick it reached 4-12 MB/s. Radio noise from the stick is the
  likely cause, but this is not proven.
- The Bluetooth chip has no address of its own. `lamina-bluetooth` gives it one
  derived from the Ethernet address.

## Internal disk

**The internal disk also holds the machine's firmware**: boot loader (XBL), TrustZone,
and modem calibration data that is unique to each machine. Erasing the whole disk can
brick it.

A whole-disk `blockdev --setro` makes every partition read-only as well, so the
installed system locks each firmware partition separately with a udev rule.

Windows started `\EFI\Microsoft\Boot\bootmgfw.efi`. GRUB is installed both there and
in the standard `\EFI\BOOT\BOOTAA64.EFI`.

## HDMI sound (unfinished)

Sound goes ADSP -> DisplayPort -> AG6311 converter -> HDMI. `hdmi-audio-wip.patch` adds
a sound card, and it appears, but playback fails:

    qcom-q6afe: AFE enable for port 0x6020 failed -110

Likely cause from reading the 7.0 source (not proven): `q6afe-dai` starts the port in its
`prepare` step, before `hdmi-codec` has switched on DisplayPort audio in its own `prepare`.
Mixer switch to set: `DISPLAY_PORT_RX Audio Mixer MultiMedia1`. Help is welcome.
