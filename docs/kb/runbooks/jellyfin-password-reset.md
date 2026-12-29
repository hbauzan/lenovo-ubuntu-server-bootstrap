# Runbook: Jellyfin password reset

1. Jellyfin writes a ForgotPassword PIN file under the Jellyfin config directory when a reset is requested from the UI.
2. Read the PIN from that JSON/text file on the host (`CONFIG_ROOT/jellyfin`), complete the reset in the UI, then delete the PIN file.
3. Do not copy the PIN into Git, tickets, or the KB.
4. If the UI is unreachable, confirm container `jellyfin` is healthy on `:8096` first.
