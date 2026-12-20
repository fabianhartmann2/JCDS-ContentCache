---
title: "HTTP and CLI reference"
description: "Find package request rules, health and metrics endpoints, and certificate signing request commands."
---

## Package requests

Use either `/Packages/<filename>.pkg` or `/packages/<filename>.pkg`. The case-sensitive filename is one path segment of 5–255 ASCII bytes including `.pkg`. Start with a letter or digit. After that, letters, digits, spaces, periods, underscores, plus signs, parentheses, and hyphens are accepted. Percent-encode spaces as `%20`. Leave out query strings and fragments.

Use GET to request a package and HEAD to inspect a cached package. A cold HEAD returns 503 with `Retry-After: 1` and does not begin a fill. A GET with one satisfiable byte range can trigger a fill, then waits for publication and returns the range with source `LOCAL`. Use a full GET to verify a cold fill. [Trusted HTTPS examples](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit)

When download authentication is required, send the cache’s HTTP Basic credentials over trusted HTTPS for both GET and HEAD package requests. The gateway responds with `WWW-Authenticate: Basic realm="JCDS Asset Cache"` if the credentials are missing or invalid. Health, readiness, and metrics endpoints remain available to clients with network access. [Configure download authentication](../deploy/jamf.md#require-download-authentication)

| Header or result | Meaning |
| --- | --- |
| `X-Package-Source: LOCAL` | Served from the published cache. |
| `X-Package-Source: JCDS` | The request started a fill from JCDS. |
| `X-Package-Source: INFLIGHT` | The request shares an already running fill. |
| 200 / 206 | Full response or satisfiable byte range. |
| 400 / 405 | Invalid request path or unsupported HTTP method. |
| 401 | The cache requires download credentials and the request did not supply a valid pair. |
| 404 | Package is missing or excluded by the package allowlist. |
| 416 | Requested range cannot be fulfilled. |
| 500 | The gateway could not use the local package or its metadata. |
| 502 / 504 | Upstream error or timeout. A transfer can also stop early if a failure occurs after the response starts. |
| 503 | No fill is available, the helper is unreachable, the request is a cold HEAD, or required download credentials are unavailable on the cache Mac. |
| 507 | Storage could not be reserved for the fill. |

## Health and metrics

| Path | Meaning |
| --- | --- |
| `/health` | Liveness of the HTTP gateway. |
| `/ready` | Returns 200 when the helper responds and free space meets the reserve, otherwise 503. This check does not contact Jamf Pro or JCDS. A cached object may still be readable when readiness fails. |
| `/metrics`, `/health/metrics` | Same versioned JSON snapshot, or 503 until the first report is available. |

An MDM-paused gateway closes the HTTPS listener, so these URLs are also unavailable during the pause. [Monitoring guide](../operate/monitoring.md)

## Certificate signing request CLI

From 0.5.43, the signed installer links `/usr/local/bin/JCDSAssetCache` to the CLI inside the app bundle. An upgrade replaces the previous standalone executable at that path. If `/usr/local/bin` is on your shell’s `PATH`, you can run `JCDSAssetCache` by name. These commands use the local gateway service and still work while its HTTPS listener is paused.

```bash
/usr/local/bin/JCDSAssetCache csr export --output ./jcds-cache.csr
sudo /usr/local/bin/JCDSAssetCache csr regenerate --output ./jcds-cache-new.csr
```

Omit `--output` to write PEM to standard output. An existing output file is left intact. Regenerating a request requires administrator privileges and uses the existing private key. Use `JCDSAssetCache --help` to display the supported commands. [Certificate operations](../deploy/tls.md#issue-or-renew-a-certificate)
