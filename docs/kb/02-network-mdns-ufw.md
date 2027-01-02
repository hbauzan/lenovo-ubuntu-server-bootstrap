# Network, mDNS, and UFW

- LAN: static `192.168.1.200/24` on Wi-Fi `wlp3s0`.
- Config: Netplan file mode `0600`, renderer `networkd` (use `band: "5GHz"` under the SSID on dual-band routers so `wlp3s0` stays off slow 2.4 GHz). Apply with `netplan try` / `netplan apply`.
- mDNS: Avahi advertises `<hostname>.local`. Portal aliases `fandango3.local` and `murray.local` are published with `avahi-publish -a` (`scumm-mdns-alias.service`). This does **not** rename the host.
- UFW: OpenSSH first, then RFC1918 policy for homelab ports. Docker publishes ports via `nat PREROUTING` / `DOCKER-USER`, so UFW is policy, not the Docker publish lock.
- murray-llm binds `127.0.0.1:11435` only. No new LAN/UFW ports.
- Wi-Fi quirk: `ideapad_laptop` can fake an rfkill hard-block. It is blacklisted in `/etc/modprobe.d/blacklist-ideapad.conf`. `wifi-hardening.service` forces `power_save off`.
