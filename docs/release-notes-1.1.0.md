## SANsymphony Diagnose 1.1.0

Health Check für DataCore SANsymphony – für DCIE-Techniker, Partner und Administratoren. Schwerpunkt dieser Version: **keine stillen Lücken** – was nicht geprüft werden konnte, wird sichtbar statt als OK zu erscheinen. Dazu Erfahrungen aus Feldtests auf einem FC-Cluster und einem hyperkonvergenten iSCSI-Cluster.

![Übersicht](https://raw.githubusercontent.com/ghostsailorgit/sansymphony-diagnose/v1.1.0/docs/images/01-uebersicht-befunde.png)

### Highlights
- **Punkte-Aufschlüsselung**: `100 - Abzüge = Punktzahl`, und bei jedem Befund die Spalte **Punkte** – was das Beheben bringt und welche Ampel danach gilt
- **Befund akzeptieren** per Rechtsklick: Ausnahmeliste mit Grund und optionalem Ablaufdatum in einer **Konfigurationsdatei**, dazu Schwellwerte je Kunde
- **Offline-Analyse**: Rohdaten beim Kunden aufzeichnen (`-ExportRaw`) und auf einem beliebigen Rechner auswerten (`-ImportRaw`)
- **Leistung mit Spitzenwerten** aus 5-s-Teilintervallen, Warnung bei Latenzspitzen, meistbelastete vDisks
- **Spiegelstrecke**: Laufzeit unter 1 ms per TCP-Verbindungsaufbau, Spiegelpfade zwischen den Servern (FC und iSCSI)
- **Hyperkonvergente Cluster**: Pfade der Server als eigene Hosts werden je vDisk geprüft
- **Bereich „Tool“**: gescheiterte Abfragen und fehlende Eigenschaften werden gemeldet statt als OK gewertet
- **HTML-Bericht filterbar**, **Gruppenbericht** aus mehreren Server-Berichten (`-MergeReports`)
- Konsolenmodus mit **Exit-Codes** (0 Grün, 1 Gelb, 2 Rot, 3 Diagnose nicht möglich)
- Zahlreiche Fehlalarme aus den Feldtests behoben – Details im [CHANGELOG](https://github.com/ghostsailorgit/sansymphony-diagnose/blob/v1.1.0/CHANGELOG.md)

### Hinweise zum Update
- Standard-Messdauer ist jetzt 60 s (bisher 30 s); ein Lauf dauert dadurch etwa 40 s länger.
- DataCore-Port-Monitore heißen jetzt „Port-Status“ statt „State“. Wer solche Befunde bereits per Ausnahme akzeptiert hat, muss die Ausnahme umstellen.

### Installation
1. `SsyDiagnose-1.1.0.zip` herunterladen und auf einem SANsymphony-Server entpacken
2. `Start-SsyDiagnose.cmd` doppelklicken
3. **Diagnose starten**

Voraussetzungen: SANsymphony 10.0 mit DataCore-PowerShell-Cmdlets (getestet mit PSP 20 und PSP 22), Windows PowerShell 5.1, Administratorrechte.

Prüfsumme: siehe `SsyDiagnose-1.1.0.zip.sha256`.

*Community-Projekt, kein offizielles Produkt der DataCore Software Corporation.*
