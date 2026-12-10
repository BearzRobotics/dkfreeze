# Booting once into maintenance (optional; the kernel argument is the real interface)

`dkfreeze maintenance` needs no bootloader support: it sets `once=maintenance` in `/etc/dkfreeze/state`, which the initramfs hook consumes. That works with
every loader and is the default. The kernel word `dkfreeze=maintenance|off|on|discard` is the manual override for ONE boot, whatever the state says.
A boot entry is an optional convenience for a person standing at the machine.

| Loader | Set it once | Status |
|---|---|---|
| any | at the boot menu, edit the entry and append `dkfreeze=maintenance` (GRUB: `e`; systemd-boot: `e`; dklilo: `m`) | the word is read by the hook: TESTED (tests/hook.sh); the menus: NOT TESTED |
| GRUB | a static entry: copy the menuentry in `/etc/grub.d/40_custom` with `dkfreeze=maintenance` added, then `grub-reboot "ENTRY TITLE"` (needs `GRUB_DEFAULT=saved` and `grub-mkconfig`; `grub2-reboot` on Fedora) | NOT TESTED |
| systemd-boot | a second entry `loader/entries/NAME-maintenance.conf` with `options ... dkfreeze=maintenance`, then `bootctl set-oneshot NAME-maintenance.conf` | NOT TESTED |
| dklilo (FenrirOS) | an `image =` block with `label = maintenance` and `append = "... dkfreeze=maintenance"` in `/boot/dklilo.conf`; dklilo has no one-shot, so pick it in the menu | NOT TESTED |
| other | an extra entry with the word; or use `dkfreeze maintenance` | - |

A permanent maintenance entry is a hole if the menu is reachable by visitors: set a boot loader password, or do not add it.
