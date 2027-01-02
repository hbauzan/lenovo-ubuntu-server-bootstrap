# Hardware and OS (`fandango3`)

- Host: Lenovo Ideapad 320-15IKB, Ubuntu Server LTS minimized.
- CPU: Intel Core i7-7500U, 2 cores / 4 threads, AVX2 (no AVX-512 / VNNI).
- GPU: Intel HD 620 is used for Jellyfin QuickSync (`/dev/dri/renderD128`). NVIDIA 940MX is ignored and isolated via `/etc/modprobe.d/blacklist-nouveau.conf` (`nouveau`/`nvidiafb` blacklisted + `update-initramfs -u -k all`) to prevent PCIe/DMAR hangs on kernel upgrades. Do not install NVIDIA drivers, CUDA, or `nvidia-container-toolkit`.
- RAM: 18 GiB total, 8 GiB `/swap.img`. Keep LLM and `byparr` off mechanical-HDD swap (`memswap_limit == mem_limit` in `docker-compose.lenovo.yml`; `byparr` `cpu_shares: 256`).
- Disk: 1 TB HDD `/dev/sda`, LVM. `/` and `/srv/media` share the volume. Avoid continuous background writes.
- OS purity: Netplan + `systemd-networkd` only. No NetworkManager, snapd, cloud-init, or cockpit-pcp.
- Memory/IO sysctl: `/etc/sysctl.d/99-homeserver.conf` (`vm.swappiness=10`, `vm.vfs_cache_pressure=50`). `/dev/shm` is enlarged in `/etc/fstab`.
- SMART: `smartd` enabled; inspect with `smartctl` on `/dev/sda`.
- Lid: logind drop-in keeps the laptop awake headless.
