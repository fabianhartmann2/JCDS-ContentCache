---
title: "Monitoring and logging"
description: "Inspect cache activity, read Unified Logs, and deliver HTTPS metrics and webhooks."
---

## App and Unified Log

**Overview (Übersicht)** displays package requests, cache hits, shared requests, JCDS downloads, active downloads, and delivered bytes by source. It groups IPv4 source networks by `/24` and IPv6 by `/64`. **Measurements (Messwerte)** shows cached packages, network throughput, fills, and storage. **Events** provides filters for individual requests, downloads, and service incidents. The gateway and helper persist the app’s event and metrics history across restarts. The default retention is 30 days.

The service status and the last successful measurements refresh appear separately. If a refresh fails, the app marks the last result for that time range as stale. Click a chart to pin a sample, or move keyboard focus to the chart and use the left and right arrow keys. Press Escape to clear the selection. In **Measurements → Packages**, turn on **Only cached packages (Nur Pakete im Cache)** to limit the table to the current cache inventory.

In **Events**, click **Live** to pause automatic updates and click **Paused (Pausiert)** to resume them. Selecting an event or loading older entries also pauses updates so you can inspect them. **Clear filters (Filter zurücksetzen)** clears the event type, severity, and search text while keeping the selected time range.

Package events log under `ch.appfruit.jcds-cache.events`. Start, activation and webhook failures use `ch.appfruit.jcds-cache.platform`. Enable `metricsDebugMode` only where you need to see full client IPs in new diagnostic events. The normal app view uses the source subnet. The HTTPS metrics response is aggregated unless the explicit `full` inventory mode is configured.



![Events view with package request results and source details](../../../assets/events.png)

```bash
log show --last 15m --predicate 'subsystem == "ch.appfruit.jcds-cache.events"'
log show --last 15m --predicate 'subsystem == "ch.appfruit.jcds-cache.platform"'
```

## Cache pressure

**Cache Pressure (Cache-Druck)** on the **Overview (Übersicht)** shows the highest storage pressure the cache recorded in the selected time range. It measures the impact of making room for incoming packages. To check current disk usage, use the storage measurements.

The helper records pressure when it evicts a cached package to make room for an incoming download or rejects the download for lack of space. The space check accounts for the free-space reserve, active downloads, and any configured cache quota. For an eviction, age is measured from when the cache published the package.

| Pressure | Recorded condition |
| --- | --- |
| 100% | The helper rejected a download for lack of space (HTTP 507). |
| 80% | The helper evicted a package published less than 1 day ago. |
| 60% | The helper evicted a package published 1 day to less than 7 days ago. |
| 40% | The helper evicted a package published 7 days to less than 30 days ago. |
| 20% | The helper evicted a package published at least 30 days ago or whose publication date was unavailable. |
| 0% | The time range contains no recorded storage pressure. |

For example, evicting a two-day-old package records 60%. The overview keeps showing at least 60% while that event falls within the selected range, even after space becomes available again.

To find the cause, open **Events** with the same time range and filter by **Storage (Speicher)**. Check the [free-space reserve and cache quota](./cache.md#manage-cache-storage) if the cache repeatedly evicts recent packages or rejects downloads.

## HTTPS monitoring

| Path | Response |
| --- | --- |
| `/health` | Gateway liveness. |
| `/ready` | HTTP 200 when the helper responds and free space meets the reserve. It does not test upstream access. A 503 can coexist with a working cache hit. |
| `/metrics`, `/health/metrics` | Same cached JSON snapshot, with `X-JCDS-Metrics-Event-ID`. Returns HTTP 503 while a report is unavailable. |

The version-1 snapshot includes `schema_version`, `event_id`, `sequence` and `observed_at`, followed by `instance`, `health`, `tls`, `storage`, `cache`, `traffic`, `cleanup` and `reporter`. Traffic counters cover the last completed reporting interval. The app’s historical views use the selected time range. The default reporting interval is 60 seconds. In `full` mode the cache inventory includes package names, sizes and last access. The gateway exposes these endpoints over the same listener as package traffic. Configure network access and inventory detail accordingly.

## Webhook

Configure the recipient under **Settings (Einstellungen) → Webhook** or use the [Jamf Pro keys](../reference/configuration.mdx#webhook). Enable delivery, enter the HTTPS URL, and allow its hostname. Allow private addresses explicitly if the receiver uses them. The gateway sends the same JSON bytes as the metrics endpoint. A successful receiver responds with HTTP 2xx. The next snapshot records the previous delivery result and consecutive failures in `reporter`.

### Authentication and retries

- Every request sends `Content-Type: application/json` and `X-JCDS-Event-ID`. Deduplicate retried deliveries by the event ID.
- In HMAC mode, `X-JCDS-Timestamp` is an integer Unix timestamp in seconds. `X-JCDS-Signature` is `sha256=` followed by the lowercase hexadecimal HMAC-SHA256 of the timestamp, one LF byte and the exact request body, in that order.
- For HMAC, the receiver should use constant-time comparison and enforce a timestamp window. The gateway reads the key from the configured root-owned file at delivery time, so it can be rotated by replacing the file. [Key file requirements](../reference/configuration.mdx#webhook)
- Signed trigger URLs are credentials. Store them in an access-controlled profile or configure them locally. The gateway enforces the recipient allowlist, uses TLS and rejects redirects.

## Operation checks

Poll `/ready` from a separate client and alert on repeated failures. Alert when TLS expiry approaches, storage reserve is breached, package requests fail repeatedly or the receiver stops receiving reports. A paused gateway closes its HTTPS listener, so coordinate external checks with a planned pause. For additional diagnosis, correlate events in the app with Unified Log entries.
