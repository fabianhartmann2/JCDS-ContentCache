# Native Swift Architektur- und Entscheidungsdokument

Status: Architekturentscheidungen erfasst  
Branch: codex/native-swift-architecture  
Ausgangsbasis: codex/m1-streaming-cache  
Stand: 2026-12-07

## Zweck

Dieses Dokument überführt die getroffenen Entscheidungen für eine native macOS-Produktionsversion des JCDS Content Cache in überprüfbare Architekturvorgaben.

Die native Version ersetzt Docker durch signierte Swift-Binaries, behält aber das bewährte Streaming-Verhalten bei:

- Der erste Client startet genau einen Upstream-Fill.
- Weitere Clients klinken sich in denselben laufenden Fill ein.
- Der Helper schreibt in eine wachsende .part-Datei.
- Der Gateway liest diese Datei unabhängig für weitere Clients.
- Nach vollständiger Validierung erfolgt ein atomisches Rename in den lokalen Cache.
- HEAD- und Range-Anfragen warten bei Bedarf auf die finale Datei.

## Zielarchitektur

~~~text
Sandboxed SwiftUI Admin App
        │
        └── authentifiziertes XPC
                │
                ├── JCDSCacheGateway (LaunchDaemon, root)
                │       ├── HTTPS :8443
                │       └── lokale Cache-Auslieferung
                │
                └── JCDSCacheHelper (LaunchDaemon, root)
                        ├── Jamf OAuth/JCDS Upstream
                        ├── Fill-Koordination
                        ├── Cleanup und Retention
                        └── HTTP/1.1 über Unix Domain Socket
~~~

Gateway und Helper verwenden gemeinsame Dateien. Über den internen HTTP/1.1-Socket laufen ausschließlich Steuerung und Status; Paketdaten werden nicht unnötig über den Socket kopiert.

## Prozess- und Sicherheitsmodell

- Die SwiftUI-App ist sandboxed.
- Gateway und Helper laufen als root-LaunchDaemons.
- Es wird kein dedizierter macOS-Service-User angelegt.
- Die Gruppe jcds-cache entfällt.
- XPC akzeptiert nur die signierte App beziehungsweise das signierte CLI mit passender Team-ID.
- Schreibende XPC-Aktionen benötigen zusätzlich eine macOS-Administratorautorisierung.
- Keine Shell-Aufrufe, keine beliebigen Prozessstarts und keine externe Verwaltungs-API.
- Der Gateway- und Helper-Code wird separat signiert, notarisiert und als PKG verteilt.
- Die System-Keychain wird nach Least Privilege verwendet:
  - Helper: Jamf-API-Secret
  - Gateway: TLS-Identität und privater TLS-Schlüssel
  - UI: keine Secret-Werte und kein Private-Key-Export

### Pfade und Rechte

~~~text
/Library/Preferences/
└── ch.appfruit.JCDSAssetCache.plist

/Library/Application Support/ch.appfruit.jcds-cache/
├── run/helper.sock
├── packages/
├── temp/
├── logs/
├── state/cache.sqlite
└── tls/jcds-cache.csr
~~~

Die Dienstdateien sind root-owned. Der Unix-Socket wird im Application-Support-Verzeichnis mit restriktiven Rechten und zusätzlicher Peer-Prüfung angelegt.

## Konfiguration

Application-/Preferences-ID:

~~~text
ch.appfruit.JCDSAssetCache
~~~

Lokale Einstellungen werden über die macOS-Preferences-Mechanik in der systemweiten Domain verwaltet. Die UI schreibt nicht direkt nach /Library/Preferences, sondern verwendet XPC; der Dienst führt die privilegierte Preferences-Änderung aus.

Effektive Priorität:

~~~text
MDM-Wert
    >
lokaler UserDefaults-/CFPreferences-Wert
    >
letzte gültige Konfiguration
    >
integrierter Standardwert
~~~

Regeln:

- Jeder in MDM gesetzte Wert ist erzwungen.
- Ein erzwungener Wert ist in der UI gesperrt und als „Von MDM erzwungen“ markiert.
- Ist ein Schlüssel nicht im MDM-Profil enthalten, greift die lokale Einstellung.
- Wird ein MDM-Wert entfernt, wird die lokale Einstellung wieder wirksam.
- Ist die neue effektive Konfiguration ungültig, bleibt die letzte gültige Konfiguration aktiv.
- Änderungen werden als atomare Transaktion auf Gateway und Helper angewendet.
- Bei einem Fehler bleiben beide Prozesse auf der letzten gültigen Konfiguration.
- Bei mehrfach gesetzten MDM-Schlüsseln soll der zuletzt installierte Profilwert gewinnen. Dieses Verhalten wird als verpflichtender Jamf-Abnahmetest mit zwei überlappenden Profilen geprüft.
- Es wird keine eigene Profilrevision als Prioritätsmechanismus verwendet.

## MDM-Profilvorlage

Ein gemeinsames Profil dient als Vorlage. Daraus können getrennte Profile für Service, Credentials, TLS und Monitoring abgeleitet werden. Das Basisprofil enthält den Secret-Schlüssel nur als Platzhalter.

