# JCDS Cacher über Jamf Pro konfigurieren

Diese Referenz gilt für die native macOS-App JCDS Cacher und ihre beiden Hintergrunddienste.

## Konfigurationsprofil erstellen

1. In Jamf Pro unter **Computers → Configuration Profiles** ein Profil auf **Computer-Ebene** erstellen.
2. Unter **Application & Custom Settings → Upload → Add** als **Preference Domain** `ch.appfruit.JCDSAssetCache` eintragen. Die App selbst hat die Bundle-ID `ch.appfruit.JCDSCacher`.
3. Eine PLIST mit den gewünschten Schlüsseln als oberstem Dictionary hochladen. Jamf Pro verpackt die Werte als erzwungene Einstellungen. In einer vollständigen `.mobileconfig` stehen sie unter `com.apple.ManagedClient.preferences` → `PayloadContent` → `ch.appfruit.JCDSAssetCache` → `Forced` → `mcx_preference_settings`. [Jamf-Anleitung zum PLIST-Upload](https://learn.jamf.com/r/en-US/technical-articles/Deploying_Custom_Computer_Configuration_Profiles_Using_the_Application_and_Custom_Settings_Payload)
4. Unter **Scope** die Zielgeräte auswählen. Das mitgelieferte [Testprofil](../native/fixtures/JCDS-Cacher-Test.mobileconfig) enthält Beispielwerte und die Freigabe der Hintergrunddienste. Den Scope für die erste Prüfung auf den gewählten Test-Mac begrenzen.

Schlüsselnamen exakt übernehmen und die PLIST-Typen aus den Tabellen verwenden. Boolesche Werte werden als `<true/>` oder `<false/>` geschrieben. Listen verwenden ein `<array>` mit einem `<string>` pro Eintrag. Zeiten und Byte-Angaben sind Ganzzahlen.

Die Spalte **Standard** beschreibt den Wert ohne Profil und ohne lokale Vorgabe. **Ungesetzt** bedeutet, dass der Schlüssel weggelassen werden kann, sofern keine Einstellung für den betreffenden Betriebsmodus nötig ist. Ein erzwungener Wert hat Vorrang und wird in der App mit **Von MDM erzwungen** angezeigt. Nach einer Profilentfernung greift wieder der lokale Wert oder der Standard. Für ein zuletzt verwendetes MDM-Zertifikat gilt die unten beschriebene Ausnahme.

### Beispiel für eine Jamf-Upload-PLIST

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>gatewayHostname</key>
    <string>cache.example.org</string>
    <key>tlsSANs</key>
    <array>
        <string>cache-alias.example.org</string>
    </array>
    <key>gatewayPaused</key>
    <false/>
    <key>tsoWorkaroundEnabled</key>
    <false/>
    <key>listenAddress</key>
    <string>192.0.2.10</string>
    <key>maxConcurrentFills</key>
    <integer>10</integer>
    <key>allowedPackageNames</key>
    <array>
        <string>Example.pkg</string>
    </array>
    <key>metricsDebugMode</key>
    <false/>
</dict>
</plist>
```

Für den Einsatz den Beispiel-DNS-Namen, die Beispiel-IP und den Paketnamen ersetzen. Vor dem Upload kann `plutil -lint JCDS-Cacher.plist` die Syntax prüfen. Für einen frischen Cache werden zusätzlich die Jamf-Pro-URL und die passenden OAuth-Zugangsdaten benötigt.

## Netzwerk und Cache

| Schlüssel | PLIST-Typ | Standard | Bedeutung und gültige Werte |
| --- | --- | --- | --- |
| `listenAddress` | String | `::` | Der HTTPS-Gateway lauscht standardmässig auf allen lokalen IPv4- und IPv6-Adressen. Auch `0.0.0.0` wird vom macOS-HTTPS-Listener als Wildcard behandelt. Eine konkrete lokale IP begrenzt den Zugriff auf diese Zieladresse. |
| `listenPort` | Integer | `8443` | HTTPS-Port von `1` bis `65535`. |
| `tsoWorkaroundEnabled` | Boolean | `false` | Bei `true` deaktiviert der Helper TCP Segmentation Offload systemweit (`net.inet.tcp.tso = 0`). Bei `false` stellt er den ursprünglichen Wert wieder her, sofern er TSO im laufenden Boot selbst deaktiviert hat. Eine bereits manuell deaktivierte Einstellung bleibt erhalten. In **Einstellungen → Netzwerk** ist der aktuelle Systemwert sichtbar. |
| `gatewayHostname` | String | Ungesetzt | DNS-Name, über den Clients den Cache erreichen, etwa `cache.example.org`. Nur den DNS-Namen eintragen. Der DNS-Eintrag muss zur erreichbaren Adresse des Cache-Macs passen. Der Name wird im CSR aufgenommen und im SAN der aktiven TLS-Identität geprüft. |
| `gatewayPaused` | Boolean | `false` | Nur ein erzwungenes `true` pausiert den HTTPS-Dienst. Der Gateway nimmt keine neuen Anfragen an und gibt bestehenden Anfragen bis zu 30 Sekunden zum Abschluss. Bei `false` oder nach Entfernen des Schlüssels läuft der Dienst mit der letzten gültigen Konfiguration weiter und übernimmt eine neuere nach erfolgreicher Prüfung. |
| `cacheRoot` | String | `/Library/Application Support/ch.appfruit.JCDSCacher/Cache` | Absoluter Pfad mit mindestens zwei Pfadkomponenten. Beim Wechsel kopiert der Helper veröffentlichte Pakete und deren Index ins Ziel und aktiviert es danach. Das bisherige Verzeichnis bleibt für die Rückkehr verfügbar. |
| `minimumFreeBytes` | Integer | `30000000000` (30 GB) | Freier Speicher, den der Cache für das Volume reserviert. Werte ab `0`, in Bytes. |
| `maximumCacheBytes` | Integer | Ungesetzt | Cache-Quota in Bytes. Positive Werte setzen eine Obergrenze. Ohne Schlüssel gilt die Speicherreserve. |
| `maxConcurrentFills` | Integer | `10` | `1` bis `256` gleichzeitige Downloads verschiedener Pakete von JCDS. Weitere Abrufe desselben Pakets können einen laufenden Download teilen. |
| `fillQueueTimeoutSeconds` | Integer | `30` | `1` bis `300` Sekunden Wartezeit pro Anfrage auf einen freien Download-Platz. |
| `fillQueueMaxLength` | Integer | `0` | Maximale Anzahl wartender Pakete. Positive Werte begrenzen die Warteschlange. `0` lässt die Länge offen und die Wartezeit pro Anfrage gilt weiterhin. |
| `allowedPackageNames` | Array von Strings | Ungesetzt, alle gültigen Paketnamen | Optionale MDM-Vorgabe für bestehende Profile. Bei gesetztem Schlüssel `1` bis `1024` exakte Dateinamen aus dem Jamf-Katalog, inklusive `.pkg`. Ohne Profilwert gilt der gesamte konfigurierte Katalog. |

### TSO-Fix bei langsamen Downloads

Bei TCP Segmentation Offload (TSO) übergibt macOS grössere TCP-Datenblöcke an den Netzwerkadapter. Der Adapter teilt sie für die Übertragung in einzelne TCP-Segmente auf. Das entlastet die CPU. Wenn die Segmentierung im Zusammenspiel mit macOS und dem Adapter gestört ist, können Segmente verspätet eintreffen oder müssen erneut gesendet werden. Dann kann TCP den Durchsatz stark reduzieren. Bei deaktiviertem TSO segmentiert macOS die Daten in Software. Das kann den Durchsatz in dieser Situation wiederherstellen und erhöht unter Last möglicherweise die CPU-Auslastung. [Softron-Bericht zu TSO](https://softron.zendesk.com/hc/en-us/articles/24168299853212-macOS-Sequoia-15-6-and-Tahoe-Network-Performance-Degradation-Workarounds)

Im Ethernet-Test auf einem Test-Mac stieg der direkte Durchsatz des JCDS Cachers für denselben 512-KiB-Download nach dem Abschalten von TSO von rund 34–35 kB/s auf 25–30 MB/s. Im separaten Test mit `NWListener` fielen die gemessenen TCP-Wiederholungen danach auf null.

Lokal unter **Einstellungen → Netzwerk → TSO-Fix aktivieren** einschalten und **Übernehmen** wählen. Für Jamf Pro denselben Schalter in der oben beschriebenen Preference Domain als Boolean erzwingen.

```xml
<key>tsoWorkaroundEnabled</key>
<true/>
```

Der Helper wendet die Einstellung systemweit an und berücksichtigt sie auch nach einem Neustart. Bei erzwungenem `false` ist der Fix ausgeschaltet. Wird der Profilwert entfernt, greift die lokale Einstellung oder der Standard `false`. Unter **TSO in macOS** zeigt die App den tatsächlichen Systemwert.


## Jamf Pro und Upstream

| Schlüssel | PLIST-Typ | Standard | Bedeutung und gültige Werte |
| --- | --- | --- | --- |
| `jamfBaseURL` | String | Ungesetzt | HTTPS-Basisadresse des Tenants, etwa `https://tenant.example.org`. Verwendet Port `443` und einen leeren Pfad oder `/`. |
| `jamfClientID` | String | Ungesetzt | OAuth-Client-ID des Jamf-Pro-API-Clients, bis 512 UTF-8-Bytes. |
| `jamfClientSecret` | String | Ungesetzt | OAuth-Client-Secret, `1` bis `16384` UTF-8-Bytes. Der Helper verwendet das erzwungene Secret vorrangig. Ohne Profilwert verwendet er das zur Client-ID gehörende Secret aus dem Systemschlüsselbund. |
| `jamfTokenPath` | String | `/api/v1/oauth/token` | OAuth-Tokenpfad. Unterstützt auch `/api/oauth/token`. |
| `allowedDownloadHosts` | Array von Strings | Die fünf Hosts unten | `1` bis `256` exakte DNS-Hostnamen für JCDS-Download-URLs. Nur Hostnamen eintragen. Download-URLs müssen über HTTPS auf Port `443` zu einer freigegebenen öffentlichen Adresse führen. |
| `upstreamRetryAttempts` | Integer | `5` | `0` bis `12` zusätzliche Versuche bei einer Zeitüberschreitung während der Jamf-Paketauflösung. `0` bedeutet einen Versuch. |

Vorkonfigurierte Download-Hosts

- `d3vkdkwvc3vitl.cloudfront.net`
- `d1590uekmzbnci.cloudfront.net`
- `d2zt4v5bo59xg8.cloudfront.net`
- `d3zqyxnkgrm1p.cloudfront.net`
- `d1keoc0lihzxgs.cloudfront.net`

Der API-Client benötigt die Berechtigung **Read Jamf Cloud Distribution Service Files**. Mit **Einstellungen → Jamf → Authentifizierung testen** lässt sich der OAuth-Zugang prüfen. Verwahre PLIST-Dateien und Profile mit echten Secrets zugriffsgeschützt ausserhalb des Repos.

## TLS-Zertifikat

| Schlüssel | PLIST-Typ | Standard | Bedeutung und gültige Werte |
| --- | --- | --- | --- |
| `tlsSANs` | Array von Strings | Ungesetzt | Zusätzliche DNS-Namen, die das Zertifikat als Subject Alternative Names (SAN) enthalten muss. Zusammen mit `gatewayHostname` sind bis zu 100 unterschiedliche DNS-Namen möglich. |
| `tlsCertificateSHA256` | String | Ungesetzt | SHA-256-Fingerabdruck des Serverzertifikats als 64 Hex-Zeichen. Wählt eine vorhandene Identität mit zugänglichem ECDSA-P-256-Schlüssel im Systemschlüsselbund. |
| `tlsCertificateBundlePEMBase64` | String | Ungesetzt | Einzeiliges Base64 des vollständigen PEM-Bundles. Erster PEM-Block ist das Serverzertifikat, gefolgt von bis zu sieben Zwischenzertifikaten in Ausstellerreihenfolge. Bei direkter Ausstellung durch die Root-CA enthält das Bundle nur das Serverzertifikat. |

### Ein Zertifikat aus dem CSR verteilen

1. Auf dem Cache-Mac `gatewayHostname` setzen und unter **Einstellungen → TLS → Zertifikatsstatus** den CSR exportieren. Die CA stellt das Zertifikat für diesen CSR mit den benötigten DNS-SANs aus. Der erzeugte private Schlüssel bleibt im Systemschlüsselbund dieses Macs.
2. Das Serverzertifikat im PEM-Format zuerst in die Datei schreiben, dann die Zwischenzertifikate in Richtung Root-CA anhängen. **Die Root-CA erhält ein eigenes Certificates-Payload** für den Cache-Mac und die zugreifenden Clients, sofern sie dort noch nicht als vertrauenswürdig installiert ist. [Apple-Dokumentation zu Zertifikatsprofilen](https://support.apple.com/guide/deployment/dep91d2eb26/web)
3. Das PEM-Bundle als Base64-String in `tlsCertificateBundlePEMBase64` verteilen. Für die automatische Zuordnung zum CSR-Schlüssel nur den Bundle-Schlüssel für die Identität setzen. Die App leitet den Fingerabdruck aus dem ersten Zertifikat ab.
4. Den Scope auf den Mac begrenzen, dessen CSR signiert wurde. In **Einstellungen → TLS** auf **Von MDM bereitgestellt** und **HTTPS aktiv** prüfen. Die MDM-Abnahme wurde mit einem direkt von der Root-CA ausgestellten Serverzertifikat bestätigt.

Die folgenden Befehle erzeugen die Upload-PLIST. Den auskommentierten Befehl für jedes vorhandene Zwischenzertifikat in Ausstellerreihenfolge ausführen.

```bash
cp server.pem jcds-chain.pem
# cat intermediate.pem >> jcds-chain.pem
plutil -create xml1 JCDS-Cacher-TLS.plist
plutil -insert tlsCertificateBundlePEMBase64 -string \
  "$(base64 < jcds-chain.pem | tr -d '\r\n')" JCDS-Cacher-TLS.plist
plutil -lint JCDS-Cacher-TLS.plist
```

Ohne bereitgestellte Identität erzeugt der Gateway ein selbstsigniertes Startzertifikat. Ab 0.5.20 verwenden neu erzeugte CSRs und Startzertifikate `gatewayHostname` als Common Name, wenn der Name höchstens 64 ASCII-Zeichen umfasst. Längere Namen stehen vollständig im SAN, mit `JCDS Cache` als Common Name. Für TLS zählt der DNS-Name im SAN. Wird ein verwaltetes Zertifikat entfernt und steht keine lokale Identität bereit, kann der Gateway das zuletzt aktive MDM-Zertifikat bis zu seinem Ablauf weiterverwenden.

Ändern sich Hostname oder SANs, erzeugt der Gateway einen CSR mit den gewünschten DNS-Namen und demselben privaten Schlüssel. Lokale IP-Adressen bleiben Teil des selbstsignierten Startzertifikats. Fehlen Namen im bereitgestellten Zertifikat, zeigt die App **Wartet auf passendes Zertifikat** und nennt die fehlenden SANs. Das zuletzt bestätigte Zertifikat bleibt bis zum Wechsel oder bis zu seinem Ablauf in Betrieb. Bei einem Prüfungsfehler das PEM-Format, die Reihenfolge und das Vertrauen in die Root-CA prüfen. Der Gateway prüft bereitgestellte Identitäten erneut, etwa wenn die Root-CA später eintrifft.

### CSR per CLI

Der Installer legt die signierte CLI unter `/usr/local/bin/JCDSAssetCache` ab. Beide Befehle verwenden den laufenden Gateway und funktionieren auch während der MDM-Pause.

```bash
/usr/local/bin/JCDSAssetCache csr export --output /tmp/jcds-cache.csr
sudo /usr/local/bin/JCDSAssetCache csr regenerate --output /tmp/jcds-cache-new.csr
```

Ohne `--output` schreibt die CLI den PEM-CSR auf die Standardausgabe. Für die Neugenerierung sind Administratorrechte nötig. Ein vorhandenes Ausgabefile bleibt erhalten. Der private Schlüssel bleibt im Systemschlüsselbund.

### Gateway per MDM pausieren

`gatewayPaused = true` schliesst den Listener einschliesslich `/health`, `/ready` und `/metrics`. Der Gateway lässt laufenden Anfragen bis zu 30 Sekunden zum Abschluss. Die App zeigt den Status unter **Dienste** und **Einstellungen → TLS**. Der lokale Zugriff auf CSR und Messwertverlauf bleibt verfügbar. `false` oder das Entfernen des Schlüssels hebt die Pause auf.

## Metriken und Protokollierung

| Schlüssel | PLIST-Typ | Standard | Bedeutung und gültige Werte |
| --- | --- | --- | --- |
| `metricsRetentionDays` | Integer | `30` | `1` bis `365` Tage für persistente Messwerte und Events in der App. |
| `metricsDebugMode` | Boolean | `false` | Bei `true` enthalten neue Events die vollständige Client-IP. Sie ist bei aktivem Debug-Modus in den Eventdetails und im macOS Unified Log sichtbar. |
| `metricsPackageInventory` | String | `summary` | `none` und `summary` liefern in der nativen App aggregierte Betriebs- und Inventardaten. `full` ergänzt Paketnamen, Grösse und letzten Zugriff für indexierte Pakete im Cache. Der Modus gilt für die HTTP-Metriken und den Webhook. |
| `metricsPackageInventoryMaxItems` | Integer | `5000` | `1` bis `5000` Einträge im Modus `full`. Wenn die Liste gekürzt wird, liefert der Bericht Gesamtzahl, Anzahl übermittelter Einträge und ein Kennzeichen für die Kürzung. |
| `metricsSnapshotIntervalSeconds` | Integer | `60` | `10` bis `86400` Sekunden zwischen Berichten. Gilt für den Metrikendpunkt und den Webhook. |
| `logDetailMode` | String | `minimal` | `minimal` schreibt einen kompakten Bereitschaftsstatus in die lokalen Diagnosedateien. `detailed` ergänzt aggregierte Laufzeitwerte. |
| `logRetentionDays` | Integer | `14` | `1` bis `3650` Tage für die lokalen Diagnosedateien. Das macOS Unified Log verwendet seine eigene Aufbewahrung. |

Clients mit Zugriff auf den Metrikendpunkt können den Bericht einschliesslich der Paketnamen im Modus `full` lesen. Paket-Events erscheinen im Unified-Log-Subsystem `ch.appfruit.jcds-cache.events`. Start- und Aktivierungsfehler erscheinen unter `ch.appfruit.jcds-cache.platform`.

## Webhook

| Schlüssel | PLIST-Typ | Standard | Bedeutung und gültige Werte |
| --- | --- | --- | --- |
| `metricsWebhookEnabled` | Boolean | `false` | Aktiviert den periodischen HTTPS-Versand bei gültiger Empfängerkonfiguration. |
| `metricsWebhookURL` | String | Ungesetzt | Vollständige HTTPS-Empfänger-URL, maximal 16 384 UTF-8-Bytes. Ein Query-String für signierte Trigger-URLs ist möglich. Benutzername, Passwort und Fragment im URL-Aufbau weglassen. Der Empfänger muss in der Hostliste stehen. |
| `metricsWebhookAllowedHosts` | Array von Strings | Ungesetzt, keine freigegebenen Empfänger | Exakte Empfänger-Hostnamen oder IP-Adressen. Nur die Hosts eintragen. |
| `metricsWebhookAllowPrivateIPs` | Boolean | `false` | Bei `true` dürfen freigegebene Empfänger auch auf private Adressen auflösen. |
| `metricsWebhookAuthMode` | String | `none` | `none` für Empfänger ohne zusätzliche Request-Signatur, etwa einen signierten Power-Automate-Trigger. `hmac` ergänzt eine HMAC-SHA256-Signatur. |
| `metricsWebhookHMACSecretFile` | String | Ungesetzt | Absoluter Pfad zur Schlüsseldatei auf dem Cache-Mac. Für `hmac` eine reguläre, root-eigene Datei mit mindestens 32 Byte nach Entfernen des Rand-Whitespace verwenden. Modus `0600` oder `0640` mit der effektiven Gruppe des Gateways. |
| `metricsWebhookTimeoutSeconds` | Integer | `10` | Zeitlimit von `1` bis `300` Sekunden pro Zustellversuch. |
| `metricsWebhookMaxAttempts` | Integer | `3` | `1` bis `5` Versuche pro Bericht, inklusive Erstversuch. |

Zum Aktivieren `metricsWebhookEnabled`, die Empfänger-URL und ihre Hostfreigabe setzen. Für `hmac` zusätzlich die Schlüsseldatei bereitstellen. Signierte Trigger-URLs wie Zugangsdaten behandeln. Der Webhook versendet dieselben JSON-Daten wie der Metrikendpunkt. Der nächste Bericht weist unter `reporter` den vorherigen Zustellstatus und aufeinanderfolgende Fehler aus. Einzelheiten zur Signatur stehen im [Webhook-Vertrag](webhook-monitoring.md#authentication-and-retries).

## Feste Pfade und Hintergrunddienste

| Fester Wert | Einstellung |
| --- | --- |
| `/health` | Health-Endpunkt (`healthPath`) |
| `/ready` | Readiness-Endpunkt (`readyPath`) |
| `/metrics` und `/health/metrics` | Metrikendpunkt und kompatibler Alias (`metricsPath`) |
| `json` | Metrikformat (`metricsFormat`) |
| `/Library/Application Support/ch.appfruit.jcds-cache.platform/cache-fill.sock` | Interner Helper-Socket (`helperSocketPath`) |

In einem vollständigen MDM-Profil lassen sich die beiden mitgelieferten Hintergrunddienste über das macOS-Payload `com.apple.servicemanagement` freigeben. Unter `Rules` je einen Eintrag mit `RuleType = Label` und dem passenden `RuleValue` anlegen.

- `ch.appfruit.jcds-cache.platform.gateway`
- `ch.appfruit.jcds-cache.platform.helper`

Das [Testprofil](../native/fixtures/JCDS-Cacher-Test.mobileconfig) zeigt beide Rules und die erzwungenen Einstellungen in einer vollständigen `.mobileconfig`.
