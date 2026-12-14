---
title: "Troubleshooting"
description: "Diagnose DNS, certificates, managed preferences, downloads, or service startup."
---

| Symptom | Check first |
| --- | --- |
| App shows the cache is unconfigured | Check the saved tenant URL, client ID, and the matching secret under **Settings → Jamf**. Run **Authentifizierung testen**. If the button is disabled, apply the saved connection fields and check that the helper is reachable. |
| Managed fields are editable or show an invalid profile value | Check the profile’s status in Jamf, computer-level scope, and the preference domain `ch.appfruit.JCDSAssetCache`. Check the value types and look for two profiles enforcing the same key. |
| Gateway or helper shows unavailable | Check **Services (Dienste)** for both runtime and background-item approval. Verify the installer receipt and look for startup or activation errors in Unified Log. |
| TLS activation failed | Confirm that the leaf matches this Mac’s CSR key, the SAN includes the client DNS name, the leaf is first, and intermediate certificates follow in issuer order. If you use a private CA, confirm the cache Mac trusts the root before retrying activation. |
| `/health` works and `/ready` returns 503 | Check helper reachability and free disk space against the reserve. A warm package may still be served. |
| All HTTPS endpoints stop responding | Check the client’s DNS and TCP path, the bind address, port, gateway pause state, and certificate expiry. |
| OAuth succeeds but a cold GET returns 404 | Check the case-sensitive JCDS filename and `allowedPackageNames`. The sample profiles allow only the package named in the array. |
| OAuth succeeds but a cold GET returns 502 or 504 | Confirm the API role can read JCDS v1 and the package has size and SHA3-512 metadata. Check the permitted object hostname and outbound HTTPS. Share the hostname only if you need to report a rejected destination. |
| A fill returns 507 | Check free space above the reserve and any cache quota. For a busy response or queue timeout, check concurrent fills and queue settings. |
| A webhook does not arrive | Check `reporter` in `/metrics`, the allowlisted hostname, DNS and TLS trust, receiver status, and whether private IPs need explicit approval. |

Use the [HTTP and CLI reference](../reference/http-cli.md) for request and response details, the [configuration reference](../reference/configuration.mdx) for defaults, and the [monitoring guide](monitoring.md) for logging commands. Redact tenant names, signed URLs, credentials, and client or package identifiers before sharing output.

## Isolate a client connection problem

From the affected client, request `/health` using the exact DNS name in the certificate. If DNS is suspect, retry against the intended cache address while keeping the same HTTPS hostname. Replace the example hostname, port, and IP. Add `--cacert /path/to/root-ca.pem` to both commands if your curl installation needs an explicit trust file.

```bash
curl --fail --silent --show-error --connect-timeout 5 'https://cache.example.org:8443/health'
curl --fail --silent --show-error --connect-timeout 5 \
  --resolve 'cache.example.org:8443:192.0.2.10' 'https://cache.example.org:8443/health'
```

- If only the IP override works, check the client’s DNS or address selection.
- If both attempts report a TLS error, check the active hostname, validity period, and CA chain. During a pending change, the certificate may still cover the previous hostname.
- If both attempts time out or fail to connect, check the network path, listener port and bind address, and whether the gateway is paused.
- If `/health` returns `{"healthy":true}`, check `/ready` next. If both succeed and a package fails, compare the package response with the table above.

## Check an installer or service failure

On the cache Mac, check the receipt and then inspect both system jobs. A successful receipt confirms the package installation. The job state and its last exit status help diagnose services that quit after installation.

```bash
pkgutil --pkg-info ch.appfruit.JCDSAssetCache
sudo launchctl print system/ch.appfruit.jcds-cache.platform.gateway
sudo launchctl print system/ch.appfruit.jcds-cache.platform.helper
log show --last 15m --predicate 'subsystem == "ch.appfruit.jcds-cache.platform"'
```

If the PKG policy failed, check that policy’s log in Jamf and the Mac’s `/var/log/install.log` around the attempted install. If **Services (Dienste)** shows a background item is allowed but its service is unavailable, read the startup error before changing its approval or retrying the install. [Background service status](cache.md#check-background-services)

## Slow downloads

Compare a trusted HTTPS download on the cache Mac and from an affected client. Separate a warm `LOCAL` hit from a cold JCDS fill. Inspect the network view for throughput and link utilization. A slow local hit only from remote clients points you toward the network path or host networking rather than the upstream package fetch.

The TSO compatibility setting changes TCP Segmentation Offload system-wide. Consider it only after isolating the issue. Compare the same download before and after the change and inspect the displayed system TSO value in **Settings → Network (Netzwerk)**. [TSO setting](../reference/configuration.mdx#network-and-cache) · [Softron’s macOS TSO report](https://softron.zendesk.com/hc/en-us/articles/24168299853212-macOS-Sequoia-15-6-and-Tahoe-Network-Performance-Degradation-Workarounds)
