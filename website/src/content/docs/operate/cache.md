---
title: "Operate the cache"
description: "Check services, manage cached packages, pause the gateway, rotate credentials, or retire a cache Mac."
---

## Follow delivery in Services

Open **Services (Dienste)** and read the HTTPS status at the top. Click it to open the gateway details, where you can see the active endpoint, certificate validity, and any TLS warning. Select a station in the diagram to see the state of that part of delivery.

![Services view with the HTTPS status, package delivery flow, and selected gateway controls](../../../assets/services.png)

- **Managed Macs (Verwaltete Macs)** shows package transfers to clients. **Local cache (Lokaler Cache)** shows the package count, cached size, free space, minimum free-space reserve, and effective quota when configured. A low-space indicator or a recent rejected fill flags a storage problem. The quota bar shows usage against the configured limit. Select **Manage packages (Pakete verwalten)** to open the filtered inventory.
- **Helper** shows reachability, active fills, and queued fills. **Technical details (Technische Details)** shows the limit for concurrent cache fills from JCDS.
- **Jamf Pro API** shows the result, timestamp, and token use for the last observed catalog or signed package URL request. Cache fills supply this status. It starts fresh when the helper restarts.
- **Jamf Cloud (JCDS)** shows active downloads and the last measured transfer result. Choose a time range to see verified and failed downloads and bytes received from JCDS, including data from partial transfers. Each upstream transfer counts once even if multiple clients share it. Counts and bytes appear in the interval when the transfer finishes.

Hover over a connection label for a short explanation. Select **Explain data flow (Datenfluss erklären)** to read all six connections with the keyboard or VoiceOver.

## Check background services

Expand **Background items (Hintergrundobjekte)** in Services to check macOS approval for the gateway and helper. A background item can be allowed while the corresponding service is unavailable. Use the diagram to check reachability, then follow the startup checks for any service that failed to start. [Troubleshooting](troubleshooting.md)

## Pause or resume the gateway

Open **Services (Dienste)** and select **Gateway** in the diagram. Choose **Pause cache (Cache pausieren …)** and confirm. The gateway stops accepting new HTTPS connections and gives existing requests up to 30 seconds to finish. Overview and Services show the drain and pause states. The pause survives app and service restarts. Choose **Resume cache (Cache fortsetzen)** to reopen the listener, then verify from a client.

To manage the pause remotely, set the Boolean `gatewayPaused` through MDM. A forced `true` pauses the gateway. A forced `false` permits it to run. Either value locks the local control. Removing the managed key restores the last local choice.

Package delivery and the health and metrics URLs share the HTTPS listener. The local CSR interface and retained event history remain available while the listener is paused.

## Manage cache storage

- Open **Measurements (Messwerte) → Packages (Pakete)** to inspect package counts, sizes, and cached entries. The **Manage packages (Pakete verwalten)** shortcut in Services opens the same view with **Only cached packages (Nur Pakete im Cache)** selected. Select a package for details. Use the app’s removal action when you need to invalidate a cached copy. This requires administrator authorization and leaves JCDS content intact. An active reader can prevent removal. The gateway checks its published cache before consulting Jamf. If a package changes upstream, use a new filename or remove the cached copy before requesting the same filename again.

![Package inventory with cached packages, sizes, and activity](../../../assets/packages.png)
- Keep free disk space above the configured reserve. Account for concurrent fills and for other uses of the volume. If a quota is configured, it limits cache storage in addition to the free-space reserve. The cache can evict older entries when it needs space and can reject a fill if it cannot reserve enough.
- To move the cache, select a dedicated target directory in **Settings → Cache** and apply it. The helper copies published packages and indexes before activation. The old directory stays available for recovery. Verify a hit at the new location before deciding whether to retire the old data.
- For a permission problem, use the app’s repair action when the displayed path is eligible. It requires administrator authorization. Avoid changing ownership or permissions recursively by hand. [Storage settings](../reference/configuration.mdx#network-and-cache)

## Rotate the download credentials

1. In **Settings → Network → Download Authentication**, choose **Rotate credentials (Zugangsdaten rotieren …)**. The guided sheet generates both a new username and a new password. Copy the prepared pair and use **Check entries (Einträge prüfen)** to identify matching Jamf records.
2. Select **Start grace period (Übergangsfrist starten …)**. Both pairs work for one hour. Save the new pair in the HTTPS settings of each matching File Share Distribution Point.
3. Run a regular policy on an enrolled Mac for a full package download through this cache. After the gateway delivers the full package using the new pair, the sheet shows **New pair verified (Neues Paar bestätigt)** and a timestamp. A request with the old pair, a HEAD request, an incomplete transfer, a partial range, or a direct JCDS fallback does not verify the new pair.
4. Once you have updated all matching records and seen a verified download, choose **Revoke old credentials (Alte Zugangsdaten widerrufen …)**. The gateway requires the verification before early revocation. The old pair expires automatically at the displayed deadline, even if you have yet to complete a verification. The grace period and its verification survive a service restart. Use **Continue rotation (Rotation fortsetzen …)** to resume the guide.

The timeline under **Settings → Network → Download Authentication** is visible while authentication is required and a rotation is in progress. **Services → Gateway → Download Authentication** shows rotation progress even while authentication is off, and shows the latest completed outcome after a gateway restart. If the grace period expires before a verified download, Services reports that the rotation expired without confirmation.

Use **Further actions → Replace immediately (Weitere Aktionen → Sofort ersetzen …)** on the prepared pair for an emergency replacement. The old credentials are revoked immediately, before the new pair has been verified. The app records rotation, verification and revocation in **Events** and macOS Unified Log. [Authentication events](monitoring.md#download-authentication-events)

## Rotate the Jamf secret

Generate the replacement secret in Jamf Pro and promptly update the credential for the same client ID in its current source. Update the scoped MDM profile for an enforced secret. Otherwise replace the secret in **Settings → Jamf**. If replacing the API client as well, update the ID and secret through the same configuration workflow. Test authentication first and then request a genuinely cold package to verify catalog access and object delivery. [Jamf secret generation](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Generating_a_Client_Secret)

## Recover or retire a cache Mac

Keep a secure record of the nonsecret MDM settings, DNS, signing artifact, access policies, and CA issuance process. Cache objects can be downloaded again from JCDS. Reissue the certificate from a CSR on the replacement Mac when its private key differs. Reapply the appropriate managed settings, provision credentials, and verify the replacement before routing clients to it.

To retire a cache, move client delivery first, unregister the macOS services, and revoke the old server certificate. [Retire and uninstall a cache](uninstall.md)
