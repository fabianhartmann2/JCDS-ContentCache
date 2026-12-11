# Operate the cache

## Check background services

Open **Services (Dienste)** to check the runtime status of the gateway and helper, and the macOS authorization status of their background items. A background item can be allowed while its service is unavailable. Check both rows before changing configuration. [Services screenshot](assets/services.png)

The services are registered by the installer and can run independently of the app window. For a planned service outage, use the MDM pause below. For unexpected failures, follow [troubleshooting](troubleshooting.md) before restarting or replacing services.

## Pause or resume the gateway

Set the managed Boolean `gatewayPaused` to `true` to stop accepting new HTTPS requests and give existing requests up to 30 seconds to finish. The app shows the draining or paused state. Package requests and the health and metrics URLs use the same listener. The local CSR interface and retained event history remain available. To resume, remove the managed key or set it to `false`, then verify from a client.

## Manage cache storage

- Use **Measurements (Messwerte) → Packages (Pakete)** to inspect package counts, sizes, and cached entries. Select a package for details. Use the app’s removal action when you need to invalidate a cached copy. This requires administrator authorization and leaves JCDS content intact. An active reader can prevent removal. The gateway checks its published cache before consulting Jamf. If a package changes upstream, use a new filename or remove the cached copy before requesting the same filename again. [Package inventory screenshot](assets/packages.png)
- Keep free disk space above the configured reserve. Account for concurrent fills and for other uses of the volume. If a quota is configured, it limits cache storage in addition to the free-space reserve. The cache can evict older entries when it needs space and can reject a fill if it cannot reserve enough.
- To move the cache, select a dedicated target directory in **Settings → Cache** and apply it. The helper copies published packages and indexes before activation. The old directory stays available for recovery. Verify a hit at the new location before deciding whether to retire the old data.
- For a permission problem, use the app’s repair action when the displayed path is eligible. It requires administrator authorization. Avoid changing ownership or permissions recursively by hand. [Storage settings](jamf-mdm-configuration.md#network-and-cache)

## Issue or renew a certificate

1. Set **Hostname des Cachers** to the DNS name clients use. Add any other DNS names under **Erforderliche Zertifikatsnamen (SAN)**, or set both values through MDM. Apply local changes. In **Settings → TLS**, check the DNS names displayed in the CSR section and choose **CSR exportieren …**. For renewal, choose **CSR neu erzeugen** before exporting. Both operations use the gateway’s existing private key. [CSR CLI](reference.md#certificate-signing-request-cli)
2. Have your CA issue a TLS server certificate from that CSR with the required DNS SANs. For a private CA, install its root trust on the cache Mac before activating the certificate, and on clients before they connect. The gateway validates the managed certificate on the cache Mac even if clients already trust it. [Apple root certificate payload](https://developer.apple.com/documentation/devicemanagement/certificateroot)
3. Build a PEM chain with the server certificate first and each intermediate after it, beginning with the issuer of the server certificate. The root is a separate trust payload. If the root signed the server certificate directly, use only the server PEM in the chain.

```bash
awk '1' server.pem intermediate.pem > jcds-chain.pem
base64 < jcds-chain.pem | tr -d '\r\n' > jcds-chain.base64
```

Follow one of these installation paths with the resulting Base64 value.

- **In the app:** Paste the value into **Settings → TLS → Öffentliche Zertifikatskette** and click **Apply (Übernehmen)**.
- **Through Jamf:** Add `tlsCertificateBundlePEMBase64` as a String in the cache Mac’s existing preference payload under `ch.appfruit.JCDSAssetCache`. Keep the other preferences in that payload, then deploy the updated profile to the Mac that generated the CSR. [Profile upload paths](jamf-mdm-configuration.md#deploy-a-configuration-profile)

For either path, leave **SHA-256-Fingerabdruck** (`tlsCertificateSHA256`) unset for a certificate issued from this CSR. The gateway locates the matching local key. Confirm **Aktiver Hostname**, **Identität**, and **Gültig bis** in the TLS pane, then test HTTPS with the DNS name from a separate client. During a replacement the previous valid certificate can remain active, so check the displayed fingerprint or expiry against the certificate you just issued. [TLS settings screenshot](assets/settings.png) · [Client download checks](getting-started.md#3-verify-a-cold-request-and-a-local-hit)

## Rotate the Jamf secret

Generate the replacement secret in Jamf Pro and promptly update the credential for the same client ID in its current source. Update the scoped MDM profile for an enforced secret. Otherwise replace the secret in **Settings → Jamf**. If replacing the API client as well, update the ID and secret through the same configuration workflow. Test authentication first and then request a genuinely cold package to verify catalog access and object delivery. [Jamf secret generation](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Generating_a_Client_Secret)

## Recover or retire a cache Mac

Keep a secure record of the nonsecret MDM settings, DNS, signing artifact, access policies, and CA issuance process. Cache objects can be downloaded again from JCDS. Reissue the certificate from a CSR on the replacement Mac when its private key differs. Reapply the appropriate managed settings, provision credentials, and verify the replacement before routing clients to it.

The repository includes an installer and a service unregistration command. It does not include a one-step uninstaller. Before retiring a cache, move clients off it, remove it from the Jamf install scope, and stop or unregister its services. The [developer guide](../native/README.md#signed-installer) shows the bundled registration tool and its administrator login context. Verify the jobs are gone before removing the app and consider the installed CLI, receipts, settings, profiles, Keychain items, and cache directory separately. Keep data required for rollback. Cache or credential deletion is a separate administrative decision. Complete uninstall has not been verified end to end for 0.5.33.