Beispielhafte Managed-Preference-Schlüssel:

| Bereich | Schlüssel | Beispiel |
|---|---|---|
| Netzwerk | listenPort | 8443 |
| Netzwerk | listenAddress | 0.0.0.0 |
| Speicher | cacheRoot | /Library/Application Support/ch.appfruit.jcds-cache |
| IPC | helperSocketPath | .../run/helper.sock |
| Fills | maxConcurrentFills | 8 |
| Queue | fillQueueTimeoutSeconds | 30 |
| Queue | fillQueueMaxLength | 0 = keine konfigurierbare Queue-Obergrenze |
| Upstream | upstreamRetryAttempts | 3 |
| Logging | logDetailMode | minimal oder detailed |
| Logging | logRetentionDays | MDM-konfigurierbar |
| Monitoring | healthPath | /health |
| Monitoring | readyPath | /ready |
| Monitoring | metricsPath | /metrics |
| Monitoring | metricsFormat | json |
| TLS | tlsSANs | MDM-konfigurierbare Array-Werte |
| TLS | tlsCertificateBundlePEMBase64 | Base64-kodiertes PEM-Bundle |
| Credentials | jamfBaseURL | Jamf-URL |
| Credentials | jamfClientID | Client-ID |
| Credentials | jamfClientSecret | Platzhalter im Template |

## Credentials

Credential-Priorität:

~~~text
MDM-Secret
    >
System-Keychain-Secret
    >
kein Upstream-Zugriff
~~~

- Das MDM-Secret wird direkt aus Managed Preferences gelesen.
- Es wird nicht automatisch in die Keychain kopiert.
- Wird das MDM-Profil entfernt, fällt der Helper auf das vorhandene Keychain-Secret zurück.
- Secrets werden niemals angezeigt oder geloggt.
- Ein echtes Secret darf nicht in Git oder in der allgemeinen Profilvorlage gespeichert werden.

## TLS, CSR und PKI

- Schlüsselalgorithmus: ECDSA P-256.
- Privater Schlüssel: lokal generiert, System-Keychain, nicht exportierbar.
- TLS-Identität ist vor der Benutzeranmeldung verfügbar.
- CSR wird manuell erzeugt, zur PKI übertragen und danach signiert zurückgeliefert.
- Die CSR liegt als Datei unter:

~~~text
/Library/Application Support/ch.appfruit.jcds-cache/tls/jcds-cache.csr
~~~

- CSR-Metadaten werden im Unified Log protokolliert: Pfad, SANs, Algorithmus, Public-Key-Fingerprint, CSR-Fingerprint und Zeitstempel.
- Der vollständige CSR-Inhalt wird nicht in den Logstream geschrieben.
- Das Zertifikat wird als ein Base64-kodiertes PEM-Bundle konfiguriert.
- Reihenfolge im Bundle: Leaf-Zertifikat, danach Intermediate-Zertifikate.
- Root-CA bleibt ein separates MDM-Trust-Payload.
- Das Zertifikat wird gegen den lokalen Public Key geprüft.
- Bei erfolgreicher Prüfung erfolgt ein atomarer Live-Wechsel.
- Der alte Schlüssel und das alte Zertifikat bleiben aktiv, bis das neue Zertifikat erfolgreich validiert wurde.
- Bei Entfernung des MDM-Zertifikats bleibt das letzte gültige Zertifikat bis zum Ablauf aktiv. Danach wird ein temporäres selbstsigniertes Bootstrap-Zertifikat erzeugt.
- CSR-/Schlüsselrotation ist nur explizit über UI oder CLI mit Administratorrechten möglich.
- Manuelle Zertifikatsimporte sind über UI und CLI möglich.

CLI-Beispiele:

~~~bash
jcds-cache tls csr info
jcds-cache tls csr path
jcds-cache tls csr export --stdout
jcds-cache tls csr export --output /tmp/jcds-cache.csr
jcds-cache tls csr rotate
jcds-cache tls certificate import /path/to/certificate-bundle.pem
~~~

Die eigentliche CLI liegt im App-Bundle. Ein signierter Launcher unter /usr/local/bin/jcds-cache macht sie systemweit aufrufbar:

~~~text
/Applications/JCDS Asset Cache.app/Contents/Helpers/jcds-cache
/usr/local/bin/jcds-cache
~~~

Lesebefehle sind für alle lokalen Benutzer verfügbar. Änderungen, Rotation und Zertifikatsimport benötigen Administratorrechte.

## Gateway, Helper und Recovery

- Beide Daemons starten beim Boot und verwenden KeepAlive mit Crash-Throttling.
- Gateway und Helper laufen unabhängig voneinander.
- Bei Helper-Ausfall liefert der Gateway lokale Cache-Hits weiter aus.
- Neue Cache-Misses erhalten 503 Service Unavailable.
- Bei Gateway-Neustart setzt der Helper laufende Fills fort; ein neuer Gateway kann sich wieder anhängen.
- Bei Helper-Neustart werden laufende Fills abgebrochen und .part-Dateien gelöscht.
- Bei zu wenig Speicher werden zunächst die am längsten nicht verwendeten und bei Gleichstand die ältesten Dateien gelöscht.
- Aktive Fills und laufende .part-Dateien werden niemals evicted.
- Wird der Zielwert nicht erreicht, bleiben lokale Hits verfügbar; neue Fills erhalten 507 Insufficient Storage.
- Lokale Paketdaten starten bei einer nativen Neuinstallation leer.
- Es gibt kein maximales Paketgrössenlimit; der Speicher- und Cleanup-Mechanismus ist die Begrenzung.

