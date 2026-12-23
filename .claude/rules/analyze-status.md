---
paths:
  - "cmd/analyze/**"
  - "cmd/status/**"
  - "bin/analyze.sh"
  - "bin/status.sh"
---

# Analyze and status

- Volumes come from `/proc/self/mountinfo`, read once at the start of every scan, together with one `filepath.EvalSymlinks` of the scan root (`/home -> /var/home`); that scan's walkers and `du` runs use that table until the next scan replaces it. Walkers and `du` enter local block-device mounts (a `/dev/` source: ext4, xfs, btrfs, vfat, LUKS) and btrfs subvolumes of the same filesystem; network, FUSE, 9p/virtiofs, overlay, tmpfs, squashfs and pseudo mounts show as "mounted, not scanned" and stay out of `du`, which runs without `-x` and excludes `.snapshots`. On btrfs, decide "same filesystem" by mount source plus fstype, not `st_dev` (each subvolume has its own). On noatime mounts "unused" reads the later of atime and mtime. On an OSTree system (`/run/ostree-booted`) a scan from above shows `/sysroot` as "mounted, not scanned" and the overview gives neither it nor another mount of its btrfs volume a row, because `/usr`, `/etc` and often `/var` are views of folders in it and would count twice (tw93/Mole#2659); opened itself it is scanned, which is where a rollback deployment's space shows. Snapshots (`/.snapshots`, snapper, Timeshift) are counted, never scanned; when a store exists but cannot be listed (snapper's root-only `/.snapshots`), the overview says snapshots exist without a count. Hardlinks are keyed by `(dev, ino)` and counted once.
- Status reads sysfs and procfs without root: `/sys/class/power_supply` (Battery and UPS, `energy_*` else `charge_*`), hwmon and `thermal_zone*` temperatures, `/sys/class/dmi/id` (treat `Default string`, `To be filled by O.E.M.`, `QEMU` as unknown), `/proc/pressure/memory` and swap for memory pressure, `/sys/fs/btrfs/<fsid>/allocation` and `devices` (data and metadata allocation; red when metadata is 90% used and under 1 GiB is unallocated), `/proc/<pid>/cgroup` (processes grouped into apps by their `app-*` systemd unit, Flatpak included) and `/proc/<pid>/fdinfo` (per-process GPU memory from DRM `drm-memory-*`, only for the processes behind the shown rows). Health scoring must read memory pressure; a restart recommendation needs a Linux-specific basis or is not shown.
