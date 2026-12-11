# Configuration and MDM reference

The cache services read typed settings from `ch.appfruit.JCDSAssetCache`. This is also the installer receipt ID. The app bundle ID is `ch.appfruit.JCDSCacher`.

## Deploy a configuration profile

Choose one of the two examples for your initial settings payload.

| File | Where to upload it | What it contains |
| --- | --- | --- |
| [Pilot profile](examples/jcds-cacher-pilot.mobileconfig) | **Computers → Configuration Profiles → Upload** | Computer-level forced preferences and both Service Management rules. |
| [Settings plist](examples/cache-settings.plist) | **Computers → Configuration Profiles → New → Application & Custom Settings → Upload** | A dictionary of typed preferences. Enter `ch.appfruit.JCDSAssetCache` as the preference domain and choose the computer level. Configure the Service Management rules separately if you want MDM to approve the services. |

In your copy, replace the example hostname, tenant URL, and client ID. Replace `Example.pkg` with the exact JCDS filename for your test. Both examples set `allowedPackageNames`, so only the named package is eligible. Remove that key and its array if your pilot should serve all eligible JCDS packages.

Scope the profile to the cache Mac. Jamf may omit unknown keys or payloads when it imports an unsigned profile. Check the profile’s status in Jamf and confirm that the intended values show **Enforced by MDM (Von MDM erzwungen)** in the app. For a second independent upload of the example, use unique profile and payload identifiers and UUIDs. Jamf rejects a full upload with an existing profile UUID. [Jamf full profile upload](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Uploading_a_Configuration_Profile_macOS) · [Jamf custom settings upload](https://learn.jamf.com/r/en-US/technical-articles/Deploying_Custom_Computer_Configuration_Profiles_Using_the_Application_and_Custom_Settings_Payload)

Provision the Jamf secret and certificate separately after customizing the example. Save the secret in the System Keychain through the app or manage it in an access-controlled profile. Scope a certificate chain issued from a CSR to the Mac that generated it. [Certificate workflow](administration.md#issue-or-renew-a-certificate)

```bash
plutil -lint docs/examples/cache-settings.plist docs/examples/jcds-cacher-pilot.mobileconfig
```

## Precedence and activation

For each setting, an enforced MDM value takes precedence over the local value, which takes precedence over the built-in default. Removing a managed key reveals the saved local value or default. The app stages changes and keeps the last valid configuration if the new one fails validation. Changes that require a service reload can briefly interrupt requests. Save local changes with **Apply (Übernehmen)**.

All table entries support forced MDM values. A dash means the key has no built-in value. Settings are optional unless their row says they are required for a deployment or mode. Where a setting is absent from the app, the table identifies it as MDM-only.

| Activation | Meaning |
| --- | --- |
| Configuration | The services revalidate the configuration and reload as needed. Allow for a short interruption. |
| Live | Applies to the running services without a configuration reload when the revision only changes live settings. |
| Listener | Changes HTTPS state or identity. See the [certificate and pause procedures](administration.md#issue-or-renew-a-certificate). |
| Credential | Used for subsequent authentication. Verify it in the app and with a cold package request. |
| System | The helper applies a host-wide change during its regular reconciliation. |

## Network and cache

<a id="netzwerk-und-cache"></a>

| Key | PLIST type | Default | Values and use | Activation |
| --- | --- | --- | --- | --- |
| `listenAddress` | String | `::` | Local IP address. `::` and `0.0.0.0` are wildcard addresses. Set an explicit address to limit the bound interface address. Apply network controls for client access. | Configuration |
| `listenPort` | Integer | `8443` | TCP port, 1–65535. | Configuration |
| `gatewayHostname` | String | — | DNS hostname such as `cache.example.org`. Required for a named production endpoint. Used for the CSR and certificate SAN validation. | Listener |
| `gatewayPaused` | Boolean | `false` | MDM-only. Forced `true` stops new HTTPS connections and allows existing requests up to 30 seconds to finish. | Listener |
| `tsoWorkaroundEnabled` | Boolean | `false` | Disables TCP Segmentation Offload system-wide when `true`. Use for a confirmed network compatibility problem. | System |
| `cacheRoot` | String | `/Library/Application Support/ch.appfruit.JCDSCacher/Cache` | Absolute path to a dedicated cache directory with at least two path components. The helper copies published packages and indexes before activating a new directory. | Configuration |
| `minimumFreeBytes` | Integer | `30000000000` | Free-space reserve in decimal bytes, zero or greater. | Configuration |
| `maximumCacheBytes` | Integer | — | Positive quota in bytes, such as `200000000000`. The free-space reserve also applies. | Configuration |
| `maxConcurrentFills` | Integer | `10` | 1–256 concurrent fills for distinct packages. Requests for the same package can share one fill. | Live |
| `fillQueueTimeoutSeconds` | Integer | `30` | 1–300 seconds to wait for a fill slot. | Configuration |
| `fillQueueMaxLength` | Integer | `0` | Nonnegative queue length. Zero leaves the length unbounded. The wait timeout still applies. | Configuration |
| `allowedPackageNames` | Array of strings | — | MDM-only. 1–1024 exact catalog filenames, including `.pkg`, such as `Example.pkg`. Without the key, all valid catalog packages are eligible. | Configuration |

<a id="tso-fix-bei-langsamen-downloads"></a>

TCP Segmentation Offload delegates TCP segmentation work to the network adapter. Disabling it makes macOS perform that work in software, which can help with a confirmed offload problem and may increase CPU usage. The helper restores the original setting only if it changed the setting in the current boot. Check **Settings → Network (Netzwerk)** for the actual system value. [TSO troubleshooting](troubleshooting.md#slow-downloads)

## Jamf Pro and upstream access

<a id="jamf-pro-und-upstream"></a>

| Key | PLIST type | Default | Values and use | Activation |
| --- | --- | --- | --- | --- |
| `jamfBaseURL` | String | — | Required. HTTPS tenant origin, such as `https://tenant.example.org`. Uses port 443 and an empty path or `/`. | Configuration |
| `jamfClientID` | String | — | Required. OAuth client ID, up to 512 UTF-8 bytes. | Configuration |
| `jamfClientSecret` | String | — | Required for OAuth. 1–16,384 UTF-8 bytes. An enforced secret takes precedence over the matching local System Keychain item. | Credential |
| `jamfTokenPath` | String | `/api/v1/oauth/token` | Default token path or `/api/oauth/token` where required by the tenant. | Configuration |
| `allowedDownloadHosts` | Array of strings | Five entries below | 1–256 exact JCDS object hostnames. Object downloads use HTTPS on port 443 and must resolve to allowed public addresses. | Configuration |
| `upstreamRetryAttempts` | Integer | `5` | 0–12 additional attempts after a package-resolution timeout. Zero means a single attempt. | Configuration |

The default object hosts are:

- `d3vkdkwvc3vitl.cloudfront.net`
- `d1590uekmzbnci.cloudfront.net`
- `d2zt4v5bo59xg8.cloudfront.net`
- `d3zqyxnkgrm1p.cloudfront.net`
- `d1keoc0lihzxgs.cloudfront.net`

Use a dedicated API client with **Read Jamf Cloud Distribution Service Files**. If provisioning the secret locally, save it through **Settings → Jamf** instead of placing it in a local preferences file. Protect profiles containing a managed secret. [Credentials and trust boundaries](security.md#credentials-and-certificates)

## TLS certificate

<a id="tls-zertifikat"></a>
<a id="ein-zertifikat-aus-dem-csr-verteilen"></a>

| Key | PLIST type | Default | Values and use | Activation |
| --- | --- | --- | --- | --- |
| `tlsSANs` | Array of strings | — | Extra DNS SANs, such as `cache-alias.example.org`. At most 100 distinct names, including `gatewayHostname`. | Listener |
| `tlsCertificateSHA256` | String | — | 64 hex digits selecting an existing certificate with an accessible ECDSA P-256 key in the System Keychain. | Listener |
| `tlsCertificateBundlePEMBase64` | String | — | Single-line Base64 of the PEM chain. Put the leaf first, followed by at most seven intermediates in issuer order. Install root trust separately on the cache Mac and clients where needed. For a locally generated CSR key, leave the fingerprint unset. | Listener |

The gateway can generate a self-signed bootstrap certificate. Changing the host or SANs updates the CSR using the existing private key. The gateway keeps the previous working identity until a replacement is validated or the old certificate expires. When MDM removes the identity and no local identity is available, the last valid managed certificate can remain active until expiry. A configured DNS name of up to 64 ASCII characters is also used as the CSR common name. Longer names remain in the SAN with `JCDS Cache` as the common name.

<a id="csr-per-cli"></a>
<a id="gateway-per-mdm-pausieren"></a>

[Issue or renew a certificate](administration.md#issue-or-renew-a-certificate) · [CSR commands](reference.md#certificate-signing-request-cli) · [Pause or resume the gateway](administration.md#pause-or-resume-the-gateway)

## Metrics and logs

<a id="metriken-und-protokollierung"></a>

| Key | PLIST type | Default | Values and use | Activation |
| --- | --- | --- | --- | --- |
| `metricsRetentionDays` | Integer | `30` | 1–365 days for local metrics and event history. | Live |
| `metricsDebugMode` | Boolean | `false` | Enables full client IPs for new events. These can appear in Events and the macOS Unified Log. | Live |
| `metricsPackageInventory` | String | `summary` | `none` and `summary` both use the aggregate inventory in this version. `full` adds package filenames, sizes, and last access times to HTTPS metrics and webhooks. | Live |
| `metricsPackageInventoryMaxItems` | Integer | `5000` | 1–5000 entries in full mode. The snapshot reports total, returned, and truncated values. | Live |
| `metricsSnapshotIntervalSeconds` | Integer | `60` | 10–86400 seconds between snapshots and webhook reports. | Live |
| `logDetailMode` | String | `minimal` | `minimal` records compact readiness diagnostics. `detailed` adds aggregated runtime data. | Configuration |
| `logRetentionDays` | Integer | `14` | 1–3650 days for local diagnostic files. Unified Log retention is managed by macOS. | Configuration |

## Webhook

| Key | PLIST type | Default | Values and use | Activation |
| --- | --- | --- | --- | --- |
| `metricsWebhookEnabled` | Boolean | `false` | Enables periodic HTTPS delivery once the receiver is valid. | Live |
| `metricsWebhookURL` | String | — | Receiver HTTPS URL up to 16,384 UTF-8 bytes. A signed query string is allowed. Omit URL credentials and fragments. The host must be allowlisted. | Live |
| `metricsWebhookAllowedHosts` | Array of strings | — | Exact receiver hostnames or IP addresses. | Live |
| `metricsWebhookAllowPrivateIPs` | Boolean | `false` | Allows an allowlisted receiver to resolve to private addresses. Keep disabled for public receivers. | Live |
| `metricsWebhookAuthMode` | String | `none` | `none` or `hmac` for HMAC-SHA256 signing. | Live |
| `metricsWebhookHMACSecretFile` | String | — | Required for `hmac`. Absolute path to a regular root-owned file with at least 32 bytes after trimming surrounding whitespace. Use mode `0600`, or `0640` with the gateway’s effective group. | Live |
| `metricsWebhookTimeoutSeconds` | Integer | `10` | 1–300 seconds per attempt. | Live |
| `metricsWebhookMaxAttempts` | Integer | `3` | 1–5 attempts per report, including the first. | Live |

The webhook sends the same bytes as the HTTP metrics report. [Receiver authentication and retry behavior](webhook-monitoring.md#authentication-and-retries)

## Fixed endpoints and background services

<a id="feste-pfade-und-hintergrunddienste"></a>

The fixed HTTPS paths are `/health`, `/ready`, `/metrics`, and `/health/metrics`. Metrics use JSON. The internal fill socket is `/Library/Application Support/ch.appfruit.jcds-cache.platform/cache-fill.sock`. The older fields `helperSocketPath`, `healthPath`, `readyPath`, `metricsPath`, and `metricsFormat` are not configurable.

Use `com.apple.servicemanagement` with one `Rules` entry per service and `RuleType = Label`. The labels are `ch.appfruit.jcds-cache.platform.gateway` and `ch.appfruit.jcds-cache.platform.helper`. See the [complete profile](examples/jcds-cacher-pilot.mobileconfig). [Apple Service Management payload](https://developer.apple.com/documentation/devicemanagement/servicemanagementmanagedloginitems)
