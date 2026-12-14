---
title: "Issue or renew a certificate"
description: "Export a CSR and activate a trusted server certificate locally or through Jamf."
---

<a id="issue-or-renew-a-certificate"></a>

## Create a request and get it signed

1. Set **Hostname des Cachers** to the DNS name clients use. Add any other DNS names under **Erforderliche Zertifikatsnamen (SAN)**, or set both values through MDM. Apply local changes. In **Settings → TLS**, check the DNS names displayed in the CSR section and choose **CSR exportieren …**. For renewal, choose **CSR neu erzeugen** before exporting. Both operations use the gateway’s existing private key. [CSR CLI](../reference/http-cli.md#certificate-signing-request-cli)
2. Have your CA issue a TLS server certificate from that CSR with the required DNS SANs. For a private CA, install its root trust on the cache Mac before activating the certificate, and on clients before they connect. The gateway validates the managed certificate on the cache Mac even if clients already trust it. [Apple root certificate payload](https://developer.apple.com/documentation/devicemanagement/certificateroot)

### Sign the request with Jamf Pro’s built-in CA

Use the certificate signing request (CSR) exported from JCDS Asset Cache. The app keeps the matching private key on the cache Mac.

1. In Jamf Pro, go to **Settings → Global → PKI Certificates → Management Certificate Template**. Open **Built-in CA** if your version shows that tab.
2. Choose **Create Certificate from CSR** and paste the full PEM request, including its opening and closing lines.
3. Select **Web Server Certificate**. Click **Create** and save the downloaded PEM as `server.pem`. [Jamf’s CSR signing instructions](https://learn.jamf.com/r/en-US/technical-articles/Creating_a_Signing_Certificate_Using_the_Jamf_Pro_Built-in_CA)
4. In the built-in CA settings, choose **Download CA Certificate**. If the issuer is not already trusted for HTTPS, deploy the matching root separately to the cache Mac and the clients that will use it. [Jamf’s CA download instructions](https://learn.jamf.com/r/en-US/jamf-pro-documentation-current/Downloading_the_Built-in_CA_Certificate)

Before installing the certificate, check that it contains every requested DNS subject alternative name (SAN) and is valid for TLS server authentication.

```bash
openssl x509 -in server.pem -noout -text
```

If your Jamf instance rejects the app’s P-256 request or issues a certificate without the required names, use a CA that can issue a server certificate from the same CSR.

## Install the signed chain

Build a PEM chain with the server certificate first and each intermediate after it, beginning with the issuer of the server certificate. The root is a separate trust payload. If the root signed the server certificate directly, omit `intermediate.pem` from the command below.

```bash
awk '1' server.pem intermediate.pem > jcds-chain.pem
base64 < jcds-chain.pem | tr -d '\r\n' > jcds-chain.base64
```

Follow one of these installation paths with the resulting Base64 value.

- **In the app:** Paste the value into **Settings → TLS → Öffentliche Zertifikatskette** and click **Apply (Übernehmen)**.
- **Through Jamf:** Add `tlsCertificateBundlePEMBase64` as a String in the cache Mac’s existing preference payload under `ch.appfruit.JCDSAssetCache`. Keep the other preferences in that payload, then deploy the updated profile to the Mac that generated the CSR. [Profile upload paths](../reference/configuration.mdx#deploy-a-configuration-profile)

For either path, leave **SHA-256-Fingerabdruck** (`tlsCertificateSHA256`) unset for a certificate issued from this CSR. The gateway locates the matching local key.

## Test with the self-signed startup certificate

For a controlled client test, set the cache hostname under **Settings → TLS** and wait for HTTPS to serve a certificate for that DNS name. In the setup assistant, select **Use the self-signed certificate for testing (Selbstsigniertes Zertifikat für den Test verwenden)** under **DNS and TLS**.

Copy the public file `/Library/Application Support/ch.appfruit.jcds-cache/tls/jcds-cache-bootstrap.pem` from the cache Mac to the client over a trusted channel. Use that file with `curl --cacert` for the [client download checks](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit). The DNS name in the URL must match the certificate. The checkbox applies to the current certificate, and the client still verifies the connection. [curl certificate verification](https://curl.se/docs/sslcerts.html)

## Verify the active certificate

Confirm **Aktiver Hostname**, **Identität**, and **Gültig bis** in the TLS pane, then test HTTPS with the DNS name from a separate client. During a replacement the previous valid certificate can remain active, so check the displayed fingerprint or expiry against the certificate you just issued.

![TLS settings with the active certificate and CSR controls](../../../assets/settings.png)

[Client download checks](../start/getting-started.md#3-verify-a-cold-request-and-a-local-hit) · [Revoke a retired server certificate](../operate/uninstall.md#3-revoke-the-retired-server-certificate)
