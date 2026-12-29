# Runbook: Wi-Fi and mDNS recovery

1. If `wlp3s0` is missing or rfkill-blocked, unload `ideapad_laptop` and clear `/sys/class/rfkill/*/soft`.
2. Confirm Netplan `0600` and `netplan apply`. Do not install NetworkManager.
3. Confirm `wifi-hardening.service` set `power_save off`.
4. Confirm `avahi-daemon` is active and `scumm-mdns-alias.service` is publishing `fandango3.local` / `murray.local`.
5. SSH remains the recovery path: `ssh <user>@192.168.1.200`.
