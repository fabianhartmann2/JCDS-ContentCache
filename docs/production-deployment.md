# Deploy JCDS Cacher

## Install through Jamf Pro

1. Select an Apple Silicon Mac running macOS 26 or newer and give it a DNS name that the clients can resolve. The gateway listens on TCP port 8443 by default.
2. In Jamf Pro, scope a computer-level profile to that cache Mac. Approve the gateway and helper through the Service Management payload. Use the managed preference domain `ch.appfruit.JCDSAssetCache`. Configure the Jamf Pro URL, client ID and secret and set `gatewayHostname` to the DNS name. Alternatively, enter the Jamf details in the app and save the secret to the System Keychain. [Configuration profiles and keys](jamf-mdm-configuration.md)
3. Distribute the signed and notarised JCDS Asset Cache PKG through Jamf. The installer places the app at `/Applications/JCDS Asset Cache.app` and the CSR CLI at `/usr/local/bin/JCDSAssetCache`. The installer receipt ID is `ch.appfruit.JCDSAssetCache`. The app bundle ID is `ch.appfruit.JCDSCacher`.
4. For the production TLS identity, export a CSR from the destination Mac and have it signed. Deploy that Mac’s leaf and intermediate certificates in issuer order through `tlsCertificateBundlePEMBase64`. Deploy the root CA separately as a trust payload wherever it is needed. Check the TLS status in the app before directing clients to the cache. [Certificate rollout and CLI](jamf-mdm-configuration.md#tls-zertifikat)
5. Use **Dienste** to check the gateway and helper. If macOS requires interactive approval, allow **JCDS Asset Cache Services** in Login Items & Extensions or apply the Service Management rules from the profile.

## Verify from a client

Use the configured DNS name and an existing test package. The following commands assume the client already trusts the issuing CA. Replace both example values with your deployment values.

```bash
curl --fail --show-error 'https://cache.example.org:8443/ready'
curl --fail --show-error --dump-header - --output /dev/null \
  'https://cache.example.org:8443/Packages/Example.pkg'
```

Run the package request twice against a test package that is initially absent. Inspect `X-Package-Source` to verify the first fill and the subsequent cache hit. Both `/Packages/` and `/packages/` work. The service supports `HEAD` and byte ranges.

The cache stores verified packages under `/Library/Application Support/ch.appfruit.JCDSCacher/Cache` by default. It reserves 30 GB of free space by default. Cache data is rebuildable from JCDS. Changing the cache location copies published packages and the index to the new location before activation. The previous directory remains available for recovery. The app can show cache folder permission errors and offer an administrator-authorised repair.

## Update, roll back and expand the rollout

The installer replaces the registered background services when updating the app. If the app was open, 0.5.33 reopens it in the same login session after registration. Settings, cached packages and System Keychain items persist through an upgrade.

Keep the previous notarised package available. On the pilot Mac, deploy the previous package if you need to roll back. Verify trusted HTTPS, package delivery, preserved settings and cache, and the installed version before deploying the current version again. For a rollback to a much older release with a different service layout, see the [developer guide](../native/README.md#signed-installer).

Start with a limited Jamf scope. Before expanding it, verify successful package requests after restart, monitoring delivery and usable storage. Record who responds to alerts and renews the server certificate. As of the 0.5.33 acceptance record, staged production rollout is still pending. [Release acceptance](../native/README.md#release-acceptance-for-0533) · [Monitoring](webhook-monitoring.md)
