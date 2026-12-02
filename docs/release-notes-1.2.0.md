## SANsymphony Diagnose 1.2.0

Health Check für DataCore SANsymphony – für DCIE-Techniker, Partner und Administratoren. Schwerpunkte dieser Version: **Oberfläche und Berichte auf Englisch** und **Überwachung mit Server-Eye**.

### Highlights
- **Deutsch und Englisch**: Oberfläche, Prüfungstexte, Empfehlungen, HTML-Bericht, Konsolenausgabe und CSV. Standard ist die Windows-Sprache (deutsches Windows → Deutsch, sonst Englisch); umschaltbar mit `-Language de|en`, `"Sprache"` in der Konfigurationsdatei oder der Sprachauswahl in der Werkzeugleiste.
- **Sprachunabhängige Daten**: JSON-Berichte, Vergleiche, Gruppenberichte und Ausnahmelisten nutzen interne Schlüssel und funktionieren unabhängig von der Sprache, in der sie entstanden sind. Die Konfigurationsdatei versteht auch englische Schlüssel (`Thresholds`, `Exceptions`, `Check`, `Reason`, `Until`).
- **Überwachung mit Server-Eye**: `-InstallMonitoring` richtet eine geplante Aufgabe ein (SYSTEM, alle 4 h mit Leistungsmessung) und kopiert Tool und Sensor nach `C:\ProgramData\SsyDiagnose`. Der neue Sensor **`SsyServerEye.ps1`** für „Erweiterte PowerShell Skriptüberprüfung“ liest nur das letzte Ergebnis und meldet per Exit-Code: 0 Grün, 1 Gelb, 2 Rot, 3 unvollständig/nicht möglich, 4 kein aktuelles Ergebnis, 5 Sensorfehler. Die erste Zeile nennt Ampel, Punkte und Anzahl der Befunde.
- In der Oberfläche akzeptierte Befunde landen bei eingerichteter Überwachung in deren Konfiguration und wirken dort ab dem nächsten Lauf.

Details im [CHANGELOG](https://github.com/ghostsailorgit/sansymphony-diagnose/blob/v1.2.0/CHANGELOG.md).

### Hinweise zum Update
- Auf nicht deutschsprachigem Windows startet das Tool jetzt auf Englisch. Deutsch erzwingen: `-Language de` oder `"Sprache": "de"` in der Konfigurationsdatei.
- Die Überwachung ist neu und noch nicht im Feld erprobt. Laufen die DataCore-Cmdlets in der geplanten Aufgabe unter SYSTEM nicht, meldet der Sensor Exit-Code 3 mit der Fehlermeldung – kein falsches Grün. Rückmeldungen bitte als Issue.

### Installation
1. `SsyDiagnose-1.2.0.zip` herunterladen und auf einem SANsymphony-Server entpacken
2. `Start-SsyDiagnose.cmd` doppelklicken
3. **Diagnose starten**

Überwachung: `SsyDiagnose.ps1 -InstallMonitoring` als Administrator, dann in Server-Eye einen Sensor „Erweiterte PowerShell Skriptüberprüfung“ mit dem Inhalt von `SsyServerEye.ps1` anlegen, positiver Exit-Code 0.

Voraussetzungen: SANsymphony 10.0 mit DataCore-PowerShell-Cmdlets (getestet mit PSP 20 und PSP 22), Windows PowerShell 5.1, Administratorrechte.

Prüfsumme: siehe `SsyDiagnose-1.2.0.zip.sha256`.

*Community-Projekt, kein offizielles Produkt der DataCore Software Corporation.*
