# Codex guidance for Windows Nginx configuration

This repository is the authoritative sanitized source for the Windows Nginx configuration and its non-secret operational helpers. It is not a complete copy of `C:\nginx`.

## Machine roles

- `192.168.178.155` is the preferred test machine.
- `192.168.178.185` is the production machine and normal certificate controller.
- The live Nginx installation path is `C:\nginx` on the target machine.
- Certificate automation source is maintained separately in `C:\Users\henk\nginx-certificate-automation`.

## Safety boundary

- Never commit certificates, private keys, passwords, cached credentials, simple-acme state, logs, binaries, ZIP packages, task exports, backups or generated song/weather data.
- Configuration files may reference certificate paths but must never contain certificate or key material.
- Do not copy this complete repository over `C:\nginx`; deploy only the exact reviewed files.
- A local source change is not a test or production deployment.

## Working method

1. Work in this repository and review the Git diff.
2. Compare exact live targets before deployment whenever `.155` or `.185` is reachable.
3. Back up every live file that will be replaced.
4. Test the candidate with `nginx -t` on `.155` first when practical.
5. Reload only after successful validation; do not restart Nginx unnecessarily.
6. Promote the same accepted files to `.185`, then validate and verify the affected sites.
7. Commit and push the verified source.

Always report local preparation, test deployment, production deployment, validation and reload actions separately.
