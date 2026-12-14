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
2. Open **Services (Dienste)**. If macOS requests approval, allow **JCDS Asset Cache Services** under **System Settings → General → Login Items & Extensions**. The HTTPS listener may still be unconfigured at this stage. [Check background services](../operate/cache.md#check-background-services)
3. In **Settings (Einstellungen) → Jamf**, enter the tenant’s HTTPS origin in **Jamf-Pro-URL**, for example `https://tenant.example.org`, and enter the **Client-ID**. Click **Apply (Übernehmen)**. In the **Client-Secret** row, click **Hinterlegen …**, enter the secret and click **Im Schlüsselbund speichern**. Authorize the change when prompted.
4. Click **Test authentication (Authentifizierung testen)**. **Jamf Pro hat die Zugangsdaten akzeptiert** confirms that the saved credentials obtained an OAuth token. Step 3 below verifies catalog access and package delivery.
5. Under **Settings → TLS**, enter the DNS name in **Hostname des Cachers** and apply it. Export the CSR, get it signed, and activate the returned certificate on this cache Mac. [Issue and install the certificate](../deploy/tls.md#issue-or-renew-a-certificate)

### Use the setup assistant

On first launch, the setup assistant opens at the first incomplete step once the app confirms that there is no existing cache configuration. While the service status is unknown, you can open the assistant from **Help**. It links to instructions for connecting Jamf Pro, activating a signed TLS certificate, configuring package distribution, and testing from a client. Use **Later (Später)** to defer it, and reopen it from **Overview (Übersicht)** or **Help → Einrichtungsassistent öffnen**.

When MDM has already configured the cache and it is ready, **Overview** offers **Open client test (Client-Test öffnen)**. Profile-managed values are shown with their current status. If a profile or background-service approval is still pending, use the linked deployment instructions and check again after the Mac receives the profile. A gateway paused by MDM shows its pause status in the client-test step. [Deploy the cache server with Jamf Pro](../deploy/jamf.md#deploy-the-cache-server)

The setup assistant can check the Jamf distribution-point records with the same read-only permissions as **Settings → Jamf**. You can also confirm the distribution point, network segment, and cloud failover yourself in Jamf Pro. The assistant asks you to confirm the HTTPS and package-source checks from a separate client. For a controlled test before a CA issues the server certificate, you can [use the self-signed startup certificate](../deploy/tls.md#test-with-the-self-signed-startup-certificate). [Inspect distribution points in the app](../deploy/jamf.md#inspect-distribution-points-in-the-app)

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
