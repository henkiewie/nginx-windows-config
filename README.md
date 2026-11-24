# Windows Nginx configuration

This private repository preserves the reusable, non-secret source needed to rebuild and maintain the Windows Nginx configuration used by the AlbumArt and stream proxy systems.

## Included

- Active `conf/nginx.conf`
- Standard Nginx parameter and MIME files
- Enabled and disabled site definitions
- Small PHP/static helper source that is not generated at runtime
- Certificate-status, FastCGI, port-check and AlbumArt-hardening helper scripts

## Deliberately excluded

- Certificates and private keys
- simple-acme account/state data
- Windows credentials
- Nginx/PHP executables and DLLs
- Logs, backups, ZIP packages and historical configuration copies
- Generated current-song, previous-song and weather files
- Scheduled-task XML exports

Certificate automation is maintained separately in the private `nginx-certificate-automation` repository.

## Source baseline

This repository was prepared from the stable `C:\productie\nginx` source workspace on 24 November 2026. The user confirmed that `.155` and `.185` had not received independent configuration changes. SMB access to both machines was unavailable while this baseline was prepared, so a live hash comparison remains pending.

The local `nginx -t` check reached the configuration but could not complete because the source workspace does not contain the production absolute certificate path `C:\nginx\certstore`. Validate on `.155` before the next deployment.

## Deployment principle

Never replace the complete live Nginx directory from this repository. Compare, back up and deploy only the exact configuration or helper files involved in the requested change. Test on `.155` first when practical, then promote the same accepted files to `.185`.