## Queue und Upstream

- Standard: maximal 8 unterschiedliche parallele Upstream-Fills.
- Weitere Clients für dasselbe Paket zählen als ein gemeinsamer Fill.
- Wenn alle Slots belegt sind, werden neue Fills FIFO eingereiht.
- Die Queue ist nicht durch eine feste Anzahl begrenzt.
- Jeder wartende Client wartet maximal 30 Sekunden; danach 503.
- Queue-Daten enthalten nur Referenzen und keine Paketdaten.
- Metriken erfassen Queue-Länge, maximale Queue-Länge, Wartezeit, Timeouts und Ressourcenablehnungen.
- Temporäre Jamf-/Netzwerkfehler verwenden drei Wiederholungen mit exponentialem Backoff.
- 4xx werden nicht wiederholt.
- 429, 5xx und Netzwerkfehler werden begrenzt wiederholt.

## Logging und Monitoring

- Logging-Detailgrad ist per MDM zwischen minimal und detailliert schaltbar.
- Source-IP, Dateiname und ausgewählte Header dürfen im detaillierten Modus sichtbar sein.
- Authorization, Cookies, Tokens, Referrer, Query-Strings und signierte URLs bleiben immer redigiert.
- Log-Aufbewahrung ist per MDM konfigurierbar.
- HTTPS-Endpunkte auf Port 8443:
  - /health
  - /ready
  - /metrics
- /metrics liefert aggregierte JSON-Daten.
- Monitoring verwendet keine zusätzliche Authentisierung.
- Die Monitoring-Endpunkte dürfen keine Secrets, Dateipfade oder individuellen Paketdaten preisgeben.
- /health zeigt Prozess-/Lebensfähigkeit.
- /ready zeigt die Betriebsbereitschaft von Konfiguration, TLS, Speicher und Helper.
- Die UI zeigt einen kombinierten Gesamtstatus mit Details für Gateway, Helper, TLS, Cache, Queue, Upstream und MDM.

## Installation, Build und Updates

- Mindestziel: macOS 26 oder neuer.
- Architektur: Apple Silicon arm64.
- Aktuelle stabile Xcode-/Swift-Version passend zum macOS-26-SDK.
- Build, Signierung und Notarisierung erfolgen zunächst manuell auf einem dedizierten Signing-Mac.
- Developer ID Application für App/Binaries.
- Developer ID Installer für PKGs.
- App und PKG werden notarisiert und notary-stapled.
- Signaturzertifikate bleiben ausschließlich in der lokalen Keychain des Signing-Macs.
- App-Installation: /Applications/JCDS Asset Cache.app.
- Updates werden als signierte Jamf-/MDM-PKGs verteilt.
- Rollback erfolgt durch erneute Installation der vorherigen signierten PKG-Version.
- Updates stoppen beide Daemons sofort; laufende Fills können dadurch abbrechen.

## Last- und Abnahmetests

- Zielumgebung: Produktions-Jamf-Tenant mit dedizierten Testpaketen.
- Zielgrösse: bis zu 5’000 verwaltete Macs.
- Spitzenlast wird durch Belastungstests ermittelt.
- Tests erhalten automatische Abbruchkriterien bei:
  - Jamf-Rate-Limits
  - erhöhter Fehlerquote
  - ungewöhnlicher Latenz
  - CPU-/Speichergrenzen
  - kritischem freiem Speicher
- Verbindliche Tests:
  1. MDM-Profilpriorität bei überlappenden Schlüsseln.
  2. System-Keychain-Zugriff vor Benutzeranmeldung.
  3. XPC-Zugriff der sandboxed UI auf Root-Dienste.
  4. PEM-Public-Key-Match mit lokalem privaten Schlüssel.
  5. Gateway-Neustart während eines aktiven Fills.
  6. Helper-Neustart und saubere .part-Bereinigung.
  7. Lasttest mit realem Jamf-Produktions-Tenant.
  8. Update, Rollback und Neustart nach einem Mac-Reboot.

## Noch technische Validierungen

Die Produktentscheidungen sind damit abgeschlossen. Vor der Implementierung müssen noch die macOS-/Jamf-Details praktisch validiert werden:

- tatsächliche Managed-Preferences-Auflösung bei mehreren Profilen
- Schreiben und Lesen der Any-User-Preferences unter /Library/Preferences
- XPC-Entitlements und Code-Signaturprüfung
- Zugriff der Root-LaunchDaemons auf die System-Keychain vor Login
- Import und Zuordnung des Base64-PEM-Bundles
- Verhalten von launchd, KeepAlive und PKG-Update
- Belastbarkeit des Produktions-Tenants und effektive Spitzenlast
