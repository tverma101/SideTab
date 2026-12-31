# Historical investigation snapshots

These dated files are historical investigation records from August 2026. They
are referenced by `docs/troubleshooting/` and are not installers or current
configuration instructions.

`backups/apk/` is a local, gitignored area used by
`scripts/backup_android_apks.sh` for recovery snapshots. Files there are not
tracked in Git and must not be selected as installers. See the installation
section of `README.md` for the current Android APK path.

The archived E3 scripts are not the current transport. The historical TCP
forwarder requires an explicit private or loopback IPv4 interface address,
for example `python3 backups/e3_transport/ss_forwarder.py --bind-address
127.0.0.1` for loopback-only testing. It relays raw TCP and provides no
additional transport security; never expose it to an untrusted network.
