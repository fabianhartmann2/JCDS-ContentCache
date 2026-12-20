---
title: "Verify your first cache hit"
description: "Install JCDS Asset Cache, configure Jamf and TLS, and verify your first local cache hit."
---

Set up one test cache Mac, then download the same Jamf Cloud Distribution Service (JCDS) package twice from a separate client. This proves that the cache can retrieve a package and serve it locally before you change any client policies.

## Before you begin

- Use an Apple Silicon Mac running macOS 26 or later. You need local administrator rights for installation and local settings. For a managed installation, you need rights to scope policies and configuration profiles in Jamf Pro.
- Download the signed, notarized **JCDS Asset Cache** test PKG from **Assets** under [GitHub Releases](https://github.com/fabianhartmann2/JCDS-ContentCache/releases), get an approved copy from your administrator, or [build with Developer ID signing](https://github.com/fabianhartmann2/JCDS-ContentCache/blob/main/native/README.md#signed-installer).
- Create a DNS record for the cache Mac. Allow your test client to reach TCP port 8443 and the cache Mac to reach Jamf Pro and the permitted JCDS hosts over HTTPS. Arrange for your CA to issue a server certificate and for the cache Mac and test client to trust its root. [Network requirements](../understand/security.md#network-and-firewall)
- Choose a small, approved package present in JCDS and absent from this cache. Use the exact case-sensitive JCDS filename, including `.pkg`. The package display name in Jamf Pro may differ. On the cache volume, allow the package size in addition to the default 30 GB free-space reserve. [Supported filenames](../reference/http-cli.md#package-requests)

## 1. Create the Jamf Pro API client

In **Settings → System → API roles and clients**, create a dedicated role with **Read Jamf Cloud Distribution Service Files**. Create an enabled API client with that role and generate its secret. Store the client ID and secret in your approved credential manager. [Create an API client](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Creating_an_API_Client) · [Generate a client secret](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Generating_a_Client_Secret)

The cache requires the JCDS v1 list and download-URL endpoints. Jamf marks these endpoints deprecated. Verify a cold cache request against your tenant before rollout, since successful OAuth alone does not establish catalog compatibility. [Compatibility details](../understand/security.md#jamf-pro-and-jcds)

## 2. Install and configure the cache Mac

These steps use the app to configure a single Mac. For a Jamf-deployed cache Mac, follow the managed procedure and return here to verify the downloads. [Managed pilot](../deploy/jamf.md#deploy-the-cache-server)

1. Open the PKG in Installer and authorize installation. Open **JCDS Asset Cache** from Applications.
2. If the setup assistant opens, [follow its checks](#use-the-setup-assistant). If macOS requests approval, allow **JCDS Asset Cache Services** under **System Settings → General → Login Items & Extensions**. Use **Services (Dienste)** to see the background approvals and HTTPS status. Continue with the following settings if you configure the cache through **Settings**. [Check background services](../operate/cache.md#check-background-services)
3. In **Settings (Einstellungen) → Jamf**, enter the tenant’s HTTPS origin in **Jamf-Pro-URL**, for example `https://tenant.example.org`, and enter the **Client-ID**. Click **Apply (Übernehmen)**. In the **Client-Secret** row, click **Hinterlegen …**, enter the secret and click **Im Schlüsselbund speichern**. Authorize the change when prompted.
4. Click **Test authentication (Authentifizierung testen)**. **Jamf Pro hat die Zugangsdaten akzeptiert** confirms that the saved credentials obtained an OAuth token. Step 3 below verifies catalog access and package delivery.
5. Under **Settings → TLS**, enter the DNS name in **Hostname des Cachers** and apply it. Export the CSR, get it signed, and activate the returned certificate on this cache Mac. [Issue and install the certificate](../deploy/tls.md#issue-or-renew-a-certificate)

### Use the setup assistant

The assistant opens at the first incomplete step when it confirms that the cache is unconfigured. An existing configuration keeps the automatic assistant from opening. Choose **Later (Später)** to close it and resume from the setup action in **Overview (Übersicht)** when available.

When the assistant opens Settings or Services, use **Back to Setup (Zurück zur Einrichtung)** to return to the same step. Open the assistant on demand from **Help → Open Setup Assistant (Hilfe → Einrichtungsassistent öffnen)**. The same menu links to this documentation and the troubleshooting guide.

![Setup assistant showing the five steps and the Jamf Pro credentials check](../../../assets/setup-assistant.png)

1. **Background services (Hintergrunddienste).** Confirm the gateway and helper are reachable. Use **Services (Dienste)** to check approvals if macOS is waiting for one.
2. **Jamf Pro.** Open Jamf settings, save the tenant URL and credentials, then run **Test authentication (Authentifizierung testen)**.
3. **DNS and TLS (DNS und TLS).** Open TLS settings, set the cache hostname, export the CSR, and activate a signed certificate. For a controlled client test, you can explicitly select **Use the self-signed certificate for testing (Selbstsigniertes Zertifikat für den Test verwenden)**. The client must trust the certificate it sees. [Issue a server certificate or test with the startup certificate](../deploy/tls.md#issue-or-renew-a-certificate)
4. **Package distribution (Paketverteilung).** Check the HTTPS File Share Distribution Point, assigned network segments, and cloud failover. The assistant uses the same read-only Jamf permissions as the app’s distribution-point check. You can confirm the configuration in Jamf Pro if you do the check manually. [Inspect distribution points in the app](../deploy/jamf.md#inspect-distribution-points-in-the-app)
5. **Client test (Client-Test).** From a separate client, run the two downloads below. After verifying TLS trust and the JCDS and local package sources, select both checkboxes and click **Confirm client test (Client-Test bestätigen)**.

Profile-managed settings retain their MDM values throughout setup. A configured, ready cache can offer **Open client test (Client-Test öffnen)** in **Overview**. If MDM paused the gateway, the assistant shows the pause and waits for HTTPS to resume before you can confirm delivery. [Deploy the cache server with Jamf Pro](../deploy/jamf.md#deploy-the-cache-server)

## 3. Verify a cold request and a local hit

Run these commands from a separate client. Replace the hostname, port if customized, and package name. Use the hostname covered by the active certificate. Encode spaces in the filename as `%20`, for example `Example%20Tools.pkg`. If `curl` needs an explicit trust file, add `--cacert /path/to/root-ca.pem` to all three calls.

```bash
cache_url='https://cache.example.org:8443'
package_url="$cache_url/Packages/Example.pkg"

curl --fail --silent --show-error --connect-timeout 5 "$cache_url/ready" &&
  curl --fail --silent --show-error --connect-timeout 5 --dump-header - --output /dev/null "$package_url" &&
  curl --fail --silent --show-error --connect-timeout 5 --dump-header - --output /dev/null "$package_url"
```

Expected results:

1. Readiness returns HTTP 200 and JSON with `"ready": true`.
2. The first full GET returns HTTP 200 with `X-Package-Source: JCDS` when there is no cached copy or active fill. The header identifies the source. A successful transfer means `curl` also exits successfully after receiving the full body.
3. The second full GET returns HTTP 200 with `X-Package-Source: LOCAL`. In **Overview (Übersicht)**, check the request and source counters. In **Measurements (Messwerte) → Packages (Pakete)**, check the cached package entry.

If the first GET reports `LOCAL` or `INFLIGHT`, choose another untouched package to verify a cold fill. A cold HEAD request does not start a fill. For DNS, trust, or HTTP failures, use the checks in the troubleshooting guide. [Troubleshooting](../operate/troubleshooting.md#isolate-a-client-connection-problem)

## 4. Move to a managed pilot

In Jamf Pro, add the cache as an HTTPS distribution point, set the cloud distribution point as its failover, and assign the local distribution point to a pilot network segment. Verify delivery through a package policy before expanding the segment. [Configure Jamf Pro client routing](../deploy/jamf.md#route-client-package-requests) · [Check distribution points in the app](../deploy/jamf.md#inspect-distribution-points-in-the-app)
