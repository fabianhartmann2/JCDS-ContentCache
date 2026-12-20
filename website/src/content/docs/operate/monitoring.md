---
title: "Monitoring and logging"
description: "Inspect package transfers, add desktop widgets, and use Unified Log, HTTPS metrics, and webhooks."
---

## App and Unified Log

**Overview (Übersicht)** displays package requests, cache hits, shared requests, JCDS downloads, active downloads, and delivered bytes by source. It groups IPv4 source networks by `/24` and IPv6 by `/64`. **Measurements (Messwerte)** shows cached packages, network throughput, fills, and storage. **Events** provides filters for individual requests, downloads, and service incidents. The gateway and helper persist the app’s event and metrics history across restarts. The default retention is 30 days.

The service status and the last successful measurements refresh appear separately. If a refresh fails, the app marks the last result for that time range as stale. Click a chart to pin a sample, or move keyboard focus to the chart and use the left and right arrow keys. Press Escape to clear the selection. In **Measurements → Packages**, turn on **Only cached packages (Nur Pakete im Cache)** to limit the table to the current cache inventory.

### Inspect recent activity by second

In 0.5.43 or later, open **Overview → Timeline (Zeitverlauf)** and choose **Last 5 min. (Letzte 5 Min.)** in the chart’s time-range menu. Switch between **Package requests (Paketabrufe)** and **Ongoing downloads (Laufende Downloads)**. The app refreshes this window while it’s in the foreground. Use the earlier five-minute windows in the same menu to inspect the rest of the last hour. The summary figures above the charts follow the main time-range control.

Package requests count recorded outcomes in each second. Ongoing downloads show the highest number of simultaneous transfers in each second, including transfers that start and finish within that second. Collection at this resolution begins with the upgrade. Seconds without a measurement appear as gaps in the ongoing downloads chart. After one hour the chart history uses minute summaries. Longer ranges group those minute summaries into wider intervals.

## Follow package transfers in Events

In 0.5.39 or later, open **Events** and filter by **Package request (Paketabruf)**. **Paketübertragung gestartet** appears when the gateway starts delivering a package to a client, including a local hit or a shared download. The row shows the package name, source, and HTTP status. A separate event records the outcome and bytes transferred when delivery ends. Each request contributes to the totals once, when the gateway records its outcome.

During a cache fill, the helper also records **JCDS-Download gestartet** under **JCDS download (JCDS-Download)**. Several client transfers can share that one fetch.

From 0.5.43, package totals and events require a valid filename in the request path, such as `/packages/Example.pkg`. A request for `/packages` or `/packages/` without a filename is excluded. A request for a named but missing package still records a failed package request.

![Events filtered to package requests, with a local-cache transfer start selected](../../../assets/events.png)

Click **Live** to pause the feed or **Paused (Pausiert)** to resume it. Selecting an event or loading older entries pauses the feed while you inspect it. Use **Clear filters (Filter zurücksetzen)** to reset the event type, severity, and search while keeping your time range.

Package events use the `ch.appfruit.jcds-cache.events` subsystem in Unified Log. Service startup, activation, and webhook failures use `ch.appfruit.jcds-cache.platform`. Event details show the source subnet. To see full client IPs in new events, enable `metricsDebugMode` where you need that diagnostic detail. [Observability settings](../reference/configuration.mdx#metrics-and-logs)

```bash
log show --last 15m --predicate 'subsystem == "ch.appfruit.jcds-cache.events"'
log show --last 15m --predicate 'subsystem == "ch.appfruit.jcds-cache.platform"'
```

## Desktop widgets

With JCDS Asset Cache 0.5.39 or later installed, Control-click the desktop on the cache Mac and choose **Edit Widgets**. Search for **JCDS Asset Cache** and add either widget. [Add widgets in macOS](https://support.apple.com/en-au/guide/mac-help/mchl52be5da5/mac)

| Widget | What it shows |
| --- | --- |
| **Cache-Messwert** | One metric in a small widget. Choose data served, cache hit rate, cache pressure, cached package count, package requests, cache size, or downloads to clients. |
| **Cache-Diagramm** | A medium or large chart. Choose package requests, ongoing downloads, network utilization, or requests by source subnet. Large widgets include summary values. |

To change a widget, Control-click it and choose **Edit Widget**. Select the metric or chart and choose **1 Std.** or **24 Std.** for historical data. You can add multiple widgets with different selections. Charts use the same series labels and colors as the app.

![Metric and chart widgets in dark mode, including stale and unavailable data states](../../../assets/widgets.png)

The widgets read aggregate metrics from the local gateway while the admin app is closed. To compare a widget with the app in 0.5.43 or later, choose the same 1-hour or 24-hour range in both and select **Selected range (Gewählter Zeitraum)** in the app’s chart menu. When the foreground app reads changed measurements, it requests a widget refresh at most once per minute. WidgetKit schedules redraws, and **Stand** shows when the data was last read. **Veraltet** marks a stale snapshot, and **Dienst nicht erreichbar** indicates a failed connection to the gateway. Open **Overview (Übersicht)** in the app for the one-second view. [How WidgetKit schedules refreshes](https://developer.apple.com/documentation/widgetkit/keeping-a-widget-up-to-date/)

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

## Download authentication events

Look for download authentication events under **Events**, or filter the `ch.appfruit.jcds-cache.events` Unified Log subsystem by the `authentication` category. During rotation, the gateway records the first complete package download using the replacement credentials. Gateway challenges for requests without credentials and rejections of supplied credentials are grouped separately in approximately 30-second batches. These requests do not count as package requests. In debug mode, a rejection batch can show the IP address of its first rejected request. The logs exclude the download username, password and Authorization header.

```sh
log show --last 20m --predicate 'subsystem == "ch.appfruit.jcds-cache.events" AND category == "authentication"'
```
