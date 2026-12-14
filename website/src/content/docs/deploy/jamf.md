---
title: "Deploy with Jamf Pro"
description: "Deploy, pilot, update, and roll back JCDS Asset Cache with Jamf Pro."
---

Start with one Jamf-enrolled cache Mac and one separate test client. The PKG and Cacher settings profile target the cache Mac. When you use a private CA, distribute root trust to both Macs. [Network requirements](../understand/security.md#network-and-firewall)

## Deploy the cache server

1. Confirm the Mac, DNS, storage, and installer prerequisites. Create a dedicated API client in Jamf Pro. [Prerequisites](../start/getting-started.md#before-you-begin) · [Create the Jamf API client](../start/getting-started.md#1-create-the-jamf-pro-api-client)
2. Scope a computer-level settings profile and the Service Management rules to the cache Mac. Set the tenant URL, API client ID, and cache hostname. Confirm that the profile installed before triggering the PKG policy. [Choose and upload a profile](../reference/configuration.mdx#deploy-a-configuration-profile)
3. Upload the signed, notarized **JCDS Asset Cache** PKG. If your principal distribution point is in the cloud, use **Settings → Computer management → Packages**. Create a policy under **Computers → Policies**, add the PKG to its **Packages** payload with the **Install** action, and scope it to the cache Mac. Choose a trigger you control for the pilot and check the policy result after it runs. [Jamf package upload](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Uploading_a_Package_to_Jamf_Pro) · [Jamf package policy](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Deploying_a_Package_Using_a_Policy)
4. On the cache Mac, open **JCDS Asset Cache → Services (Dienste)** and check both services and background approvals. Under **Settings → Jamf**, enter the secret locally if the profile does not supply it. Run **Test authentication (Authentifizierung testen)**. Check the lock indicators for values you intended to enforce. [Credential setup](../start/getting-started.md#2-install-and-configure-the-cache-mac) · [Profile verification](../reference/configuration.mdx#deploy-a-configuration-profile)
5. Export the CSR on this Mac, deploy the CA trust where needed, and add the issued certificate chain to the cache Mac’s settings. Verify trusted HTTPS and a cold and warm GET from the separate client. [Certificate workflow](tls.md#issue-or-renew-a-certificate) · [Download checks](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit)

The PKG installs `/Applications/JCDS Asset Cache.app` and `/usr/local/bin/JCDSAssetCache`. The installer receipt ID is `ch.appfruit.JCDSAssetCache` and the app bundle ID is `ch.appfruit.JCDSCacher`.

## Route client package requests

A client can use the HTTPS origin and the `/Packages/<filename>.pkg` endpoint. The cache serves GET and HEAD, including supported byte ranges, without per-client HTTP authentication. Use DNS and network access controls as described in [Security](../understand/security.md).

Existing policies continue to use their configured distribution source after you install the cache. Keep JCDS as the upstream and leave production client policies in place during the pilot. For a client workflow that can request an explicit HTTPS URL, test the same package path you verified with `curl`. Validate that workflow’s package integrity checks and what it does when the cache is unreachable. Fallback depends on the client workflow. This project has verified direct HTTPS delivery and the cache server’s Jamf installer policy. Client policy redirection remains tenant-specific and has no verified standard recipe in this repository.

## Decide when to expand the pilot

- Confirm that trusted client requests still work after a cache Mac restart and that Jamf still reports the intended profile installed.
- Confirm that an actual pilot client workflow reaches the cache. Check **Events** for the corresponding package request and source.
- Confirm that someone receives operational alerts and owns certificate renewal. Keep the approved previous PKG available and verify the client fallback before widening scope. [Monitoring checks](../operate/monitoring.md#operation-checks) · [Rollback](#upgrade-and-roll-back)

## Upgrade and roll back

1. Keep the current and previous notarized PKGs available and review the target version’s notes. Keep the test scope narrow and schedule the upgrade if active downloads would be affected.
2. Deploy the current PKG. It refreshes bundled service registration. In 0.5.33, the installer reopens the admin app in the same login session if it was open when the update began. Configuration, published cache files, and System Keychain items remain on the Mac.
3. Verify the receipt, the app version, both service states, trusted HTTPS, and a package request. Confirm that the managed profile and cache settings are still effective.

```bash
pkgutil --pkg-info ch.appfruit.JCDSAssetCache
```

If you need to roll back, deploy the approved previous PKG to the test Mac and repeat those checks. The 0.5.33 to 0.5.32 rollback and return upgrade were confirmed during pilot acceptance. Versions with an older background-service layout require the separate [legacy service procedure](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#signed-installer). [Acceptance record](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#release-acceptance-for-0533)
