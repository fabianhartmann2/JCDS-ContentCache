---
title: "Operate the cache"
description: "Check services, manage cached packages, pause the gateway, rotate credentials, or retire a cache Mac."
---

## Check background services

Open **Services (Dienste)** to check the runtime status of the gateway and helper, and the macOS authorization status of their background items. A background item can be allowed while its service is unavailable. Check both rows before changing configuration.

![Services view with separate gateway and helper statuses](../../../assets/services.png)

The services are registered by the installer and can run independently of the app window. For planned maintenance, pause the gateway from the app or from MDM. For unexpected failures, follow [troubleshooting](troubleshooting.md) before restarting or replacing services.

## Pause or resume the gateway

Open **Services (Dienste) → Operation (Betrieb)**. Below **Gateway**, choose **Pause cache (Cache pausieren …)** and confirm. The gateway stops accepting new HTTPS connections and gives existing requests up to 30 seconds to finish. Overview and Services show the drain and pause states. The pause survives app and service restarts. Choose **Resume cache (Cache fortsetzen)** to reopen the listener, then verify from a client.

To manage the pause remotely, set the Boolean `gatewayPaused` through MDM. A forced `true` pauses the gateway. A forced `false` permits it to run. Either value locks the local control. Removing the managed key restores the last local choice.

Package delivery and the health and metrics URLs share the HTTPS listener. The local CSR interface and retained event history remain available while the listener is paused.

## Manage cache storage

- Use **Measurements (Messwerte) → Packages (Pakete)** to inspect package counts, sizes, and cached entries. Select a package for details. Use the app’s removal action when you need to invalidate a cached copy. This requires administrator authorization and leaves JCDS content intact. An active reader can prevent removal. The gateway checks its published cache before consulting Jamf. If a package changes upstream, use a new filename or remove the cached copy before requesting the same filename again.

![Package inventory with cached packages, sizes, and activity](../../../assets/packages.png)
- Keep free disk space above the configured reserve. Account for concurrent fills and for other uses of the volume. If a quota is configured, it limits cache storage in addition to the free-space reserve. The cache can evict older entries when it needs space and can reject a fill if it cannot reserve enough.
- To move the cache, select a dedicated target directory in **Settings → Cache** and apply it. The helper copies published packages and indexes before activation. The old directory stays available for recovery. Verify a hit at the new location before deciding whether to retire the old data.
- For a permission problem, use the app’s repair action when the displayed path is eligible. It requires administrator authorization. Avoid changing ownership or permissions recursively by hand. [Storage settings](../reference/configuration.mdx#network-and-cache)

## Rotate the Jamf secret

Generate the replacement secret in Jamf Pro and promptly update the credential for the same client ID in its current source. Update the scoped MDM profile for an enforced secret. Otherwise replace the secret in **Settings → Jamf**. If replacing the API client as well, update the ID and secret through the same configuration workflow. Test authentication first and then request a genuinely cold package to verify catalog access and object delivery. [Jamf secret generation](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Generating_a_Client_Secret)

## Recover or retire a cache Mac

Keep a secure record of the nonsecret MDM settings, DNS, signing artifact, access policies, and CA issuance process. Cache objects can be downloaded again from JCDS. Reissue the certificate from a CSR on the replacement Mac when its private key differs. Reapply the appropriate managed settings, provision credentials, and verify the replacement before routing clients to it.

To retire a cache, move client delivery first, unregister the macOS services, and revoke the old server certificate. [Retire and uninstall a cache](uninstall.md)
