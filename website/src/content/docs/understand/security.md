---
title: "Security and network requirements"
description: "Plan firewall access, Jamf API permissions, trust, and credential handling."
---

JCDS Asset Cache serves packages and operational endpoints over HTTPS. Treat it as an internal service. By default, any client that reaches the listener can request eligible packages. Optionally require a cache-wide credential for HTTPS package requests. Health, readiness and metrics use network access controls. Use a firewall or network segment to limit access to managed clients and approved monitoring systems. [Require download authentication](../deploy/jamf.md#require-download-authentication)

## Network and firewall

| Source | Destination | Protocol and port | Purpose |
| --- | --- | --- | --- |
| Managed clients and approved monitoring hosts | Cache Mac | HTTPS TCP 8443 by default | Package requests, health, readiness, and metrics. The default bind is a wildcard. |
| Cache Mac | Configured Jamf Pro tenant | HTTPS TCP 443 | OAuth, catalog, and per-package download URL lookup. |
| Cache Mac | Allowed JCDS object hosts | HTTPS TCP 443 | Package transfer. The app checks exact hostnames and public DNS destinations and rejects redirects. |
| Cache Mac | Approved webhook receiver | HTTPS on the configured port, normally 443 | Optional metrics push. The host must be allowlisted. Private addresses require an explicit setting. |

Clients need DNS resolution for the cache hostname. The cache Mac needs DNS resolution for the upstream names. The helper’s fill socket and administrative XPC are local to the Mac. The HTTPS listener negotiates TLS 1.2 or later. [Network preferences](../reference/configuration.mdx#network-and-cache)

## Jamf Pro and JCDS

The Jamf API client needs **Read Jamf Cloud Distribution Service Files** for the JCDS v1 list and download-URL calls. The application obtains the token using OAuth client credentials. The object request uses the signed JCDS URL without forwarding the Jamf bearer token. Package size and SHA3-512 are checked before publication to the cache.

Jamf deprecated the v1 catalog and download-URL API. This version still uses them, so validate the target tenant with a cold download. The documented replacement catalog omits the size and SHA3 metadata this version uses for verification. Assign only the role needed for the actual API endpoints. [Jamf catalog contract](https://developer.jamf.com/jamf-pro/reference/get_v1-jcds-files) · [Jamf download URL contract](https://developer.jamf.com/jamf-pro/reference/get_v1-jcds-files-filename)

## Credentials and certificates

- The gateway generates the shared download username and password on the cache Mac and stores both in the System Keychain. An administrator can reveal or copy the pair to configure Jamf Pro. Authorization headers and credentials are excluded from logs and metrics.

- Store locally entered Jamf secrets in the System Keychain through the app. The helper uses an enforced secret if MDM provides one. A profile with a secret therefore needs the same access controls as the credential itself.
- Keep the gateway’s generated private key on its cache Mac. The Cacher’s certificate setting carries the public server certificate and any intermediates. Deliver a private root CA through a separate trust payload to the cache Mac and clients. The bootstrap identity is self-signed and is intended for setup. [Certificate workflow](../deploy/tls.md#issue-or-renew-a-certificate)
- Treat signed webhook URLs and HMAC keys as secrets. Keep an HMAC key in a protected root-owned file if the receiver requires signature verification. [Webhook authentication](../operate/monitoring.md#authentication-and-retries)

## Local trust boundaries

The admin app is sandboxed. The signed XPC broker presents administrator authorization for privileged changes. The gateway and helper run as system background services from a signed bundle. The helper owns package fills, cache mutation and Jamf credentials. The gateway can read published cache files and request fills over a private Unix socket. Cache directories and files are restricted to the service owner on disk. This protection is separate from the HTTPS access policy.

```mermaid
flowchart LR
    accTitle: JCDS Asset Cache trust boundaries
    accDescr: Clients use HTTPS. Local administration uses signed XPC, and server downloads go through the helper.
    Client[Approved client network] -->|HTTPS| Gateway
    subgraph Mac[Cache Mac]
        Admin[Sandboxed app] -->|Signed XPC and authorization| Helper
        Admin -->|Signed XPC| Gateway
        Gateway -->|Private Unix socket| Helper
        Helper -->|Read local Jamf secret| Keychain[(System Keychain)]
    end
    Helper -->|HTTPS| Upstream[Jamf Pro and JCDS]
```

With full inventory enabled, metrics consumers can read cached package names, sizes, and last access times. Debug events can record client IPs in local event history and Unified Log. Keep those options limited to a defined operational need. The cache does not implement file uploads, an SMB share, or tenant isolation on its client listener. [Monitoring and data exposure](../operate/monitoring.md)
