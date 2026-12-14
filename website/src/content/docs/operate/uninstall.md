---
title: "Retire and uninstall a cache"
description: "Move package delivery off JCDS Asset Cache, remove the app and services, and revoke its server certificate."
---

Retire a cache in this order. Move clients to JCDS or a replacement distribution point, verify package delivery, and then remove the old cache. The managed Macs can stay enrolled in Jamf Pro.

## 1. Record the configuration and move clients

1. On the old Mac, record the cache hostname, its aliases, the HTTPS port, and the cache directory selected in **Settings → Cache**. Save a copy of the active server certificate or its issuer, serial number, and SHA-256 fingerprint before removing the TLS settings. In version 0.5.34 or later, use **Settings → Jamf → File Share Distribution Points** to list matching records and their assigned segments. [Inspect distribution points](../deploy/jamf.md#inspect-distribution-points-in-the-app)
2. In Jamf Pro, open **Settings → Network → Network Segments**. For every segment that points to the old cache, choose a replacement distribution point or the **Cloud Distribution Point**. Use **Delete** only for a segment created for this cache after you have checked its other uses. Jamf can also use network segments for policy scope, buildings, departments, and software update servers. [Jamf network segments](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Network_Segments)
3. Check package policies that explicitly select the old distribution point and other distribution points that use it as a failover. Update those references as well. If the old record is the principal distribution point, designate its replacement before removing the record. [Jamf file share distribution points](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/File_Share_Distribution_Points)
4. Run a package policy from a representative client in each affected segment. Use a package the client still needs to download. Confirm the new source in the policy details or the client's `/var/log/jamf.log`. If practical, pause the old cache while testing to confirm that delivery still works. [Test policy delivery and fallback](../deploy/jamf.md#test-policy-delivery-and-fallback) · [Pause the cache](cache.md#pause-or-resume-the-gateway)
5. Under **Settings → Server → File Share Distribution Points**, open each record that served only the retired cache and choose **Delete**. Review every matching hostname and alias so you keep records for active caches. Keep the upstream packages in JCDS. [Jamf distribution point settings](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Adding_a_File_Share_Distribution_Point) · [Jamf distribution point removal](https://developer.jamf.com/jamf-pro/reference/delete_v1-distribution-points-id)

## 2. Uninstall the app and services from the cache Mac

1. Remove the Mac from the scope of the JCDS Asset Cache install and update policies. If you enabled the TSO workaround, turn it off before stopping the helper so it can restore the setting it changed during this boot. Use the managed settings when MDM enforces it. [Jamf scope removal](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Removing_Targets) · [TSO behavior](../reference/configuration.mdx#tso-fix-bei-langsamen-downloads)
2. Quit **JCDS Asset Cache**. In Terminal, from the Mac's logged-in administrator session, unregister both services while the installer app bundle is still in **Applications**.

   ```bash
   sudo /bin/launchctl asuser "$(id -u)" \
     '/Applications/JCDS Asset Cache.app/Contents/Helpers/JCDS Asset Cache Services.app/Contents/MacOS/JCDSServiceRegistration' unregister
   ```

   The utility should report both services as `not-registered` or `not-found`. Confirm launchd reports that it cannot find either service before removing the app.

   ```bash
   sudo /bin/launchctl print system/ch.appfruit.jcds-cache.platform.gateway
   sudo /bin/launchctl print system/ch.appfruit.jcds-cache.platform.helper
   ```

   If a job is still present or unregistration fails, resolve that while the original bundle is intact. The embedded-service procedure applies to the 0.5.34 installer and recent versions with the same bundle layout. [Apple service unregistration](https://developer.apple.com/documentation/servicemanagement/smappservice/unregister()) · [Installer layout](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#signed-installer)

3. In Jamf Pro, remove this Mac from the scope of the **Background services** and **App settings** profiles. If the Mac uses the older combined profile, remove this Mac from its scope instead. Wait for the Mac to receive the profile removal. Keep its MDM enrollment and any profiles shared with other services. [Manage profile scope](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Editing_the_Settings_or_Scope_of_a_Configuration_Profile_macOS)
4. In Finder, move `/Applications/JCDS Asset Cache.app` to the Trash. Use **Go → Go to Folder** to locate and remove `/usr/local/bin/JCDSAssetCache`. For a permanent uninstall, forget the Installer receipt after removing the files.

   ```bash
   sudo /usr/sbin/pkgutil --forget ch.appfruit.JCDSAssetCache
   /usr/sbin/pkgutil --pkg-info ch.appfruit.JCDSAssetCache
   ```

   The second command should report that no receipt is available. Forgetting a receipt only updates Installer's records. [Remove an app with Finder](https://support.apple.com/en-us/102610)

## 3. Revoke the retired server certificate

Use the issuing CA to revoke the cache's **HTTPS server certificate**. If the certificate is still used by a replacement endpoint, move that endpoint to a different certificate first. Keep the device's Jamf enrollment identity and any shared root or intermediate certificate in place.

Use the saved leaf certificate to confirm its identity before revoking it. If you saved a PEM chain in the app's leaf-first format, the command reads its first certificate.

```bash
openssl x509 -in server.pem -noout -issuer -subject -serial -fingerprint -sha256
```

### Jamf Pro built-in CA

1. In Jamf Pro, go to **Settings → Global → PKI Certificates**. Open the count under **All** for the built-in CA.
2. Open the cache's server certificate and compare its serial number and subject with the saved certificate. Use **Revoke** and confirm only after identifying that certificate precisely.
3. Confirm that Jamf shows **Inactive** and **Revoked** for the entry. If the manually signed server certificate is absent or has no **Revoke** action, contact Jamf Support with the issuer and serial number. Jamf documents the PKI revocation procedure, and availability for a manually signed server certificate depends on whether your tenant exposes that record. [View certificates in Jamf Pro](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Viewing_and_Exporting_Certificates) · [Revoke a built-in CA certificate](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Revoking_a_Certificate_from_the_Built-in_CA)

### Another issuing CA

In the issuing CA's console or portal, find the certificate by issuer and serial number, submit the revocation, and verify its status. For Microsoft AD CS, revoke it under **Issued Certificates** and publish the updated certificate revocation list (CRL). For an ACME issuer, follow the issuer's procedure with the account or other authorization it requires. For the cache's self-signed bootstrap certificate, remove the endpoint and any trust you installed specifically for that certificate. [Microsoft AD CS certificate revocation](https://learn.microsoft.com/en-us/windows-server/identity/ad-cs/operate-certificate-revocation-crl-cdp) · [Let's Encrypt certificate revocation](https://letsencrypt.org/docs/revoking/)

## 4. Clean up credentials and retained data

- Disable the API client if this Mac was its only consumer. If a replacement or another cache still uses it, coordinate credential rotation before disabling anything. Existing access tokens can remain valid until they expire. [Disable a Jamf API client](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Disabling_an_API_Client)
- Retain cache files and diagnostic history as required by your rollback and retention plan. After that, remove the cache-specific files listed below. Review the configured cache path before deleting anything, especially if the path was moved or is on a shared volume.

| Item | Location |
| --- | --- |
| Cached packages and cache index | The path recorded from **Settings → Cache**. The default is `/Library/Application Support/ch.appfruit.JCDSCacher/Cache`. |
| Runtime state and event and metric history | `/Library/Application Support/ch.appfruit.jcds-cache.platform` |
| Generated CSR and bootstrap certificate files | `/Library/Application Support/ch.appfruit.jcds-cache/tls` |
| Locally saved app settings | System preferences domain `ch.appfruit.JCDSAssetCache`. Review the app-specific preferences at `/Library/Preferences/ch.appfruit.JCDSAssetCache.plist` if clearing local settings. |
| Local Jamf credential and TLS identity | In the **System** keychain, identify the credential by service `ch.appfruit.JCDSAssetCache.JamfOAuth` and the retired client ID. Identify the cache-generated private key by label `ch.appfruit.JCDSAssetCache.GatewayTLS.P256` and the leaf certificate by issuer and serial number. Delete only items dedicated to this retired instance. |

Remove obsolete DNS records, firewall rules, and certificate trust profiles only where they were dedicated to this cache. Confirm the old jobs and listener are gone, the install policy no longer targets the Mac, and a client package policy still succeeds through the selected distribution point.

This procedure is based on the installer and the documented Jamf and macOS workflows. The complete uninstall and revocation sequence still needs an end-to-end test on a managed Mac.
