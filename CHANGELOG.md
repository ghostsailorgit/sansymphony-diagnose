# Changelog

Alle nennenswerten Änderungen an diesem Projekt. Format nach [Keep a Changelog](https://keepachangelog.com/de/1.1.0/), Versionierung nach [SemVer](https://semver.org/lang/de/).

## [1.2.0] – 2026-12-02

Schwerpunkt: Oberfläche und Berichte auf Englisch, Überwachung mit Server-Eye.

### Neu
- **Englische Oberfläche und Berichte**: alle Prüfungstexte, Empfehlungen, Zusammenfassung, HTML-Bericht, Messwerte, Bestand, Konsolenausgabe, CSV und die Oberfläche gibt es auf Deutsch und Englisch. Standard ist die Windows-Sprache (deutsches Windows → Deutsch, sonst Englisch); umschaltbar mit `-Language de|en`, in der Konfigurationsdatei mit `"Sprache": "en"` (oder `"Language"`) und in der Oberfläche über die Sprachauswahl rechts in der Werkzeugleiste.
- **Überwachung mit Server-Eye**: `-InstallMonitoring` richtet die geplante Aufgabe „SsyDiagnose Monitoring“ ein (SYSTEM, alle 4 h mit 60-s-Leistungsmessung, `-IntervalHours` 1–24) und kopiert Tool und Sensor nach `C:\ProgramData\SsyDiagnose` (`-MonitoringDir`); `-UninstallMonitoring` entfernt sie. Jeder Lauf (`-Monitor`) schreibt HTML-/JSON-Bericht nach `Berichte\` (die letzten 42 bleiben) und `status.json` mit fertiger Meldung und Exit-Code. Der neue Sensor **`SsyServerEye.ps1`** für „Erweiterte PowerShell Skriptüberprüfung“ liest nur `status.json` (unter einer Sekunde): Exit-Code 0 Grün, 1 Gelb, 2 Rot, 3 Ergebnis unvollständig oder Diagnose nicht möglich, 4 kein aktuelles Ergebnis (Standard: älter als 10 h), 5 Sensorfehler; die erste Zeile nennt Ampel, Punkte und Anzahl der Befunde, danach die wichtigsten Befunde.
- Liegt im Überwachungsordner eine `SsyDiagnose.config.json`, gilt sie auch für Läufe von anderswo (ohne eigene Konfiguration) – in der Oberfläche akzeptierte Befunde wirken so auch in der Überwachung (ab dem nächsten Lauf).
- Konfigurationsdatei versteht auch englische Schlüssel (`Thresholds`, `Exceptions` mit `Check`, `Category`, `Object`, `Reason`, `Until`); Ausnahmen greifen mit deutschem oder englischem Prüfungs- bzw. Bereichsnamen.

### Geändert
- Interne Schlüssel bleiben deutsch (Status `Kritisch`/`Warnung`/`Info`/`OK`, Ampel `Rot`/`Gelb`/`Grün`, Bereichs- und Prüfungsnamen): JSON-Berichte, Vergleiche, Gruppenberichte und Ausnahmelisten funktionieren unabhängig von der Sprache, in der sie entstanden sind. Übersetzt wird nur die Anzeige.
- CSV-Export und Konsolentabellen zeigen Status, Bereich und Prüfung in der eingestellten Sprache.
- Englische Datumsangaben im ISO-Format (`yyyy-MM-dd`).

## [1.1.0] – 2026-12-02

Schwerpunkt: keine stillen Lücken mehr – was nicht geprüft werden konnte, wird sichtbar statt als OK zu erscheinen.

### Neu
- Bereich **Tool**: gescheiterte oder in der SANsymphony-Version fehlende Abfragen, fehlende Objekteigenschaften (Datenmodell-Prüfung), nicht lesbare Leistungszähler und Snapshots ohne Zeitstempel werden gemeldet. Tool-Befunde zählen nicht zur Punktzahl; die Zusammenfassung meldet „Ergebnis unvollständig“.
- Spiegelstrecke: Laufzeit unter 1 ms per TCP-Verbindungsaufbau zu Port 3260 (Median/Max aus 20 Messungen), Schwellwerte `RttWarnMs` = 1 und `RttCritMs` = 5.
- Konsolenmodus: Prüfung auf Administratorrechte und Exit-Codes (0 Grün, 1 Gelb, 2 Rot, 3 Diagnose nicht möglich).
- **Offline-Analyse**: „Rohdaten speichern“ bzw. `-ExportRaw datei.zip` zeichnet alle Antworten der DataCore-Cmdlets eines Laufs auf (inkl. Leistungszähler und Fehler); „Offline-Analyse …“ bzw. `-ImportRaw datei.zip` wertet sie auf einem beliebigen Rechner erneut aus – ohne SANsymphony und ohne Administratorrechte, auch mit neuerer Tool-Version. Prüfungen, die den Server selbst brauchen (Windows, Netzwerk, Spiegelstrecke, Uhrzeit), entfallen offline und werden im Bereich „Tool“ genannt; Altersprüfungen beziehen sich auf den Aufzeichnungszeitpunkt. Die Antworten werden beim Aufzeichnen in neutrale Daten umgewandelt (Aufzählungswerte als Text, Objekte mit ihrer Textdarstellung) – `Export-Clixml` allein speichert DataCore-Statuswerte als Zahlen, offline wurde daraus im ersten Test ein roter Bericht mit 55 kritischen Befunden.
- Oberfläche: Schalter „Rohdaten speichern“ und Schaltfläche „Offline-Analyse …“; „Tiefenanalyse“ kürzer beschriftet (Details im Tooltip).
- **Konfigurationsdatei** (`-ConfigPath` bzw. `SsyDiagnose.config.json` neben dem Skript): Schwellwerte je Kunde und **Ausnahmeliste** (Prüfung/Bereich/Objekt mit Platzhaltern, Grund, optional Ablaufdatum). Akzeptierte Befunde stehen als OK mit ursprünglichem Status und Grund im Bericht; abgelaufene Ausnahmen greifen nicht mehr und werden gemeldet. Vorlage `src/SsyDiagnose.config.example.json`.
- **Befund akzeptieren in der Oberfläche**: Rechtsklick auf einen Befund (oder „Akzeptieren …“) – Grund, Umfang (nur dieses Objekt oder alle Objekte der Prüfung) und optionales Ablaufdatum; die Ausnahme wird in die Konfigurationsdatei geschrieben und das aktuelle Ergebnis sofort neu bewertet. „Konfigurationsdatei öffnen“ zeigt die Datei im Editor.
- **HTML-Bericht filterbar** nach Status, Bereich und Volltext; Klick auf eine Kachel zeigt deren Befunde.
- **Leistung mit Spitzenwerten**: Messung in Teilintervallen (Standard 5 s, `SampleSec`); je Objekt Mittelwert und Spitze (`*Max`, nur aus Intervallen mit Last). Warnung „Latenzspitzen“, wenn das Mittel unauffällig ist, einzelne Intervalle aber über der kritischen Grenze liegen. Zusammenfassung nennt die meistbelasteten vDisks und die höchsten Schreiblatenzen; Messwert-Tabellen nach Last sortiert.
- **Spiegelpfade zwischen Servern** aus den DataCore-Port-Verbindungen – für FC und iSCSI, auch offline: kein verbundener Pfad kritisch, nur einer Warnung, getrennte Pfade einzeln. Server-FC-Ports mit Rolle Frontend/Mirror ohne Link werden gemeldet.
- Windows: **Zeitquelle** (`w32tm`; keine externe Quelle = Warnung, Hypervisor = Hinweis) und **Ballooning/Swapping** bei VMware-VMs.
- Optionaler **Mindest-PSP** (`MinPsp` in der Konfiguration; standardmäßig aus, keine fest eingebaute Supportliste).
- **Punkte-Aufschlüsselung** in der Gesamteinschätzung (Oberfläche, HTML, Konsole) und im JSON (`Assessment.ScoreBreakdown`): Rechnung `100 - Abzüge = Punktzahl` je Status und je Prüfung, was das Beheben oder Akzeptieren aller Objekte dieser Prüfung an Punkten bringt und welche Ampel danach gilt – Prüfungen, bei denen die Obergrenze (z. B. höchstens 45 Punkte für Warnungen) den Gewinn aufzehrt, stehen je Status gesammelt in einer Zeile statt einzeln. Zusätzlich steht der Gewinn bei jedem Befund in der Spalte **Punkte** (Oberfläche, HTML, CSV, JSON-Feld `Points`): z. B. „+20“, „+1 (alle 2 Objekte)“ oder „0 (Obergrenze)“. Ohne Abzüge steht nur „Punkte: 100 (keine Abzüge)“. In der Monitor-Übersicht („DataCore-Monitore“) erscheinen akzeptierte Monitor-Befunde als „1 auffällig (akzeptiert)“ bzw. „(davon n akzeptiert)“.
- **Gruppenbericht** `-MergeReports a.json,b.json`: führt die Berichte aller Server einer Gruppe zusammen – gruppenweite Befunde einmal (schlechterer Status), serverlokale mit Servernamen.

### Intern
- **Tests** (Pester 5) mit nachgebildeter DataCore-Umgebung: vollständiger Lauf mit Erwartung je eingebautem Fehler, Aufzeichnen und Offline-Auswertung (Befunde und Messwerte identisch), Konfiguration, Spitzenwerte, Gruppenbericht, Kommandozeile. Laufen bei jedem Push in GitHub Actions (Windows PowerShell 5.1).
- Virenschutz: Erkennung eines anderen Virenschutzes bzw. Defender im Passivmodus; Prozess-Ausnahmen werden angezeigt.

### Geändert
- Standard-Messdauer 60 s statt 30 s (Oberfläche und `-Seconds`): doppelt so viele 5-s-Teilintervalle, kurze Lastspitzen werden seltener verpasst. Spiegelstrecke: 10 statt 5 Pings (Paketverlust in 10-%-Schritten) und 20 statt 10 TCP-Laufzeitmessungen, damit einzelne Ausreißer von wiederkehrenden zu unterscheiden sind (Feldtest: einmal 56 ms bei 0,18 ms Median). Ein Lauf dauert dadurch etwa 40 s länger; die Last auf den Servern bleibt vernachlässigbar.
- Ping-Auswertung sprachunabhängig (Antworten über `TTL=` statt über übersetzte Statistikzeilen) – bisher meldete ein nicht deutsch-/englischsprachiges Windows 100 % Paketverlust.
- Antwortet die Gegenstelle nicht auf Ping, ist Port 3260 aber erreichbar: Hinweis „ICMP gefiltert“ statt Paketverlust- und MTU-Alarm.
- Firewall: Prüfung je Port (3260, 3793) auf eine wirksame eingehende Freigabe; Regeln mit Port „Any“ zählen nur ohne Programm-, Dienst-, Paket- oder Benutzerbindung oder für DataCore-Programme.
- Spiegelzustand nur noch für vDisks der eigenen Gruppe; Alarme werden nur einmal abgefragt.
- Konfigurationssicherung: zählt nur echte DataCore-Sicherungen (`BACKUP_JJJJ_MM_TT_hh_mm_ss_<Server>`, Datei oder Ordner) und nimmt das Alter aus dem Namen; bisher galt jede beliebige Datei im Ordner als Sicherung.
- DataCore-Cmdlets werden nicht mehr gesucht, wenn sie bereits geladen sind.

### Behoben
- HTML-Bericht: Nach dem Neuladen stellt der Browser die zuletzt gewählten Filter wieder her, die Tabelle zeigte aber noch die Standardauswahl. Der Filter wird jetzt auch beim Anzeigen der Seite (`pageshow`) angewendet.
- Falsche Befunde bei gescheiterten Abfragen: „Keine Hosts registriert“, „Kein Pufferordner gesetzt“, „Weder E-Mail- noch Syslog-Benachrichtigung“, „Partnergruppe ohne Replikation“, „Kein Witness“.
- Lizenz-Compliance, MPIO und „An Host ausgeliefert“ werteten fehlende Eigenschaften als OK bzw. als Befund.
- Firewall-Prüfung war fast immer grün, weil jede Regel mit Port „Any“ zählte.
- Fehlalarme aus dem ersten Feldtest (FC-Cluster, 10.0 PSP 22):
  - „Disk-Warteschlange“: Der DataCore-Zähler `AverageQueueLength` lieferte Werte wie 814 bei 0,2 ms Latenz. Die Warteschlange wird jetzt nach Little's Law (IOPS × Antwortzeit) berechnet; Warnung nur noch bei zugleich erhöhter Latenz, sonst Hinweis. Der Rohwert bleibt im JSON (`QueueCounterRaw`).
  - Monitor „Connection State … Microsoft iSCSI Initiator: Not-connected“ wird zum Hinweis, wenn der Initiator nicht gebraucht wird (keine Port-Verbindungen des Initiators, keine Replikation; sonst steht der Grund in den Details) – stand bisher als wichtigste Maßnahme ganz oben.
  - „Je Server nur ein aktiver Pfad“ wird einmal je Host gemeldet statt je vDisk (vorher 20 gleichlautende Hinweise bei 4 Hosts × 5 vDisks).
  - Pool-Kapazität berücksichtigt den DataCore-Monitor „Available space“ des Pools (mit dem beim Kunden eingestellten Schwellwert); vorher stand „OK“ neben einer Monitor-Warnung zum selben Pool. Der Monitor wird nicht mehr doppelt gemeldet.
- Aus dem Feldtest auf einem hyperkonvergenten iSCSI-Cluster (10.0 PSP 20):
  - DataCore-Monitor „Link down“ an einem **Port ohne Rolle** (weder Frontend noch Mirror, wird nicht genutzt) ist ein Hinweis statt kritisch – eine ungesteckte, ungenutzte 1-GbE-Karte machte den ganzen Cluster rot. Port-Monitore heißen „Port-Status“ statt „State“; bei genutzten Ports nennt die Empfehlung die Rolle und was zu prüfen ist. Wer einen solchen Befund bereits akzeptiert hat, muss die Ausnahme auf „Port-Status“ umstellen.
  - **Hyperkonvergenter Betrieb**: Werden die vDisks an die DataCore-Server selbst ausgeliefert (keine registrierten Hosts), werden deren Pfade wie Host-Pfade je vDisk bewertet („<Server> (als Host)“) statt „Keine Hosts registriert“ zu melden. Spiegel-LUNs zählen nicht als Host-Pfade.
  - „Spiegelpfade zwischen Servern“ zählte auch die Frontend-Verbindungen, über die sich die Server im HCI-Betrieb gegenseitig als Host anmelden (8 statt 4). Gezählt werden nur Verbindungen, deren Ziel-Port die Rolle Mirror hat.
  - Port-Verbindungen werden in beiden Schreibrichtungen erkannt („Ziel to Initiator“ und „Initiator to Ziel“) – sonst galten Host-Pfade als nicht verbunden.
  - Ping-Laufzeiten unter 1 ms erscheinen als „< 1 ms“ statt „0 ms“.
- Oberfläche: Der nach der Diagnose automatisch markierte Befund erschien im Windows-Auswahlblau und sah damit wie ein Hinweis aus. Die ausgewählte Zeile zeigt jetzt einen kräftigeren Ton ihrer Statusfarbe (rot, gelb, blau, grün).

## [1.0.0] – 2026-11-27

Erste öffentliche Version.

### Neu
- Grafische Oberfläche (WinForms) mit Ampel, Punktzahl, Gesamteinschätzung und Kacheln je Bereich
- Rund 100 Prüfungen in 13 Bereichen: Verfügbarkeit, Lizenz & Software, Server & Cache, Pools & Disks, vDisks & Spiegel, Host-Pfade, Replikation & Schutz, Monitore & Alarme, Betrieb, Windows, Netzwerk, Spiegelstrecke, Leistung
- Leistungsmessung über alle Ebenen (Host, Spiegel, Cache, Pool, Disk, Port, Replikation) mit Ursachenkette
- Host-Pfad-Analyse je vDisk inkl. Erkennung von Hosts mit nur einer Initiator-IP
- Spiegelstrecke: Subnetz-Prüfung ein- und ausgehender Sessions, Pfadtrennung, Ping-, Paketverlust- und MTU-Tests
- Optionale Tiefenanalyse per `pktmon`: erkennt Initiatoren, die sich mit falscher Quell-IP anmelden
- Reiter Befunde (Filter, Suche, Details), Bestand, Messwerte, Vergleich, Protokoll
- Export als HTML, JSON und CSV; Vergleich mit früheren JSON-Berichten
- Konsolenmodus (`-NoGui`) für geplante Aufgaben
- Demo-Modus (`-Demo`) mit erfundenen Daten für Schulungen und Vorführungen

[1.2.0]: ../../releases/tag/v1.2.0
[1.1.0]: ../../releases/tag/v1.1.0
[1.0.0]: ../../releases/tag/v1.0.0
