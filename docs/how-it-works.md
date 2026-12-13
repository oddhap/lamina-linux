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

## Display

There are three separate problems, all handled by `lamina-display`:

1. **Black screen.** The GPU's IOMMU (`5040000.iommu`) needs clocks from
   `gpucc_sc7180`. If that module loads late, the kernel gives up on the IOMMU
   (`-110`, deferred probe timeout), `adreno` then fails with `-19`, and the whole
   `msm` display driver goes with it. `gpucc_sc7180` is therefore in the initramfs,
   and the IOMMU is probed again before the display driver is loaded.
2. **Endless IOMMU faults.** The UEFI leaves a display pipe running that keeps reading
   memory. The display block is reset (`DISP_CC_MDSS_CORE_BCR`, `0xaf02000`) first.
3. **Order.** `phy_qcom_qmp_combo`, `dispcc_sc7180` and `msm` are blacklisted for
   automatic loading and started in that order.

Do not run `modprobe -r msm` after a failed start: the kernel crashes in `adreno_remove`.

## Kernel

Ubuntu's arm64 kernel image is wrapped in a stub that picks its own device tree.
`09_lamina` extracts the inner kernel with `objcopy` each time `update-grub` runs, and
starts it with our device tree. The tested kernel (7.0.0-14) stays the default;
newer ones appear in the menu as "untested". Change `/etc/default/lamina` to switch.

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
