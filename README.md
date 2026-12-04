# Salarvand Server Defender

A safety-focused baseline for Debian/Ubuntu servers. It can prepare Hetzner
Abuse protection and UFW, and it can change the SSH port **without taking the
current SSH access away first**.

## Install

```bash
bash <(curl -Ls https://raw.githubusercontent.com/Salarvand-Education/Server-Defender/main/install.sh)
```

Run as root. The script no longer downloads a random SSH port from a
third-party URL.

## SSH lockout protection

Changing the SSH port is **optional and defaults to No**. When enabled, the
script:

1. Detects the current SSH port(s), including the port of the active SSH
   session, effective `sshd -T` configuration, and systemd socket activation.
2. Asks for a new port and validates it.
3. Adds the old and new ports to UFW/firewalld **before** restarting SSH.
4. Keeps the old port active as a fallback and writes the new port to a
   managed drop-in where supported.
5. Validates the configuration with `sshd -t`.
6. Detects `ssh.service` versus `sshd.service` instead of hardcoding one.
7. Verifies that the new port is listening and rolls back on failure.
8. Leaves the old port enabled until the administrator has tested a new
   connection in a second terminal.

If a provider/cloud firewall is in use, allow the new TCP port there as well.
The script warns about this before making changes.

### Non-interactive use

No SSH change is made in a non-interactive session unless explicitly requested:

```bash
SERVER_DEFENDER_SSH_PORT=2222 bash install.sh
SERVER_DEFENDER_APPLY_ABUSE=1 bash install.sh   # optional
```

The old port remains as a fallback in this mode too.

## Recovery

If a provider firewall or a manual change still causes a problem, use the
provider's web console and:

1. Restore the latest files from `/tmp/server-defender-backup.*`, or remove
   `/etc/ssh/sshd_config.d/99-salarvand-server-defender.conf`.
2. Run `sshd -t` and restart the detected service:
   `systemctl restart ssh` on Debian/Ubuntu or `systemctl restart sshd` on
   RHEL-family systems.
3. Ensure the active SSH port is allowed:
   `ufw allow <port>/tcp`.

The script never intentionally closes existing SSH sessions.

## Related components

- [Auto-ufw](https://github.com/Salarvand-Education/Auto-ufw) prepares firewall
  rules safely and can enable UFW without deleting SSH access.
- [Hetzner-Abuse](https://github.com/Salarvand-Education/Hetzner-Abuse) applies
  blocklists atomically, protects private/local networks, and provides
  disable/uninstall/recovery options.