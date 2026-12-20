---
title: "Deploy with Jamf Pro"
description: "Deploy JCDS Asset Cache with Jamf Pro, route clients by network segment, and verify cloud failover."
---

Start with one Jamf-enrolled cache Mac and one separate test client. The PKG and both configuration profiles target the cache Mac. When you use a private CA, distribute root trust to both Macs. [Network requirements](../understand/security.md#network-and-firewall)

## Deploy the cache server

1. Confirm the Mac, DNS, storage, and installer prerequisites. Create a dedicated API client in Jamf Pro. [Prerequisites](../start/getting-started.md#before-you-begin) · [Create the Jamf API client](../start/getting-started.md#1-create-the-jamf-pro-api-client)
2. Scope the computer-level **Background services** and **App settings** profiles to the cache Mac. Set the tenant URL, API client ID, and cache hostname in the app settings profile. Confirm that both profiles installed before triggering the PKG policy. [Upload and verify both profiles](../reference/configuration.mdx#deploy-a-configuration-profile)
3. Upload the signed, notarized **JCDS Asset Cache** PKG. If your principal distribution point is in the cloud, use **Settings → Computer management → Packages**. Create a policy under **Computers → Policies**, add the PKG to its **Packages** payload with the **Install** action, and scope it to the cache Mac. Choose a trigger you control for the pilot and check the policy result after it runs. [Jamf package upload](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Uploading_a_Package_to_Jamf_Pro) · [Jamf package policy](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Deploying_a_Package_Using_a_Policy)
4. On the cache Mac, open **JCDS Asset Cache → Services (Dienste)** and check the gateway and helper in the delivery diagram. Expand **Background items (Hintergrundobjekte)** to verify macOS approval. Under **Settings → Jamf**, enter the secret locally if the profile does not supply it. Run **Test authentication (Authentifizierung testen)**. Check the lock indicators for values you intended to enforce. [Credential setup](../start/getting-started.md#2-install-and-configure-the-cache-mac) · [Profile verification](../reference/configuration.mdx#deploy-a-configuration-profile)
5. Export the CSR on this Mac, deploy the CA trust where needed, and add the issued certificate chain to the cache Mac’s settings. Verify trusted HTTPS and a cold and warm GET from the separate client. [Certificate workflow](tls.md#issue-or-renew-a-certificate) · [Download checks](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit)

The PKG installs `/Applications/JCDS Asset Cache.app`. From 0.5.43, it links `/usr/local/bin/JCDSAssetCache` to the CLI inside the app. The installer receipt ID is `ch.appfruit.JCDSAssetCache` and the app bundle ID is `ch.appfruit.JCDSCacher`. [CLI reference](../reference/http-cli.md#certificate-signing-request-cli)

## Route client package requests

In Jamf Pro, a network segment determines which local distribution point clients use by default. The selected distribution point can fall back to the **Cloud Distribution Point** for regular package policies. Keep JCDS as the principal distribution point if it already is, and continue uploading packages there. JCDS Asset Cache fetches a package from JCDS when its local copy is missing. Cloud failover is a separate path in which the client downloads directly from JCDS if it cannot download from the local distribution point. Jamf documents failover for regular policies. Patch policies are outside this workflow. [Jamf network segments](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Network_Segments) · [Jamf file share distribution points and failover](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/File_Share_Distribution_Points)

### Create a local distribution point

1. In Jamf Pro, open **Settings → Server → File Share Distribution Points → New**.
2. In **General**, give the distribution point a name such as **JCDS Asset Cache – Pilot** and enter the cache Mac's DNS hostname, such as `cache.example.org`. Leave **Principal Distribution Point** disabled. Select **Cloud Distribution Point** as the failover distribution point and leave load balancing off.
3. In **HTTP** or **HTTPS**, enable **Use HTTPS downloads**. Set the port to the cache's `listenPort` (default `8443`). Use the web root (`/`) for **Context**, or leave the field empty if Jamf Pro uses a blank field for the root. Set download authentication to **None** for an open cache. Follow [Require download authentication](#require-download-authentication) for a protected cache. The resulting package URL should be `https://cache.example.org:8443/Packages/Example.pkg`. Use a hostname covered by a certificate the clients trust, and limit access to networks that should use the cache. [Jamf HTTPS downloads](https://learn.jamf.com/r/en-US/technical-articles/Enabling_HTTPS_Downloads_in_Jamf_Pro) · [Network and firewall requirements](../understand/security.md#network-and-firewall)
4. Use **None** for the file sharing connection type where the UI offers it, then save. This distribution point serves HTTPS downloads. Jamf's distribution point API also supports an HTTPS-only record with `fileSharingConnectionType` set to `NONE`. [Add a File Share Distribution Point](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Adding_a_File_Share_Distribution_Point) · [Jamf distribution point API](https://developer.jamf.com/jamf-pro/reference/post_v1-distribution-points)

### Require download authentication

A cache can require a generated username and password for HTTPS package downloads. Every File Share Distribution Point record that points to the same listener uses the same pair. The pair identifies access to the cache and is shared by the managed Macs that use it. Use this workflow with regular policies on enrolled Macs. Jamf documents a separate workflow for enrollment packages. [Jamf HTTPS downloads and enrollment](https://learn.jamf.com/r/en-US/technical-articles/Enabling_HTTPS_Downloads_in_Jamf_Pro)

1. On the cache Mac, open **Settings → Network → Download Authentication (Download-Anmeldung)**. Choose **Generate Credentials (Zugangsdaten erzeugen …)** and authorize as an administrator. The guided setup shows both copy controls and keeps the password hidden by default. If you close it, choose **Continue setup (Einrichtung fortsetzen …)**.
2. Use **Check entries (Einträge prüfen)** in the guided setup to list matching records and when they were checked. In Jamf Pro, open **Settings → Server → File Share Distribution Points** and edit each record that points to the cache. In its **HTTPS** settings, choose **Username and Password** and enter the generated pair. Complete the Jamf and cache changes in the same maintenance window for an existing deployment.
3. Enable **Require download authentication (Download-Anmeldung verlangen)** on the cache, or deploy the Boolean `requireDownloadCredentials` with value `true` to the cache Mac. Jamf Pro supplies the download credentials to clients through the distribution point record. Keep the credential pair out of the cache's configuration profile. [Managed key](../reference/configuration.mdx#network-and-cache)
4. Check the mode under **Settings → Jamf → File Share Distribution Points**. Then run a regular policy on an enrolled Mac from the target network segment. Verify a cold retrieval and a local hit in **Events**. Check fallback separately to confirm that the cache served the expected requests.

If a profile requires authentication on a new cache before you generate a pair, the gateway generates one on the cache Mac and immediately requires it. Use **Show credentials (Zugangsdaten anzeigen …)** to retrieve it and finish the Jamf configuration. If the app reports that a previously provisioned pair is missing, generate a replacement explicitly and update Jamf Pro. [Rotate the download credentials](../operate/cache.md#rotate-the-download-credentials)

### Assign the cache to a network segment

1. Open **Settings → Network → Network Segments → New**, or edit an existing pilot segment.
2. Set the starting and ending IP addresses to cover the intended pilot clients. In the distribution point field, select **JCDS Asset Cache – Pilot** and save.
3. Create or edit a regular policy under **Computers → Policies** and add a test package from JCDS to its **Packages** payload. Use **Install** or **Cache** and keep the policy's default distribution point selection so Jamf can choose based on the client's network segment. Scope the test policy to the pilot client. An explicit distribution point in the policy overrides the segment's default. Changing an existing segment's distribution point can affect other policies that use the default. [Add a Jamf network segment](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Adding_a_Network_Segment) · [Deploy a package using a policy](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Deploying_a_Package_Using_a_Policy)

### Inspect distribution points in the app

Use the Jamf settings pane to check the cache’s distribution-point records. The authentication mode comparison requires 0.5.48 or later. [Download an installer](https://github.com/fabianhartmann2/JCDS-ContentCache/releases)

1. Add **Read Distribution Points** and **Read Network Segments** to the role for the API client already configured on the cache Mac. Keep its package-download privilege. The inspection uses read-only requests. [Distribution points API](https://developer.jamf.com/jamf-pro/reference/get_v1-distribution-points) · [Classic API privileges](https://developer.jamf.com/jamf-pro/docs/classic-api-minimum-required-privileges-and-endpoint-mapping)
2. On the cache Mac, open **Settings → Jamf → File Share Distribution Points** and click **Check entries (Einträge prüfen)**. The app lists matches for the configured hostname and DNS Subject Alternative Names (SANs). Open each match to see its own network segments, IP ranges, and failover details.
3. If multiple records use the same hostname, compare their Jamf record IDs and inspect each record's own network segments. If **HTTPS port differs (HTTPS-Port weicht ab)** appears, compare the port in Jamf Pro with the cache's HTTPS port. For direct client access, set both to the same port. If a reverse proxy listens on a different port, verify the published endpoint from a client. If segment assignments are unavailable, check the role or verify the assignment in Jamf Pro.

The app checks the configuration recorded in Jamf Pro, including whether the HTTPS authentication mode matches the cache. Use a client download to verify that the configured credentials work. If a later check fails, the app can show the last successful result and its timestamp. Run a package policy from a client to verify delivery and cloud fallback. [Retire a distribution point and cache](../operate/uninstall.md#1-record-the-configuration-and-move-clients)

### Test policy delivery and fallback

1. Verify the package URL from the pilot client with a trusted HTTPS request. The path must be `/Packages/<filename>.pkg` or `/packages/<filename>.pkg`, with no share name before it. [Verify a cold request and a local hit](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit)
2. Run the test policy from a client whose address is in the pilot segment. Check **Computers → Policies → your policy → Logs** and the matching package request in **Events** in JCDS Asset Cache. On the client, check `/var/log/jamf.log` for the download. [Jamf policy logs](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Viewing_and_Flushing_Logs_for_a_Policy)
3. During the pilot, temporarily pause the local cache and repeat the policy with a package the client has yet to download. Confirm that the client can reach JCDS and that the policy log shows delivery from the cloud. Resume the cache and repeat the local delivery check. [Pause or resume the cache](../operate/cache.md#pause-or-resume-the-gateway)

## Decide when to expand the pilot

- Confirm that trusted client requests still work after a cache Mac restart and that Jamf still reports both configuration profiles installed.
- Confirm that a pilot package policy reaches the cache and falls back to JCDS when the local endpoint is unavailable. [Pilot delivery checks](#test-policy-delivery-and-fallback)
- Confirm that someone receives operational alerts and owns certificate renewal. Keep the approved previous PKG available before widening scope. [Monitoring checks](../operate/monitoring.md#operation-checks) · [Rollback](#upgrade-and-roll-back)

## Upgrade and roll back

1. Keep the current and previous notarized PKGs available and review the target version’s notes. Keep the test scope narrow and schedule the upgrade if active downloads would be affected.
2. Deploy the current PKG. It refreshes bundled service registration. In 0.5.33, the installer reopens the admin app in the same login session if it was open when the update began. Configuration, published cache files, and System Keychain items remain on the Mac.
3. Verify the receipt, the app version, both service states, trusted HTTPS, and a package request. Confirm that both profiles are still effective.

```bash
pkgutil --pkg-info ch.appfruit.JCDSAssetCache
```

If you need to roll back, deploy the approved previous PKG to the test Mac and repeat those checks. The 0.5.33 to 0.5.32 rollback and return upgrade were confirmed during pilot acceptance. Versions with an older background-service layout require the separate [legacy service procedure](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#signed-installer). [Acceptance record](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#release-acceptance-for-0533)

If the cache requires download authentication and you plan to roll back to a version before 0.5.48, move affected Jamf network segments to another distribution point first. Those versions serve packages without enforcing download credentials. Verify delivery from the alternate distribution point before rolling back. [Move clients to another distribution point](../operate/uninstall.md#1-record-the-configuration-and-move-clients)
