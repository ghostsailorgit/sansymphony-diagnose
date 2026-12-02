#requires -Version 5.1
<#
.SYNOPSIS
    SANsymphony Diagnose 1.2.0 - prüft einen DataCore-SANsymphony-Server und seine Gruppe umfassend,
    bewertet alle Ergebnisse je Bereich und gibt eine Gesamteinschätzung ab.
    Community-Werkzeug, kein offizielles Produkt der DataCore Software Corporation.

.DESCRIPTION
    Läuft direkt auf einem SANsymphony-Server (Windows PowerShell 5.1, Administratorrechte).
    Nutzt die lokal installierten DataCore-Cmdlets und Windows-Bordmittel. Rein lesend - ändert nichts.
    Optional: Tiefenanalyse per Paketmitschnitt (pktmon, nur wenn kein anderer Mitschnitt läuft).

    Start:  Start-SsyDiagnose.cmd doppelklicken
    Ohne Oberfläche:
      .\SsyDiagnose.ps1 -NoGui -Seconds 60 -ReportPath C:\Temp\bericht.html -JsonPath C:\Temp\bericht.json
      .\SsyDiagnose.ps1 -NoGui -CompareWith C:\Temp\alt.json -DeepAnalysis
    Demo ohne SANsymphony (Beispieldaten, z. B. zum Kennenlernen oder für Schulungen):
      .\SsyDiagnose.ps1 -Demo
    Sprache: -Language de|en (Standard: Windows-Sprache; Deutsch nur bei deutschem Windows).
    Exit-Code ohne Oberfläche: 0 = Grün, 1 = Gelb, 2 = Rot, 3 = Diagnose nicht möglich.
    Überwachung (z. B. Server-Eye): -InstallMonitoring richtet eine geplante Aufgabe ein (SYSTEM, alle 4 h, -IntervalHours),
      die mit -Monitor Berichte und status.json nach C:\ProgramData\SsyDiagnose schreibt; SsyServerEye.ps1 liest status.json.
      -UninstallMonitoring entfernt die Aufgabe.
#>
[CmdletBinding()]
param(
    [switch]$NoGui,
    [ValidateRange(10, 600)][int]$Seconds = 60,
    [switch]$SkipPerformance,
    [switch]$DeepAnalysis,
    [string]$ReportPath,
    [string]$JsonPath,
    [string]$CompareWith,
    [switch]$Demo,
    [string]$CaptureDir,
    [string]$ExportRaw,
    [string]$ImportRaw,
    [string]$ConfigPath,
    [string[]]$MergeReports,
    [ValidateSet('de', 'en')][string]$Language,
    [switch]$Monitor,
    [switch]$InstallMonitoring,
    [switch]$UninstallMonitoring,
    [string]$MonitoringDir,
    [ValidateRange(1, 24)][int]$IntervalHours = 4,
    [switch]$BuildFormOnly
)

$ToolVersion = '1.2.0'
# Konfiguration (Schwellwerte, Ausnahmeliste): -ConfigPath oder SsyDiagnose.config.json neben dem Skript
if (-not $ConfigPath -and $PSScriptRoot) { $cfgDefault = Join-Path $PSScriptRoot 'SsyDiagnose.config.json'; if (Test-Path $cfgDefault) { $ConfigPath = $cfgDefault } }
# Überwachungsordner (geplante Aufgabe, Server-Eye). Liegt dort eine Konfiguration, gilt sie auch für Läufe von anderswo -
# so wirken in der Oberfläche akzeptierte Befunde auch in der Überwachung.
if (-not $MonitoringDir) { $MonitoringDir = Join-Path $env:ProgramData 'SsyDiagnose' }
if (-not $ConfigPath) { $cfgMon = Join-Path $MonitoringDir 'SsyDiagnose.config.json'; if (Test-Path $cfgMon) { $ConfigPath = $cfgMon } }
# Anzeigesprache (de/en): -Language, sonst "Sprache" bzw. "Language" in der Konfigurationsdatei, sonst die Windows-Sprache
# (deutsches Windows -> Deutsch, sonst Englisch). Interne Schlüssel (Status, Bereich, Prüfung, Ampel) bleiben immer deutsch,
# damit Ausnahmelisten, Vergleiche mit älteren Berichten und JSON-Auswertungen unabhängig von der Anzeigesprache funktionieren.
$script:Lang = $Language
if (-not $script:Lang -and $ConfigPath -and (Test-Path $ConfigPath)) {
    try { $lc = Get-Content -Path $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json; $script:Lang = "$($lc.Sprache)$($lc.Language)".Trim().ToLower() } catch {}
}
if ($script:Lang -notin 'de', 'en') { $script:Lang = if ([Globalization.CultureInfo]::InstalledUICulture.TwoLetterISOLanguageName -eq 'de') { 'de' } else { 'en' } }
function L([string]$de, [string]$en) { if ($script:Lang -eq 'en') { $en } else { $de } }

# ============================================================================
#  Kernlogik (läuft in der Oberfläche in einem Hintergrund-Runspace)
# ============================================================================
$CoreScript = @'
# Anzeigesprache 'de' oder 'en' - setzt der Aufrufer vor dem Laden; ohne Vorgabe Deutsch (z. B. in den Tests)
if ($script:Lang -notin 'de', 'en') { $script:Lang = 'de' }
# Text in der Anzeigesprache: beide Fassungen stehen direkt an der Stelle, an der der Text entsteht
function L([string]$de, [string]$en) { if ($script:Lang -eq 'en') { $en } else { $de } }
$script:T = @{
    MinIops = 5; FeWarnMs = 10; FeCritMs = 20; MirrorWarnMs = 5; MirrorCritMs = 15
    PoolWarnMs = 20; PoolCritMs = 50; DiskWarnMs = 20; DiskCritMs = 50; PortWarnMs = 10
    QueueWarn = 8; CacheHitWarnPct = 80; MemWarnPct = 10; MemCritPct = 5
    PollerWarn = 80; PollerCrit = 95; PendingMirrorWarn = 32; AsymmetryFactor = 3
    PingWarnMs = 2; RttWarnMs = 1; RttCritMs = 5; PoolFreeWarnPct = 20; PoolFreeCritPct = 10; CpuWarnPct = 85
    TimeSkewWarnSec = 5; TimeSkewCritSec = 300; ReplLagWarnSec = 900; ReplBufferWarnPct = 30; SampleSec = 5; TopN = 5; MinPsp = 0
    BackupWarnDays = 7; AlertHours = 24; UptimeInfoDays = 180; SysFreeWarnPct = 10
}
$script:TDefault = $script:T.Clone()   # je Lauf wieder auf Standard, bevor eine Konfigurationsdatei angewendet wird
$script:Exceptions = @()
$script:Categories = @('Verfügbarkeit', 'Lizenz & Software', 'Server & Cache', 'Pools & Disks', 'vDisks & Spiegel', 'Host-Pfade',
    'Replikation & Schutz', 'Monitore & Alarme', 'Betrieb', 'Windows', 'Netzwerk', 'Spiegelstrecke', 'Leistung', 'Tool')
# Anzeigenamen der internen (deutschen) Schlüssel: Bereiche, Status, Ampel, Prüfungen, Abfragen und Spalten des Bestands.
# Nur für die Anzeige - Daten, Ausnahmen und JSON behalten die Schlüssel.
$script:LabelEn = @{
    'Verfügbarkeit' = 'Availability'; 'Lizenz & Software' = 'License & Software'; 'vDisks & Spiegel' = 'vDisks & Mirrors'; 'Host-Pfade' = 'Host Paths'
    'Replikation & Schutz' = 'Replication & Protection'; 'Monitore & Alarme' = 'Monitors & Alerts'; 'Betrieb' = 'Operations'; 'Netzwerk' = 'Network'
    'Spiegelstrecke' = 'Mirror Link'; 'Leistung' = 'Performance'
    'Kritisch' = 'Critical'; 'Warnung' = 'Warning'; 'Rot' = 'Red'; 'Gelb' = 'Yellow'; 'Grün' = 'Green'
    'Aktive Pfade je vDisk' = 'Active paths per vDisk'; 'Alarme' = 'Alerts'; 'Alarmierung (E-Mail/Syslog)' = 'Alerting (e-mail/syslog)'; 'Alte Snapshots' = 'Old snapshots'
    'An Host ausgeliefert' = 'Served to host'; 'Antwortzeit für Hosts' = 'Response time for hosts'; 'Anwendungsprotokoll 24 h (DataCore)' = 'Application log 24 h (DataCore)'
    'Anzahl Server' = 'Number of servers'; 'Auslagerungsdatei' = 'Page file'; 'Ausnahme abgelaufen' = 'Exception expired'; 'Ausnahmeliste' = 'Exception list'
    'Ausstehender Neustart' = 'Pending reboot'; 'Bandbreite Spiegelnetz' = 'Mirror network bandwidth'; 'Benachrichtigung' = 'Notification'
    'CPU-Auslastung' = 'CPU load'; 'CPU-Ausstattung' = 'CPU resources'; 'Cache-Destage-Latenz' = 'Cache destage latency'; 'Cache-Größe' = 'Cache size'
    'DNS-Registrierung' = 'DNS registration'; 'DR-Testmodus' = 'DR test mode'; 'DataCore-Monitore' = 'DataCore monitors'
    'DataCore-Verwaltungsport 3793' = 'DataCore management port 3793'; 'Datenmodell' = 'Data model'; 'Datenstand Spiegelseite' = 'Mirror side data status'
    'Dienste' = 'Services'; 'Disk vorhanden' = 'Disk present'; 'Disk-Latenz' = 'Disk latency'; 'Disk-Status' = 'Disk status'; 'Disk-Warteschlange' = 'Disk queue'
    'Disks im Pool' = 'Disks in pool'; 'Energieoptionen' = 'Power options'; 'Energiesparen der Karte' = 'NIC power saving'; 'Energiesparplan' = 'Power plan'
    'Ereignisprotokoll' = 'Event log'; 'Erreichbarkeit/Paketverlust' = 'Reachability/packet loss'; 'FC-Port ohne Link' = 'FC port without link'
    'Fehlschlagende Anmeldeversuche' = 'Failing login attempts'; 'Freie Kapazität' = 'Free capacity'; 'Freier Arbeitsspeicher' = 'Free memory'
    'Freier Platz C:' = 'Free space C:'; 'Gateway auf iSCSI-Karte' = 'Gateway on iSCSI NIC'; 'Getrennte Subnetze je Pfad' = 'Separate subnet per path'
    'Gleicher Versionsstand' = 'Same version'; 'Gleichmäßige Pools' = 'Balanced pools'; 'Gruppenbericht' = 'Group report'; 'Gruppenstatus' = 'Group status'
    'Host erreicht beide Spiegelseiten' = 'Host reaches both mirror sides'; 'Host im Wartungsmodus' = 'Host in maintenance mode'
    'Host-Verbindung (vCenter)' = 'Host connection (vCenter)'; 'Initiator-IPs des Hosts' = 'Host initiator IPs'; 'Konfiguration synchron' = 'Configuration in sync'
    'Konfigurationsdatei' = 'Configuration file'; 'Konfigurationssicherung' = 'Configuration backup'; 'Latenzspitzen Spiegel' = 'Mirror latency peaks'
    'Latenzspitzen für Hosts' = 'Latency peaks for hosts'; 'Laufzeit seit Neustart' = 'Uptime since reboot'; 'Leistungszähler' = 'Performance counters'
    'Letztes Windows-Update' = 'Last Windows update'; 'Link-Status' = 'Link status'; 'Lizenz-Alarme' = 'License alerts'; 'Lizenz-Compliance' = 'License compliance'
    'Lizenzablauf' = 'License expiry'; 'Lizenzkapazität' = 'License capacity'; 'Lizenztyp' = 'License type'; 'Logical-Disk-Fehler' = 'Logical disk failure'
    'Lokaler Server' = 'Local server'; 'MTU Ende-zu-Ende' = 'MTU end-to-end'; 'Manuelle Wiederherstellung' = 'Manual recovery'
    'Messung aussagekräftig' = 'Measurement meaningful'; 'Mindest-PSP' = 'Minimum PSP'; 'Monitore' = 'Monitors'; 'Namensauflösung Partner' = 'Partner name resolution'
    'Netzlaufzeit' = 'Network latency'; 'Netzwerkkarten-Typ' = 'NIC type'; 'Offene Rollbacks' = 'Open rollbacks'; 'Offline-Analyse' = 'Offline analysis'
    'Pfade je Server' = 'Paths per server'; 'Pfadtrennung Spiegel-Sessions' = 'Mirror session path separation'; 'Physische Disks' = 'Physical disks'
    'Plattform' = 'Platform'; 'Poller-Last' = 'Poller load'; 'Pool-Backend-Latenz' = 'Pool backend latency'; 'Pool-Disk-Status' = 'Pool disk status'
    'Pool-Modus' = 'Pool mode'; 'Pool-Status' = 'Pool status'; 'Port überlastet' = 'Port overloaded'; 'Port-Antwortzeit' = 'Port response time'
    'Port-Fehler' = 'Port errors'; 'Port-Status' = 'Port status'; 'Portal-IP vorhanden' = 'Portal IP present'; 'Protokollierung' = 'Logging'
    'Replikation' = 'Replication'; 'Replikation eingerichtet' = 'Replication configured'; 'Replikations-Backend' = 'Replication backend'
    'Replikationspuffer' = 'Replication buffer'; 'Replikationspuffer-Ordner' = 'Replication buffer folder'; 'Replikationsrückstand' = 'Replication lag'
    'Replikationsstatus' = 'Replication status'; 'Schreib-Cache-Modus' = 'Write cache mode'; 'Schreib-Cache-Trefferquote' = 'Write cache hit rate'
    'Server-Lizenz' = 'Server license'; 'Server-Ports' = 'Server ports'; 'Servergruppe' = 'Server group'; 'Serverstatus' = 'Server status'
    'Sessions im passenden Subnetz' = 'Sessions in matching subnet'; 'Sicherheit' = 'Security'; 'Snapshot-Alter' = 'Snapshot age'; 'Speicher der VM' = 'VM memory'
    'Spiegel-/Replikationssession verbunden' = 'Mirror/replication session connected'; 'Spiegel-Resynchronisation' = 'Mirror resynchronization'
    'Spiegel-Schreiblatenz' = 'Mirror write latency'; 'Spiegelkarte in Benutzung' = 'Mirror NIC in use'; 'Spiegelpfad getrennt' = 'Mirror path disconnected'
    'Spiegelpfade' = 'Mirror paths'; 'Spiegelpfade zwischen Servern' = 'Mirror paths between servers'; 'Spiegelseite vorhanden' = 'Mirror side present'
    'Spiegelung' = 'Mirroring'; 'Spiegelzugriff' = 'Mirror access'; 'Spiegelzustand' = 'Mirror state'; 'Stromversorgung' = 'Power supply'
    'Systemprotokoll 24 h (Speicher/Netz)' = 'System log 24 h (storage/network)'; 'Telemetrie/Support-Verbindung' = 'Telemetry/support connection'
    'Tiefenanalyse' = 'Deep analysis'; 'Tiefenanalyse (Paketmitschnitt)' = 'Deep analysis (packet capture)'; 'Uhrzeit synchron' = 'Clock in sync'
    'Unbestätigte Alarme' = 'Unacknowledged alerts'; 'Ungenutzte Disk' = 'Unused disk'; 'Verbindung zu Partnerservern' = 'Connection to partner servers'
    'Verworfene Pakete' = 'Discarded packets'; 'Virenschutz-Ausnahmen' = 'Antivirus exclusions'; 'Virtuelle Disks' = 'Virtual disks'
    'Wartende Spiegel-Schreibvorgänge' = 'Pending mirror writes'; 'Wartungsmodus' = 'Maintenance mode'; 'Witness (Split-Brain-Schutz)' = 'Witness (split-brain protection)'
    'Witness erreichbar' = 'Witness reachable'; 'Write-Through erzwungen' = 'Write-through forced'; 'Zeitquelle' = 'Time source'
    'Zeitsynchronisation' = 'Time synchronization'; 'iSCSI-Digest' = 'iSCSI digest'; 'iSCSI-Netzwerkkarten' = 'iSCSI NICs'; 'vDisk deaktiviert' = 'vDisk disabled'
    'vDisk-Status' = 'vDisk status'; 'Überbuchung' = 'Overprovisioning'; 'Übertragungsfehler' = 'Transmission errors'
    'E-Mail-Einstellungen (Get-DcsSMTPSettings)' = 'E-mail settings (Get-DcsSMTPSettings)'; 'Konfigurationsstatus (Get-DcsConfigurationState)' = 'Configuration state (Get-DcsConfigurationState)'
    'Monitore (Get-DcsMonitor)' = 'Monitors (Get-DcsMonitor)'; 'Pool-Disks (Get-DcsPoolMember)' = 'Pool disks (Get-DcsPoolMember)'
    'Replikationen (Get-DcsReplication)' = 'Replications (Get-DcsReplication)'; 'Speicherprofile (Get-DcsStorageProfile)' = 'Storage profiles (Get-DcsStorageProfile)'
    'Spiegelbeziehungen (Get-DcsMirror)' = 'Mirror relationships (Get-DcsMirror)'; 'Syslog-Einstellungen (Get-DcsSyslogSettings)' = 'Syslog settings (Get-DcsSyslogSettings)'
    'Aktiv' = 'Active'; 'AktiveSeite' = 'ActiveSide'; 'Ausgeliefert' = 'Served'; 'AusstehendMB' = 'PendingMB'; 'CacheGröße' = 'CacheSize'; 'Fehler' = 'Failure'
    'Frei' = 'Free'; 'Freigegeben' = 'Enabled'; 'Gegenstelle' = 'Remote'; 'Gesamt' = 'Total'; 'Größe' = 'Size'; 'ImSubnetz' = 'InSubnet'; 'Karte' = 'NIC'
    'Lokal' = 'Local'; 'Pausiert' = 'Paused'; 'Pfadrichtlinie' = 'PathPolicy'; 'Profil' = 'Profile'; 'PufferFrei' = 'BufferFree'; 'Richtung' = 'Direction'
    'Rolle' = 'Role'; 'Seiten' = 'Sides'; 'Treiber' = 'Driver'; 'Typ' = 'Type'; 'Verbindung' = 'Connection'; 'VersatzSek' = 'LagSec'; 'Ziel' = 'Target'
    'Übertragung' = 'Transfer'; 'Verschlüsselt' = 'Encrypted'; 'Zugriff' = 'Access'
}
# Anzeigename eines Schlüssels in der aktuellen Sprache (oder -Lang); unbekannte Namen (z. B. DataCore-Monitore) bleiben unverändert
function Get-SsyLabel([string]$Name, [string]$Lang = $script:Lang) {
    if ($Lang -ne 'en' -or -not $Name) { return $Name }
    if ($script:LabelEn.ContainsKey($Name)) { return $script:LabelEn[$Name] }
    if ($Name -match '^Abfrage: (.+)$') { return "Query: $(Get-SsyLabel $Matches[1] $Lang)" }
    if ($Name -match '^Dienst (.+)$') { return "Service $($Matches[1])" }
    if ($Name -match '^Alarme letzte (\d+) h$') { return "Alerts last $($Matches[1]) h" }
    if ($Name -match '^MTU einheitlich \((.+)\)$') { return "Consistent MTU ($($Matches[1]))" }
    if ($Name -match '^Cache-Größe (.+) \((Get-Dcs\w+)\)$') { return "Cache size $($Matches[1]) ($($Matches[2]))" }
    if ($Name -match '^Pufferordner (.+) \((Get-Dcs\w+)\)$') { return "Buffer folder $($Matches[1]) ($($Matches[2]))" }
    $Name
}
# Wert aus der Konfigurationsdatei unter deutschem oder englischem Namen
function Get-SsyCfgValue($Obj, [string[]]$Names) { foreach ($n in $Names) { if ($Obj.PSObject.Properties[$n] -and "$($Obj.$n)") { return "$($Obj.$n)" } }; '' }
function Get-SsyDateText($d) { ([datetime]$d).ToString((L 'dd.MM.yyyy' 'yyyy-MM-dd')) }
$script:Checks = New-Object System.Collections.Generic.List[object]
$script:Inventory = New-Object System.Text.StringBuilder
$script:Conn = $null
$script:PerfNarrative = ''
$script:PerfFailures = New-Object System.Collections.Generic.List[string]
$script:ReplUnknown = $false

function Write-SsyProgress([int]$Percent, [string]$Text) {
    if ($sync) { $sync.Progress = $Percent; $sync.Status = $Text; [void]$sync.Log.Add("$(Get-Date -Format HH:mm:ss)  $Text") }
    else { Write-Host ('[{0,3}%] {1}' -f $Percent, $Text) }
}
function Write-SsyLog([string]$Text) { if ($sync) { [void]$sync.Log.Add("$(Get-Date -Format HH:mm:ss)  $Text") } else { Write-Verbose $Text } }

function Add-SsyCheck {
    param([string]$Category, [string]$Check, [string]$Object, [ValidateSet('OK', 'Info', 'Warnung', 'Kritisch')][string]$Status,
        [string]$Result, [string]$Recommendation = '', [string]$Details = '')
    $rank = @{ Kritisch = 3; Warnung = 2; Info = 1; OK = 0 }[$Status]
    $script:Checks.Add([pscustomobject]@{ Status = $Status; Rank = $rank; Category = $Category; Check = $Check; Object = $Object
            Result = $Result; Recommendation = $Recommendation; Details = $Details; Key = "$Category|$Check|$Object"; Accepted = ''; Points = '' })
}

#region Konfiguration und Ausnahmen
# Konfigurationsdatei (JSON), z. B. SsyDiagnose.config.json neben dem Skript:
#   { "Schwellwerte": { "PoolFreeWarnPct": 25, "FeWarnMs": 5 },
#     "Ausnahmen": [ { "Pruefung": "Delayed ACK", "Objekt": "*", "Grund": "vom Kunden so gewünscht", "Bis": "2027-06-30" } ] }
# Ausnahmen: Pruefung = Name der Prüfung (Platzhalter * erlaubt), optional Bereich und Objekt (Platzhalter), Grund (Pflicht), Bis (optional).
function Import-SsyConfig([string]$Path) {
    $script:T = $script:TDefault.Clone(); $script:Exceptions = @()
    if (-not $Path) { return }
    try { $cfg = Get-Content -Path $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }
    catch { Add-SsyCheck 'Tool' 'Konfigurationsdatei' (Split-Path $Path -Leaf) 'Info' (L "Nicht lesbar: $($_.Exception.Message) - es gelten die Standardwerte" "Not readable: $($_.Exception.Message) - default values apply") (L 'JSON-Datei prüfen (z. B. mit einem JSON-Validator)' 'Check the JSON file (e.g. with a JSON validator)'); return }
    $unknown = @()
    # Deutsche und englische Schlüssel: Schwellwerte/Thresholds, Ausnahmen/Exceptions, Pruefung/Check, Grund/Reason, Bis/Until, Bereich/Category, Objekt/Object
    $thr = if ($cfg.Schwellwerte) { $cfg.Schwellwerte } else { $cfg.Thresholds }
    if ($thr) {
        foreach ($p in $thr.PSObject.Properties) {
            if (-not $script:T.ContainsKey($p.Name)) { $unknown += $p.Name; continue }
            try { $script:T[$p.Name] = [double]$p.Value } catch { $unknown += "$($p.Name) $(L '(kein Zahlenwert)' '(not a number)')" }
        }
    }
    if ($unknown) { Add-SsyCheck 'Tool' 'Konfigurationsdatei' (Split-Path $Path -Leaf) 'Info' (L "Unbekannte oder ungültige Schwellwerte ignoriert: $($unknown -join ', ')" "Unknown or invalid thresholds ignored: $($unknown -join ', ')") (L "Gültige Namen: $(($script:T.Keys | Sort-Object) -join ', ')" "Valid names: $(($script:T.Keys | Sort-Object) -join ', ')") }
    $bad = 0
    $script:Exceptions = @(foreach ($e in @(@($cfg.Ausnahmen) + @($cfg.Exceptions))) {
            if (-not $e) { continue }
            $ck = Get-SsyCfgValue $e 'Pruefung', 'Check'; $why = Get-SsyCfgValue $e 'Grund', 'Reason'; $until = Get-SsyCfgValue $e 'Bis', 'Until'
            $cat = Get-SsyCfgValue $e 'Bereich', 'Category'; $objp = Get-SsyCfgValue $e 'Objekt', 'Object'
            if (-not $ck -or -not $why) { $bad++; continue }
            $bis = $null; if ($until) { try { $bis = [datetime]::ParseExact($until, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture) } catch { $bad++; continue } }
            [pscustomobject]@{ Check = $ck; Category = $cat; Object = $(if ($objp) { $objp } else { '*' }); Reason = $why; Until = $bis; Used = $false; Expired = $false }
        })
    if ($bad) { Add-SsyCheck 'Tool' 'Ausnahmeliste' (Split-Path $Path -Leaf) 'Info' (L "$bad Ausnahme(n) unvollständig oder mit ungültigem Datum ignoriert" "$bad exception(s) incomplete or with invalid date ignored") (L 'Jede Ausnahme braucht "Pruefung" und "Grund"; "Bis" im Format JJJJ-MM-TT' 'Each exception needs "Check" and "Reason"; "Until" in the format YYYY-MM-DD') }
    Write-SsyLog (L "Konfiguration geladen: $Path ($(@($script:Exceptions).Count) Ausnahme(n))" "Configuration loaded: $Path ($(@($script:Exceptions).Count) exception(s))")
}
# Akzeptierte Befunde: Status wird OK, der ursprüngliche Status und der Grund bleiben im Ergebnis sichtbar.
# Abgelaufene Ausnahmen greifen nicht mehr und werden gemeldet - eine Ausnahme soll kein Problem auf Dauer verstecken.
function Set-SsyExceptions {
    if (-not @($script:Exceptions).Count) { return }
    $now = Get-Date
    foreach ($c in $script:Checks.ToArray()) {
        if ($c.Rank -lt 1 -or $c.Category -eq 'Tool') { continue }
        foreach ($e in $script:Exceptions) {
            # Prüfung und Bereich dürfen auch mit ihrem englischen Anzeigenamen angegeben sein
            if (($c.Check -notlike $e.Check -and (Get-SsyLabel $c.Check 'en') -notlike $e.Check) -or "$($c.Object)" -notlike $e.Object -or ($e.Category -and $c.Category -notlike $e.Category -and (Get-SsyLabel $c.Category 'en') -notlike $e.Category)) { continue }
            if ($e.Until -and $e.Until.Date -lt $now.Date) { $e.Expired = $true; continue }
            $c.Accepted = "$(Get-SsyLabel $c.Status): $($e.Reason)$(if ($e.Until) { " ($(L 'bis' 'until') $(Get-SsyDateText $e.Until))" })"
            $c.Result = L "[akzeptiert, war $($c.Status)] $($c.Result) - Grund: $($e.Reason)" "[accepted, was $(Get-SsyLabel $c.Status)] $($c.Result) - reason: $($e.Reason)"
            $c.Status = 'OK'; $c.Rank = 0; $e.Used = $true
            break
        }
    }
    foreach ($e in @($script:Exceptions | Where-Object { $_.Expired -eq $true })) {   # eigenes Feld: "$true -eq 'text'" wäre in PowerShell wahr
        Add-SsyCheck 'Betrieb' 'Ausnahme abgelaufen' $e.Check 'Info' (L "Ausnahme für '$($e.Check)' ($($e.Object)) ist am $(Get-SsyDateText $e.Until) abgelaufen - der Befund wird wieder gewertet" "Exception for '$($e.Check)' ($($e.Object)) expired on $(Get-SsyDateText $e.Until) - the finding counts again") (L 'Befund beheben oder Ausnahme bewusst verlängern' 'Fix the finding or deliberately extend the exception')
    }
    Update-SsyMonitorSummary
}
# "DataCore-Monitore: x gesund, n auffällig" um akzeptierte Monitor-Befunde ergänzen (Feldtest: akzeptierter Port zählte weiter als
# auffällig). Monitor-Befunde sind alle Befunde im Bereich "Monitore & Alarme" außer den Sammel- und Alarmzeilen. Wiederholbar.
function Update-SsyMonitorSummary {
    $sum = $script:Checks | Where-Object { $_.Category -eq 'Monitore & Alarme' -and $_.Check -eq 'DataCore-Monitore' } | Select-Object -First 1
    if (-not $sum) { return }
    $acc = @($script:Checks | Where-Object { $_.Category -eq 'Monitore & Alarme' -and $_.Accepted -and $_.Check -ne 'DataCore-Monitore' -and $_.Check -notmatch '^Alarme letzte|^Unbestätigte Alarme' }).Count
    $txt = "$($sum.Result)" -replace ' \((davon \d+ akzeptiert|akzeptiert|\d+ of them accepted|accepted)\)', ''
    if ($acc -and $txt -match '(\d+) (auffällig|with issues)') {
        $n = [int]$Matches[1]
        $txt = $txt -replace '(\d+ (auffällig|with issues))', $(if ($acc -ge $n) { "`$1 ($(L 'akzeptiert' 'accepted'))" } else { "`$1 ($(L "davon $acc akzeptiert" "$acc of them accepted"))" })
    }
    $sum.Result = $txt
}
# Schreibt eine Ausnahme in die Konfigurationsdatei (legt sie bei Bedarf an); übrige Inhalte bleiben erhalten.
# Prüfungs- und Objektname werden maskiert, damit Zeichen wie [ ] * im Namen nicht als Platzhalter wirken.
function Add-SsyConfigException([string]$Path, [string]$Check, [string]$Category, [string]$Object, [string]$Reason, $Until) {
    if (-not "$Reason".Trim()) { throw (L 'Bitte einen Grund angeben - er erscheint im Bericht.' 'Please enter a reason - it appears in the report.') }
    if (-not $Check) { throw (L 'Keine Prüfung angegeben.' 'No check specified.') }
    $cfg = $null
    if (Test-Path $Path) { $cfg = Get-Content -Path $Path -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop }   # unlesbar: abbrechen statt überschreiben
    if (-not $cfg) { $cfg = New-Object PSObject }
    $e = [ordered]@{ Pruefung = [Management.Automation.WildcardPattern]::Escape($Check) }
    if ($Category) { $e.Bereich = $Category }
    $e.Objekt = if ($Object) { [Management.Automation.WildcardPattern]::Escape($Object) } else { '*' }
    $e.Grund = "$Reason".Trim()
    if ($Until) { $e.Bis = ([datetime]$Until).ToString('yyyy-MM-dd') }
    $e.Angelegt = (Get-Date).ToString('yyyy-MM-dd')
    $list = @(@($cfg.Ausnahmen) | Where-Object { $_ }) + @([pscustomobject]$e)
    if ($cfg.PSObject.Properties['Ausnahmen']) { $cfg.Ausnahmen = $list } else { Add-Member -InputObject $cfg -NotePropertyName Ausnahmen -NotePropertyValue $list }
    Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue   # sonst schreibt PS 5.1 Listen als {"value":[…],"Count":n}
    [IO.File]::WriteAllText($Path, ($cfg | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding $true))
}
# Wendet die Ausnahmen der Konfigurationsdatei auf ein vorhandenes Ergebnis an (ohne neue Diagnose) und bewertet neu.
function Update-SsyResultExceptions($Result, [string]$ConfigPath) {
    $script:Checks = New-Object System.Collections.Generic.List[object]
    # Hinweise zur Konfiguration selbst neu erzeugen statt zu verdoppeln
    foreach ($c in @($Result.Checks)) { if (-not (($c.Category -eq 'Tool' -and $c.Check -in 'Konfigurationsdatei', 'Ausnahmeliste') -or $c.Check -eq 'Ausnahme abgelaufen')) { $script:Checks.Add($c) } }
    $script:PerfNarrative = "$($Result.PerfNarrative)"
    Import-SsyConfig $ConfigPath
    Set-SsyExceptions
    $Result.Checks = @($script:Checks.ToArray() | Sort-Object @{ e = 'Rank'; Descending = $true }, Category, Check, Object)
    $Result.Assessment = Get-SsyAssessment
    $Result
}
#endregion
function Invoke-SsyStep([string]$Category, [string]$Name, [scriptblock]$Body) {
    try { & $Body } catch {
        Write-SsyLog (L "FEHLER in '$Name': $($_.Exception.Message)" "ERROR in '$(Get-SsyLabel $Name)': $($_.Exception.Message)")
        Add-SsyCheck 'Tool' $Name $Category 'Info' (L "Prüfung konnte nicht vollständig ausgeführt werden: $($_.Exception.Message)" "Check could not be completed: $($_.Exception.Message)") (L 'Tool als Administrator auf einem SANsymphony-Server starten; ggf. ältere SANsymphony-Version ohne diese Funktion' 'Run the tool as administrator on a SANsymphony server; possibly an older SANsymphony version without this function')
    }
}
# Führt eine Abfrage aus und liefert immer ein Array - oder $null, wenn die Abfrage gescheitert ist.
# Ein Fehler wird nie still verschluckt, sondern als Tool-Befund sichtbar: sonst fehlt eine Prüfung
# unbemerkt oder ein leeres Ergebnis wird als "nichts gefunden" (= OK) fehlgedeutet.
# Aufrufer unterscheiden: $null -eq $x  -> unbekannt;  $x.Count -eq 0 -> tatsächlich leer.
function Get-SsyData([string]$Category, [string]$What, [scriptblock]$Query) {
    $ErrorActionPreference = 'Stop'
    try { return , @(& $Query) }
    catch {
        $notThere = ($_.Exception -is [System.Management.Automation.CommandNotFoundException]) -or ("$($_.FullyQualifiedErrorId)" -match 'CommandNotFound')
        $msg = if ($notThere) { L "Abfrage '$What' gibt es in dieser SANsymphony-Version nicht" "Query '$(Get-SsyLabel $What)' does not exist in this SANsymphony version" } else { L "Abfrage '$What' fehlgeschlagen: $($_.Exception.Message)" "Query '$(Get-SsyLabel $What)' failed: $($_.Exception.Message)" }
        Write-SsyLog $msg
        Add-SsyCheck 'Tool' "Abfrage: $What" $Category 'Info' (L "$msg - die davon abhängigen Prüfungen fehlen im Ergebnis bzw. sind als 'nicht prüfbar' markiert" "$msg - dependent checks are missing from the result or marked as 'not checkable'") $(if ($notThere) { L 'Prüfung entfällt bei dieser Version' 'Check not applicable for this version' } else { L 'Tool als Administrator auf einem SANsymphony-Server starten; Dienst DataCore Executive prüfen' 'Run the tool as administrator on a SANsymphony server; check the DataCore Executive service' })
        return $null
    }
}
# Neueste DataCore-Konfigurationssicherung in einem Ordner. Sicherungen heißen BACKUP_JJJJ_MM_TT_hh_mm_ss_<Server> (Datei oder Ordner);
# andere Dateien im Ordner zählen nicht. Das Alter kommt aus dem Namen - Kopieren/Verschieben ändert sonst das Dateidatum.
function Get-SsyLatestBackup([string]$Folder) {
    $best = $null
    foreach ($i in @(Get-ChildItem -Path $Folder -ErrorAction SilentlyContinue)) {
        if ($i.Name -notmatch '^BACKUP_(\d{4})_(\d{2})_(\d{2})_(\d{2})_(\d{2})_(\d{2})_') { continue }
        try { $t = New-Object DateTime ([int]$Matches[1]), ([int]$Matches[2]), ([int]$Matches[3]), ([int]$Matches[4]), ([int]$Matches[5]), ([int]$Matches[6]) } catch { continue }
        if (-not $best -or $t -gt $best.Time) { $best = [pscustomobject]@{ Name = $i.Name; Time = $t } }
    }
    $best
}
function Test-SsyProp($Obj, [string]$Name) { ($null -ne $Obj) -and ($null -ne $Obj.PSObject.Properties[$Name]) }
function Add-SsyInventory([string]$Title, $Rows, [string[]]$Columns) {
    [void]$script:Inventory.AppendLine("=== $Title ===")
    $r = @($Rows)
    if ($r.Count) {
        $t = if ($Columns) { $r | Select-Object $Columns } else { $r }
        # Spaltennamen in der Anzeigesprache (die Zeilen selbst behalten ihre Eigenschaften, Prüfungen greifen darauf zu)
        if ($script:Lang -eq 'en') { $t = @($t | ForEach-Object { $h = [ordered]@{}; foreach ($p in $_.PSObject.Properties) { $h[(Get-SsyLabel $p.Name)] = $p.Value }; [pscustomobject]$h }) }
        [void]$script:Inventory.AppendLine((($t | Format-Table -AutoSize -Wrap | Out-String -Width 400).Trim()))
    } else { [void]$script:Inventory.AppendLine((L '(keine)' '(none)')) }
    [void]$script:Inventory.AppendLine('')
}

#region Hilfsfunktionen
function ConvertTo-SsyNumber($v) {
    if ($null -eq $v) { return $null }
    if ($v.PSObject.Properties['Value']) { return [double]$v.Value }
    if ($v -is [ValueType]) { return [double]$v }
    try { return [double]"$v" } catch { return $null }
}
function Format-SsyGB($v) { $n = ConvertTo-SsyNumber $v; if ($null -eq $n) { '' } else { '{0:N1} GB' -f ($n / 1GB) } }
function Get-SsyServerFromCaption([string]$ext) { if ($ext -match ' on (.+)$') { $Matches[1] } else { $null } }
function Get-SsyDelta($a, $b, [string]$p) {
    if (-not $a.PSObject.Properties[$p] -or -not $b.PSObject.Properties[$p]) { return $null }
    [double]$b.$p - [double]$a.$p
}
function Get-SsyRatio($num, $den, [int]$digits = 2) { if ($null -eq $num -or $null -eq $den -or $den -le 0) { return $null }; [math]::Round($num / $den, $digits) }
function Get-SsyHitPct($h, $m) { if ($null -eq $h -or $null -eq $m -or ($h + $m) -le 0) { return $null }; [math]::Round(100 * $h / ($h + $m), 1) }
function ConvertTo-SsyUInt32([string]$ip) { $b = [System.Net.IPAddress]::Parse($ip).GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
function Get-SsySubnet([string]$ip, [int]$prefix) {
    $mask = if ($prefix -le 0) { [uint32]0 } else { [uint32]([math]::Pow(2, 32) - [math]::Pow(2, 32 - $prefix)) }
    [pscustomobject]@{ Net = ((ConvertTo-SsyUInt32 $ip) -band $mask); Mask = $mask; Prefix = $prefix; Text = "$ip/$prefix" }
}
function Test-SsySubnetOverlap($a, $b) { ((($a.Net -band $b.Mask) -eq $b.Net) -or (($b.Net -band $a.Mask) -eq $a.Net)) }
function Test-SsyInSubnet([string]$ip, $subnet) { ((ConvertTo-SsyUInt32 $ip) -band $subnet.Mask) -eq $subnet.Net }
function Get-SsyCleanIp($addr) { ("$addr" -replace '^::(ffff:)?', '').Trim() }
function Get-SsyShort([string]$s, [int]$n = 90) { if (-not $s) { return '' }; $s = $s.Trim(); if ($s.Length -le $n) { $s } else { $s.Substring(0, $n) + '…' } }
function Get-SsyPerf($id) {
    try { Get-DcsPerformanceCounter -Object ([string]$id) -ErrorAction Stop }
    catch { if ($script:PerfFailures -notcontains "$id") { [void]$script:PerfFailures.Add("$id"); Write-SsyLog (L "Leistungszähler für $id nicht lesbar: $($_.Exception.Message)" "Performance counters for $id not readable: $($_.Exception.Message)") }; $null }
}
function Test-SsyTcpPort([string]$HostName, [int]$Port, [int]$TimeoutMs = 2000) {
    $c = New-Object System.Net.Sockets.TcpClient
    try { $ar = $c.BeginConnect($HostName, $Port, $null, $null); $ok = $ar.AsyncWaitHandle.WaitOne($TimeoutMs) -and $c.Connected; $ok } catch { $false } finally { $c.Close() }
}
#endregion

#region Rohdaten: Aufzeichnung und Offline-Analyse
# Aufzeichnung: Jedes DataCore-Cmdlet (Get-/Connect-/Disconnect-Dcs*) wird durch eine gleichnamige Funktion ersetzt, die das echte
# Cmdlet aufruft und Aufruf + Ergebnis (oder Fehler) mitschreibt. Offline: dieselben Funktionen liefern die aufgezeichneten Ergebnisse.
# Die Prüfungen bleiben unverändert. Schlüssel = Phase + Cmdlet + Argumente; mehrfache Aufrufe (Leistungszähler) in Reihenfolge.
$script:Raw = $null        # @{ Mode = 'Record'|'Replay'; Meta; Calls = @{ key = Liste }; Pos = @{ key = n } }
$script:RawPhase = 'Check' # Check | Snap1 | Snap2 - trennt die zwei Leistungs-Schnappschüsse von den Prüfungen
$script:RawCmds = @{}
$script:RawCmdTypes = 'Cmdlet'   # Tests setzen 'Function', um nachgebildete DataCore-Cmdlets aufzuzeichnen
$script:RefTime = $null    # offline: Zeitpunkt der Aufzeichnung (für Alter von Lizenz, Alarmen, Snapshots)

function Get-SsyNow { if ($script:RefTime) { $script:RefTime } else { Get-Date } }
function Test-SsyOffline { $script:Raw -and $script:Raw.Mode -eq 'Replay' }
function Get-SsyRawKey([string]$Name, $A) { ("$script:RawPhase|$Name " + ((@($A) | ForEach-Object { "$_" }) -join ' ')).Trim() }

# Wandelt DataCore-Objekte in neutrale Daten um, BEVOR sie gespeichert werden. Grund (Feldtest): Export-Clixml legt Aufzählungswerte
# (State, CacheState, PoolStatus, Port-Rolle …) als Zahl ab - offline wurde aus "Online" eine 2 und jede Prüfung schlug an.
# Enums werden zu ihrem Text; andere Objekte zu Eigenschaftslisten, die ihre Textdarstellung in __Text mitführen (z. B. IP-Adressen).
function ConvertTo-SsyRawValue($o, [int]$d = 0) {
    if ($null -eq $o) { return $null }
    if ($o -is [string] -or $o -is [datetime] -or $o -is [bool] -or $o -is [guid] -or $o -is [timespan] -or $o -is [decimal]) { return $o }
    if ($o -is [enum]) { return "$o" }
    if ($o.GetType().IsPrimitive) { return $o }
    if ($d -ge 8) { return "$o" }
    if ($o -is [System.Collections.IDictionary]) { $h = [ordered]@{}; foreach ($k in $o.Keys) { $h["$k"] = ConvertTo-SsyRawValue $o[$k] ($d + 1) }; return [pscustomobject]$h }
    if ($o -is [System.Collections.IEnumerable]) { return , @(foreach ($x in $o) { ConvertTo-SsyRawValue $x ($d + 1) }) }
    $h = [ordered]@{ __Text = "$o" }
    foreach ($p in $o.PSObject.Properties) {
        if ($p.MemberType -notmatch 'Property') { continue }
        try { $h[$p.Name] = ConvertTo-SsyRawValue $p.Value ($d + 1) } catch {}
    }
    [pscustomobject]$h
}
# Offline: Textdarstellung der umgewandelten Objekte wiederherstellen, damit "$($obj)" wie beim echten Objekt aussieht
function Restore-SsyRawText($o, [int]$d = 0) {
    if ($null -eq $o -or $o -is [string] -or $o -is [ValueType] -or $d -gt 10) { return }
    if ($o -is [System.Collections.IEnumerable] -and -not ($o -is [System.Management.Automation.PSCustomObject])) { foreach ($x in $o) { Restore-SsyRawText $x ($d + 1) }; return }
    if ($o.PSObject.Properties['__Text']) { Add-Member -InputObject $o -MemberType ScriptMethod -Name ToString -Value { "$($this.__Text)" } -Force }
    foreach ($p in $o.PSObject.Properties) { if ($p.Name -ne '__Text') { Restore-SsyRawText $p.Value ($d + 1) } }
}

function Add-SsyRawCall([string]$Name, $A, $Data, [string]$ErrorText) {
    $k = Get-SsyRawKey $Name $A
    if (-not $script:Raw.Calls.ContainsKey($k)) { $script:Raw.Calls[$k] = New-Object System.Collections.ArrayList }
    $plain = @(foreach ($x in @($Data)) { ConvertTo-SsyRawValue $x })
    [void]$script:Raw.Calls[$k].Add([pscustomobject]@{ Key = $k; Ok = (-not $ErrorText); Error = $ErrorText; Data = $plain })
}

function Import-SsyCmdlets {
    # Sind die Cmdlets schon geladen (Modul, Offline-Wiedergabe, Test-Attrappen), wird die DLL nicht gesucht
    if (Get-Command Connect-DcsServer -ErrorAction SilentlyContinue) { return }
    $dll = 'C:\Program Files\DataCore\Powershell Support\DataCore.Executive.Cmdlets.dll'
    if (-not (Test-Path $dll)) {
        $base = (Get-ItemProperty 'HKLM:\SOFTWARE\DataCore\SANsymphony' -ErrorAction SilentlyContinue).InstallPath
        if ($base) { $alt = Join-Path (Split-Path $base -Parent) 'Powershell Support\DataCore.Executive.Cmdlets.dll'; if (Test-Path $alt) { $dll = $alt } }
    }
    if (-not (Test-Path $dll)) { throw (L 'DataCore-PowerShell-Cmdlets nicht gefunden. Das Tool muss auf einem SANsymphony-Server laufen.' 'DataCore PowerShell cmdlets not found. The tool must run on a SANsymphony server.') }
    Import-Module $dll -DisableNameChecking -WarningAction SilentlyContinue -ErrorAction Stop
}

function Enable-SsyRawRecording([int]$Seconds, [bool]$SkipPerformance, [string]$ToolVersion) {
    $cmds = @(Get-Command -CommandType $script:RawCmdTypes -Name 'Get-Dcs*', 'Connect-DcsServer', 'Disconnect-DcsServer' -ErrorAction SilentlyContinue)
    if (-not $cmds.Count) { throw (L 'Aufzeichnung nicht möglich: keine DataCore-Cmdlets geladen.' 'Recording not possible: no DataCore cmdlets loaded.') }
    $script:Raw = @{ Mode = 'Record'; Calls = @{}; Pos = @{}
        Meta = [ordered]@{ Format = 2; ToolVersion = $ToolVersion; Computer = $env:COMPUTERNAME; CaptureTime = (Get-Date).ToString('o'); LocalServerId = ''
            Seconds = $(if ($SkipPerformance) { 0 } else { $Seconds }); Commands = @($cmds | ForEach-Object { $_.Name }) } }
    foreach ($c in $cmds) {
        $script:RawCmds[$c.Name] = $c
        $body = "try { `$r = @(& `$script:RawCmds['$($c.Name)'] @args) } catch { Add-SsyRawCall '$($c.Name)' `$args `$null `"`$(`$_.Exception.Message)`"; throw }; Add-SsyRawCall '$($c.Name)' `$args `$r ''; `$r"
        Set-Item -Path "function:script:$($c.Name)" -Value ([scriptblock]::Create($body))
    }
}

function Save-SsyRawData([string]$Path) {
    if (-not $script:Raw -or $script:Raw.Mode -ne 'Record') { return }
    $dir = Join-Path $env:TEMP ('SsyRaw_' + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        $entries = @(foreach ($k in $script:Raw.Calls.Keys) { $script:Raw.Calls[$k] })
        # Tiefe 14: Hülle (Objekt > Entries > Eintrag > Data) plus bis zu 8 Ebenen umgewandelter DataCore-Werte, z. B.
        # Port > PortADescriptor > Connections > Verbindung > ConnectionParams > DataDigestMode. Zu flach = offline still leere Werte.
        [pscustomobject]@{ Meta = [pscustomobject]$script:Raw.Meta; Entries = $entries } | Export-Clixml -Path (Join-Path $dir 'rohdaten.clixml') -Depth 14 -Encoding UTF8
        if (Test-Path $Path) { Remove-Item $Path -Force }
        Compress-Archive -Path (Join-Path $dir 'rohdaten.clixml') -DestinationPath $Path -CompressionLevel Optimal
    } finally { Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue }
}

function Import-SsyRawData([string]$Path) {
    if (-not (Test-Path $Path)) { throw (L "Rohdaten-Datei nicht gefunden: $Path" "Raw data file not found: $Path") }
    $dir = Join-Path $env:TEMP ('SsyRaw_' + [guid]::NewGuid().ToString('N'))
    try {
        Expand-Archive -Path $Path -DestinationPath $dir -Force
        $file = Get-ChildItem -Path $dir -Filter 'rohdaten.clixml' -Recurse | Select-Object -First 1
        if (-not $file) { throw (L 'Keine Rohdaten (rohdaten.clixml) in der Datei gefunden.' 'No raw data (rohdaten.clixml) found in the file.') }
        $data = Import-Clixml -Path $file.FullName
    } finally { Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue }
    if ([int]$data.Meta.Format -lt 2) { throw (L "Diese Rohdaten stammen aus einer Vorabversion des Tools ($($data.Meta.ToolVersion)) und speichern Statuswerte als Zahlen - die Auswertung wäre falsch. Bitte mit der aktuellen Version neu aufzeichnen." "This raw data comes from a pre-release of the tool ($($data.Meta.ToolVersion)) and stores status values as numbers - the analysis would be wrong. Please record again with the current version.") }
    $calls = @{}
    foreach ($e in @($data.Entries)) {
        Restore-SsyRawText $e.Data
        if (-not $calls.ContainsKey($e.Key)) { $calls[$e.Key] = New-Object System.Collections.ArrayList }; [void]$calls[$e.Key].Add($e)
    }
    $script:Raw = @{ Mode = 'Replay'; Meta = $data.Meta; Calls = $calls; Pos = @{} }
    $script:RefTime = [datetime]::Parse("$($data.Meta.CaptureTime)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
    # Nur Cmdlets anlegen, die es bei der Aufzeichnung gab - alle anderen verhalten sich wie "gibt es in dieser Version nicht"
    foreach ($n in @($data.Meta.Commands)) {
        Set-Item -Path "function:script:$n" -Value ([scriptblock]::Create("Get-SsyRawReplay '$n' `$args"))
    }
}

# Entfernt die Stellvertreter-Funktionen nach einem Lauf, damit ein späterer Lauf in derselben Sitzung wieder die echten Cmdlets nutzt
function Remove-SsyRawFunctions {
    if (-not $script:Raw) { return }
    $names = if ($script:Raw.Mode -eq 'Replay') { @($script:Raw.Meta.Commands) } else { @($script:RawCmds.Keys) }
    # "Remove-Item function:script:X" greift nicht (CI-Test) - daher über den normalen Suchweg entfernen, aber nur eigene
    # Stellvertreter (erkennbar am Rumpf), nie fremde Funktionen gleichen Namens
    foreach ($n in $names) {
        for ($i = 0; $i -lt 5; $i++) {
            $f = Get-Item -Path "function:$n" -ErrorAction SilentlyContinue
            if (-not $f -or "$($f.ScriptBlock)" -notmatch 'Get-SsyRawReplay|RawCmds\[') { break }
            Remove-Item -Path "function:$n" -Force -ErrorAction SilentlyContinue
        }
    }
    $script:RawCmds = @{}
}

function Get-SsyRawReplay([string]$Name, $A) {
    $k = Get-SsyRawKey $Name $A
    $list = $script:Raw.Calls[$k]
    if (-not $list -and $script:RawPhase -ne 'Check') { $k = $k -replace '^[^|]+', 'Check'; $list = $script:Raw.Calls[$k] }
    if (-not $list) { throw (L "Offline-Analyse: Aufruf '$Name $((@($A) | ForEach-Object { "$_" }) -join ' ')' ist nicht in den Rohdaten enthalten (andere Tool-Version bei der Aufzeichnung?)" "Offline analysis: call '$Name $((@($A) | ForEach-Object { "$_" }) -join ' ')' is not contained in the raw data (different tool version when recording?)") }
    $i = [int]$script:Raw.Pos[$k]; $script:Raw.Pos[$k] = $i + 1
    $e = $list[[math]::Min($i, $list.Count - 1)]
    if (-not $e.Ok) { throw "$($e.Error)" }
    @($e.Data) | Where-Object { $null -ne $_ }
}
#endregion

function Initialize-Ssy {
    Import-SsyCmdlets
    $script:Conn = Connect-DcsServer
    if (Test-SsyOffline) { $script:LocalServerId = "$($script:Raw.Meta.LocalServerId)" }
    else {
        $script:LocalServerId = "$((Get-ItemProperty 'HKLM:\SOFTWARE\DataCore\Executive' -ErrorAction SilentlyContinue).ServerID)"
        if ($script:Raw) { $script:Raw.Meta.LocalServerId = $script:LocalServerId }
    }
    $script:Group = Get-DcsServerGroup | Where-Object { $_.OurGroup } | Select-Object -First 1
    $script:AllServers = @(Get-DcsServer)
    $script:OwnServers = @($script:AllServers | Where-Object { "$($_.GroupId)" -eq "$($script:Group.Id)" })
    $script:OwnNames = @($script:OwnServers | ForEach-Object { $_.Caption })
    $script:OwnIds = @($script:OwnServers | ForEach-Object { "$($_.Id)" })
    $script:LocalServer = $script:OwnServers | Where-Object { "$($_.Id)" -eq $script:LocalServerId } | Select-Object -First 1
    $script:Ports = @(Get-DcsPort)
    $script:PortConns = @(Get-DcsPortConnection)
    $script:VDisks = @(Get-DcsVirtualDisk)
    $script:LDisks = @(Get-DcsLogicalDisk)
    $script:Pools = @(Get-DcsPool | Where-Object { $script:OwnIds -contains "$($_.ServerId)" })
    $script:PDisks = @(Get-DcsPhysicalDisk | Where-Object { $script:OwnIds -contains "$($_.HostId)" })
    $script:Repl = Get-SsyData 'Replikation & Schutz' 'Replikationen (Get-DcsReplication)' { Get-DcsReplication }
    $script:ReplUnknown = ($null -eq $script:Repl); if ($script:ReplUnknown) { $script:Repl = @() }
    $script:Monitors = Get-SsyData 'Monitore & Alarme' 'Monitore (Get-DcsMonitor)' { Get-DcsMonitor }   # $null = nicht lesbar
    $script:CoveredMonitors = @{}   # Monitore, die eine eigene Prüfung bereits übernommen hat (nicht doppelt melden)
    $script:IsVm = [bool]($script:LocalServer.IsVirtualMachine) -or ((-not (Test-SsyOffline)) -and ("$((Get-CimInstance Win32_ComputerSystem).Model)" -match 'VMware|Virtual|KVM|HVM'))
    # lokale iSCSI-Karten (Frontend/Mirror) für Netzwerk- und Pfadprüfungen - offline nicht verfügbar (Karten des Analyse-Rechners)
    $script:Nics = New-Object System.Collections.Generic.List[object]
    foreach ($p in $script:Ports | Where-Object { -not (Test-SsyOffline) } | Where-Object { "$($_.HostId)" -eq $script:LocalServerId -and $_.ServerPortProperties -and $_.ServerPortProperties.IScsiPortalsConfig }) {
        $role = "$($p.ServerPortProperties.Role)"
        if ($role -notmatch 'Frontend|Mirror') { continue }
        foreach ($portal in $p.ServerPortProperties.IScsiPortalsConfig) {
            $ip = Get-SsyCleanIp $portal.Address
            $nip = Get-NetIPAddress -AddressFamily IPv4 -IPAddress $ip -ErrorAction SilentlyContinue
            if (-not $nip) { $script:Nics.Add([pscustomobject]@{ Port = $p.Caption; Role = $role; IP = $ip; Missing = $true }); continue }
            $ad = Get-NetAdapter -InterfaceIndex $nip.InterfaceIndex
            $script:Nics.Add([pscustomobject]@{ Port = $p.Caption; Role = $role; IP = $ip; Missing = $false; Prefix = [int]$nip.PrefixLength; Adapter = $ad.Name; Desc = $ad.InterfaceDescription
                    IfIndex = $nip.InterfaceIndex; Guid = $ad.InterfaceGuid; SpeedGbps = [math]::Round($ad.Speed / 1e9, 1); Mtu = [int](Get-NetIPInterface -InterfaceIndex $nip.InterfaceIndex -AddressFamily IPv4).NlMtu
                    Subnet = (Get-SsySubnet $ip ([int]$nip.PrefixLength)); Driver = "$($ad.DriverVersion)"; Status = "$($ad.Status)" })
        }
    }
}

# Prüft, ob die DataCore-Objekte die Eigenschaften haben, auf denen die Prüfungen beruhen. Fehlt eine
# (andere SANsymphony-Version), wird das sichtbar - statt dass "$($x.Fehlt)" leer ist und als unauffällig gilt.
function Test-SsySchema {
    $expect = [ordered]@{
        (L 'Servergruppe' 'Server group') = @{ Obj = $script:Group; Props = 'OurGroup', 'OutOfCompliance', 'LicenseType', 'NextExpirationDate', 'State' }
        'Server'         = @{ Obj = ($script:OwnServers | Select-Object -First 1); Props = 'State', 'CacheState', 'PowerState', 'MaintenanceModeEnabled', 'LicenseExceeded', 'OutOfCompliance', 'TotalSystemMemory', 'AvailableSystemMemory', 'ProductVersion', 'ProductBuild', 'GroupId' }
        'Pool'           = @{ Obj = ($script:Pools | Select-Object -First 1); Props = 'PoolStatus', 'PoolMode', 'ServerId' }
        (L 'Physische Disk' 'Physical disk') = @{ Obj = ($script:PDisks | Select-Object -First 1); Props = 'DiskStatus', 'SmartStatus', 'PresenceStatus', 'PoolMemberId', 'Type', 'HostId' }
        'vDisk'          = @{ Obj = ($script:VDisks | Select-Object -First 1); Props = 'DiskStatus', 'Type', 'WriteThrough', 'IsServed', 'Offline', 'Disabled' }
        'Logical Disk'   = @{ Obj = ($script:LDisks | Select-Object -First 1); Props = 'VirtualDiskId', 'Failure', 'DataStatus', 'PresenceStatus', 'ExtendedCaption' }
        'Port'           = @{ Obj = ($script:Ports | Where-Object { $_.ServerPortProperties } | Select-Object -First 1); Props = 'HostId', 'Connected', 'ServerPortProperties' }
        (L 'Replikation' 'Replication') = @{ Obj = ($script:Repl | Select-Object -First 1); Props = 'ReplicationState', 'FailureStatus', 'Paused', 'IsActiveSide', 'FirstServerId' }
    }
    foreach ($k in $expect.Keys) {
        $o = $expect[$k].Obj; if ($null -eq $o) { continue }   # keine Objekte dieses Typs
        $miss = @($expect[$k].Props | Where-Object { -not (Test-SsyProp $o $_) })
        if ($miss.Count) {
            Add-SsyCheck 'Tool' 'Datenmodell' $k 'Info' (L "Eigenschaften fehlen: $($miss -join ', ') - davon abhängige Prüfungen sind unzuverlässig" "Properties missing: $($miss -join ', ') - dependent checks are unreliable") (L 'Andere SANsymphony-Version als erwartet: betroffene Werte in der DataCore-Konsole kontrollieren und Tool anpassen' 'SANsymphony version differs from what is expected: verify the affected values in the DataCore console and adapt the tool') ((L 'Vorhandene Eigenschaften: ' 'Available properties: ') + (($o.PSObject.Properties.Name | Sort-Object) -join ', '))
        }
    }
}

#region Konfiguration: Gruppe, Lizenz, Server
function Test-SsyGroupAndServers {
    $g = $script:Group
    Invoke-SsyStep 'Lizenz & Software' 'Servergruppe' {
        if (-not (Test-SsyProp $g 'OutOfCompliance')) { Add-SsyCheck 'Lizenz & Software' 'Lizenz-Compliance' $g.Caption 'Info' (L "Nicht prüfbar - Eigenschaft OutOfCompliance fehlt (Lizenztyp: $($g.LicenseType))" "Not checkable - property OutOfCompliance missing (license type: $($g.LicenseType))") (L 'Lizenzstatus in der DataCore-Konsole prüfen' 'Check the license status in the DataCore console') }
        elseif ($g.OutOfCompliance) { Add-SsyCheck 'Lizenz & Software' 'Lizenz-Compliance' $g.Caption 'Kritisch' (L 'Servergruppe ist außerhalb der Lizenzbedingungen' 'Server group is out of license compliance') (L 'Lizenz prüfen und aktualisieren' 'Check and update the license') }
        else { Add-SsyCheck 'Lizenz & Software' 'Lizenz-Compliance' $g.Caption 'OK' (L "Lizenztyp: $($g.LicenseType)" "License type: $($g.LicenseType)") }
        if ("$($g.LicenseType)" -match 'Trial') { Add-SsyCheck 'Lizenz & Software' 'Lizenztyp' $g.Caption 'Info' (L 'Testlizenz (Trial) aktiv' 'Trial license active') (L 'Vor Produktivbetrieb reguläre Lizenz einspielen' 'Install a regular license before production use') }
        $exp = $g.NextExpirationDate
        if ($exp -and ([datetime]$exp).Year -gt 2000) {
            $days = [int]((([datetime]$exp) - (Get-SsyNow)).TotalDays)
            $st = if ($days -lt 0) { 'Kritisch' } elseif ($days -lt 30) { 'Warnung' } else { 'OK' }
            Add-SsyCheck 'Lizenz & Software' 'Lizenzablauf' $g.Caption $st (L "Nächster Ablauf: $(([datetime]$exp).ToString('dd.MM.yyyy')) ($days Tage)" "Next expiry: $(Get-SsyDateText $exp) ($days days)") $(if ($st -ne 'OK') { (L 'Lizenz rechtzeitig verlängern - abgelaufene Lizenz stoppt Server' 'Renew the license in time - an expired license stops the servers') })
        }
        $vers = @($script:OwnServers | ForEach-Object { "$($_.ProductVersion) (Build $($_.ProductBuild))" } | Sort-Object -Unique)
        if ($vers.Count -gt 1) { Add-SsyCheck 'Lizenz & Software' 'Gleicher Versionsstand' $g.Caption 'Warnung' (L "Unterschiedliche Versionen: $($vers -join '; ')" "Different versions: $($vers -join '; ')") (L 'Alle Server auf denselben PSP-Stand bringen' 'Bring all servers to the same PSP level') }
        else { Add-SsyCheck 'Lizenz & Software' 'Gleicher Versionsstand' $g.Caption 'OK' (L "Alle Server auf $($vers -join '')" "All servers on $($vers -join '')") }
        # Mindest-PSP nur, wenn in der Konfiguration gesetzt (MinPsp) - Supportstände ändern sich, daher keine fest eingebaute Liste
        if ($script:T.MinPsp -gt 0) {
            foreach ($s in $script:OwnServers) {
                if ("$($s.ProductVersion)" -match 'PSP\s*(\d+)' -and [int]$Matches[1] -lt $script:T.MinPsp) { Add-SsyCheck 'Lizenz & Software' 'Mindest-PSP' $s.Caption 'Warnung' (L "$($s.ProductVersion) liegt unter dem vorgegebenen Mindeststand PSP $([int]$script:T.MinPsp)" "$($s.ProductVersion) is below the required minimum PSP $([int]$script:T.MinPsp)") (L 'Update auf einen aktuellen, unterstützten PSP planen (Release Notes und Kompatibilitätsliste von DataCore beachten)' 'Plan an update to a current, supported PSP (observe the DataCore release notes and compatibility list)') }
            }
        }
        if ($script:OwnServers.Count -lt 2) { Add-SsyCheck 'Verfügbarkeit' 'Anzahl Server' $g.Caption 'Info' (L "Gruppe hat $($script:OwnServers.Count) Server - keine synchrone Spiegelung möglich" "Group has $($script:OwnServers.Count) server(s) - no synchronous mirroring possible") '' }
        else { Add-SsyCheck 'Verfügbarkeit' 'Anzahl Server' $g.Caption 'OK' (L "$($script:OwnServers.Count) Server in der Gruppe" "$($script:OwnServers.Count) servers in the group") }
        if ($script:OwnServers.Count -eq 2) {
            $wit = Get-SsyData 'Verfügbarkeit' 'Witness (Get-DcsWitness)' { Get-DcsWitness }
            if ($null -eq $wit -and -not $g.DefaultWitness) { Add-SsyCheck 'Verfügbarkeit' 'Witness (Split-Brain-Schutz)' $g.Caption 'Info' (L 'Nicht prüfbar - Witness-Abfrage gescheitert' 'Not checkable - witness query failed') (L 'Witness in der DataCore-Konsole prüfen' 'Check the witness in the DataCore console') }
            elseif (-not $wit.Count -and -not $g.DefaultWitness) { Add-SsyCheck 'Verfügbarkeit' 'Witness (Split-Brain-Schutz)' $g.Caption 'Info' (L 'Kein Witness konfiguriert' 'No witness configured') (L 'Bei zwei Servern einen Witness einrichten, damit bei Verbindungsverlust automatisch die richtige Seite aktiv bleibt' 'With two servers, set up a witness so that the correct side automatically stays active if the connection is lost') }
            else { Add-SsyCheck 'Verfügbarkeit' 'Witness (Split-Brain-Schutz)' $g.Caption 'OK' (L 'Witness vorhanden' 'Witness present') }
        }
        if ("$($g.State)" -notmatch 'Present|Online|Healthy') { Add-SsyCheck 'Verfügbarkeit' 'Gruppenstatus' $g.Caption 'Warnung' "Status: $($g.State)" (L 'Gruppenstatus in der Konsole prüfen' 'Check the group status in the console') }
        $csAll = Get-SsyData 'Betrieb' 'Konfigurationsstatus (Get-DcsConfigurationState)' { Get-DcsConfigurationState }
        if ($null -ne $csAll) {
            $cs = $csAll | Select-Object -First 1
            if (-not $cs) { Add-SsyCheck 'Betrieb' 'Konfiguration synchron' $g.Caption 'Info' (L 'Nicht prüfbar - kein Konfigurationsstatus geliefert' 'Not checkable - no configuration state returned') '' }
            elseif ("$($cs.State)" -ne 'Synchronized') { Add-SsyCheck 'Betrieb' 'Konfiguration synchron' $g.Caption 'Warnung' (L "Konfigurationsstatus: $($cs.State)" "Configuration state: $($cs.State)") (L 'Konfiguration ist nicht auf allen Servern synchron - Verbindung zwischen den Servern prüfen' 'Configuration is not in sync on all servers - check the connection between the servers') }
            else { Add-SsyCheck 'Betrieb' 'Konfiguration synchron' $g.Caption 'OK' 'Synchronized' }
        }
    }
    Invoke-SsyStep 'Server & Cache' 'Server' {
        $rows = foreach ($s in $script:OwnServers) {
            if ("$($s.State)" -ne 'Online') { Add-SsyCheck 'Verfügbarkeit' 'Serverstatus' $s.Caption 'Kritisch' "Status: $($s.State)" (L 'Server und Dienst DataCore Executive prüfen' 'Check the server and the DataCore Executive service') }
            else { Add-SsyCheck 'Verfügbarkeit' 'Serverstatus' $s.Caption 'OK' 'Online' }
            if ($s.MaintenanceModeEnabled) { Add-SsyCheck 'Verfügbarkeit' 'Wartungsmodus' $s.Caption 'Warnung' (L 'Server ist im Wartungsmodus' 'Server is in maintenance mode') (L 'Wartungsmodus nach Abschluss der Arbeiten beenden' 'End maintenance mode when the work is finished') }
            if ("$($s.CacheState)" -notmatch '^Writeback') { Add-SsyCheck 'Server & Cache' 'Schreib-Cache-Modus' $s.Caption 'Kritisch' (L "Cache-Status: $($s.CacheState)" "Cache state: $($s.CacheState)") (L 'Write-Through kostet massiv Leistung: Ursache klären (Partner offline, USV, Speicher)' 'Write-through costs a lot of performance: find the cause (partner offline, UPS, storage)') }
            else { Add-SsyCheck 'Server & Cache' 'Schreib-Cache-Modus' $s.Caption 'OK' "$($s.CacheState)" }
            if ("$($s.PowerState)" -ne 'ACOnline') { Add-SsyCheck 'Server & Cache' 'Stromversorgung' $s.Caption 'Warnung' (L "Power-Status: $($s.PowerState)" "Power state: $($s.PowerState)") (L 'USV/Stromversorgung prüfen' 'Check the UPS/power supply') }
            else { Add-SsyCheck 'Server & Cache' 'Stromversorgung' $s.Caption 'OK' (L 'Netzbetrieb' 'On mains power') }
            if ("$($s.LogStatus)" -and "$($s.LogStatus)" -ne 'Operational') { Add-SsyCheck 'Server & Cache' 'Protokollierung' $s.Caption 'Warnung' "LogStatus: $($s.LogStatus)" (L 'Ereignisprotokollierung von DataCore prüfen (Platz auf C:, Dienst)' 'Check DataCore event logging (space on C:, service)') }
            if ($s.LicenseExceeded) { Add-SsyCheck 'Lizenz & Software' 'Lizenzkapazität' $s.Caption 'Kritisch' (L 'Lizenz überschritten' 'License exceeded') (L 'Kapazität erweitern oder Lizenz aufstocken' 'Expand capacity or upgrade the license') }
            if ($s.OutOfCompliance) { Add-SsyCheck 'Lizenz & Software' 'Server-Lizenz' $s.Caption 'Kritisch' (L 'Server außerhalb der Lizenzbedingungen' 'Server out of license compliance') (L 'Lizenz prüfen' 'Check the license') }
            $total = ConvertTo-SsyNumber $s.TotalSystemMemory; $avail = ConvertTo-SsyNumber $s.AvailableSystemMemory
            $cache = $null; $srvName = $s.Caption
            $cs1 = Get-SsyData 'Server & Cache' "Cache-Größe $srvName (Get-DcsServerCacheSize)" { Get-DcsServerCacheSize -Server $srvName }
            if ($cs1) { $cache = ConvertTo-SsyNumber ($cs1 | Select-Object -First 1) }
            if ($total) {
                $pct = [math]::Round(100 * $avail / $total, 1)
                $txt = (L "$([math]::Round($avail/1GB,2)) GB von $([math]::Round($total/1GB,1)) GB frei ($pct %)" "$([math]::Round($avail/1GB,2)) GB of $([math]::Round($total/1GB,1)) GB free ($pct %)")
                if ($pct -le $script:T.MemCritPct) { Add-SsyCheck 'Server & Cache' 'Freier Arbeitsspeicher' $s.Caption 'Kritisch' $txt (L 'RAM erweitern; DataCore-Cache und Windows brauchen Reserve' 'Add RAM; the DataCore cache and Windows need headroom') }
                elseif ($pct -le $script:T.MemWarnPct) { Add-SsyCheck 'Server & Cache' 'Freier Arbeitsspeicher' $s.Caption 'Warnung' $txt (L 'RAM erweitern oder Speicherverbraucher (z. B. ILDC/ZFS-Cache, andere Software) begrenzen' 'Add RAM or limit memory consumers (e.g. ILDC/ZFS cache, other software)') }
                else { Add-SsyCheck 'Server & Cache' 'Freier Arbeitsspeicher' $s.Caption 'OK' $txt }
                if ($cache) {
                    $cp = [math]::Round(100 * $cache / $total, 0)
                    $txt2 = (L "$([math]::Round($cache/1GB,2)) GB Cache ($cp % des RAM)" "$([math]::Round($cache/1GB,2)) GB cache ($cp % of RAM)")
                    if ($cache -lt 2GB) { Add-SsyCheck 'Server & Cache' 'Cache-Größe' $s.Caption 'Warnung' $txt2 (L 'Sehr kleiner Schreib-/Lesecache - RAM erweitern (DataCore-Empfehlung: großzügig RAM für Cache)' 'Very small read/write cache - add RAM (DataCore recommendation: generous RAM for cache)') }
                    else { Add-SsyCheck 'Server & Cache' 'Cache-Größe' $s.Caption 'OK' $txt2 }
                }
            }
            if ($s.IsVirtualMachine) { Add-SsyCheck 'Server & Cache' 'Plattform' $s.Caption 'Info' (L 'Virtueller SANsymphony-Server' 'Virtual SANsymphony server') (L 'RAM und CPU im Hypervisor reservieren, VMXNET3-NICs, Pass-Through für Speicher bevorzugen' 'Reserve RAM and CPU in the hypervisor, use VMXNET3 NICs, prefer pass-through for storage') }
            [pscustomobject]@{ Server = $s.Caption; Status = "$($s.State)"; Version = "$($s.ProductVersion)"; Build = "$($s.ProductBuild)"; Cache = "$($s.CacheState)"
                RAM = "$([math]::Round($total/1GB,1)) GB"; Frei = "$([math]::Round($avail/1GB,2)) GB"; CacheGröße = $(if ($cache) { "$([math]::Round($cache/1GB,1)) GB" }); CPU = "$($s.ProcessorInfo.NumberCores) $(L 'Kerne' 'cores')"
                VM = $s.IsVirtualMachine; IPs = "$($s.IpAddresses)" }
        }
        Add-SsyInventory (L "Servergruppe $($g.Caption) - Server" "Server group $($g.Caption) - servers") $rows
        $foreign = @($script:AllServers | Where-Object { $script:OwnIds -notcontains "$($_.Id)" })
        if ($foreign.Count) { Add-SsyInventory (L 'Server anderer Gruppen (Partner)' 'Servers of other groups (partners)') ($foreign | ForEach-Object { [pscustomobject]@{ Server = $_.Caption; Status = "$($_.State)" } }) }
    }
    Invoke-SsyStep 'Betrieb' 'Zeitsynchronisation' {
        if (Test-SsyOffline) { return }   # vergleicht mit der Uhr dieses Rechners - offline sinnlos
        foreach ($s in $script:OwnServers) {
            $t0 = [datetime]::UtcNow
            $st = Get-DcsServerTime -Server $s.Caption -ErrorAction Stop
            $t1 = [datetime]::UtcNow
            $mid = $t0.AddTicks(($t1 - $t0).Ticks / 2)
            $skew = [math]::Round([math]::Abs((([datetime]$st).ToUniversalTime() - $mid).TotalSeconds), 1)
            $txt = (L "Abweichung zu diesem Server: $skew s" "Offset to this server: $skew s")
            if ($skew -ge $script:T.TimeSkewCritSec) { Add-SsyCheck 'Betrieb' 'Uhrzeit synchron' $s.Caption 'Kritisch' $txt (L 'Zeitsynchronisation (NTP/Domäne) auf allen Servern einrichten' 'Set up time synchronization (NTP/domain) on all servers') }
            elseif ($skew -ge $script:T.TimeSkewWarnSec) { Add-SsyCheck 'Betrieb' 'Uhrzeit synchron' $s.Caption 'Warnung' $txt (L 'Zeitsynchronisation (NTP/Domäne) prüfen - abweichende Uhren erschweren Fehleranalyse und Replikation' 'Check time synchronization (NTP/domain) - clocks that differ complicate troubleshooting and replication') }
            else { Add-SsyCheck 'Betrieb' 'Uhrzeit synchron' $s.Caption 'OK' $txt }
        }
    }
    Invoke-SsyStep 'Betrieb' 'Konfigurationssicherung' {
        foreach ($s in $script:OwnServers) {
            $f = "$(Get-DcsBackUpFolder -Server $s.Caption -ErrorAction Stop)"
            if (-not $f) { Add-SsyCheck 'Betrieb' 'Konfigurationssicherung' $s.Caption 'Warnung' (L 'Kein Sicherungsordner für die DataCore-Konfiguration festgelegt' 'No backup folder set for the DataCore configuration') (L 'Sicherungsordner festlegen und Konfiguration regelmäßig sichern (Backup-DcsConfiguration)' 'Set a backup folder and back up the configuration regularly (Backup-DcsConfiguration)'); continue }
            if ("$($s.Id)" -eq $script:LocalServerId -and -not (Test-SsyOffline)) {
                $last = Get-SsyLatestBackup $f
                if (-not $last) { Add-SsyCheck 'Betrieb' 'Konfigurationssicherung' $s.Caption 'Warnung' (L "Ordner $f enthält keine DataCore-Sicherung (BACKUP_JJJJ_MM_TT_hh_mm_ss_<Server>)" "Folder $f contains no DataCore backup (BACKUP_YYYY_MM_DD_hh_mm_ss_<server>)") (L 'Konfiguration sichern (Backup-DcsConfiguration) und regelmäßig wiederholen' 'Back up the configuration (Backup-DcsConfiguration) and repeat regularly') }
                else {
                    $age = [int]((Get-Date) - $last.Time).TotalDays
                    $st = if ($age -gt $script:T.BackupWarnDays) { 'Warnung' } else { 'OK' }
                    Add-SsyCheck 'Betrieb' 'Konfigurationssicherung' $s.Caption $st (L "Letzte Sicherung: $($last.Name) vor $age Tag(en)" "Last backup: $($last.Name) $age day(s) ago") $(if ($st -ne 'OK') { (L 'Konfiguration nach jeder Änderung und regelmäßig sichern' 'Back up the configuration after every change and regularly') })
                }
            } else { Add-SsyCheck 'Betrieb' 'Konfigurationssicherung' $s.Caption 'OK' (L "Sicherungsordner: $f (Inhalt nur lokal prüfbar)" "Backup folder: $f (content can only be checked locally)") }
        }
    }
    Invoke-SsyStep 'Betrieb' 'Benachrichtigung' {
        $smtp = Get-SsyData 'Betrieb' 'E-Mail-Einstellungen (Get-DcsSMTPSettings)' { Get-DcsSMTPSettings }
        $sys = Get-SsyData 'Betrieb' 'Syslog-Einstellungen (Get-DcsSyslogSettings)' { Get-DcsSyslogSettings }
        $unknown = ($null -eq $smtp -or $null -eq $sys)
        $smtp = @($smtp | Where-Object { $_ }); $sys = @($sys | Where-Object { $_ })   # leere Rückgaben nicht als "eingerichtet" werten
        if (-not $smtp -and -not $sys -and -not $script:Group.SmtpSettings -and -not $script:Group.SyslogSettings -and $unknown) {
            Add-SsyCheck 'Betrieb' 'Alarmierung (E-Mail/Syslog)' $script:Group.Caption 'Info' (L 'Nicht prüfbar - Abfrage der Benachrichtigungseinstellungen gescheitert' 'Not checkable - query of the notification settings failed') (L 'E-Mail-/Syslog-Benachrichtigung in der DataCore-Konsole prüfen' 'Check e-mail/syslog notification in the DataCore console')
        } elseif (-not $smtp -and -not $sys -and -not $script:Group.SmtpSettings -and -not $script:Group.SyslogSettings) {
            Add-SsyCheck 'Betrieb' 'Alarmierung (E-Mail/Syslog)' $script:Group.Caption 'Warnung' (L 'Weder E-Mail- noch Syslog-Benachrichtigung eingerichtet' 'Neither e-mail nor syslog notification configured') (L 'SMTP oder Syslog einrichten, damit Ausfälle und Warnungen jemand erfährt' 'Set up SMTP or syslog so that someone learns about failures and warnings')
        } else { Add-SsyCheck 'Betrieb' 'Alarmierung (E-Mail/Syslog)' $script:Group.Caption 'OK' "$(if ($smtp -or $script:Group.SmtpSettings) { (L 'E-Mail ' 'E-mail ') })$(if ($sys -or $script:Group.SyslogSettings) { 'Syslog' })" }
        $tel = $script:Group.TelemetryStatusInfo
        if ($tel -and "$($tel.Status)" -and "$($tel.Status)" -ne 'Connected' -and "$($script:Group.Telemetry)" -eq 'Enabled') {
            Add-SsyCheck 'Betrieb' 'Telemetrie/Support-Verbindung' $script:Group.Caption 'Info' "Status: $($tel.Status) $($tel.Reason)" (L 'Internetzugang für DataCore Insight Services prüfen' 'Check internet access for DataCore Insight Services')
        }
    }
}
#endregion

#region Pools, Disks
function Test-SsyPoolsDisks {
    Invoke-SsyStep 'Pools & Disks' 'Pools' {
        $members = Get-SsyData 'Pools & Disks' 'Pool-Disks (Get-DcsPoolMember)' { Get-DcsPoolMember }
        $membersKnown = ($null -ne $members); if (-not $membersKnown) { $members = @() }
        $rows = foreach ($p in $script:Pools) {
            if ("$($p.PoolStatus)" -ne 'Running') { Add-SsyCheck 'Pools & Disks' 'Pool-Status' $p.ExtendedCaption 'Kritisch' "Status: $($p.PoolStatus)" (L 'Pool-Disks und Backend prüfen' 'Check the pool disks and backend') }
            else { Add-SsyCheck 'Pools & Disks' 'Pool-Status' $p.ExtendedCaption 'OK' 'Running' }
            if ("$($p.PoolMode)" -and "$($p.PoolMode)" -ne 'ReadWrite') { Add-SsyCheck 'Pools & Disks' 'Pool-Modus' $p.ExtendedCaption 'Warnung' (L "Modus: $($p.PoolMode)" "Mode: $($p.PoolMode)") (L 'Pool ist nicht beschreibbar - Ursache prüfen' 'Pool is not writable - find the cause') }
            $pc = Get-SsyPerf $p.Id
            $free = $null
            if ($pc -and $null -ne $pc.PercentAvailable) {
                $free = [double]$pc.PercentAvailable
                $txt = (L "$free % frei ($([math]::Round($pc.BytesAvailable/1GB,1)) GB von $([math]::Round($pc.BytesTotal/1GB,1)) GB)" "$free % free ($([math]::Round($pc.BytesAvailable/1GB,1)) GB of $([math]::Round($pc.BytesTotal/1GB,1)) GB)")
                $st = if ($free -le $script:T.PoolFreeCritPct) { 'Kritisch' } elseif ($free -le $script:T.PoolFreeWarnPct) { 'Warnung' } else { 'OK' }
                # Passenden DataCore-Monitor "Available space of Disk Pool <Pool>" berücksichtigen: Sein Schwellwert ist beim Kunden
                # eingestellt (z. B. 30 %). Sonst stünde "OK" neben einer Monitor-Warnung zum selben Pool (Feldtest).
                $pcap = "$($p.ExtendedCaption)"
                $mon = @($script:Monitors | Where-Object { $_ -and "$($_.Caption)" -match 'space' -and "$($_.ExtendedCaption)".EndsWith(" $pcap") -and "$($_.ExtendedCaption)" -match 'Pool' }) | Select-Object -First 1
                if ($mon) {
                    $script:CoveredMonitors["$($mon.ExtendedCaption)"] = $true
                    if ("$($mon.State)" -notin 'Healthy', 'Undefined') {
                        $mst = if ("$($mon.State)" -match 'Critical|Error|Failed') { 'Kritisch' } else { 'Warnung' }
                        if (@{ OK = 0; Warnung = 2; Kritisch = 3 }[$mst] -gt @{ OK = 0; Warnung = 2; Kritisch = 3 }[$st]) { $st = $mst }
                        $txt += (L "; DataCore-Monitor: $($mon.MessageText) (seit $($mon.TimeStamp))" "; DataCore monitor: $($mon.MessageText) (since $($mon.TimeStamp))")
                    }
                }
                $rec = switch ($st) { 'Kritisch' { (L 'Sofort Kapazität erweitern - voller Pool stoppt Schreibzugriffe' 'Expand capacity immediately - a full pool stops write access') } 'Warnung' { (L 'Kapazitätserweiterung planen' 'Plan a capacity expansion') } default { '' } }
                Add-SsyCheck 'Pools & Disks' 'Freie Kapazität' $p.ExtendedCaption $st $txt $rec
                if ($pc.BytesOverSubscribed -gt 0) { Add-SsyCheck 'Pools & Disks' 'Überbuchung' $p.ExtendedCaption 'Info' (L "$([math]::Round($pc.BytesOverSubscribed/1GB,1)) GB mehr vergeben als physisch vorhanden (Thin Provisioning)" "$([math]::Round($pc.BytesOverSubscribed/1GB,1)) GB more allocated than physically available (thin provisioning)") (L 'Belegung regelmäßig beobachten' 'Monitor the usage regularly') }
            } else { Add-SsyCheck 'Pools & Disks' 'Freie Kapazität' $p.ExtendedCaption 'Info' (L 'Nicht prüfbar - Leistungszähler des Pools liefern keine Kapazitätswerte' 'Not checkable - the pool performance counters return no capacity values') (L 'Belegung in der DataCore-Konsole prüfen' 'Check the usage in the DataCore console') }
            $pm = @($members | Where-Object { "$($_.DiskPoolId)" -eq "$($p.Id)" })
            foreach ($m in $pm | Where-Object { "$($_.MemberState)" -ne 'Healthy' }) { Add-SsyCheck 'Pools & Disks' 'Pool-Disk-Status' $m.ExtendedCaption 'Kritisch' "Status: $($m.MemberState)" (L 'Disk prüfen/ersetzen' 'Check/replace the disk') }
            $tiers = @($pm | ForEach-Object { $_.DiskTier } | Sort-Object -Unique)
            if ($pm.Count -eq 1) { Add-SsyCheck 'Pools & Disks' 'Disks im Pool' $p.ExtendedCaption 'Info' (L 'Pool besteht aus nur einer Disk' 'Pool consists of only one disk') (L 'Ausfallsicherheit hängt vollständig am Backend-RAID - sicherstellen, dass die Disk redundant ist' 'Resilience depends entirely on the backend RAID - make sure the disk is redundant') }
            if ($p.AutoTieringEnabled -and $tiers.Count -gt 1) { Add-SsyCheck 'Pools & Disks' 'Auto-Tiering' $p.ExtendedCaption 'OK' (L "Aktiv über $($tiers.Count) Tiers ($($tiers -join ', '))" "Active across $($tiers.Count) tiers ($($tiers -join ', '))") }
            [pscustomobject]@{ Pool = $p.ExtendedCaption; Status = "$($p.PoolStatus)"; Typ = "$($p.Type)"; Chunk = "$($p.ChunkSize)"; Tiering = $p.AutoTieringEnabled; Tiers = ($tiers -join ','); Disks = $(if ($membersKnown) { $pm.Count } else { '?' })
                Frei = $(if ($null -ne $free) { "$free %" }); Gesamt = $(if ($pc) { '{0:N1} GB' -f ($pc.BytesTotal / 1GB) }); Dedup = "$($p.DeduplicationState)"; Verschlüsselt = $p.HasEncryption }
        }
        Add-SsyInventory (L 'Disk-Pools' 'Disk pools') $rows
    }
    Invoke-SsyStep 'Pools & Disks' 'Physische Disks' {
        $rows = foreach ($d in $script:PDisks) {
            $srv = Get-SsyServerFromCaption $d.ExtendedCaption
            if ("$($d.Type)" -eq 'Pool' -or $d.PoolMemberId) {
                if ("$($d.DiskStatus)" -ne 'Online') { Add-SsyCheck 'Pools & Disks' 'Disk-Status' $d.ExtendedCaption 'Kritisch' "Status: $($d.DiskStatus)" (L 'Disk/Pfad prüfen' 'Check the disk/path') }
                if ("$($d.SmartStatus)" -match 'Fail|Bad|Critical|Predict') { Add-SsyCheck 'Pools & Disks' 'S.M.A.R.T.' $d.ExtendedCaption 'Kritisch' "SMART: $($d.SmartStatus)" (L 'Disk vorsorglich ersetzen' 'Replace the disk as a precaution') }
                if ("$($d.PresenceStatus)" -ne 'Present') { Add-SsyCheck 'Pools & Disks' 'Disk vorhanden' $d.ExtendedCaption 'Kritisch' "Presence: $($d.PresenceStatus)" (L 'Disk fehlt - Verkabelung/Controller prüfen' 'Disk missing - check cabling/controller') }
            } elseif ("$($d.Type)" -notmatch 'Mirror|Client|Proxy|Remote|Replication|Witness|Rollback|Stream' -and -not $d.IsBootDisk -and -not $d.InUse -and -not $d.Partitioned -and "$($d.PresenceStatus)" -eq 'Present') {
                Add-SsyCheck 'Pools & Disks' 'Ungenutzte Disk' $d.ExtendedCaption 'Info' (L "$(Format-SsyGB $d.Size) unpartitioniert und ungenutzt ($($d.BusType))" "$(Format-SsyGB $d.Size) unpartitioned and unused ($($d.BusType))") (L 'Bei Bedarf einem Pool hinzufügen' 'Add to a pool if needed')
            }
            [pscustomobject]@{ Disk = $d.Caption; Server = $srv; Typ = "$($d.Type)"; Größe = (Format-SsyGB $d.Size); Bus = "$($d.BusType)"; SSD = $d.IsSolidState; Status = "$($d.DiskStatus)"; SMART = "$($d.SmartStatus)"; Pool = [bool]$d.PoolMemberId; Inquiry = "$($d.InquiryData)".Trim() }
        }
        Add-SsyInventory (L 'Physische Disks' 'Physical disks') $rows
    }
}
#endregion

#region vDisks, Spiegel, Host-Pfade
function Test-SsyVirtualDisks {
    Invoke-SsyStep 'vDisks & Spiegel' 'Virtuelle Disks' {
        $profiles = @{}; foreach ($sp in @(Get-SsyData 'vDisks & Spiegel' 'Speicherprofile (Get-DcsStorageProfile)' { Get-DcsStorageProfile })) { if ($sp) { $profiles["$($sp.Id)"] = $sp.Caption } }
        $ownVd = @{}
        $rows = foreach ($v in $script:VDisks) {
            $sz = Format-SsyGB $v.Size
            $mine = @($script:LDisks | Where-Object { "$($_.VirtualDiskId)" -eq "$($v.Id)" -and $script:OwnNames -contains (Get-SsyServerFromCaption $_.ExtendedCaption) })
            if (-not $mine.Count) { continue }   # vDisk gehört zu anderer Gruppe
            $ownVd["$($v.Id)"] = $true
            if ("$($v.DiskStatus)" -ne 'Online') { Add-SsyCheck 'vDisks & Spiegel' 'vDisk-Status' $v.Caption 'Kritisch' "Status: $($v.DiskStatus)" (L 'Spiegelstatus, Logical Disks und Pools prüfen' 'Check the mirror state, logical disks and pools') }
            else { Add-SsyCheck 'vDisks & Spiegel' 'vDisk-Status' $v.Caption 'OK' "Online, $($v.Type), $sz" }
            if ($v.Offline -or $v.Disabled) { Add-SsyCheck 'vDisks & Spiegel' 'vDisk deaktiviert' $v.Caption 'Warnung' "Offline=$($v.Offline) Disabled=$($v.Disabled)" (L 'Prüfen, ob gewollt' 'Check whether this is intended') }
            if ("$($v.Type)" -match 'NonMirrored|Single') { Add-SsyCheck 'Verfügbarkeit' 'Spiegelung' $v.Caption 'Info' (L 'vDisk ist nicht gespiegelt - fällt ihr Server aus, ist sie nicht erreichbar' 'vDisk is not mirrored - if its server fails, it is unavailable') (L 'Für produktive Daten gespiegelte vDisks verwenden' 'Use mirrored vDisks for production data') }
            if ($v.WriteThrough) { Add-SsyCheck 'vDisks & Spiegel' 'Write-Through erzwungen' $v.Caption 'Warnung' (L 'vDisk arbeitet ohne Schreib-Cache' 'vDisk runs without write cache') (L 'Prüfen, ob gewollt - kostet deutlich Latenz' 'Check whether this is intended - costs significant latency') }
            if ((Test-SsyProp $v 'IsServed') -and -not $v.IsServed) { Add-SsyCheck 'vDisks & Spiegel' 'An Host ausgeliefert' $v.Caption 'Info' (L 'vDisk ist keinem Host zugeordnet' 'vDisk is not assigned to any host') (L 'Ungenutzte vDisk? Ggf. löschen oder zuordnen' 'Unused vDisk? Delete or assign it if appropriate') }
            if ($v.ManualRecovery) { Add-SsyCheck 'vDisks & Spiegel' 'Manuelle Wiederherstellung' $v.Caption 'Info' (L 'Spiegel-Recovery muss manuell gestartet werden' 'Mirror recovery must be started manually') (L 'Nach Ausfällen Recovery in der Konsole anstoßen' 'Start the recovery in the console after failures') }
            foreach ($l in $mine) {
                if ("$($l.Failure)" -and "$($l.Failure)" -ne 'Healthy') { Add-SsyCheck 'vDisks & Spiegel' 'Logical-Disk-Fehler' $l.ExtendedCaption 'Kritisch' "Failure: $($l.Failure)" (L 'Backend/Pool dieser Seite prüfen' 'Check the backend/pool of this side') }
                if ("$($l.DataStatus)" -and "$($l.DataStatus)" -ne 'UpToDate') { Add-SsyCheck 'vDisks & Spiegel' 'Datenstand Spiegelseite' $l.ExtendedCaption 'Warnung' "DataStatus: $($l.DataStatus)" (L 'Spiegelseite ist nicht aktuell - Recovery/Resync prüfen' 'Mirror side is not up to date - check recovery/resync') }
                if ("$($l.PresenceStatus)" -ne 'Present') { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelseite vorhanden' $l.ExtendedCaption 'Kritisch' "Presence: $($l.PresenceStatus)" (L 'Server/Pool dieser Seite prüfen' 'Check the server/pool of this side') }
                if ($l.MirrorAccessDisabled) { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelzugriff' $l.ExtendedCaption 'Warnung' (L 'Spiegelzugriff deaktiviert' 'Mirror access disabled') (L 'Prüfen, ob gewollt' 'Check whether this is intended') }
                if ($l.WitnessContactFailed) { Add-SsyCheck 'Verfügbarkeit' 'Witness erreichbar' $l.ExtendedCaption 'Warnung' (L 'Witness nicht erreichbar' 'Witness not reachable') (L 'Witness-Verbindung prüfen' 'Check the witness connection') }
                $pc = Get-SsyPerf $l.Id
                if ($pc -and $pc.BytesToRecover -gt 0) { Add-SsyCheck 'vDisks & Spiegel' 'Spiegel-Resynchronisation' $l.ExtendedCaption 'Warnung' (L "Resync läuft: $([math]::Round($pc.BytesToRecover/1GB,2)) GB offen ($($pc.PercentRecovered) %)" "Resync running: $([math]::Round($pc.BytesToRecover/1GB,2)) GB outstanding ($($pc.PercentRecovered) %)") (L 'Während des Resync ist die Redundanz eingeschränkt; Backend und Spiegelnetz sind zusätzlich belastet' 'Redundancy is reduced during the resync; backend and mirror network carry extra load') }
            }
            [pscustomobject]@{ vDisk = $v.Caption; Typ = "$($v.Type)"; Größe = $sz; Status = "$($v.DiskStatus)"; Ausgeliefert = $v.IsServed; Profil = $profiles["$($v.StorageProfileId)"]; Recovery = "$($v.RecoveryPriority)"
                WriteThrough = $v.WriteThrough; Seiten = (($mine | ForEach-Object { "$(Get-SsyServerFromCaption $_.ExtendedCaption):$($_.DataStatus)" }) -join ', ') }
        }
        Add-SsyInventory (L 'Virtuelle Disks' 'Virtual disks') $rows
        $mir = Get-SsyData 'vDisks & Spiegel' 'Spiegelbeziehungen (Get-DcsMirror)' { Get-DcsMirror }
        if ($null -eq $mir) { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelzustand' $script:Group.Caption 'Info' (L 'Nicht prüfbar - Spiegelbeziehungen konnten nicht gelesen werden (Datenstand je Seite siehe oben)' 'Not checkable - mirror relationships could not be read (data status per side see above)') (L 'Spiegelstatus in der DataCore-Konsole prüfen' 'Check the mirror state in the DataCore console'); $mir = @() }
        $mir = @($mir | Where-Object { -not "$($_.VirtualDiskId)" -or $ownVd.ContainsKey("$($_.VirtualDiskId)") })   # nur Spiegel dieser Gruppe
        foreach ($m in $mir) {
            $vd = $script:VDisks | Where-Object { "$($_.Id)" -eq "$($m.VirtualDiskId)" } | Select-Object -First 1
            $name = if ($vd) { $vd.Caption } else { $m.Caption }
            $rec = @("$($m.FirstRecovery)", "$($m.SecondRecovery)") | Where-Object { $_ -and $_ -notmatch '^(NoRecoveryNeeded|Undefined|None)$' }
            if ("$($m.DataStatus)" -ne 'UpToDate') { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelzustand' $name 'Warnung' "DataStatus: $($m.DataStatus)" (L 'Spiegel ist nicht synchron' 'Mirror is not in sync') }
            elseif ($rec) { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelzustand' $name 'Warnung' "Recovery: $($rec -join ', ')" (L 'Recovery läuft oder steht aus' 'Recovery is running or pending') }
        }
        if ($mir.Count -and -not @($script:Checks.ToArray() | Where-Object { $_.Check -eq 'Spiegelzustand' }).Count) { Add-SsyCheck 'vDisks & Spiegel' 'Spiegelzustand' $script:Group.Caption 'OK' (L "$($mir.Count) Spiegelbeziehung(en) synchron" "$($mir.Count) mirror relationship(s) in sync") }
    }
}

# Spiegelpfade und Server-Ports - unabhängig vom Transport (FC, iSCSI) und auch offline prüfbar, da nur DataCore-Daten.
# Port-Verbindungen zwischen zwei Servern der Gruppe heißen "<Port> on <Server A> to <Port> on <Server B>" (Feldtest FC).
function Test-SsyFabric {
    Invoke-SsyStep 'Spiegelstrecke' 'Spiegelpfade' {
        if ($script:OwnServers.Count -lt 2) { return }
        $pairs = @{}
        foreach ($pc in $script:PortConns) {
            $sides = "$($pc.Caption)" -split ' to '
            if ($sides.Count -ne 2) { continue }
            $a = Get-SsyServerFromCaption $sides[0]; $b = Get-SsyServerFromCaption $sides[1]
            if (-not $a -or -not $b -or $a -eq $b -or $script:OwnNames -notcontains $a -or $script:OwnNames -notcontains $b) { continue }
            # Nur Spiegelpfade zählen: Im HCI-Betrieb melden sich die Server auch als Host an den Frontend-Ports des Partners an
            # (Feldtest iSCSI-HCI: 4 Spiegel- + 4 Frontend-Verbindungen wurden als "8 Spiegelpfade" gezählt). Maßgeblich ist die Rolle
            # der Zielseite (nicht des Initiators - der Microsoft-iSCSI-Initiator trägt selbst die Rolle Mirror). Unbekannte Ports: mitzählen.
            $tgt = @(foreach ($sd in $sides) { $script:Ports | Where-Object { "$($_.ExtendedCaption)" -eq $sd -and "$($_.PortMode)" -ne 'Initiator' } | Select-Object -First 1 })
            $roles = @($tgt | Where-Object { $_.ServerPortProperties } | ForEach-Object { "$($_.ServerPortProperties.Role)" })
            if ($roles.Count -and -not @($roles | Where-Object { $_ -match 'Mirror' }).Count) { continue }
            $k =(@($a, $b) | Sort-Object) -join ' <-> '
            if (-not $pairs[$k]) { $pairs[$k] = @() }
            $pairs[$k] += [pscustomobject]@{ Caption = "$($pc.Caption)"; Connected = [bool]$pc.Connected }
        }
        $mirrored = @($script:VDisks | Where-Object { "$($_.Type)" -match 'Mirror' }).Count
        foreach ($srvPair in @(for ($i = 0; $i -lt $script:OwnNames.Count; $i++) { for ($j = $i + 1; $j -lt $script:OwnNames.Count; $j++) { (@($script:OwnNames[$i], $script:OwnNames[$j]) | Sort-Object) -join ' <-> ' } })) {
            $p = @($pairs[$srvPair]); $up = @($p | Where-Object Connected); $down = @($p | Where-Object { -not $_.Connected })
            if (-not $p.Count) {
                if ($mirrored) { Add-SsyCheck 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' $srvPair 'Warnung' (L 'Keine Port-Verbindung zwischen diesen Servern gefunden' 'No port connection found between these servers') (L 'Spiegelpfade in der DataCore-Konsole prüfen (Ports mit Rolle Mirror, Zoning/Netz)' 'Check the mirror paths in the DataCore console (ports with role Mirror, zoning/network)') }
                continue
            }
            if (-not $up.Count) { Add-SsyCheck 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' $srvPair 'Kritisch' (L "Kein Spiegelpfad verbunden ($($p.Count) konfiguriert)" "No mirror path connected ($($p.Count) configured)") (L 'Gespiegelte vDisks können nicht synchron bleiben - Spiegelports, Kabel/Zoning bzw. Netz sofort prüfen' 'Mirrored vDisks cannot stay in sync - check mirror ports, cabling/zoning or network immediately') }
            elseif ($up.Count -lt 2) { Add-SsyCheck 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' $srvPair 'Warnung' (L "Nur ein Spiegelpfad verbunden: $($up[0].Caption)" "Only one mirror path connected: $($up[0].Caption)") (L 'Zweiten Spiegelpfad über getrennte Karte und Switch/Fabric einrichten - fällt der eine aus, laufen die Spiegel nicht mehr synchron' 'Set up a second mirror path over a separate NIC and switch/fabric - if the one path fails, the mirrors are no longer in sync') }
            else { Add-SsyCheck 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' $srvPair 'OK' (L "$($up.Count) Spiegelpfade verbunden" "$($up.Count) mirror paths connected") }
            foreach ($d in $down) { Add-SsyCheck 'Spiegelstrecke' 'Spiegelpfad getrennt' $d.Caption 'Warnung' (L 'Konfigurierte Port-Verbindung ist nicht verbunden' 'Configured port connection is not connected') (L 'Port, Kabel/Zoning bzw. iSCSI-Anmeldung prüfen' 'Check the port, cabling/zoning or iSCSI login') }
        }
    }
    Invoke-SsyStep 'Netzwerk' 'Server-Ports' {
        foreach ($p in $script:Ports | Where-Object { $script:OwnIds -contains "$($_.HostId)" -and "$($_.PortType)" -match 'Fibre' -and "$($_.PortMode)" -ne 'Initiator' -and $_.ServerPortProperties -and "$($_.ServerPortProperties.Role)" -match 'Frontend|Mirror' }) {
            if (-not $p.Connected) { Add-SsyCheck 'Netzwerk' 'FC-Port ohne Link' $p.ExtendedCaption 'Warnung' (L "Rolle $($p.ServerPortProperties.Role), nicht verbunden" "Role $($p.ServerPortProperties.Role), not connected") (L 'Kabel, SFP und Switch-Port prüfen - oder Rolle entfernen, wenn der Port bewusst nicht genutzt wird' 'Check cable, SFP and switch port - or remove the role if the port is deliberately unused') }
        }
    }
}

# Port-Verbindungen sind je nach Richtung des Sitzungsaufbaus "Ziel to Initiator" oder "Initiator to Ziel" benannt
# (Feldtest iSCSI-HCI: beide Schreibweisen in derselben Gruppe) - deshalb beide Richtungen nachschlagen.
function Get-SsyPortConn([hashtable]$Connected, [string]$PortA, [string]$PortB) {
    $pc = $Connected["$PortA to $PortB"]; if (-not $pc) { $pc = $Connected["$PortB to $PortA"] }; $pc
}
# Pfade eines Hosts (oder eines DataCore-Servers, der vDisks selbst nutzt) je vDisk bewerten. Liefert die Pfadzeilen.
function Test-SsyVdiskPaths([string]$HostName, [string[]]$PortNames, $Vlun, [hashtable]$Connected) {
    $myVl = @($Vlun | Where-Object { $PortNames -contains (("$($_.Caption)" -split ' \| ')[0]) })
    $paths = @(foreach ($vl in $myVl) {
        $parts = "$($vl.Caption)" -split ' \| '
        $ld = $script:LDisks | Where-Object { "$($_.Id)" -eq "$($vl.LogicalDiskId)" } | Select-Object -First 1
        $vd = if ($ld) { $script:VDisks | Where-Object { "$($_.Id)" -eq "$($ld.VirtualDiskId)" } | Select-Object -First 1 }
        $pc = Get-SsyPortConn $Connected $parts[1] $parts[0]
        $ips = ''
        if ($pc) { $ips = (@(foreach ($d in @($pc.PortADescriptor, $pc.PortBDescriptor)) { if ($d) { foreach ($cc in $d.Connections) { "$(Get-SsyCleanIp $cc.InitiatorIpAddress)->$(Get-SsyCleanIp $cc.TargetIpAddress)" } } }) -join ', ') }
        [pscustomobject]@{ Host = $HostName; vDisk = $(if ($vd) { $vd.Caption } else { '?' }); Initiator = $parts[0]; Ziel = $parts[1]; Server = (Get-SsyServerFromCaption $parts[1]); LUN = "$($vl.Lun)"
            Aktiv = [bool]$pc; Freigegeben = $vl.Enabled; Verbindung = $ips; Zugriff = "$($vl.Access)" }
    })
    $singlePath = @()   # vDisks mit nur einem aktiven Pfad je Server - einmal je Host melden, nicht je vDisk
    foreach ($g in $paths | Group-Object vDisk) {
        $tot = $g.Count; $act = @($g.Group | Where-Object { $_.Aktiv -and $_.Freigegeben }).Count
        $srvAct = @($g.Group | Where-Object { $_.Aktiv -and $_.Freigegeben } | ForEach-Object { $_.Server } | Sort-Object -Unique)
        $srvAll = @($g.Group | ForEach-Object { $_.Server } | Sort-Object -Unique)
        $o = "$HostName / $($g.Name)"
        if ($act -eq 0) { Add-SsyCheck 'Host-Pfade' 'Aktive Pfade je vDisk' $o 'Kritisch' (L "0 von $tot Pfaden aktiv" "0 of $tot paths active") (L 'Host erreicht die vDisk nicht: iSCSI-Sessions, Netz und Mapping prüfen' 'Host cannot reach the vDisk: check iSCSI sessions, network and mapping') }
        elseif ($act -lt $tot) {
            $down = @($g.Group | Where-Object { -not ($_.Aktiv -and $_.Freigegeben) } | ForEach-Object { $_.Ziel })
            Add-SsyCheck 'Host-Pfade' 'Aktive Pfade je vDisk' $o 'Warnung' (L "$act von $tot Pfaden aktiv; ohne Verbindung: $($down -join ', ')" "$act of $tot paths active; not connected: $($down -join ', ')") (L 'Fehlende iSCSI-Sessions herstellen (Netz, Subnetze, VMkernel-Ports/Initiator-IPs, Discovery, Rescan)' 'Establish the missing iSCSI sessions (network, subnets, VMkernel ports/initiator IPs, discovery, rescan)')
        } else { Add-SsyCheck 'Host-Pfade' 'Aktive Pfade je vDisk' $o 'OK' (L "$act von $tot Pfaden aktiv" "$act of $tot paths active") }
        if ($srvAll.Count -ge 2 -and $srvAct.Count -lt 2) { Add-SsyCheck 'Verfügbarkeit' 'Host erreicht beide Spiegelseiten' $o 'Warnung' (L "Aktive Pfade nur zu: $($srvAct -join ', ')" "Active paths only to: $($srvAct -join ', ')") (L 'Fällt dieser Server aus, verliert der Host die vDisk - Pfade zum zweiten Server herstellen' 'If this server fails, the host loses the vDisk - establish paths to the second server') }
        elseif ($srvAll.Count -ge 2 -and $act -lt 4 -and $act -eq $srvAct.Count) { $singlePath += "$($g.Name)" }
    }
    if ($singlePath.Count) {
        $all = @($paths | ForEach-Object { $_.vDisk } | Sort-Object -Unique).Count
        $which = if ($singlePath.Count -eq $all) { (L "alle $all vDisks" "all $all vDisks") } else { (L "$($singlePath.Count) von $all vDisks: $($singlePath -join ', ')" "$($singlePath.Count) of $all vDisks: $($singlePath -join ', ')") }
        Add-SsyCheck 'Host-Pfade' 'Pfade je Server' $HostName 'Info' (L "Je Server nur ein aktiver Pfad ($which)" "Only one active path per server ($which)") (L 'Fällt der eine Port/die Karte/der Switch-Pfad zu einem Server aus, läuft der Host nur noch über den Spiegelpartner - ein zweiter Pfad je Server erhöht die Ausfallsicherheit' 'If the one port/NIC/switch path to a server fails, the host runs only via the mirror partner - a second path per server improves resilience')
    }
    Add-SsyInventory (L "Host-Pfade: $HostName" "Host paths: $HostName") $paths
    , $paths
}
function Test-SsyHostPaths {
    Invoke-SsyStep 'Host-Pfade' 'Hosts' {
        $clients = Get-SsyData 'Host-Pfade' 'Hosts (Get-DcsClient)' { Get-DcsClient }
        if ($null -eq $clients) { Add-SsyCheck 'Host-Pfade' 'Hosts' $script:Group.Caption 'Info' (L 'Nicht prüfbar - Hosts konnten nicht gelesen werden; Pfadprüfungen entfallen' 'Not checkable - hosts could not be read; path checks skipped') (L 'Host-Pfade in der DataCore-Konsole prüfen' 'Check the host paths in the DataCore console'); return }
        $vlun = @(Get-DcsVirtualLogicalUnit | Where-Object { "$($_.Type)" -eq 'Client' })
        $connected = @{}
        foreach ($pc in $script:PortConns) { if ($pc.Connected) { $connected["$($pc.Caption)"] = $pc } }
        foreach ($c in $clients) {
            $obj = $c.ExtendedCaption
            if ("$($c.ConnectionState)" -and "$($c.ConnectionState)" -notmatch 'Connected') { Add-SsyCheck 'Host-Pfade' 'Host-Verbindung (vCenter)' $obj 'Warnung' "ConnectionState: $($c.ConnectionState)" (L 'Host im vCenter prüfen' 'Check the host in vCenter') }
            if ($c.InMaintenanceMode) { Add-SsyCheck 'Host-Pfade' 'Host im Wartungsmodus' $obj 'Info' (L 'Host ist im Wartungsmodus' 'Host is in maintenance mode') '' }
            if ((Test-SsyProp $c 'MpioCapable') -and -not $c.MpioCapable) { Add-SsyCheck 'Host-Pfade' 'Multipathing' $obj 'Warnung' (L 'Host ist nicht als MPIO-fähig markiert' 'Host is not marked as MPIO-capable') (L 'MPIO auf dem Host aktivieren und Host-Eigenschaft in DataCore setzen' 'Enable MPIO on the host and set the host property in DataCore') }
            if ($c.PSObject.Properties['AluaSupport'] -and -not $c.AluaSupport) { Add-SsyCheck 'Host-Pfade' 'ALUA' $obj 'Info' (L 'ALUA nicht aktiv' 'ALUA not active') (L 'Für bevorzugte Pfade ALUA aktivieren (Host-Typ passend wählen)' 'Enable ALUA for preferred paths (choose a matching host type)') }
            $hpNames = @($script:Ports | Where-Object { "$($_.HostId)" -eq "$($c.Id)" } | ForEach-Object { $_.ExtendedCaption })
            $paths = Test-SsyVdiskPaths $c.Caption $hpNames $vlun $connected
            # Initiator-IPs des Hosts
            $hostIps = @(); $cross = @()
            foreach ($pc in $script:PortConns | Where-Object { $_.Connected -and @("$($_.Caption)" -split ' to ' | Where-Object { $hpNames -contains $_ }).Count }) {
                foreach ($d in @($pc.PortADescriptor, $pc.PortBDescriptor)) {
                    if (-not $d) { continue }
                    foreach ($cc in $d.Connections) {
                        $src = Get-SsyCleanIp $cc.InitiatorIpAddress; $dst = Get-SsyCleanIp $cc.TargetIpAddress
                        if ($src -and $src -ne '0.0.0.0') { $hostIps += $src }
                        $n = $script:Nics | Where-Object { $_.IP -eq $dst -and -not $_.Missing } | Select-Object -First 1
                        if ($n -and $src -and $src -ne '0.0.0.0' -and -not (Test-SsyInSubnet $src $n.Subnet)) { $cross += "$src->$dst" }
                    }
                }
            }
            $hostIps = @($hostIps | Sort-Object -Unique)
            if ($hostIps.Count -eq 1 -and @($paths).Count -ge 2) { Add-SsyCheck 'Host-Pfade' 'Initiator-IPs des Hosts' $c.Caption 'Warnung' (L "Alle Sessions kommen von einer einzigen IP ($($hostIps[0]))" "All sessions come from a single IP ($($hostIps[0]))") (L 'Zweiten iSCSI-Netzwerkport (z. B. VMkernel) im zweiten Netz anlegen, damit ein NIC-/Switch-Ausfall nicht alle Pfade trifft' 'Create a second iSCSI network port (e.g. VMkernel) in the second network so that a NIC/switch failure does not affect all paths') }
            elseif ($hostIps.Count -ge 2) { Add-SsyCheck 'Host-Pfade' 'Initiator-IPs des Hosts' $c.Caption 'OK' ($hostIps -join ', ') }
            if ($cross) { Add-SsyCheck 'Host-Pfade' 'Sessions im passenden Subnetz' $c.Caption 'Warnung' (L "Sessions über Kreuz (Quelle nicht im Subnetz des Ziels): $($cross -join ', ')" "Crossed sessions (source not in the subnet of the target): $($cross -join ', ')") (L 'Host-seitig jedem Netz einen eigenen iSCSI-Port mit passender Netzmaske geben' 'On the host, give each network its own iSCSI port with a matching netmask') }
        }
        Add-SsyInventory 'Hosts' @($clients | ForEach-Object { [pscustomobject]@{ Host = $_.ExtendedCaption; Typ = "$($_.Type)"; Version = "$($_.Description)"; Status = "$($_.State)"; MPIO = $_.MpioCapable; ALUA = $_.AluaSupport; Pfadrichtlinie = "$($_.PathPolicy)" } })
        # Hyperkonvergent (HCI): vDisks werden an die DataCore-Server selbst ausgeliefert - der Initiator-Port gehört dem Server, nicht einem Host.
        # Diese Pfade wie Host-Pfade bewerten (Feldtest iSCSI-HCI: ohne registrierte Hosts lief die Pfadprüfung sonst ins Leere).
        # Spiegelpfade (VLU-Typ Mirror) sind oben bereits ausgefiltert.
        $hci = @()
        foreach ($s in $script:OwnServers) {
            $spNames = @($script:Ports | Where-Object { "$($_.HostId)" -eq "$($s.Id)" } | ForEach-Object { $_.ExtendedCaption })
            if (-not @($vlun | Where-Object { $spNames -contains (("$($_.Caption)" -split ' \| ')[0]) }).Count) { continue }
            $hci += $s.Caption
            $null = Test-SsyVdiskPaths "$($s.Caption) $(L '(als Host)' '(as host)')" $spNames $vlun $connected
        }
        if (-not $clients.Count) {
            if ($hci.Count) { Add-SsyCheck 'Host-Pfade' 'Hosts' $script:Group.Caption 'OK' (L "Keine externen Hosts - vDisks werden an die DataCore-Server selbst ausgeliefert (hyperkonvergent): $($hci -join ', ')" "No external hosts - vDisks are served to the DataCore servers themselves (hyperconverged): $($hci -join ', ')") }
            else { Add-SsyCheck 'Host-Pfade' 'Hosts' $script:Group.Caption 'Info' (L 'Keine Hosts registriert' 'No hosts registered') '' }
        }
    }
}
#endregion

#region Replikation, Snapshots, Monitore, Alarme
function Test-SsyProtection {
    Invoke-SsyStep 'Replikation & Schutz' 'Replikation' {
        $partners = @(Get-DcsServerGroup | Where-Object { -not $_.OurGroup })
        if ($partners.Count -and -not $script:Repl.Count -and -not $script:ReplUnknown) { Add-SsyCheck 'Replikation & Schutz' 'Replikation eingerichtet' ($partners.Caption -join ', ') 'Info' (L 'Partnergruppe verbunden, aber keine Replikation' 'Partner group connected, but no replication') (L 'Replikation für schutzbedürftige vDisks anlegen' 'Create replication for vDisks that need protection') }
        if (-not $partners.Count) { Add-SsyCheck 'Replikation & Schutz' 'Disaster Recovery' $script:Group.Caption 'Info' (L 'Keine Partnergruppe für Replikation' 'No partner group for replication') (L 'Für Standortausfälle Replikation an zweiten Standort erwägen' 'Consider replication to a second site to cover site failures') }
        $rows = foreach ($r in $script:Repl) {
            $state = "$($r.ReplicationState)"; $fail = "$($r.FailureStatus)"; $xfer = "$($r.TransferStatus)"
            $pc = Get-SsyPerf $r.Id
            $lag = if ($pc) { [double]$pc.TimeLag } else { $null }
            $init = if ($pc) { $pc.InitializationPercentage } else { $null }
            $toSend = if ($pc) { [math]::Round($pc.BytesToSend / 1MB, 1) } else { $null }
            $buf = if ($pc) { $pc.ReplicationBufferPercentFreeSpace } else { $null }
            $txt = (L "Status: $state; Übertragung: $xfer; Fehler: $(if ($fail) { $fail } else { 'keine' })" "Status: $state; transfer: $xfer; failure: $(if ($fail) { $fail } else { 'none' })") + $(if ($null -ne $init -and $state -match 'Init') { L "; Initialisierung $init %" "; initialization $init %" }) + $(if ($toSend) { L "; $toSend MB ausstehend" "; $toSend MB pending" })
            if ($r.Paused) { Add-SsyCheck 'Replikation & Schutz' 'Replikationsstatus' $r.Caption 'Warnung' (L "$txt; pausiert" "$txt; paused") (L 'Replikation fortsetzen, sonst wächst der Rückstand' 'Resume the replication, otherwise the lag grows') }
            elseif ($fail -and $fail -notmatch '^(None|Ok|NoFailure)$') { Add-SsyCheck 'Replikation & Schutz' 'Replikationsstatus' $r.Caption 'Warnung' $txt (L 'Verbindung zur Partnergruppe und Replikationspuffer prüfen' 'Check the connection to the partner group and the replication buffer') }
            elseif ("$($r.InitializationFailureStatus)" -and "$($r.InitializationFailureStatus)" -ne 'NoFailure') { Add-SsyCheck 'Replikation & Schutz' 'Replikationsstatus' $r.Caption 'Warnung' (L "$txt; Initialisierungsfehler: $($r.InitializationFailureStatus)" "$txt; initialization failure: $($r.InitializationFailureStatus)") (L 'Initialisierung neu starten' 'Restart the initialization') }
            elseif ($state -match 'Init') { Add-SsyCheck 'Replikation & Schutz' 'Replikationsstatus' $r.Caption 'Info' $txt (L 'Erstkopie läuft - erzeugt zusätzliche Last auf Quelle und Netz; Ziel ist erst danach nutzbar' 'Initial copy running - creates extra load on source and network; the target is usable only afterwards') }
            else { Add-SsyCheck 'Replikation & Schutz' 'Replikationsstatus' $r.Caption 'OK' $txt }
            if ($null -ne $lag -and $lag -gt $script:T.ReplLagWarnSec -and $state -notmatch 'Init') { Add-SsyCheck 'Replikation & Schutz' 'Replikationsrückstand' $r.Caption 'Warnung' (L "Zeitversatz $([math]::Round($lag/60,1)) min" "Time lag $([math]::Round($lag/60,1)) min") (L 'Bandbreite zur DR-Seite und Puffer prüfen - bei Ausfall gingen diese Daten verloren' 'Check the bandwidth to the DR site and the buffer - this data would be lost in a failure') }
            if ($null -ne $buf -and $buf -lt $script:T.ReplBufferWarnPct -and $r.IsActiveSide) { Add-SsyCheck 'Replikation & Schutz' 'Replikationspuffer' $r.Caption 'Warnung' (L "Nur $buf % frei" "Only $buf % free") (L 'Puffer vergrößern oder Übertragung beschleunigen - voller Puffer stoppt die Replikation' 'Enlarge the buffer or speed up the transfer - a full buffer stops the replication') }
            if ("$($r.BackendStatus)" -and "$($r.BackendStatus)" -notmatch '^(Normal|NA|None|NotApplicable)$') { Add-SsyCheck 'Replikation & Schutz' 'Replikations-Backend' $r.Caption 'Warnung' "BackendStatus: $($r.BackendStatus)" (L 'Replikationspuffer-Datenträger prüfen' 'Check the replication buffer volume') }
            if ("$($r.TestModeStatus)" -and "$($r.TestModeStatus)" -ne 'Disabled') { Add-SsyCheck 'Replikation & Schutz' 'DR-Testmodus' $r.Caption 'Info' (L "Testmodus: $($r.TestModeStatus)" "Test mode: $($r.TestModeStatus)") (L 'Testmodus nach dem DR-Test beenden' 'End test mode after the DR test') }
            if ($r.IsActiveSide -and $script:OwnIds -contains "$($r.FirstServerId)") {
                $srv = $script:OwnServers | Where-Object { "$($_.Id)" -eq "$($r.FirstServerId)" } | Select-Object -First 1
                $srvName = $srv.Caption
                $bfRaw = Get-SsyData 'Replikation & Schutz' "Pufferordner $srvName (Get-DcsReplicationBufferFolder)" { Get-DcsReplicationBufferFolder -Server $srvName }
                $bf = "$($bfRaw | Select-Object -First 1)".Trim()
                if ($null -ne $bfRaw -and -not $bf) { Add-SsyCheck 'Replikation & Schutz' 'Replikationspuffer-Ordner' $srv.Caption 'Warnung' (L 'Kein Pufferordner gesetzt' 'No buffer folder set') (L 'Pufferordner auf eigenem, ausreichend großem Datenträger festlegen' 'Set the buffer folder on a separate, sufficiently large volume') }
            }
            [pscustomobject]@{ Replikation = $r.ExtendedCaption; Status = $state; Übertragung = $xfer; Fehler = $fail; Pausiert = $r.Paused; AktiveSeite = $r.IsActiveSide; Init = $init; AusstehendMB = $toSend; VersatzSek = $lag; PufferFrei = $buf }
        }
        Add-SsyInventory (L 'Replikationen' 'Replications') $rows
    }
    Invoke-SsyStep 'Replikation & Schutz' 'Snapshots & CDP' {
        $snaps = Get-SsyData 'Replikation & Schutz' 'Snapshots (Get-DcsSnapshot)' { Get-DcsSnapshot }
        $snapsKnown = ($null -ne $snaps); if (-not $snapsKnown) { $snaps = @() }
        $old = @(); $noTs = @()
        foreach ($s in $snaps) {
            $ts = $null
            foreach ($pn in 'TimeStamp', 'CreationTime', 'Created', 'CreationDate') { if ($s.PSObject.Properties[$pn] -and $s.$pn) { try { $ts = [datetime]$s.$pn } catch {}; if ($ts) { break } } }
            if (-not $ts) { $noTs += "$($s.Caption)"; continue }
            if (((Get-SsyNow) - $ts).TotalDays -gt 14) { $old += "$($s.Caption) ($([int]((Get-SsyNow) - $ts).TotalDays) $(L 'Tage' 'days'))" }
        }
        if ($old) { Add-SsyCheck 'Replikation & Schutz' 'Alte Snapshots' $script:Group.Caption 'Warnung' (L "Älter als 14 Tage: $($old -join ', ')" "Older than 14 days: $($old -join ', ')") (L 'Alte Snapshots belegen Platz und kosten Leistung - löschen oder Zweck prüfen' 'Old snapshots use space and cost performance - delete them or check their purpose') }
        if ($noTs) { Add-SsyCheck 'Tool' 'Snapshot-Alter' 'Replikation & Schutz' 'Info' (L "Für $($noTs.Count) Snapshot(s) kein Zeitstempel gefunden - Alter nicht prüfbar" "No timestamp found for $($noTs.Count) snapshot(s) - age not checkable") (L 'Alter der Snapshots in der DataCore-Konsole prüfen' 'Check the snapshot age in the DataCore console') ((L "Eigenschaften des ersten Snapshots: " "Properties of the first snapshot: ") + (($snaps[0].PSObject.Properties.Name) -join ', ')) }
        $cdp = @($script:LDisks | Where-Object { "$($_.StreamState)" -and "$($_.StreamState)" -ne 'NotPresent' })
        $rb = Get-SsyData 'Replikation & Schutz' 'Rollbacks (Get-DcsRollback)' { Get-DcsRollback }
        $rbTxt = if ($null -eq $rb) { $rb = @(); (L '? Rollback(s) (nicht lesbar)' '? rollback(s) (not readable)') } else { "$($rb.Count) Rollback(s)" }
        $snTxt = if ($snapsKnown) { "$($snaps.Count) Snapshot(s)" } else { (L '? Snapshot(s) (nicht lesbar)' '? snapshot(s) (not readable)') }
        $st = if ($snaps.Count -or $cdp.Count) { 'OK' } else { 'Info' }
        $rec = if (-not $snaps.Count -and -not $cdp.Count) { if ($snapsKnown) { (L 'Kein Schutz gegen logische Fehler/Ransomware innerhalb SANsymphony - Snapshots oder CDP für wichtige vDisks erwägen' 'No protection against logical errors/ransomware within SANsymphony - consider snapshots or CDP for important vDisks') } else { (L 'Snapshots in der DataCore-Konsole prüfen' 'Check the snapshots in the DataCore console') } } else { '' }
        Add-SsyCheck 'Replikation & Schutz' 'Snapshots/CDP/Rollbacks' $script:Group.Caption $st (L "$snTxt, $($cdp.Count) vDisk-Seite(n) mit CDP, $rbTxt" "$snTxt, $($cdp.Count) vDisk side(s) with CDP, $rbTxt") $rec
        if ($rb.Count) { Add-SsyCheck 'Replikation & Schutz' 'Offene Rollbacks' $script:Group.Caption 'Info' (L "$($rb.Count) Rollback(s) vorhanden" "$($rb.Count) rollback(s) present") (L 'Nicht mehr benötigte Rollbacks entfernen' 'Remove rollbacks that are no longer needed') }
    }
}

function Test-SsyMonitorsAlerts {
    Invoke-SsyStep 'Monitore & Alarme' 'Monitore' {
        if ($null -eq $script:Monitors) { return }   # Abfrage gescheitert - als Tool-Befund bereits gemeldet
        $mons = @($script:Monitors)
        $bad = @($mons | Where-Object { "$($_.State)" -notin 'Healthy', 'Undefined' -and -not $script:CoveredMonitors.ContainsKey("$($_.ExtendedCaption)") })
        # Der Microsoft-iSCSI-Initiator des Servers wird nur für iSCSI-Spiegel und Replikation gebraucht. Laufen Spiegel über
        # Fibre Channel und gibt es keine Replikation, ist "nicht verbunden" erwartbar und kein Handlungsbedarf (Feldtest FC-Cluster).
        # Kriterium: Gibt es überhaupt Port-Verbindungen des Initiators (Spiegel-/Replikationspfade, verbunden oder nicht)?
        # (Nicht über Porttyp/Rolle: Der Initiator-Port selbst trägt Typ iSCSI und Rolle Mirror - im 2. Feldtest blieb die Warnung deshalb.)
        $initConns = @($script:PortConns | Where-Object { "$($_.Caption)" -match 'Microsoft iSCSI Initiator' })
        $why = @()
        if ($initConns.Count) { $why += (L "$($initConns.Count) Port-Verbindung(en) des Initiators konfiguriert: $((@($initConns | Select-Object -First 3 | ForEach-Object { $_.Caption })) -join '; ')" "$($initConns.Count) port connection(s) of the initiator configured: $((@($initConns | Select-Object -First 3 | ForEach-Object { $_.Caption })) -join '; ')") }
        if ($script:Repl.Count) { $why += (L "$($script:Repl.Count) Replikation(en)" "$($script:Repl.Count) replication(s)") }
        if ($script:ReplUnknown) { $why += (L 'Replikationen nicht lesbar' 'Replications not readable') }
        $initiatorUnused = -not $why.Count
        foreach ($mo in $bad) {
            $st = if ("$($mo.State)" -match 'Critical|Error|Failed') { 'Kritisch' } else { 'Warnung' }
            if ($initiatorUnused -and "$($mo.ExtendedCaption)" -match 'Microsoft iSCSI Initiator' -and "$($mo.Caption)" -match 'Connection' -and "$($mo.MessageText)" -match 'Not.?connected') {
                Add-SsyCheck 'Monitore & Alarme' $mo.Caption $mo.ExtendedCaption 'Info' (L "$($mo.MessageText) (seit $($mo.TimeStamp)) - der Microsoft-iSCSI-Initiator wird hier nicht genutzt (keine Spiegel-/Replikationspfade über iSCSI)" "$($mo.MessageText) (since $($mo.TimeStamp)) - the Microsoft iSCSI initiator is not used here (no mirror/replication paths over iSCSI)") (L 'Erwartbar, kein Handlungsbedarf - wird der Initiator später für Spiegel oder Replikation gebraucht, muss er verbunden sein' 'Expected, no action needed - if the initiator is later needed for mirrors or replication, it must be connected')
                continue
            }
            # Monitor eines Server-Ports? (z. B. "State of Server iSCSI Port Server iSCSI Port 13 on SRV2") - längste passende Port-Bezeichnung
            $port = $script:Ports | Where-Object { $_.ExtendedCaption -and "$($mo.ExtendedCaption)".EndsWith(" $($_.ExtendedCaption)") } | Sort-Object { "$($_.ExtendedCaption)".Length } -Descending | Select-Object -First 1
            $chk = if ($port -and "$($mo.Caption)" -eq 'State') { 'Port-Status' } else { $mo.Caption }
            $role = if ($port -and $port.ServerPortProperties) { "$($port.ServerPortProperties.Role)" } else { '' }
            # Port ohne Rolle (weder Frontend noch Mirror) trägt keinen Verkehr - "Link down" dort ist kein Verfügbarkeitsrisiko (Feldtest iSCSI-HCI:
            # ungenutzte 1-GbE-Karte ohne Kabel machte den ganzen Cluster rot)
            if ($port -and $role -eq 'None' -and "$($port.PortMode)" -ne 'Initiator') {
                Add-SsyCheck 'Monitore & Alarme' $chk $mo.ExtendedCaption 'Info' (L "$($mo.MessageText) (seit $($mo.TimeStamp)) - Port ohne Rolle, wird von DataCore nicht genutzt" "$($mo.MessageText) (since $($mo.TimeStamp)) - port without role, not used by DataCore") (L 'Kein Einfluss auf Spiegel oder Hosts. Bleibt der Port dauerhaft ungenutzt, in der DataCore-Konsole deaktivieren; soll er genutzt werden, Kabel/Switch-Port prüfen und Rolle zuweisen' 'No impact on mirrors or hosts. If the port stays unused, disable it in the DataCore console; if it is to be used, check cable/switch port and assign a role')
                continue
            }
            $rec = if ($port -and $role -match 'Frontend|Mirror') { (L "Port wird als $role genutzt - Kabel, Switch-Port, NIC/HBA und Port-Status in der DataCore-Konsole prüfen" "Port is used as $role - check cable, switch port, NIC/HBA and port status in the DataCore console") } else { (L 'Siehe DataCore-Konsole, Bereich Monitore' 'See the DataCore console, Monitors section') }
            $det = if ("$($mo.ExtendedCaption)" -match 'Microsoft iSCSI Initiator') { (L "Initiator gilt als genutzt: $($why -join '; ')" "Initiator counts as used: $($why -join '; ')") } else { '' }
            Add-SsyCheck 'Monitore & Alarme' $chk $mo.ExtendedCaption $st (L "$($mo.MessageText) (seit $($mo.TimeStamp))" "$($mo.MessageText) (since $($mo.TimeStamp))") $rec $det
        }
        $covered = @($mons | Where-Object { "$($_.State)" -notin 'Healthy', 'Undefined' -and $script:CoveredMonitors.ContainsKey("$($_.ExtendedCaption)") }).Count
        Add-SsyCheck 'Monitore & Alarme' 'DataCore-Monitore' $script:Group.Caption 'OK' (L "$(@($mons | Where-Object { "$($_.State)" -eq 'Healthy' }).Count) gesund, $($bad.Count) auffällig$(if ($covered) { ", $covered weitere bei der zugehörigen Prüfung bewertet (z. B. Pool-Kapazität)" })" "$(@($mons | Where-Object { "$($_.State)" -eq 'Healthy' }).Count) healthy, $($bad.Count) with issues$(if ($covered) { ", $covered more assessed by the related check (e.g. pool capacity)" })")
    }
    Invoke-SsyStep 'Monitore & Alarme' 'Alarme' {
        $since = (Get-SsyNow).ToUniversalTime().AddHours(-$script:T.AlertHours)
        $alAll = @(Get-DcsAlert)
        $al = @($alAll | Where-Object { $_.TimeStamp -and ([datetime]$_.TimeStamp).ToUniversalTime() -gt $since })
        $err = @($al | Where-Object { "$($_.Level)" -eq 'Error' }); $warn = @($al | Where-Object { "$($_.Level)" -eq 'Warning' })
        $top = @($err | Group-Object { Get-SsyShort (($_.MessageText -replace '\d+', '#')) 80 } | Sort-Object Count -Descending | Select-Object -First 4 | ForEach-Object { "$($_.Count)× $($_.Name)" })
        $st = if ($err.Count) { 'Warnung' } elseif ($warn.Count) { 'Info' } else { 'OK' }
        Add-SsyCheck 'Monitore & Alarme' "Alarme letzte $($script:T.AlertHours) h" $script:Group.Caption $st (L "$($err.Count) Fehler, $($warn.Count) Warnungen" "$($err.Count) errors, $($warn.Count) warnings") $(if ($err.Count) { (L 'Häufigste Fehler prüfen (Details)' 'Check the most frequent errors (details)') }) ($top -join "`r`n")
        $lic = @($al | Where-Object { $_.MessageText -match 'licen' -and "$($_.Level)" -eq 'Error' })
        if ($lic.Count) {
            # Alte Meldungen nur dann kritisch werten, wenn die Lizenz jetzt noch ein Problem hat
            $g = $script:Group; $why = @()
            if ($g.OutOfCompliance) { $why += (L 'Gruppe außerhalb der Lizenzbedingungen' 'Group out of license compliance') }
            $exp = $g.NextExpirationDate
            if ($exp -and ([datetime]$exp).Year -gt 2000 -and ([datetime]$exp) -lt (Get-SsyNow)) { $why += (L "Lizenz abgelaufen am $(([datetime]$exp).ToString('dd.MM.yyyy'))" "License expired on $(Get-SsyDateText $exp)") }
            foreach ($s in $script:OwnServers) {
                if ($s.OutOfCompliance) { $why += (L "$($s.Caption) außerhalb der Lizenzbedingungen" "$($s.Caption) out of license compliance") }
                if ($s.LicenseExceeded) { $why += (L "$($s.Caption) Lizenzkapazität überschritten" "$($s.Caption) license capacity exceeded") }
                if ("$($s.State)" -ne 'Online') { $why += (L "$($s.Caption) nicht online ($($s.State))" "$($s.Caption) not online ($($s.State))") }
            }
            $last = ($lic | Sort-Object { [datetime]$_.TimeStamp } -Descending | Select-Object -First 1)
            $lastTxt = ([datetime]$last.TimeStamp).ToLocalTime().ToString((L 'dd.MM.yyyy HH:mm' 'yyyy-MM-dd HH:mm'))
            $base = (L "$($lic.Count) Lizenz-Fehlermeldungen in $($script:T.AlertHours) h (letzte $lastTxt), z. B.: $(Get-SsyShort $last.MessageText 120)" "$($lic.Count) license error messages in $($script:T.AlertHours) h (last $lastTxt), e.g.: $(Get-SsyShort $last.MessageText 120)")
            if ($why.Count) {
                Add-SsyCheck 'Lizenz & Software' 'Lizenz-Alarme' $g.Caption 'Kritisch' (L "$base - aktuell: $($why -join '; ')" "$base - currently: $($why -join '; ')") (L 'Lizenz sofort prüfen/erneuern - abgelaufene Lizenz deaktiviert Server' 'Check/renew the license immediately - an expired license disables servers')
            } else {
                Add-SsyCheck 'Lizenz & Software' 'Lizenz-Alarme' $g.Caption 'Info' (L "$base - aktuelle Lizenz ist gültig ($($g.LicenseType)), alle Server online" "$base - current license is valid ($($g.LicenseType)), all servers online") (L 'Lizenz ist inzwischen gültig - Meldungen vermutlich vor der Erneuerung entstanden; nur prüfen, falls neue hinzukommen' 'License is now valid - messages probably date from before the renewal; check only if new ones appear')
            }
        }
        $ack = @($alAll | Where-Object { $_.NeedsAcknowledge })
        if ($ack.Count) { Add-SsyCheck 'Monitore & Alarme' 'Unbestätigte Alarme' $script:Group.Caption 'Info' (L "$($ack.Count) Alarm(e) warten auf Bestätigung" "$($ack.Count) alert(s) waiting for acknowledgement") (L 'In der Konsole prüfen und bestätigen' 'Check and acknowledge in the console') }
    }
}
#endregion

#region Windows
function Test-SsyPortInList([string[]]$List, [int]$Port) {
    foreach ($e in $List) {
        foreach ($p in ("$e" -split ',')) {
            $p = $p.Trim()
            if ($p -eq 'Any') { return $true }
            if ($p -match '^(\d+)-(\d+)$') { if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true } }
            elseif ($p -match '^\d+$' -and [int]$p -eq $Port) { return $true }
        }
    }
    $false
}
# Liefert die Ports, für die keine aktive eingehende Allow-Regel (TCP) existiert; -1 = Regeln nicht lesbar.
# Eine Regel mit Port "Any" zählt nur, wenn sie für alle Programme gilt oder ein DataCore-Programm freigibt -
# sonst würde jede beliebige Programmregel die Prüfung fälschlich grün machen.
function Get-SsyFirewallGap([int[]]$Ports) {
    try {
        $rules = @(Get-NetFirewallRule -Enabled True -Direction Inbound -Action Allow -ErrorAction Stop)
        # "-All" ist schnell, verlangt aber Adminrechte; ohne sie die (deutlich langsamere) Abfrage je Regel über die Pipeline
        try { $pfL = @(Get-NetFirewallPortFilter -All -ErrorAction Stop); $afL = @(Get-NetFirewallApplicationFilter -All -ErrorAction Stop); $sfL = @(Get-NetFirewallServiceFilter -All -ErrorAction Stop) }
        catch { $pfL = @($rules | Get-NetFirewallPortFilter -ErrorAction Stop); $afL = @($rules | Get-NetFirewallApplicationFilter -ErrorAction Stop); $sfL = @($rules | Get-NetFirewallServiceFilter -ErrorAction Stop) }
        $pf = @{}; foreach ($x in $pfL) { $pf[$x.InstanceID] = $x }
        $af = @{}; foreach ($x in $afL) { $af[$x.InstanceID] = $x }
        $svc = @{}; foreach ($x in $sfL) { if ("$($x.Service)" -and "$($x.Service)" -ne 'Any') { $svc[$x.InstanceID] = $true } }   # an einen Dienst gebundene Regeln
    } catch { return -1 }
    foreach ($port in $Ports) {
        $hit = $false
        foreach ($r in $rules) {
            $p = $pf[$r.InstanceID]; if (-not $p) { continue }
            if ("$($p.Protocol)" -notin 'TCP', 'Any', '6') { continue }
            $lp = @($p.LocalPort)
            if (-not (Test-SsyPortInList $lp $port)) { continue }
            $a = $af[$r.InstanceID]; $prog = "$($a.Program)"
            $anyPort = (@($lp | Where-Object { "$_" -eq 'Any' }).Count -gt 0)
            if (-not $anyPort) { $hit = $true; break }
            # Port "Any": nur echte Pauschalfreigaben oder DataCore-Programme zählen. App-/Benutzerregeln (Owner, Paket)
            # gelten nur für deren Prozesse und würden die Prüfung sonst fälschlich grün machen.
            if ("$($r.Owner)" -or ("$($a.Package)" -and "$($a.Package)" -ne 'Any')) { continue }
            if ($prog -match 'DataCore' -or ((-not $prog -or $prog -eq 'Any') -and -not $svc.ContainsKey($r.InstanceID))) { $hit = $true; break }
        }
        if (-not $hit) { $port }
    }
}

function Test-SsyHostOs {
    $me = $env:COMPUTERNAME
    Invoke-SsyStep 'Windows' 'Dienste' {
        foreach ($svc in @(@{ N = 'Dcsx'; D = 'DataCore Executive'; C = 'Kritisch' }, @{ N = 'DcsTmy'; D = 'DataCore Intelligence Service'; C = 'Info' }, @{ N = 'dcmpio'; D = 'DataCore MPIO'; C = 'Warnung' }, @{ N = 'MSiSCSI'; D = 'Microsoft iSCSI-Initiator'; C = 'Warnung' }, @{ N = 'VMTools'; D = 'VMware Tools'; C = 'Info' })) {
            $s = Get-Service -Name $svc.N -ErrorAction SilentlyContinue
            if (-not $s) { continue }
            if ($svc.N -eq 'VMTools' -and -not $script:IsVm) { continue }
            if ("$($s.Status)" -ne 'Running') { Add-SsyCheck 'Windows' "Dienst $($svc.D)" $me $svc.C (L "Status: $($s.Status), Starttyp $($s.StartType)" "Status: $($s.Status), start type $($s.StartType)") (L 'Dienst starten und Ereignisprotokoll prüfen' 'Start the service and check the event log') }
            else { Add-SsyCheck 'Windows' "Dienst $($svc.D)" $me 'OK' (L 'läuft' 'running') }
        }
    }
    Invoke-SsyStep 'Windows' 'Energieoptionen' {
        $line = (powercfg /getactivescheme) | Out-String
        if ($line -match '8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c|e9a42b02-d5df-448d-aa00-03f14749eb61') { Add-SsyCheck 'Windows' 'Energiesparplan' $me 'OK' (L 'Höchstleistung' 'High performance') }
        else { Add-SsyCheck 'Windows' 'Energiesparplan' $me 'Warnung' ($line.Trim() -replace '^.*\(', '(') (L 'Energiesparplan Höchstleistung aktivieren (DataCore-Empfehlung)' 'Activate the High performance power plan (DataCore recommendation)') }
    }
    Invoke-SsyStep 'Windows' 'CPU' {
        $cs = Get-CimInstance Win32_ComputerSystem
        $n = [int]$cs.NumberOfLogicalProcessors
        $samples = 1..3 | ForEach-Object { (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'").PercentProcessorTime; Start-Sleep -Milliseconds 700 }
        $avg = [math]::Round(($samples | Measure-Object -Average).Average, 0)
        $poller = $null; if ($script:LocalServer) { $pc = Get-SsyPerf $script:LocalServer.Id; if ($pc) { $poller = $pc.PollerDedicatedCPUs } }
        $txt = (L "$n logische CPUs, Auslastung $avg %" "$n logical CPUs, load $avg %")
        if ($poller) {
            $rest = $n - $poller
            $est = if ($rest -gt 0) { [math]::Round([math]::Max(0, ($avg * $n - 100 * $poller) / $rest), 0) } else { 100 }
            $txt += (L "; $poller für DataCore-Poller reserviert, geschätzte Last der übrigen CPUs ~$est %" "; $poller reserved for DataCore pollers, estimated load of the remaining CPUs ~$est %")
            if ($rest -lt 2) { Add-SsyCheck 'Windows' 'CPU-Ausstattung' $me 'Warnung' $txt (L 'Mehr CPUs zuweisen - für Windows bleiben zu wenige übrig' 'Assign more CPUs - too few are left for Windows') }
            elseif ($est -ge $script:T.CpuWarnPct) { Add-SsyCheck 'Windows' 'CPU-Auslastung' $me 'Warnung' $txt (L 'CPU-Engpass: mehr CPUs zuweisen oder Last (Replikations-Erstkopie, Dedup/Kompression) reduzieren' 'CPU bottleneck: assign more CPUs or reduce load (initial replication copy, dedup/compression)') }
            else { Add-SsyCheck 'Windows' 'CPU-Auslastung' $me 'OK' $txt }
        } elseif ($avg -ge $script:T.CpuWarnPct) { Add-SsyCheck 'Windows' 'CPU-Auslastung' $me 'Warnung' $txt (L 'CPU-Engpass prüfen' 'Check for a CPU bottleneck') } else { Add-SsyCheck 'Windows' 'CPU-Auslastung' $me 'OK' $txt }
    }
    Invoke-SsyStep 'Windows' 'System' {
        $os = Get-CimInstance Win32_OperatingSystem
        $up = (Get-Date) - $os.LastBootUpTime
        if ($up.TotalDays -gt $script:T.UptimeInfoDays) { Add-SsyCheck 'Windows' 'Laufzeit seit Neustart' $me 'Info' (L "$([int]$up.TotalDays) Tage" "$([int]$up.TotalDays) days") (L 'Lange Laufzeit deutet auf ausstehende Updates hin - Patchstand prüfen' 'Long uptime suggests pending updates - check the patch level') }
        else { Add-SsyCheck 'Windows' 'Laufzeit seit Neustart' $me 'OK' (L "$([int]$up.TotalDays) Tage, $($up.Hours) h" "$([int]$up.TotalDays) days, $($up.Hours) h") }
        $d = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='C:'"
        $pct = [math]::Round(100 * $d.FreeSpace / $d.Size, 1); $txt = (L "$([math]::Round($d.FreeSpace/1GB,1)) GB frei ($pct %)" "$([math]::Round($d.FreeSpace/1GB,1)) GB free ($pct %)")
        if ($pct -lt $script:T.SysFreeWarnPct) { Add-SsyCheck 'Windows' 'Freier Platz C:' $me 'Warnung' $txt (L 'Platz schaffen - Logs, Support-Bundles und Updates brauchen Raum' 'Free up space - logs, support bundles and updates need room') } else { Add-SsyCheck 'Windows' 'Freier Platz C:' $me 'OK' $txt }
        $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        if ($pending) { Add-SsyCheck 'Windows' 'Ausstehender Neustart' $me 'Info' (L 'Windows wartet auf einen Neustart' 'Windows is waiting for a reboot') (L 'Neustart geplant durchführen (vorher Spiegel prüfen, Server in der Konsole stoppen)' 'Perform a planned reboot (check the mirrors first, stop the server in the console)') }
        else { Add-SsyCheck 'Windows' 'Ausstehender Neustart' $me 'OK' (L 'keiner' 'none') }
        $pf = @(Get-CimInstance Win32_PageFileUsage -ErrorAction SilentlyContinue)
        if (-not $pf.Count) { Add-SsyCheck 'Windows' 'Auslagerungsdatei' $me 'Info' (L 'Keine Auslagerungsdatei' 'No page file') (L 'Für Speicherabbilder bei Abstürzen eine Auslagerungsdatei auf C: vorsehen' 'Provide a page file on C: for crash dumps') }
        $hf = Get-HotFix -ErrorAction SilentlyContinue | Where-Object InstalledOn | Sort-Object InstalledOn -Descending | Select-Object -First 1
        if ($hf) { $age = [int]((Get-Date) - $hf.InstalledOn).TotalDays; Add-SsyCheck 'Windows' 'Letztes Windows-Update' $me $(if ($age -gt 120) { 'Info' } else { 'OK' }) (L "$($hf.HotFixID) vom $($hf.InstalledOn.ToString('dd.MM.yyyy')) (vor $age Tagen)" "$($hf.HotFixID) of $(Get-SsyDateText $hf.InstalledOn) ($age days ago)") $(if ($age -gt 120) { (L 'Patchstand prüfen (nur von DataCore freigegebene Updates)' 'Check the patch level (only updates approved by DataCore)') }) }
    }
    Invoke-SsyStep 'Windows' 'Zeitquelle' {
        $src = "$((& w32tm.exe /query /source 2>&1 | Out-String))".Trim()
        if ($LASTEXITCODE -ne 0 -or -not $src) { Add-SsyCheck 'Windows' 'Zeitquelle' $me 'Warnung' (L "Zeitdienst nicht abfragbar: $(Get-SsyShort $src 120)" "Time service cannot be queried: $(Get-SsyShort $src 120)") (L 'Dienst "Windows-Zeitgeber" (W32Time) starten und Zeitquelle konfigurieren' 'Start the "Windows Time" service (W32Time) and configure a time source') }
        elseif ($src -match 'Local CMOS Clock|Free-running System Clock|Lokale CMOS-Uhr') { Add-SsyCheck 'Windows' 'Zeitquelle' $me 'Warnung' (L "Keine externe Zeitquelle: $src" "No external time source: $src") (L 'Domänenhierarchie oder NTP-Server einrichten - abweichende Uhren zwischen den Servern erschweren Fehleranalyse und Replikation' 'Set up the domain hierarchy or an NTP server - clocks that differ between the servers complicate troubleshooting and replication') }
        elseif ($src -match 'VM IC Time|VMware|Hyper-V') { Add-SsyCheck 'Windows' 'Zeitquelle' $me 'Info' (L "Zeit kommt vom Hypervisor: $src" "Time comes from the hypervisor: $src") (L 'In Domänen besser die Domänenhierarchie/NTP nutzen und die Zeitsynchronisierung der Integrationsdienste/VMware Tools abschalten' 'In domains, prefer the domain hierarchy/NTP and disable time sync of the integration services/VMware Tools') }
        else { Add-SsyCheck 'Windows' 'Zeitquelle' $me 'OK' $src }
    }
    Invoke-SsyStep 'Windows' 'Speicher der VM' {
        # VMware Tools stellen die Zähler "VM Memory" bereit: Ballooning/Swapping entzieht dem Server RAM - für den DataCore-Cache kritisch
        if (-not $script:IsVm -or -not (Get-Service -Name VMTools -ErrorAction SilentlyContinue)) { return }
        $cs = $null; try { $cs = Get-Counter -Counter '\VM Memory\Memory Ballooned in MB', '\VM Memory\Memory Swapped in MB' -ErrorAction Stop } catch { return }
        $v = @{}; foreach ($x in $cs.CounterSamples) { $v[($x.Path -split '\\')[-1]] = [math]::Round($x.CookedValue, 0) }
        $bal = [double]$v['memory ballooned in mb']; $swp = [double]$v['memory swapped in mb']
        if ($swp -gt 0) { Add-SsyCheck 'Windows' 'Speicher der VM' $me 'Kritisch' (L "Hypervisor lagert $swp MB RAM dieser VM aus (Ballooning $bal MB)" "Hypervisor swaps out $swp MB RAM of this VM (ballooning $bal MB)") (L 'RAM der VM im Hypervisor vollständig reservieren - Auslagerung macht den DataCore-Cache extrem langsam' 'Fully reserve the VM RAM in the hypervisor - swapping makes the DataCore cache extremely slow') }
        elseif ($bal -gt 0) { Add-SsyCheck 'Windows' 'Speicher der VM' $me 'Warnung' (L "Ballooning entzieht der VM $bal MB RAM" "Ballooning takes $bal MB RAM from the VM") (L 'RAM der VM im Hypervisor vollständig reservieren (DataCore-Empfehlung für virtuelle Server)' 'Fully reserve the VM RAM in the hypervisor (DataCore recommendation for virtual servers)') }
        else { Add-SsyCheck 'Windows' 'Speicher der VM' $me 'OK' (L 'Kein Ballooning und kein Swapping durch den Hypervisor' 'No ballooning and no swapping by the hypervisor') }
    }
    Invoke-SsyStep 'Windows' 'Ereignisprotokoll' {
        $start = (Get-Date).AddHours(-24)
        $ev = @(Get-WinEvent -FilterHashtable @{ LogName = 'System'; Level = 1, 2, 3; StartTime = $start } -MaxEvents 2000 -ErrorAction SilentlyContinue)
        $rel = @($ev | Where-Object { $_.ProviderName -match 'disk|iScsiPrt|Ntfs|stor|e1i|e1e|e1r|vmxnet|Tcpip|NDIS|mpio|DataCore|dcs|Kernel-Power|EventLog|WHEA' })
        $crit = @($rel | Where-Object { $_.Level -le 2 })
        $top = @($rel | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object { "$($_.Count)× $($_.Name): $(Get-SsyShort ($_.Group[0].Message -split "`n")[0] 90)" })
        $st = if (@($crit | Where-Object { $_.ProviderName -match 'disk|iScsiPrt|stor|WHEA|Ntfs' }).Count) { 'Warnung' } elseif ($rel.Count) { 'Info' } else { 'OK' }
        Add-SsyCheck 'Windows' 'Systemprotokoll 24 h (Speicher/Netz)' $me $st (L "$($crit.Count) Fehler, $($rel.Count - $crit.Count) Warnungen relevanter Quellen" "$($crit.Count) errors, $($rel.Count - $crit.Count) warnings from relevant sources") $(if ($st -ne 'OK') { (L 'Häufigste Einträge in den Details prüfen' 'Check the most frequent entries in the details') }) ($top -join "`r`n")
        $app = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Level = 1, 2; StartTime = $start } -MaxEvents 1000 -ErrorAction SilentlyContinue | Where-Object { $_.ProviderName -match 'DataCore|Dcs' })
        if ($app.Count) { Add-SsyCheck 'Windows' 'Anwendungsprotokoll 24 h (DataCore)' $me 'Info' (L "$($app.Count) Fehler von DataCore-Quellen" "$($app.Count) errors from DataCore sources") (L 'Details prüfen' 'Check the details') (@($app | Group-Object ProviderName, Id | Sort-Object Count -Descending | Select-Object -First 5 | ForEach-Object { "$($_.Count)× $($_.Name): $(Get-SsyShort ($_.Group[0].Message -split "`n")[0] 90)" }) -join "`r`n") }
    }
    Invoke-SsyStep 'Windows' 'Sicherheit' {
        $mp = $null; try { $mp = Get-MpComputerStatus -ErrorAction Stop } catch {}
        if (-not $mp) {
            Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'Info' (L 'Defender-Status nicht abrufbar - vermutlich anderer Virenschutz installiert' 'Defender status not available - probably another antivirus installed') (L 'Im eingesetzten Virenschutz Ausnahmen gemäß DataCore-Empfehlung prüfen (Installationsordner, Pufferordner, Prozesse)' 'Check the exclusions in the antivirus in use according to the DataCore recommendation (installation folder, buffer folder, processes)')
        } elseif ("$($mp.AMRunningMode)" -match 'Passive|EDR') {
            Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'Info' (L "Defender im Modus '$($mp.AMRunningMode)' - ein anderer Virenschutz ist führend" "Defender in mode '$($mp.AMRunningMode)' - another antivirus is primary") (L 'Im eingesetzten Virenschutz Ausnahmen gemäß DataCore-Empfehlung prüfen' 'Check the exclusions in the antivirus in use according to the DataCore recommendation')
        } elseif ($mp.RealTimeProtectionEnabled) {
            $pref = $null; try { $pref = Get-MpPreference -ErrorAction Stop } catch {}
            if (-not $pref) { Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'Info' (L 'Defender-Echtzeitschutz aktiv, Ausnahmen nicht lesbar' 'Defender real-time protection active, exclusions not readable') (L 'Ausnahmen manuell prüfen' 'Check the exclusions manually') }
            else {
                $exP = @($pref.ExclusionPath | Where-Object { $_ -match 'DataCore' }); $exX = @($pref.ExclusionProcess | Where-Object { $_ -match 'DataCore|Dcs' })
                if (-not $exP.Count) { Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'Warnung' (L "Defender-Echtzeitschutz aktiv, keine Ordner-Ausnahme für DataCore ($($exX.Count) Prozess-Ausnahmen)" "Defender real-time protection active, no folder exclusion for DataCore ($($exX.Count) process exclusions)") (L 'Ausnahmen gemäß DataCore-Empfehlung setzen (Installationsordner, Pufferordner, Prozesse) - Scanner kann I/O verzögern' 'Set exclusions according to the DataCore recommendation (installation folder, buffer folder, processes) - the scanner can delay I/O') }
                else { Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'OK' (L "Ordner-Ausnahmen: $($exP -join ', ')$(if ($exX.Count) { "; Prozesse: $($exX -join ', ')" })" "Folder exclusions: $($exP -join ', ')$(if ($exX.Count) { "; processes: $($exX -join ', ')" })") }
            }
        } else { Add-SsyCheck 'Windows' 'Virenschutz-Ausnahmen' $me 'OK' (L 'Defender-Echtzeitschutz aus' 'Defender real-time protection off') }
        $fw = @(Get-NetFirewallProfile -ErrorAction SilentlyContinue | Where-Object Enabled)
        if ($fw.Count) {
            $missing = @(Get-SsyFirewallGap -Ports 3260, 3793)
            if ($null -eq $missing -or ($missing.Count -eq 1 -and $missing[0] -eq -1)) { Add-SsyCheck 'Windows' 'Firewall' $me 'Info' (L "Aktiv in: $(($fw.Name) -join ', '); Regeln nicht auswertbar" "Active in: $(($fw.Name) -join ', '); rules cannot be evaluated") (L 'Eingehende Freigaben für TCP 3260 und 3793 manuell prüfen' 'Check inbound rules for TCP 3260 and 3793 manually') }
            elseif ($missing.Count) { Add-SsyCheck 'Windows' 'Firewall' $me 'Warnung' (L "Aktiv in: $(($fw.Name) -join ', '); keine eingehende Freigabe für TCP $($missing -join ', ')" "Active in: $(($fw.Name) -join ', '); no inbound rule for TCP $($missing -join ', ')") (L 'Eingehend TCP 3260 (iSCSI) und 3793 (DataCore) freigeben - oder prüfen, ob eine vorgelagerte Gruppenrichtlinie sie setzt' 'Allow inbound TCP 3260 (iSCSI) and 3793 (DataCore) - or check whether a group policy sets this') }
            else { Add-SsyCheck 'Windows' 'Firewall' $me 'OK' (L "Aktiv in: $(($fw.Name) -join ', '); TCP 3260 und 3793 eingehend freigegeben" "Active in: $(($fw.Name) -join ', '); TCP 3260 and 3793 allowed inbound") }
        } else { Add-SsyCheck 'Windows' 'Firewall' $me 'Info' (L 'Windows-Firewall in allen Profilen aus' 'Windows Firewall off in all profiles') (L 'Bei Bedarf aktivieren und iSCSI/DataCore-Ports freigeben' 'Enable if needed and allow the iSCSI/DataCore ports') }
    }
}
#endregion

#region Netzwerk und Spiegelstrecke
# Wertet ping.exe-Ausgaben sprachunabhängig aus: Echte Antworten enthalten immer "TTL=", die Zeit steht
# direkt davor ("Zeit=3ms", "time<1ms", "temps<1ms", "время=2мс" ...). Die Zusammenfassung am Ende
# ist dagegen übersetzt und wird bewusst nicht gelesen.
function ConvertFrom-SsyPingOutput([string[]]$Lines, [int]$Count) {
    $replies = @($Lines | Where-Object { $_ -match 'TTL=' })
    $times = @(foreach ($l in $replies) { if ($l -match '(=|<)\s*(\d+)[^\s\d=<]*\s+TTL=') { if ($Matches[1] -eq '<') { 0 } else { [int]$Matches[2] } } })
    $n = [math]::Max(1, $Count)
    [pscustomobject]@{
        Replies        = $replies.Count
        LossPct        = [int][math]::Round(100 * [math]::Max(0, $n - $replies.Count) / $n)
        AvgMs          = $(if ($times.Count) { [math]::Round(($times | Measure-Object -Average).Average, 1) } else { $null })
        MaxMs          = $(if ($times.Count) { ($times | Measure-Object -Maximum).Maximum } else { $null })
        FragmentNeeded = [bool](@($Lines | Where-Object { $_ -match 'fragment' -or $_ -cmatch '\bDF\b' }).Count)
    }
}
# ping.exe löst nur ganze ms auf, "<1ms" wird als 0 gezählt - im Bericht als "< 1 ms" ausgeben statt "0 ms"
function Format-SsyPingMs($v) { if ($null -eq $v) { '?' } elseif ($v -lt 1) { '< 1 ms' } else { "$v ms" } }
function Invoke-SsyPing([string]$Source, [string]$Target, [int]$Count = 10, [int]$Size = 32, [switch]$NoFragment) {
    $a = @('-n', $Count, '-l', $Size, '-w', 1000); if ($NoFragment) { $a += '-f' }; if ($Source) { $a += @('-S', $Source) }
    ConvertFrom-SsyPingOutput -Lines @(& ping.exe @a $Target) -Count $Count
}
# Laufzeit unter 1 ms: ping.exe kennt nur ganze Millisekunden. Gemessen wird stattdessen der TCP-Verbindungsaufbau
# (SYN -> SYN/ACK) zum iSCSI-Port der Gegenstelle, von der Quell-IP der Spiegelkarte aus - ohne iSCSI-Anmeldung,
# die Verbindung wird sofort wieder geschlossen. Der erste Versuch dient als Aufwärmen und Erreichbarkeitstest.
function Measure-SsyTcpRtt([string]$Source, [string]$Target, [int]$Port = 3260, [int]$Count = 10, [int]$TimeoutMs = 1000) {
    $vals = New-Object System.Collections.Generic.List[double]
    $src = New-Object System.Net.IPEndPoint ([System.Net.IPAddress]::Parse($Source)), 0
    $dst = [System.Net.IPAddress]::Parse($Target)
    for ($i = 0; $i -le $Count; $i++) {
        $c = New-Object System.Net.Sockets.TcpClient ([System.Net.Sockets.AddressFamily]::InterNetwork)
        try {
            $c.NoDelay = $true; $c.Client.Bind($src)
            if ($i -eq 0) {
                $ar = $c.BeginConnect($dst, $Port, $null, $null)
                if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs)) { return $null }
                $c.EndConnect($ar)
            } else {
                $sw = [System.Diagnostics.Stopwatch]::StartNew(); $c.Connect($dst, $Port); $sw.Stop()
                $vals.Add($sw.Elapsed.TotalMilliseconds)
            }
        } catch { if ($i -eq 0) { return $null } }
        finally { $c.Close() }
    }
    if (-not $vals.Count) { return $null }
    $s = @($vals | Sort-Object)
    [pscustomobject]@{ Samples = $s.Count; MedianMs = [math]::Round($s[[int][math]::Floor(($s.Count - 1) / 2)], 2); MaxMs = [math]::Round($s[-1], 2) }
}

function Test-SsyNetwork {
    if (-not $script:LocalServer) { Add-SsyCheck 'Netzwerk' 'Lokaler Server' $env:COMPUTERNAME 'Info' (L 'Lokaler Server nicht in der Gruppe gefunden - Netzwerkprüfung übersprungen' 'Local server not found in the group - network check skipped') ''; return }
    $me = $script:LocalServer.Caption
    $nics = @($script:Nics.ToArray())
    Invoke-SsyStep 'Netzwerk' 'iSCSI-Netzwerkkarten' {
        foreach ($n in $nics | Where-Object Missing) { Add-SsyCheck 'Netzwerk' 'Portal-IP vorhanden' "$($n.Port) ($($n.IP))" 'Warnung' (L 'IP-Adresse ist keiner Windows-Netzwerkkarte zugeordnet' 'IP address is not assigned to any Windows network adapter') (L 'IP-Konfiguration der Karte und des DataCore-Ports abgleichen' 'Align the IP configuration of the adapter and the DataCore port') }
        $ok = @($nics | Where-Object { -not $_.Missing })
        foreach ($n in $ok) {
            $obj = "$($n.Adapter) ($($n.Port), $($n.IP)/$($n.Prefix))"
            if ($n.Status -ne 'Up') { Add-SsyCheck 'Netzwerk' 'Link-Status' $obj 'Kritisch' "Status: $($n.Status)" (L 'Kabel/vSwitch prüfen' 'Check the cable/vSwitch') }
            if ($n.Desc -match 'E1000|82574|82545|PRO/1000|8254\d') { Add-SsyCheck 'Netzwerk' 'Netzwerkkarten-Typ' $obj $(if ($script:IsVm) { 'Warnung' } else { 'Info' }) (L "Emulierte/ältere NIC: $($n.Desc)" "Emulated/older NIC: $($n.Desc)") (L 'Im Hypervisor auf VMXNET3 (paravirtualisiert) umstellen - geringere Latenz und CPU-Last pro Paket' 'Switch to VMXNET3 (paravirtualized) in the hypervisor - lower latency and CPU load per packet') }
            else { Add-SsyCheck 'Netzwerk' 'Netzwerkkarten-Typ' $obj 'OK' (L "$($n.Desc), Treiber $($n.Driver)" "$($n.Desc), driver $($n.Driver)") }
            if ($n.Role -match 'Mirror' -and $n.SpeedGbps -lt 10) { Add-SsyCheck 'Netzwerk' 'Bandbreite Spiegelnetz' $obj 'Info' "$($n.SpeedGbps) Gbit/s" (L 'Für Spiegelstrecken sind 10 Gbit/s oder mehr üblich' '10 Gbit/s or more is common for mirror links') }
            $ack = (Get-ItemProperty "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($n.Guid)" -ErrorAction SilentlyContinue).TcpAckFrequency
            if ("$ack" -ne '1') { Add-SsyCheck 'Netzwerk' 'Delayed ACK' $obj 'Info' (L 'Delayed ACK aktiv (Windows-Standard)' 'Delayed ACK active (Windows default)') (L 'Für iSCSI-Schnittstellen TcpAckFrequency=1 setzen (verringert Latenzspitzen; Neustart der Karte nötig)' 'Set TcpAckFrequency=1 for iSCSI interfaces (reduces latency spikes; adapter restart required)') }
            $pm = Get-NetAdapterPowerManagement -Name $n.Adapter -ErrorAction SilentlyContinue
            if ($pm -and "$($pm.AllowComputerToTurnOffDevice)" -eq 'Enabled') { Add-SsyCheck 'Netzwerk' 'Energiesparen der Karte' $obj 'Warnung' (L 'Windows darf die Karte zum Energiesparen abschalten' 'Windows may turn off the adapter to save power') (L 'In den Karteneigenschaften die Energiesparoption deaktivieren' 'Disable the power saving option in the adapter properties') }
            $rss = Get-NetAdapterRss -Name $n.Adapter -ErrorAction SilentlyContinue
            if ($rss -and -not $rss.Enabled) { Add-SsyCheck 'Netzwerk' 'Receive Side Scaling' $obj 'Info' (L 'RSS aus' 'RSS off') (L 'RSS aktivieren, damit Netzlast auf mehrere CPUs verteilt wird' 'Enable RSS so that network load is spread over several CPUs') }
            $gw = (Get-NetIPConfiguration -InterfaceIndex $n.IfIndex -ErrorAction SilentlyContinue).IPv4DefaultGateway
            if ($gw) { Add-SsyCheck 'Netzwerk' 'Gateway auf iSCSI-Karte' $obj 'Info' (L "Standardgateway $($gw.NextHop) gesetzt" "Default gateway $($gw.NextHop) set") (L 'iSCSI-Karten brauchen in der Regel kein Gateway - kann zu falschem Routing führen' 'iSCSI adapters usually need no gateway - can lead to wrong routing') }
            $dns = (Get-DnsClient -InterfaceIndex $n.IfIndex -ErrorAction SilentlyContinue).RegisterThisConnectionsAddress
            if ($dns) { Add-SsyCheck 'Netzwerk' 'DNS-Registrierung' $obj 'Info' (L 'Karte registriert ihre IP im DNS' 'Adapter registers its IP in DNS') (L 'Für iSCSI-Karten DNS-Registrierung abschalten, damit der Servername auf die Verwaltungs-IP auflöst' 'Disable DNS registration for iSCSI adapters so that the server name resolves to the management IP') }
            $st = Get-NetAdapterStatistics -Name $n.Adapter -ErrorAction SilentlyContinue
            if ($st) {
                $err = [int64]$st.ReceivedPacketErrors + [int64]$st.OutboundPacketErrors; $disc = [int64]$st.ReceivedDiscardedPackets + [int64]$st.OutboundDiscardedPackets
                if ($err -gt 0) { Add-SsyCheck 'Netzwerk' 'Übertragungsfehler' $obj 'Warnung' (L "$err Paketfehler seit Systemstart" "$err packet errors since system start") (L 'Kabel, NIC, Switch-Port bzw. vSwitch prüfen' 'Check cable, NIC, switch port or vSwitch') }
                elseif ($disc -gt 1000) { Add-SsyCheck 'Netzwerk' 'Verworfene Pakete' $obj 'Info' (L "$disc verworfene Pakete seit Systemstart" "$disc discarded packets since system start") (L 'Puffer (Receive/Transmit Buffers) und Last prüfen' 'Check buffers (receive/transmit buffers) and load') }
                else { Add-SsyCheck 'Netzwerk' 'Übertragungsfehler' $obj 'OK' (L 'keine Fehler' 'no errors') }
            }
        }
        $overlaps = @()
        for ($i = 0; $i -lt $ok.Count; $i++) { for ($j = $i + 1; $j -lt $ok.Count; $j++) { $a = $ok[$i]; $b = $ok[$j]; if ($a.Adapter -ne $b.Adapter -and (Test-SsySubnetOverlap $a.Subnet $b.Subnet)) { $overlaps += "$($a.Adapter) $($a.Subnet.Text) <-> $($b.Adapter) $($b.Subnet.Text)" } } }
        if ($overlaps) { Add-SsyCheck 'Netzwerk' 'Getrennte Subnetze je Pfad' $me 'Warnung' ((L 'Mehrere Karten liegen im selben IP-Netz: ' 'Several adapters are in the same IP network: ') + ($overlaps -join '; ')) (L 'Jedem Pfad ein eigenes Subnetz geben (z. B. /24 je Netz) - auf allen Servern UND auf den Hosts. Reihenfolge beachten, sonst brechen Pfade weg' 'Give each path its own subnet (e.g. /24 per network) - on all servers AND on the hosts. Mind the order, otherwise paths drop') }
        elseif ($ok.Count) { Add-SsyCheck 'Netzwerk' 'Getrennte Subnetze je Pfad' $me 'OK' (L 'Jede iSCSI-Karte hat ein eigenes Subnetz' 'Each iSCSI adapter has its own subnet') }
        foreach ($grp in $ok | Group-Object { if ($_.Role -match 'Mirror') { 'Mirror' } else { 'Frontend' } }) {
            $mtus = @($grp.Group | ForEach-Object { $_.Mtu } | Sort-Object -Unique)
            if ($mtus.Count -gt 1) { Add-SsyCheck 'Netzwerk' "MTU einheitlich ($($grp.Name))" $me 'Warnung' (L "Unterschiedliche MTU: $($mtus -join ', ')" "Different MTU: $($mtus -join ', ')") (L 'MTU auf allen Karten und Switches einheitlich setzen' 'Set the MTU uniformly on all adapters and switches') }
            else { Add-SsyCheck 'Netzwerk' "MTU einheitlich ($($grp.Name))" $me 'OK' "MTU $($mtus -join '')" }
        }
        Add-SsyInventory (L "iSCSI-Karten $me" "iSCSI adapters $me") ($ok | ForEach-Object { [pscustomobject]@{ Karte = $_.Adapter; Port = $_.Port; Rolle = $_.Role; IP = "$($_.IP)/$($_.Prefix)"; MTU = $_.Mtu; Gbit = $_.SpeedGbps; Typ = $_.Desc; Treiber = $_.Driver; Status = $_.Status } })
    }
    Invoke-SsyStep 'Netzwerk' 'Verbindung zu Partnerservern' {
        foreach ($s in $script:OwnServers | Where-Object { "$($_.Id)" -ne $script:LocalServerId }) {
            $hn = if ($s.HostName) { $s.HostName } else { $s.Caption }
            $res = $null; try { $res = [System.Net.Dns]::GetHostAddresses($hn) | Where-Object AddressFamily -eq 'InterNetwork' | Select-Object -First 1 } catch {}
            if (-not $res) { Add-SsyCheck 'Netzwerk' 'Namensauflösung Partner' $s.Caption 'Warnung' (L "$hn lässt sich nicht auflösen" "$hn cannot be resolved") (L 'DNS oder hosts-Datei pflegen' 'Maintain DNS or the hosts file'); continue }
            $ok = Test-SsyTcpPort $hn 3793 2500
            if ($ok) { Add-SsyCheck 'Netzwerk' 'DataCore-Verwaltungsport 3793' $s.Caption 'OK' (L "$hn ($($res.IPAddressToString)) erreichbar" "$hn ($($res.IPAddressToString)) reachable") }
            else { Add-SsyCheck 'Netzwerk' 'DataCore-Verwaltungsport 3793' $s.Caption 'Warnung' (L "$hn ($($res.IPAddressToString)) auf TCP 3793 nicht erreichbar" "$hn ($($res.IPAddressToString)) not reachable on TCP 3793") (L 'Firewall/Netz zwischen den Servern prüfen - Server können sich sonst nicht abstimmen' 'Check the firewall/network between the servers - otherwise the servers cannot coordinate') }
        }
    }
    Invoke-SsyStep 'Spiegelstrecke' 'iSCSI-Sessions (TCP)' {
        $ok = @($nics | Where-Object { -not $_.Missing })
        $localIps = @($ok | ForEach-Object { $_.IP })
        $tcp = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { ($_.RemotePort -eq 3260 -or $_.LocalPort -eq 3260) -and $localIps -contains $_.LocalAddress })
        $rows = foreach ($c in $tcp) {
            $n = $ok | Where-Object { $_.IP -eq $c.LocalAddress } | Select-Object -First 1
            $dir = if ($c.LocalPort -eq 3260) { L 'eingehend' 'incoming' } else { L 'ausgehend' 'outgoing' }
            $inNet = Test-SsyInSubnet $c.RemoteAddress $n.Subnet
            [pscustomobject]@{ Richtung = $dir; Lokal = $c.LocalAddress; Karte = $n.Adapter; Rolle = $n.Role; Gegenstelle = $c.RemoteAddress; ImSubnetz = $inNet }
        }
        $rows = @($rows)
        $bad = @($rows | Where-Object { -not $_.ImSubnetz })
        if ($bad.Count) { Add-SsyCheck 'Spiegelstrecke' 'Sessions im passenden Subnetz' $me 'Warnung' (L "$($bad.Count) Session(s) über Kreuz: $(($bad | ForEach-Object { "$($_.Gegenstelle)->$($_.Lokal) ($($_.Richtung))" }) -join ', ')" "$($bad.Count) crossed session(s): $(($bad | ForEach-Object { "$($_.Gegenstelle)->$($_.Lokal) ($($_.Richtung))" }) -join ', ')") (L 'Gegenstelle nutzt eine Quell-IP aus einem anderen Netz - Subnetze/Netzmasken auf beiden Seiten angleichen und Sessions neu anmelden' 'The remote side uses a source IP from another network - align subnets/netmasks on both sides and log the sessions in again') }
        elseif ($rows.Count) { Add-SsyCheck 'Spiegelstrecke' 'Sessions im passenden Subnetz' $me 'OK' (L "$($rows.Count) iSCSI-Session(s), alle im Subnetz ihrer Karte" "$($rows.Count) iSCSI session(s), all in the subnet of their adapter") }
        $out = @($rows | Where-Object { $_.Richtung -eq (L 'ausgehend' 'outgoing') -and $_.Rolle -match 'Mirror' })
        $mrNics = @($ok | Where-Object { $_.Role -match 'Mirror' } | ForEach-Object { $_.Adapter } | Sort-Object -Unique)
        $usedSrc = @($out | ForEach-Object { $_.Lokal } | Sort-Object -Unique); $dsts = @($out | ForEach-Object { $_.Gegenstelle } | Sort-Object -Unique)
        if ($mrNics.Count -ge 2 -and $dsts.Count -ge 2 -and $usedSrc.Count -lt 2) { Add-SsyCheck 'Spiegelstrecke' 'Pfadtrennung Spiegel-Sessions' $me 'Warnung' (L "Alle ausgehenden Spiegel-Sessions ($($dsts -join ', ')) nutzen dieselbe Quell-IP $($usedSrc -join '') - die zweite Spiegelkarte sendet nicht" "All outgoing mirror sessions ($($dsts -join ', ')) use the same source IP $($usedSrc -join '') - the second mirror adapter does not send") (L 'Spiegelnetze in getrennte Subnetze legen, damit jeder Spiegelpfad seine eigene Karte nutzt' 'Put the mirror networks in separate subnets so that each mirror path uses its own adapter') }
        elseif ($out.Count) { Add-SsyCheck 'Spiegelstrecke' 'Pfadtrennung Spiegel-Sessions' $me 'OK' (L "$($usedSrc.Count) Quell-IP(s) für $($dsts.Count) Ziel(e)" "$($usedSrc.Count) source IP(s) for $($dsts.Count) target(s)") }
        foreach ($n in $ok | Where-Object { $_.Role -match 'Mirror' }) {
            $cnt = @($rows | Where-Object { $_.Lokal -eq $n.IP }).Count
            if ($cnt -eq 0 -and $script:OwnServers.Count -ge 2) { Add-SsyCheck 'Spiegelstrecke' 'Spiegelkarte in Benutzung' "$($n.Adapter) ($($n.IP))" 'Warnung' (L 'Keine einzige iSCSI-Session über diese Spiegelkarte' 'Not a single iSCSI session over this mirror adapter') (L 'Spiegelpfad über diese Karte herstellen (Gegenstelle, Subnetz, iSCSI-Anmeldung)' 'Establish a mirror path over this adapter (remote side, subnet, iSCSI login)') }
        }
        $pairs = @($out | Select-Object Lokal, Gegenstelle -Unique)
        foreach ($pr in $pairs) {
            $obj = "$($pr.Lokal) -> $($pr.Gegenstelle)"
            # 10 Pings (Verlust in 10-%-Schritten statt 20 %) und 20 TCP-Messungen (einzelne Ausreißer von Wiederholungen unterscheiden)
            $pingCount = 10
            $r = Invoke-SsyPing -Source $pr.Lokal -Target $pr.Gegenstelle -Count $pingCount
            $rtt = $null; try { $rtt = Measure-SsyTcpRtt -Source $pr.Lokal -Target $pr.Gegenstelle -Count 20 } catch { Write-SsyLog (L "TCP-Laufzeitmessung $obj fehlgeschlagen: $($_.Exception.Message)" "TCP round trip measurement $obj failed: $($_.Exception.Message)") }
            $icmpBlocked = ($r.Replies -eq 0 -and $rtt)
            if ($icmpBlocked) { Add-SsyCheck 'Spiegelstrecke' 'Erreichbarkeit/Paketverlust' $obj 'Info' (L 'Ping wird nicht beantwortet, iSCSI-Port 3260 ist aber erreichbar - ICMP vermutlich gefiltert' 'Ping is not answered, but iSCSI port 3260 is reachable - ICMP probably filtered') (L 'Für Paketverlust- und MTU-Prüfung ICMP auf den Spiegelnetzen zulassen' 'Allow ICMP on the mirror networks for the packet loss and MTU checks') }
            elseif ($r.LossPct -gt 0) { Add-SsyCheck 'Spiegelstrecke' 'Erreichbarkeit/Paketverlust' $obj 'Warnung' (L "$($r.LossPct) % Verlust ($($r.Replies) von $pingCount Antworten), Ø $(Format-SsyPingMs $r.AvgMs), max $(Format-SsyPingMs $r.MaxMs)" "$($r.LossPct) % loss ($($r.Replies) of $pingCount replies), avg $(Format-SsyPingMs $r.AvgMs), max $(Format-SsyPingMs $r.MaxMs)") (L 'Netzpfad (NIC, vSwitch, Switch) prüfen' 'Check the network path (NIC, vSwitch, switch)') }
            if ($rtt) {
                $txt = (L "TCP-Verbindungsaufbau Port 3260: Median $($rtt.MedianMs) ms, max $($rtt.MaxMs) ms ($($rtt.Samples) Messungen); Ping Ø $(Format-SsyPingMs $r.AvgMs)" "TCP connection setup port 3260: median $($rtt.MedianMs) ms, max $($rtt.MaxMs) ms ($($rtt.Samples) samples); ping avg $(Format-SsyPingMs $r.AvgMs)")
                $st = if ($rtt.MedianMs -ge $script:T.RttCritMs) { 'Kritisch' } elseif ($rtt.MedianMs -ge $script:T.RttWarnMs) { 'Warnung' } else { 'OK' }
                Add-SsyCheck 'Spiegelstrecke' 'Netzlaufzeit' $obj $st $txt $(if ($st -ne 'OK') { (L "Jeder Host-Schreibvorgang wartet mindestens eine Runde über diese Strecke - für synchrone Spiegelung sollte sie deutlich unter $($script:T.RttWarnMs) ms liegen (NIC-Typ, vSwitch/Switch, CPU-Last, Energiesparen prüfen)" "Every host write waits at least one round trip over this link - for synchronous mirroring it should be well below $($script:T.RttWarnMs) ms (check NIC type, vSwitch/switch, CPU load, power saving)") })
            } elseif ($r.LossPct -lt 100) {
                $st = if ($r.AvgMs -ge $script:T.PingWarnMs) { 'Warnung' } else { 'OK' }
                Add-SsyCheck 'Spiegelstrecke' 'Netzlaufzeit' $obj $st (L "Ping Ø $(Format-SsyPingMs $r.AvgMs), max $(Format-SsyPingMs $r.MaxMs) (nur ms-Auflösung; TCP-Messung auf Port 3260 nicht möglich)" "Ping avg $(Format-SsyPingMs $r.AvgMs), max $(Format-SsyPingMs $r.MaxMs) (ms resolution only; TCP measurement on port 3260 not possible)") $(if ($st -ne 'OK') { (L 'Für synchrone Spiegelung sollte die Laufzeit deutlich unter 1 ms liegen' 'For synchronous mirroring the round trip time should be well below 1 ms') } else { (L 'Werte unter 1 ms sind per Ping nicht unterscheidbar' 'Values below 1 ms cannot be distinguished by ping') })
            }
            $n = $ok | Where-Object { $_.IP -eq $pr.Lokal } | Select-Object -First 1; $mtu = if ($n) { $n.Mtu } else { 1500 }
            if ($icmpBlocked -or $r.Replies -eq 0) { Add-SsyCheck 'Spiegelstrecke' 'MTU Ende-zu-Ende' $obj 'Info' (L "Nicht prüfbar - keine Ping-Antworten (MTU $mtu)" "Not checkable - no ping replies (MTU $mtu)") (L 'MTU auf NIC, vSwitch, Switch und Gegenseite manuell abgleichen' 'Align the MTU on NIC, vSwitch, switch and remote side manually'); continue }
            $f = Invoke-SsyPing -Source $pr.Lokal -Target $pr.Gegenstelle -Count 2 -Size ($mtu - 28) -NoFragment
            if ($f.LossPct -gt 0 -or $f.FragmentNeeded) { Add-SsyCheck 'Spiegelstrecke' 'MTU Ende-zu-Ende' $obj 'Kritisch' (L "Pakete mit MTU $mtu kommen nicht unfragmentiert an" "Packets with MTU $mtu do not arrive unfragmented") (L 'MTU auf allen Strecken (NIC, vSwitch, Switch, Gegenseite) angleichen' 'Align the MTU on all segments (NIC, vSwitch, switch, remote side)') }
            else { Add-SsyCheck 'Spiegelstrecke' 'MTU Ende-zu-Ende' $obj 'OK' (L "MTU $mtu durchgängig" "MTU $mtu end-to-end") }
        }
        foreach ($c in $script:PortConns | Where-Object { $_.Caption -match '^Microsoft iSCSI Initiator on' -and "$($_.Caption)" -match [regex]::Escape("on $me ") }) {
            foreach ($d in @($c.PortADescriptor, $c.PortBDescriptor)) { if (-not $d) { continue }; foreach ($cc in $d.Connections) {
                    if ("$($cc.ConnectionParams.DataDigestMode)" -match 'CRC' -or "$($cc.ConnectionParams.HeaderDigestMode)" -match 'CRC') { Add-SsyCheck 'Spiegelstrecke' 'iSCSI-Digest' $c.Caption 'Info' "Header $($cc.ConnectionParams.HeaderDigestMode), Data $($cc.ConnectionParams.DataDigestMode)" (L 'CRC-Digest kostet CPU und Latenz - nur nutzen, wenn nötig' 'CRC digest costs CPU and latency - use only if needed') } } } }
        foreach ($c in $script:PortConns | Where-Object { $_.Caption -match '^Microsoft iSCSI Initiator on' -and -not $_.Connected }) { Add-SsyCheck 'Spiegelstrecke' 'Spiegel-/Replikationssession verbunden' $c.Caption 'Warnung' (L 'Session nicht verbunden' 'Session not connected') (L 'iSCSI-Anmeldung in der Konsole prüfen' 'Check the iSCSI login in the console') }
        Add-SsyInventory (L "iSCSI-Sessions über die Karten von $me" "iSCSI sessions over the adapters of $me") $rows
    }
}

function Invoke-SsyDeepAnalysis([int]$Seconds = 20) {
    Invoke-SsyStep 'Spiegelstrecke' 'Tiefenanalyse (Paketmitschnitt)' {
        if (-not (Get-Command pktmon.exe -ErrorAction SilentlyContinue)) { Add-SsyCheck 'Tool' 'Tiefenanalyse' $env:COMPUTERNAME 'Info' (L 'pktmon nicht verfügbar (ab Windows Server 2019)' 'pktmon not available (Windows Server 2019 or later)') ''; return }
        $stat = (pktmon status) -join ' '
        if ($stat -notmatch 'not running|nicht ausgef|wird nicht') { Add-SsyCheck 'Tool' 'Tiefenanalyse' $env:COMPUTERNAME 'Info' (L 'Es läuft bereits ein Paketmitschnitt - Tiefenanalyse übersprungen' 'A packet capture is already running - deep analysis skipped') ''; return }
        $flt = (pktmon filter list) -join ' '
        if ($flt -notmatch 'None|Keine') { Add-SsyCheck 'Tool' 'Tiefenanalyse' $env:COMPUTERNAME 'Info' (L 'Es sind bereits pktmon-Filter gesetzt - Tiefenanalyse übersprungen, um sie nicht zu verändern' 'pktmon filters are already set - deep analysis skipped so as not to change them') ''; return }
        $dir = Join-Path $env:TEMP ("SsyDiag_" + [guid]::NewGuid().ToString('N')); New-Item -ItemType Directory -Path $dir -Force | Out-Null
        try {
            pktmon filter add SsyIscsi -t TCP -p 3260 | Out-Null
            pktmon start --capture --pkt-size 128 --file-name (Join-Path $dir 'c.etl') | Out-Null
            for ($i = 1; $i -le $Seconds; $i++) { Start-Sleep -Seconds 1 }
            pktmon stop | Out-Null
            pktmon etl2txt (Join-Path $dir 'c.etl') --out (Join-Path $dir 'c.txt') | Out-Null
            $lines = Get-Content (Join-Path $dir 'c.txt') -ErrorAction SilentlyContinue
            $portals = @($script:Nics.ToArray() | Where-Object { -not $_.Missing })
            $syn = @{}
            foreach ($l in $lines) {
                if ($l -match '(\d+\.\d+\.\d+\.\d+)\.(\d+) > (\d+\.\d+\.\d+\.\d+)\.3260: Flags \[S(EW)?\]') {
                    $src = $Matches[1]; $dst = $Matches[3]
                    $n = $portals | Where-Object { $_.IP -eq $dst } | Select-Object -First 1
                    if ($n) { $syn["$src>$dst"] = [pscustomobject]@{ Src = $src; Dst = $dst; Nic = $n } }
                }
            }
            $established = @(Get-NetTCPConnection -State Established -LocalPort 3260 -ErrorAction SilentlyContinue | ForEach-Object { "$($_.RemoteAddress)>$($_.LocalAddress)" })
            $fails = @($syn.Values | Where-Object { $established -notcontains "$($_.Src)>$($_.Dst)" })
            foreach ($f in $fails) {
                $wrong = -not (Test-SsyInSubnet $f.Src $f.Nic.Subnet)
                Add-SsyCheck 'Spiegelstrecke' 'Fehlschlagende Anmeldeversuche' "$($f.Src) -> $($f.Dst) ($($f.Nic.Adapter))" 'Warnung' $(if ($wrong) { (L "Initiator $($f.Src) versucht sich anzumelden, liegt aber nicht im Subnetz der Zielkarte - Antwort kann nicht zugestellt werden" "Initiator $($f.Src) tries to log in but is not in the subnet of the target adapter - the reply cannot be delivered") } else { (L "Verbindungsversuche von $($f.Src) ohne Erfolg" "Connection attempts from $($f.Src) unsuccessful") }) $(if ($wrong) { (L 'Auf der Initiator-Seite (Host/Partner) einen Netzwerkport im passenden Subnetz verwenden bzw. Netzmasken angleichen (z. B. ESXi: VMkernel-Port mit /24 im Zielnetz)' 'On the initiator side (host/partner), use a network port in the matching subnet or align the netmasks (e.g. ESXi: VMkernel port with /24 in the target network)') } else { (L 'Zielport, Firewall und iSCSI-Konfiguration prüfen' 'Check the target port, firewall and iSCSI configuration') })
            }
            if (-not $fails.Count) { Add-SsyCheck 'Spiegelstrecke' 'Fehlschlagende Anmeldeversuche' $env:COMPUTERNAME 'OK' (L "Keine im Mitschnitt ($Seconds s)" "None in the capture ($Seconds s)") }
        } finally {
            if (((pktmon status) -join ' ') -notmatch 'not running|nicht ausgef|wird nicht') { $null = & pktmon stop 2>&1 }
            $null = & pktmon filter remove 2>&1
            Remove-Item -Path $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
#endregion

#region Leistung
function Get-SsySnapshot {
    $items = New-Object System.Collections.Generic.List[object]
    $add = { param($kind, $obj, $name, $server) $pc = Get-SsyPerf $obj.Id; if ($pc -and $pc.CollectionTime -and ([datetime]$pc.CollectionTime).Year -gt 2000) { $items.Add([pscustomobject]@{ Kind = $kind; Id = [string]$obj.Id; Name = $name; Server = $server; Counter = $pc; Object = $obj }) } }
    foreach ($s in $script:OwnServers) { & $add 'Server' $s $s.Caption $s.Caption }
    foreach ($p in $script:Pools) { & $add 'Pool' $p $p.ExtendedCaption (Get-SsyServerFromCaption $p.ExtendedCaption) }
    foreach ($v in $script:VDisks) { & $add 'VirtualDisk' $v $v.Caption $null }
    foreach ($l in $script:LDisks) { $sv = Get-SsyServerFromCaption $l.ExtendedCaption; if ($script:OwnNames -contains $sv) { & $add 'LogicalDisk' $l $l.ExtendedCaption $sv } }
    foreach ($d in $script:PDisks | Where-Object { $_.PoolMemberId }) { & $add 'PhysicalDisk' $d $d.ExtendedCaption (Get-SsyServerFromCaption $d.ExtendedCaption) }
    foreach ($pt in $script:Ports) {
        if ($script:OwnIds -notcontains "$($pt.HostId)" -or "$($pt.PortType)" -eq 'Loopback' -or -not $pt.Connected -or -not $pt.ServerPortProperties) { continue }
        if ("$($pt.ServerPortProperties.Role)" -notmatch 'Frontend|Mirror' -or "$($pt.PortMode)" -eq 'Initiator') { continue }
        & $add 'Port' $pt $pt.ExtendedCaption (Get-SsyServerFromCaption $pt.ExtendedCaption)
    }
    foreach ($r in $script:Repl) { & $add 'Replication' $r $r.ExtendedCaption $null }
    $items
}

# Misst in mehreren Schnappschüssen (alle T.SampleSec Sekunden). Ergebnis je Objekt: Mittelwert über die ganze Messung (wie bisher)
# plus Spitzenwerte (*Max) aus den Einzelintervallen - kurze Latenzspitzen gehen im Mittel sonst unter.
# Spitzen der Latenz zählen nur aus Intervallen mit nennenswerter Last (T.MinIops), sonst erzeugt eine einzelne I/O Scheinspitzen.
function Measure-SsyPerformance([int]$Seconds = 60) {
    $n = if (Test-SsyOffline) { [math]::Max(1, [int]$script:Raw.Meta.Snapshots - 1) } else { [math]::Max(1, [int][math]::Floor($Seconds / [math]::Max(1, $script:T.SampleSec))) }
    if ($script:Raw -and $script:Raw.Mode -eq 'Record') { $script:Raw.Meta['Snapshots'] = $n + 1 }
    $snaps = New-Object System.Collections.Generic.List[object]
    $script:RawPhase = 'Snap1'; $snaps.Add(@(Get-SsySnapshot))
    $t0 = Get-Date
    for ($i = 1; $i -le $n; $i++) {
        if (-not (Test-SsyOffline)) {   # offline liegen alle Schnappschüsse schon vor - die Intervalle kommen aus deren Zeitstempeln
            $target = $t0.AddSeconds($Seconds * $i / $n)
            while ((Get-Date) -lt $target) { Start-Sleep -Milliseconds 200 }
            Write-SsyProgress ([int](55 + 35 * $i / $n)) "Messe Leistung … $([int]($Seconds * $i / $n)) / $Seconds s"
        }
        $script:RawPhase = "Snap$($i + 1)"; $snaps.Add(@(Get-SsySnapshot))
    }
    $script:RawPhase = 'Check'
    $total = @(Get-SsyIntervalSet $snaps[0] $snaps[$n] $Seconds)
    if ($n -ge 2) {
        $parts = @{}
        for ($i = 0; $i -lt $n; $i++) { foreach ($x in @(Get-SsyIntervalSet $snaps[$i] $snaps[$i + 1] ($Seconds / $n))) { $k = "$($x.Kind)|$($x.Id)"; if (-not $parts[$k]) { $parts[$k] = @() }; $parts[$k] += $x } }
        $peak = [ordered]@{ FeLatMs = 'FeIOPS'; MirrorLatMs = 'MirrorIOPS'; PoolLatMs = 'PoolIOPS'; LatMs = 'IOPS'; ReadLatMs = 'IOPS'; WriteLatMs = 'IOPS'; BackendLatMs = 'IOPS'; FeIOPS = $null; MirrorIOPS = $null; IOPS = $null; MBps = $null }
        foreach ($t in $total) {
            $same = @($parts["$($t.Kind)|$($t.Id)"])
            foreach ($prop in $peak.Keys) {
                if (-not $t.PSObject.Properties[$prop]) { continue }
                $load = $peak[$prop]
                $vals = @($same | Where-Object { $null -ne $_.$prop -and (-not $load -or [double]$_.$load -ge $script:T.MinIops) } | ForEach-Object { [double]$_.$prop })
                if ($vals.Count) { Add-Member -InputObject $t -NotePropertyName "${prop}Max" -NotePropertyValue (($vals | Measure-Object -Maximum).Maximum) -Force }
            }
            Add-Member -InputObject $t -NotePropertyName 'Intervals' -NotePropertyValue $n -Force
        }
    }
    $total
}

# Rechnet aus zwei Schnappschüssen die Werte je Objekt (Raten, Latenzen, Trefferquoten)
function Get-SsyIntervalSet($s1, $s2, [double]$Seconds) {
    $first = @{}; foreach ($x in $s1) { $first["$($x.Kind)|$($x.Id)"] = $x }
    foreach ($b in $s2) {
        $a = $first["$($b.Kind)|$($b.Id)"]; if (-not $a) { continue }
        $c1 = $a.Counter; $c2 = $b.Counter
        $dt = ([datetime]$c2.CollectionTime - [datetime]$c1.CollectionTime).TotalSeconds; if ($dt -le 0) { $dt = $Seconds }
        $D = { param($p) Get-SsyDelta $c1 $c2 $p }
        $rate = { param($v) if ($null -eq $v) { $null } else { [math]::Round($v / $dt, 1) } }
        $ops = & $D 'TotalOperations'; $rd = & $D 'TotalReads'; $wr = & $D 'TotalWrites'; $by = & $D 'TotalBytesTransferred'
        $mb = if ($null -ne $by) { $by / 1MB } else { $null }
        $r = [ordered]@{ Kind = $b.Kind; Id = $b.Id; Name = $b.Name; Server = $b.Server; IntervalSec = [math]::Round($dt, 1) }
        switch ($b.Kind) {
            'Server' {
                $feOps = & $D 'FrontEndTargetOperations'; $miOps = & $D 'MirrorTargetOperations'; $poOps = & $D 'PoolOperations'
                $r.FeIOPS = & $rate $feOps; $r.FeLatMs = Get-SsyRatio (& $D 'FrontEndTargetTotalOperationsTime') $feOps
                $r.MirrorIOPS = & $rate $miOps; $r.MirrorLatMs = Get-SsyRatio (& $D 'MirrorTargetTotalOperationsTime') $miOps
                $r.PoolIOPS = & $rate $poOps; $r.PoolLatMs = Get-SsyRatio (& $D 'PoolTotalOperationsTime') $poOps
                $tb = & $D 'TargetBytesTransferred'; $r.MBps = & $rate ($(if ($null -ne $tb) { $tb / 1MB }))
                $r.CacheWriteHitPct = Get-SsyHitPct (& $D 'CacheWriteHits') (& $D 'CacheWriteMisses'); $r.CacheReadHitPct = Get-SsyHitPct (& $D 'CacheReadHits') (& $D 'CacheReadMisses')
                $r.PollerLoad = $c2.PollerLoad; $r.ReplMBToSend = [math]::Round($c2.ReplicationBytesToSend / 1MB, 1)
            }
            'Pool' { $r.IOPS = & $rate $ops; $r.ReadIOPS = & $rate $rd; $r.WriteIOPS = & $rate $wr; $r.MBps = & $rate $mb; $r.LatMs = Get-SsyRatio (& $D 'TotalOperationsTime') $ops; $r.ReadLatMs = Get-SsyRatio (& $D 'TotalReadTime') $rd; $r.WriteLatMs = Get-SsyRatio (& $D 'TotalWriteTime') $wr }
            'PhysicalDisk' { $r.IOPS = & $rate $ops; $r.MBps = & $rate $mb; $r.LatMs = Get-SsyRatio (& $D 'TotalOperationsTime') $ops; $r.ReadLatMs = Get-SsyRatio (& $D 'TotalReadsTime') $rd; $r.WriteLatMs = Get-SsyRatio (& $D 'TotalWritesTime') $wr
                # Mittlere Zahl offener Aufträge nach Little's Law (IOPS x Antwortzeit). Der DataCore-Zähler AverageQueueLength
                # ist dafür nicht brauchbar (im Feldtest 814 bei 986 IOPS und 0,21 ms - rechnerisch 0,2); er bleibt nur als Rohwert im JSON.
                $r.QueueLen = if ($null -ne $r.IOPS -and $null -ne $r.LatMs) { [math]::Round($r.IOPS * $r.LatMs / 1000, 2) } else { $null }
                $r.QueueCounterRaw = $c2.AverageQueueLength }
            'LogicalDisk' {
                $r.IOPS = & $rate $ops; $r.WriteIOPS = & $rate $wr; $r.MBps = & $rate $mb; $r.ReadLatMs = Get-SsyRatio (& $D 'TotalReadTime') $rd; $r.WriteLatMs = Get-SsyRatio (& $D 'TotalWriteTime') $wr
                $r.BackendLatMs = Get-SsyRatio (& $D 'CacheBackendTotalOperationsTime') (& $D 'CacheBackendTotalOperations'); $r.CacheWriteHitPct = Get-SsyHitPct (& $D 'CacheWriteHits') (& $D 'CacheWriteMisses'); $r.PendingToMirror = $c2.PendingClientIOsToMirror
            }
            'VirtualDisk' { $r.IOPS = & $rate $ops; $r.ReadIOPS = & $rate $rd; $r.WriteIOPS = & $rate $wr; $r.MBps = & $rate $mb; $r.AvgKB = Get-SsyRatio ($(if ($null -ne $by) { $by / 1KB })) $ops 1; $r.CacheWriteHitPct = Get-SsyHitPct (& $D 'CacheWriteHits') (& $D 'CacheWriteMisses'); $r.CacheReadHitPct = Get-SsyHitPct (& $D 'CacheReadHits') (& $D 'CacheReadMisses') }
            'Port' {
                $tOps = & $D 'TargetOperations'; $r.Role = "$($b.Object.ServerPortProperties.Role)"; $r.IOPS = & $rate $ops; $r.MBps = & $rate $mb; $r.LatMs = Get-SsyRatio (& $D 'TargetTotalOperationsTime') $tOps
                $err = 0; foreach ($e in 'LinkFailureCount', 'LossOfSyncCount', 'LossOfSignalCount', 'PrimitiveSeqProtocolErrCount', 'InvalidTransmissionWordCount', 'InvalidCrcCount') { $v = & $D $e; if ($v) { $err += $v } }
                $r.ErrorsDelta = $err; $r.BusyDelta = & $D 'BusyCount'
            }
            'Replication' { $sent = & $D 'BytesSent'; $r.MBps = & $rate ($(if ($null -ne $sent) { $sent / 1MB })); $r.MBToSend = [math]::Round($c2.BytesToSend / 1MB, 1); $r.TimeLagSec = $c2.TimeLag; $r.InitPct = $c2.InitializationPercentage; $r.BufferFreePct = $c2.ReplicationBufferPercentFreeSpace }
        }
        [pscustomobject]$r
    }
}

function Format-SsyMeasurement($m) {
    $cols = [ordered]@{
        Server = 'Name', 'FeIOPS', 'FeLatMs', 'FeLatMsMax', 'MirrorIOPS', 'MirrorLatMs', 'MirrorLatMsMax', 'PoolIOPS', 'PoolLatMs', 'MBps', 'CacheWriteHitPct', 'CacheReadHitPct', 'PollerLoad', 'ReplMBToSend'
        VirtualDisk = 'Name', 'IOPS', 'ReadIOPS', 'WriteIOPS', 'MBps', 'AvgKB', 'CacheWriteHitPct', 'CacheReadHitPct'
        LogicalDisk = 'Name', 'IOPS', 'WriteIOPS', 'MBps', 'ReadLatMs', 'WriteLatMs', 'BackendLatMs', 'CacheWriteHitPct', 'PendingToMirror'
        Pool = 'Name', 'IOPS', 'ReadIOPS', 'WriteIOPS', 'MBps', 'LatMs', 'LatMsMax', 'ReadLatMs', 'WriteLatMs'
        PhysicalDisk = 'Name', 'IOPS', 'MBps', 'LatMs', 'ReadLatMs', 'WriteLatMs', 'QueueLen'
        Port = 'Name', 'Role', 'IOPS', 'MBps', 'LatMs', 'ErrorsDelta', 'BusyDelta'
        Replication = 'Name', 'MBps', 'MBToSend', 'TimeLagSec', 'InitPct', 'BufferFreePct'
    }
    $titles = if ($script:Lang -eq 'en') { @{ Server = 'Servers (Fe = host access, Mirror = incoming mirror writes)'; VirtualDisk = 'Virtual disks'; LogicalDisk = 'Logical disks (per server)'; Pool = 'Disk pools'; PhysicalDisk = 'Pool disks'; Port = 'Frontend and mirror ports'; Replication = 'Replications' } }
    else { @{ Server = 'Server (Fe = Host-Zugriffe, Mirror = eingehende Spiegel-Schreibvorgänge)'; VirtualDisk = 'Virtuelle Disks'; LogicalDisk = 'Logical Disks (je Server)'; Pool = 'Disk-Pools'; PhysicalDisk = 'Pool-Disks'; Port = 'Frontend- und Spiegel-Ports'; Replication = 'Replikationen' } }
    $sb = New-Object System.Text.StringBuilder
    foreach ($k in $cols.Keys) {
        $g = @($m | Where-Object Kind -eq $k | Sort-Object @{ e = { if ($null -ne $_.IOPS) { [double]$_.IOPS } else { [double]$_.FeIOPS } }; Descending = $true }, Name); if (-not $g.Count) { continue }
        [void]$sb.AppendLine("=== $($titles[$k]) - $(L 'Intervall' 'interval') $($g[0].IntervalSec) s ===")
        [void]$sb.AppendLine((($g | Select-Object $cols[$k] | Format-Table -AutoSize | Out-String -Width 400).Trim())); [void]$sb.AppendLine('')
    }
    [void]$sb.AppendLine((L "Einheiten: IOPS = Operationen/s, MBps = MB/s, *LatMs = mittlere Antwortzeit in ms, *Max = Spitzenwert des schlechtesten Teilintervalls (ca. $([int]$script:T.SampleSec) s, nur bei Last), *Pct = Prozent. Sortiert nach Last." "Units: IOPS = operations/s, MBps = MB/s, *LatMs = average response time in ms, *Max = peak of the worst sub-interval (approx. $([int]$script:T.SampleSec) s, only under load), *Pct = percent. Sorted by load."))
    $sb.ToString()
}

function Test-SsyPerformance($m) {
    $T = $script:T; $m = @($m)
    $sev = { param($v, $warn, $crit) if ($null -eq $v) { $null } elseif ($v -ge $crit) { 'Kritisch' } elseif ($v -ge $warn) { 'Warnung' } else { $null } }
    $srv = @($m | Where-Object Kind -eq 'Server'); $narr = @()
    foreach ($s in $srv) {
        if ($s.FeIOPS -ge $T.MinIops) {
            $x = & $sev $s.FeLatMs $T.FeWarnMs $T.FeCritMs; $cause = @()
            foreach ($p in $srv | Where-Object { $_.Name -ne $s.Name -and $_.MirrorIOPS -ge $T.MinIops }) {
                if ($p.MirrorLatMs -ge $T.MirrorWarnMs) { $cause += (L "Spiegelziel $($p.Name) braucht $($p.MirrorLatMs) ms pro Spiegel-Schreibvorgang" "mirror target $($p.Name) needs $($p.MirrorLatMs) ms per mirror write") }
                if ($p.PoolLatMs -ge $T.PoolWarnMs) { $cause += (L "Pool-Backend auf $($p.Name) braucht $($p.PoolLatMs) ms" "pool backend on $($p.Name) needs $($p.PoolLatMs) ms") }
            }
            if ($s.PoolLatMs -ge $T.PoolWarnMs) { $cause += (L "eigenes Pool-Backend braucht $($s.PoolLatMs) ms" "own pool backend needs $($s.PoolLatMs) ms") }
            if ($null -ne $s.CacheWriteHitPct -and $s.CacheWriteHitPct -lt $T.CacheHitWarnPct) { $cause += (L "Schreib-Cache-Trefferquote nur $($s.CacheWriteHitPct) %" "write cache hit rate only $($s.CacheWriteHitPct) %") }
            $line = (L "$($s.Name): $($s.FeIOPS) IOPS von Hosts, mittlere Antwortzeit $($s.FeLatMs) ms$(if ($null -ne $s.FeLatMsMax) { " (Spitze $($s.FeLatMsMax) ms)" })" "$($s.Name): $($s.FeIOPS) IOPS from hosts, average response time $($s.FeLatMs) ms$(if ($null -ne $s.FeLatMsMax) { " (peak $($s.FeLatMsMax) ms)" })")
            if ($x) { $why = if ($cause) { (L 'Wahrscheinliche Ursache: ' 'Probable cause: ') + ($cause -join '; ') } else { (L 'Keine eindeutige Ursache in Spiegel/Pool/Cache - Frontend-Netz und Host-Seite prüfen' 'No clear cause in mirror/pool/cache - check the frontend network and host side') }; Add-SsyCheck 'Leistung' 'Antwortzeit für Hosts' $s.Name $x (L "$($s.FeLatMs) ms bei $($s.FeIOPS) IOPS / $($s.MBps) MB/s" "$($s.FeLatMs) ms at $($s.FeIOPS) IOPS / $($s.MBps) MB/s") $why; $narr += (L "$line - zu hoch. $why." "$line - too high. $why.") }
            else { Add-SsyCheck 'Leistung' 'Antwortzeit für Hosts' $s.Name 'OK' (L "$($s.FeLatMs) ms bei $($s.FeIOPS) IOPS" "$($s.FeLatMs) ms at $($s.FeIOPS) IOPS"); $narr += (L "$line - im grünen Bereich." "$line - fine.") }
            # Mittelwert unauffällig, aber kurze Spitzen über der kritischen Grenze: Hosts spüren das als Hänger
            if (-not $x -and $null -ne $s.FeLatMsMax -and $s.FeLatMsMax -ge $T.FeCritMs) { Add-SsyCheck 'Leistung' 'Latenzspitzen für Hosts' $s.Name 'Warnung' (L "Mittel $($s.FeLatMs) ms, Spitze $($s.FeLatMsMax) ms (schlechtestes von $($s.Intervals) Intervallen à ca. $([int]$T.SampleSec) s)" "Average $($s.FeLatMs) ms, peak $($s.FeLatMsMax) ms (worst of $($s.Intervals) intervals of approx. $([int]$T.SampleSec) s)") (L 'Kurzzeitige Engpässe: Messung unter Last wiederholen und Spitzen den Ebenen zuordnen (Spiegel, Pool, Disks in den Messwerten, Spalten *Max)' 'Short bottlenecks: repeat the measurement under load and attribute the peaks to the layers (mirror, pool, disks in the measurements, columns *Max)') }
        }
        if ($s.MirrorIOPS -ge $T.MinIops) {
            $x = & $sev $s.MirrorLatMs $T.MirrorWarnMs $T.MirrorCritMs
            if ($x) {
                $cacheOk = ($null -eq $s.CacheWriteHitPct -or $s.CacheWriteHitPct -ge $T.CacheHitWarnPct); $poolOk = ($null -eq $s.PoolLatMs -or $s.PoolLatMs -lt $T.PoolWarnMs)
                $rec = if ($cacheOk -and $poolOk) { (L "Cache ($($s.CacheWriteHitPct) % Treffer) und Pool ($($s.PoolLatMs) ms) auf $($s.Name) sind unauffällig - die Zeit geht auf der Spiegelstrecke verloren (NIC-Typ, Subnetz-Design, CPU-Last, iSCSI-Einstellungen; siehe Netzwerk/Spiegelstrecke)" "Cache ($($s.CacheWriteHitPct) % hits) and pool ($($s.PoolLatMs) ms) on $($s.Name) are fine - the time is lost on the mirror link (NIC type, subnet design, CPU load, iSCSI settings; see Network/Mirror Link)") } else { (L "Ziel $($s.Name) kann nicht schnell genug aufnehmen (Cache-Treffer $($s.CacheWriteHitPct) %, Pool $($s.PoolLatMs) ms) - RAM/Cache und Backend dort prüfen" "Target $($s.Name) cannot absorb fast enough (cache hits $($s.CacheWriteHitPct) %, pool $($s.PoolLatMs) ms) - check RAM/cache and backend there") }
                Add-SsyCheck 'Leistung' 'Spiegel-Schreiblatenz' $s.Name $x (L "$($s.MirrorLatMs) ms bei $($s.MirrorIOPS) Spiegel-IOPS (jeder Host-Schreibvorgang wartet darauf)" "$($s.MirrorLatMs) ms at $($s.MirrorIOPS) mirror IOPS (every host write waits for this)") $rec
            } else { Add-SsyCheck 'Leistung' 'Spiegel-Schreiblatenz' $s.Name 'OK' (L "$($s.MirrorLatMs) ms bei $($s.MirrorIOPS) IOPS" "$($s.MirrorLatMs) ms at $($s.MirrorIOPS) IOPS") }
            if (-not $x -and $null -ne $s.MirrorLatMsMax -and $s.MirrorLatMsMax -ge $T.MirrorCritMs) { Add-SsyCheck 'Leistung' 'Latenzspitzen Spiegel' $s.Name 'Warnung' (L "Mittel $($s.MirrorLatMs) ms, Spitze $($s.MirrorLatMsMax) ms (schlechtestes von $($s.Intervals) Intervallen)" "Average $($s.MirrorLatMs) ms, peak $($s.MirrorLatMsMax) ms (worst of $($s.Intervals) intervals)") (L 'Kurzzeitige Engpässe auf der Spiegelstrecke oder beim Spiegelziel - Netz und Ziel-Backend in diesem Zeitraum prüfen' 'Short bottlenecks on the mirror link or at the mirror target - check the network and target backend in this period') }
        }
        if ($s.PoolIOPS -ge 1) { $x = & $sev $s.PoolLatMs $T.PoolWarnMs $T.PoolCritMs; if ($x) { Add-SsyCheck 'Leistung' 'Pool-Backend-Latenz' $s.Name $x (L "$($s.PoolLatMs) ms bei $($s.PoolIOPS) Ops/s" "$($s.PoolLatMs) ms at $($s.PoolIOPS) ops/s") (L 'Darunterliegenden Speicher (RAID, Disks, Datastore) prüfen oder Last verteilen' 'Check the underlying storage (RAID, disks, datastore) or spread the load') } else { Add-SsyCheck 'Leistung' 'Pool-Backend-Latenz' $s.Name 'OK' "$($s.PoolLatMs) ms" } }
        if ($null -ne $s.CacheWriteHitPct -and $s.CacheWriteHitPct -lt $T.CacheHitWarnPct -and ($s.FeIOPS + $s.MirrorIOPS) -ge $T.MinIops) { Add-SsyCheck 'Leistung' 'Schreib-Cache-Trefferquote' $s.Name 'Warnung' "$($s.CacheWriteHitPct) %" (L 'Cache läuft voll: Backend schreibt nicht schnell genug weg oder zu wenig RAM für Cache' 'Cache is filling up: backend does not destage fast enough or too little RAM for cache') }
        $x = & $sev $s.PollerLoad $T.PollerWarn $T.PollerCrit; if ($x) { Add-SsyCheck 'Leistung' 'Poller-Last' $s.Name $x "$($s.PollerLoad) %" (L 'Mehr Poller-CPUs oder Last verteilen' 'More poller CPUs or spread the load') }
    }
    if (-not ($srv | Where-Object { $_.FeIOPS -ge $T.MinIops })) {
        $narr += (L "Im Messzeitraum lag kaum Host-Last an (unter $($T.MinIops) IOPS) - Antwortzeiten sind so nicht aussagekräftig. Messung unter typischer Last wiederholen." "There was hardly any host load during the measurement (below $($T.MinIops) IOPS) - response times are therefore not meaningful. Repeat the measurement under typical load.")
        Add-SsyCheck 'Leistung' 'Messung aussagekräftig' $script:Group.Caption 'Info' (L 'Zu wenig Host-Last im Messzeitraum' 'Too little host load during the measurement') (L 'Messung unter typischer Last wiederholen' 'Repeat the measurement under typical load')
    }
    $pools = @($m | Where-Object { $_.Kind -eq 'Pool' -and $_.IOPS -ge 1 -and $_.LatMs })
    if ($pools.Count -ge 2) {
        $slow = $pools | Sort-Object LatMs -Descending | Select-Object -First 1; $fast = $pools | Sort-Object LatMs | Select-Object -First 1
        if ($fast.LatMs -gt 0 -and ($slow.LatMs / $fast.LatMs) -ge $T.AsymmetryFactor -and $slow.LatMs -ge 5) { Add-SsyCheck 'Leistung' 'Gleichmäßige Pools' $slow.Name 'Warnung' (L "$([math]::Round($slow.LatMs / $fast.LatMs, 1))-mal langsamer als $($fast.Name) ($($slow.LatMs) vs. $($fast.LatMs) ms)" "$([math]::Round($slow.LatMs / $fast.LatMs, 1)) times slower than $($fast.Name) ($($slow.LatMs) vs. $($fast.LatMs) ms)") (L 'Bei gespiegelten vDisks bestimmt die langsamere Seite das Tempo - Backends angleichen' 'With mirrored vDisks the slower side sets the pace - align the backends') }
    }
    foreach ($d in $m | Where-Object { $_.Kind -eq 'PhysicalDisk' -and $_.IOPS -ge 1 }) {
        $x = & $sev $d.LatMs $T.DiskWarnMs $T.DiskCritMs; if ($x) { Add-SsyCheck 'Leistung' 'Disk-Latenz' $d.Name $x (L "$($d.LatMs) ms bei $($d.IOPS) IOPS" "$($d.LatMs) ms at $($d.IOPS) IOPS") (L 'Disk/Datastore prüfen, ggf. ersetzen oder entlasten' 'Check the disk/datastore, replace or relieve it if needed') }
        if ($null -ne $d.QueueLen -and $d.QueueLen -ge $T.QueueWarn) {
            $txt = (L "Im Mittel $($d.QueueLen) offene Aufträge (IOPS x Antwortzeit) bei $($d.IOPS) IOPS, $($d.LatMs) ms" "On average $($d.QueueLen) outstanding requests (IOPS x response time) at $($d.IOPS) IOPS, $($d.LatMs) ms")
            if ($d.LatMs -ge $T.DiskWarnMs) { Add-SsyCheck 'Leistung' 'Disk-Warteschlange' $d.Name 'Warnung' $txt (L 'Disk ist ausgelastet und antwortet langsam - Last verteilen oder schnellere Disk' 'Disk is saturated and responds slowly - spread the load or use a faster disk') }
            else { Add-SsyCheck 'Leistung' 'Disk-Warteschlange' $d.Name 'Info' $txt (L 'Viele parallele Aufträge, die Disk antwortet aber noch schnell - beobachten' 'Many parallel requests, but the disk still responds quickly - keep an eye on it') }
        }
    }
    foreach ($l in $m | Where-Object Kind -eq 'LogicalDisk') {
        if ($l.PendingToMirror -ge $T.PendingMirrorWarn) { Add-SsyCheck 'Leistung' 'Wartende Spiegel-Schreibvorgänge' $l.Name 'Warnung' (L "$($l.PendingToMirror) ausstehend" "$($l.PendingToMirror) pending") (L 'Spiegelpfad und Partner prüfen' 'Check the mirror path and partner') }
        if ($l.IOPS -ge $T.MinIops) { $x = & $sev $l.BackendLatMs $T.PoolWarnMs $T.PoolCritMs; if ($x) { Add-SsyCheck 'Leistung' 'Cache-Destage-Latenz' $l.Name $x "$($l.BackendLatMs) ms" (L 'Backend dieser Seite prüfen' 'Check the backend of this side') } }
    }
    foreach ($p in $m | Where-Object Kind -eq 'Port') {
        if ($p.ErrorsDelta -gt 0) { Add-SsyCheck 'Leistung' 'Port-Fehler' $p.Name 'Warnung' (L "$($p.ErrorsDelta) Übertragungsfehler im Messintervall" "$($p.ErrorsDelta) transmission errors in the measurement interval") (L 'Verkabelung, NIC, Switch-Port prüfen' 'Check cabling, NIC, switch port') }
        if ($p.BusyDelta -gt 0) { Add-SsyCheck 'Leistung' 'Port überlastet' $p.Name 'Warnung' (L "$($p.BusyDelta) Busy-Antworten" "$($p.BusyDelta) busy responses") (L 'Last auf weitere Ports verteilen' 'Spread the load over more ports') }
        if ($p.IOPS -ge $T.MinIops -and $p.LatMs -ge $T.PortWarnMs) { Add-SsyCheck 'Leistung' 'Port-Antwortzeit' $p.Name 'Warnung' (L "$($p.LatMs) ms ($($p.Role)) bei $($p.IOPS) IOPS" "$($p.LatMs) ms ($($p.Role)) at $($p.IOPS) IOPS") (L 'Latenz entsteht hinter dem Port (Cache/Spiegel/Backend) oder im Netz' 'Latency arises behind the port (cache/mirror/backend) or in the network') }
    }
    $topV = @($m | Where-Object { $_.Kind -eq 'VirtualDisk' -and $_.IOPS -ge $T.MinIops } | Sort-Object { [double]$_.IOPS } -Descending | Select-Object -First ([int]$T.TopN))
    if ($topV.Count) { $narr += (L "Meiste Last (vDisks): " "Highest load (vDisks): ") + (($topV | ForEach-Object { "$($_.Name) $($_.IOPS) IOPS/$($_.MBps) MB/s" }) -join '; ') + '.' }
    $slowL = @($m | Where-Object { $_.Kind -eq 'LogicalDisk' -and $_.IOPS -ge $T.MinIops -and $null -ne $_.WriteLatMs } | Sort-Object { [double]$_.WriteLatMs } -Descending | Select-Object -First 3)
    if ($slowL.Count -and [double]$slowL[0].WriteLatMs -ge $T.MirrorWarnMs) { $narr += (L "Höchste Schreiblatenz (vDisk je Server): " "Highest write latency (vDisk per server): ") + (($slowL | ForEach-Object { "$($_.Name) $($_.WriteLatMs) ms" }) -join '; ') + '.' }
    foreach ($r in $m | Where-Object Kind -eq 'Replication') { if ($r.MBps -gt 0) { $narr += (L "Replikation $($r.Name): $($r.MBps) MB/s übertragen, $($r.MBToSend) MB ausstehend$(if ($r.InitPct) { ", Initialisierung $($r.InitPct) %" })." "Replication $($r.Name): $($r.MBps) MB/s transferred, $($r.MBToSend) MB pending$(if ($r.InitPct) { ", initialization $($r.InitPct) %" }).") } }
    $script:PerfNarrative = $narr -join "`r`n"
}
#endregion

#region Bewertung, Vergleich, Bericht
# Punktzahl: Abzug je ART von Befund (Prüfung), nicht je Objekt - kritisch 20 (max. 60), Warnung 3 (max. 45), Hinweis 1 (max. 5).
# Tool-Befunde und akzeptierte Befunde (Status OK) zählen nicht.
$script:ScoreRules = @{ Kritisch = @{ Points = 20; Max = 60 }; Warnung = @{ Points = 3; Max = 45 }; Info = @{ Points = 1; Max = 5 } }
function Get-SsyScore($Checks) {
    $c = @($Checks | Where-Object { $_.Category -ne 'Tool' })
    $score = 100
    foreach ($st in 'Kritisch', 'Warnung', 'Info') {
        $n = @($c | Where-Object Status -eq $st | Select-Object -ExpandProperty Check -Unique).Count
        $score -= [math]::Min($script:ScoreRules[$st].Max, $script:ScoreRules[$st].Points * $n)
    }
    [int][math]::Max(0, $score)
}
function Get-SsyGrade($Checks) {
    $c = @($Checks | Where-Object { $_.Category -ne 'Tool' })
    if (@($c | Where-Object Status -eq 'Kritisch').Count) { 'Rot' } elseif (@($c | Where-Object Status -eq 'Warnung').Count) { 'Gelb' } else { 'Grün' }
}
# Aufschlüsselung: Abzug je Status und je Prüfung, dazu was das Beheben (oder Akzeptieren) aller Objekte einer Prüfung brächte.
# Wegen der Obergrenzen kann das weniger sein als der Nennwert (z. B. 7 Hinweis-Prüfungen, aber höchstens 5 Punkte Abzug).
function Get-SsyScoreBreakdown($Checks) {
    $c = @($Checks | Where-Object { $_.Category -ne 'Tool' })
    $score = Get-SsyScore $c
    $rows = foreach ($g in @($c | Where-Object { $_.Rank -ge 1 } | Group-Object Status, Check)) {
        $f = $g.Group[0]
        $rest = @($c | Where-Object { -not ($_.Status -eq $f.Status -and $_.Check -eq $f.Check) })
        $after = Get-SsyScore $rest
        [pscustomobject]@{ Status = $f.Status; Rank = $f.Rank; Check = $f.Check; Category = (@($g.Group | ForEach-Object { $_.Category } | Sort-Object -Unique) -join ', ')
            Objects = $g.Count; Points = $script:ScoreRules[$f.Status].Points; Gain = $after - $score; ScoreAfter = $after; GradeAfter = (Get-SsyGrade $rest) }
    }
    $sums = foreach ($st in 'Kritisch', 'Warnung', 'Info') {
        $n = @($rows | Where-Object Status -eq $st).Count
        [pscustomobject]@{ Status = $st; Checks = $n; Nominal = $script:ScoreRules[$st].Points * $n; Deduction = [math]::Min($script:ScoreRules[$st].Max, $script:ScoreRules[$st].Points * $n); Max = $script:ScoreRules[$st].Max }
    }
    [pscustomobject]@{ Score = $score; Totals = @($sums); Items = @($rows | Sort-Object @{ Expression = 'Gain'; Descending = $true }, @{ Expression = 'Rank'; Descending = $true }, Check) }
}
function Format-SsyScoreBreakdown($B) {
    $sb = New-Object System.Text.StringBuilder
    $en = ($script:Lang -eq 'en')
    $label = if ($en) { @{ Kritisch = 'critical'; Warnung = 'with warning'; Info = 'with info' } } else { @{ Kritisch = 'kritisch'; Warnung = 'mit Warnung'; Info = 'mit Hinweis' } }
    $parts = @(foreach ($t in $B.Totals | Where-Object Checks) { if ($en) { "$($t.Deduction) ($($t.Checks) check(s) $($label[$t.Status])$(if ($t.Nominal -gt $t.Max) { ", at most $($t.Max)" }))" } else { "$($t.Deduction) ($($t.Checks) Prüfung(en) $($label[$t.Status])$(if ($t.Nominal -gt $t.Max) { ", höchstens $($t.Max)" }))" } })
    if (-not $parts.Count) { return (L 'Punkte: 100 (keine Abzüge)' 'Score: 100 (no deductions)') }
    [void]$sb.AppendLine("$(L 'Punkte' 'Score'): 100 - $($parts -join ' - ') = $($B.Score)")
    [void]$sb.AppendLine((L 'Abzug je Art von Befund (Prüfung), nicht je Objekt: kritisch 20 (höchstens 60), Warnung 3 (höchstens 45), Hinweis 1 (höchstens 5).' 'Deduction per type of finding (check), not per object: critical 20 (at most 60), warning 3 (at most 45), info 1 (at most 5).'))
    # Prüfungen ohne Gewinn (Obergrenze erreicht) je Status in einer Zeile zusammenfassen statt einzeln aufzulisten
    $show = @($B.Items | Where-Object { $_.Gain -gt 0 })
    $capped = @(foreach ($st in 'Kritisch', 'Warnung', 'Info') {
        $z = @($B.Items | Where-Object { $_.Status -eq $st -and $_.Gain -le 0 })
        if ($z.Count) {
            $t = $B.Totals | Where-Object Status -eq $st
            $plural = if ($en) { @{ Kritisch = 'Critical findings'; Warnung = 'Warnings'; Info = 'Infos' }[$st] } else { @{ Kritisch = 'Kritische Befunde'; Warnung = 'Warnungen'; Info = 'Hinweise' }[$st] }
            $limit = [math]::Floor($t.Max / $script:ScoreRules[$st].Points)
            $names = @($z | ForEach-Object { Get-SsyLabel $_.Check }) -join ', '
            if ($en) { "  $($plural): $($t.Checks) checks, but at most $($t.Max) points deducted - fixing single ones only gains points once at most $limit checks $($label[$st]) remain ($names)." }
            else { "  $($plural): $($t.Checks) Prüfungen, aber höchstens $($t.Max) Punkte Abzug - einzelne davon zu beheben bringt erst Punkte, sobald höchstens $limit Prüfungen $($label[$st]) übrig sind ($names)." }
        }
    })
    if ($show.Count -or $capped.Count) {
        [void]$sb.AppendLine((L 'Was das Beheben bringt (alle Objekte der Prüfung; per Ausnahmeliste akzeptieren zählt genauso):' 'What fixing gains (all objects of the check; accepting via the exception list counts the same):'))
        foreach ($i in $show) {
            $obj = if ($i.Objects -gt 1) { L "$($i.Objects) Objekte" "$($i.Objects) objects" } else { L '1 Objekt' '1 object' }
            [void]$sb.AppendLine("  +$($i.Gain) -> $($i.ScoreAfter) $(L 'Punkte, Ampel' 'points, rating') $(Get-SsyLabel $i.GradeAfter): [$(Get-SsyLabel $i.Status)] $(Get-SsyLabel $i.Check) ($obj)")
        }
        foreach ($l in $capped) { [void]$sb.AppendLine($l) }
    }
    $sb.ToString().TrimEnd()
}
function Get-SsyAssessment {
    # Tool-Befunde (Abfrage gescheitert, Eigenschaft fehlt) sagen nichts über die Umgebung aus: Sie gehen nicht in
    # Ampel und Punktzahl ein, machen aber in der Zusammenfassung deutlich, dass das Ergebnis unvollständig ist.
    $all = $script:Checks.ToArray()
    $c = @($all | Where-Object Category -ne 'Tool')
    $toolGaps = @($all | Where-Object { $_.Category -eq 'Tool' -and $_.Rank -ge 1 })
    $cnt ={ param($st) @($c | Where-Object Status -eq $st).Count }
    $crit = & $cnt 'Kritisch'; $warn = & $cnt 'Warnung'; $info = & $cnt 'Info'; $ok = & $cnt 'OK'
    $breakdown = Get-SsyScoreBreakdown $c
    $score = $breakdown.Score
    # Punkte je Befund: was das Beheben/Akzeptieren seiner Prüfung brächte (Spalte "Punkte" in Oberfläche, HTML, CSV, JSON)
    $byCheck = @{}; foreach ($it in $breakdown.Items) { $byCheck["$($it.Status)|$($it.Check)"] = $it }
    foreach ($x in $all) {
        $it = if ($x.Category -ne 'Tool') { $byCheck["$($x.Status)|$($x.Check)"] }
        $txt = if (-not $it) { '' } elseif ($it.Gain -le 0) { (L '0 (Obergrenze)' '0 (cap)') } elseif ($it.Objects -gt 1) { (L "+$($it.Gain) (alle $($it.Objects) Objekte)" "+$($it.Gain) (all $($it.Objects) objects)") } else { "+$($it.Gain)" }
        $x | Add-Member -NotePropertyName Points -NotePropertyValue $txt -Force
    }
    $grade = Get-SsyGrade $c
    $cats = foreach ($cat in $script:Categories) {
        $g = @($all | Where-Object Category -eq $cat); if (-not $g.Count) { continue }
        $worst = ($g | Sort-Object Rank -Descending | Select-Object -First 1).Status
        [pscustomobject]@{ Category = $cat; Worst = $worst; Critical = @($g | Where-Object Status -eq 'Kritisch').Count; Warnings = @($g | Where-Object Status -eq 'Warnung').Count; Infos = @($g | Where-Object Status -eq 'Info').Count; Ok = @($g | Where-Object Status -eq 'OK').Count }
    }
    $verdict = switch ($grade) { 'Rot' { (L 'Es gibt kritische Befunde, die Verfügbarkeit oder Leistung unmittelbar gefährden. Diese zuerst beheben.' 'There are critical findings that directly endanger availability or performance. Fix these first.') } 'Gelb' { (L 'Die Umgebung läuft, hat aber Schwachstellen bei Leistung, Ausfallsicherheit oder Betrieb.' 'The environment is running, but has weaknesses in performance, resilience or operations.') } default { if ($toolGaps.Count) { (L 'Keine Auffälligkeiten in den geprüften Bereichen - einige Prüfungen fehlen jedoch (siehe unten).' 'No issues in the checked areas - however, some checks are missing (see below).') } else { (L 'Keine Auffälligkeiten - die Umgebung ist in gutem Zustand.' 'No issues - the environment is in good condition.') } } }
    $area = { param([string[]]$names) $w = @($c | Where-Object { $names -contains $_.Category -and $_.Rank -ge 2 }); if (@($w | Where-Object Rank -eq 3).Count) { L 'kritisch' 'critical' } elseif ($w.Count) { L "$($w.Count) Warnung(en)" "$($w.Count) warning(s)" } else { L 'in Ordnung' 'fine' } }
    $top = @($c | Where-Object { $_.Rank -ge 2 -and $_.Recommendation } | Sort-Object Rank -Descending | Group-Object Recommendation | Select-Object -First 6 | ForEach-Object { $f = $_.Group[0]; "[$(Get-SsyLabel $f.Status)] $(Get-SsyLabel $f.Check) - $($f.Object): $($f.Recommendation)" })
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine((L "Gesamtbewertung: $grade ($score von 100 Punkten)" "Overall rating: $(Get-SsyLabel $grade) ($score of 100 points)"))
    [void]$sb.AppendLine((L "Kritisch: $crit   Warnungen: $warn   Hinweise: $info   OK: $ok" "Critical: $crit   Warnings: $warn   Infos: $info   OK: $ok"))
    [void]$sb.AppendLine($verdict)
    $acc = @($all | Where-Object { $_.Accepted })
    if ($acc.Count) { [void]$sb.AppendLine((L "$($acc.Count) Befund(e) per Ausnahmeliste akzeptiert (Status OK, ursprünglicher Status und Grund im Ergebnis)." "$($acc.Count) finding(s) accepted via the exception list (status OK, original status and reason in the result).")) }
    if ($toolGaps.Count) { [void]$sb.AppendLine((L "ACHTUNG: Ergebnis unvollständig - $($toolGaps.Count) Abfrage(n)/Prüfung(en) konnten nicht ausgeführt werden (Bereich 'Tool'). Dort kann sich ein Problem verbergen." "ATTENTION: result incomplete - $($toolGaps.Count) query(s)/check(s) could not be run (category 'Tool'). A problem may be hidden there.")) }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("$(L 'Verfügbarkeit' 'Availability'): $(& $area @('Verfügbarkeit','vDisks & Spiegel','Host-Pfade'))  |  $(L 'Leistung' 'Performance'): $(& $area @('Leistung','Spiegelstrecke','Server & Cache'))  |  $(L 'Schutz/DR' 'Protection/DR'): $(& $area @('Replikation & Schutz'))  |  $(L 'Betrieb' 'Operations'): $(& $area @('Betrieb','Lizenz & Software','Monitore & Alarme','Windows','Netzwerk','Pools & Disks'))")
    if ($script:PerfNarrative) { [void]$sb.AppendLine(''); [void]$sb.AppendLine((L 'Leistung:' 'Performance:')); [void]$sb.AppendLine($script:PerfNarrative) }
    if ($top) { [void]$sb.AppendLine(''); [void]$sb.AppendLine((L 'Wichtigste Maßnahmen:' 'Most important actions:')); $i = 1; foreach ($t in $top) { [void]$sb.AppendLine("$i. $t"); $i++ } }
    [void]$sb.AppendLine(''); [void]$sb.AppendLine((Format-SsyScoreBreakdown $breakdown))
    [pscustomobject]@{ Grade = $grade; Score = $score; Critical = $crit; Warnings = $warn; Infos = $info; Ok = $ok; ToolGaps = $toolGaps.Count; Complete = (-not $toolGaps.Count); Categories = @($cats)
        ScoreBreakdown = @($breakdown.Items | Select-Object Status, Check, Category, Objects, Points, Gain, ScoreAfter, GradeAfter); Summary = $sb.ToString().TrimEnd() }
}

function Get-SsyArray($x) { if ($null -ne $x -and $x.PSObject.Properties['value'] -and $x.PSObject.Properties['Count'] -and -not ($x -is [array])) { @($x.value) } else { @($x) } }
function Compare-SsyResult($Old, $New) {
    $sb = New-Object System.Text.StringBuilder
    $Old = $Old | Select-Object *, @{ n = 'ChecksA'; e = { Get-SsyArray $_.Checks } }, @{ n = 'MeasA'; e = { Get-SsyArray $_.Measurements } }
    $Old.Checks = $Old.ChecksA; $Old.Measurements = $Old.MeasA
    $oc = @{}; foreach ($c in @($Old.Checks)) { $oc["$($c.Category)|$($c.Check)|$($c.Object)"] = $c }
    $nc = @{}; foreach ($c in @($New.Checks)) { $nc["$($c.Category)|$($c.Check)|$($c.Object)"] = $c }
    [void]$sb.AppendLine((L "Vergleich: alt $($Old.Time) ($($Old.Server))  ->  neu $($New.Time) ($($New.Server))" "Comparison: old $($Old.Time) ($($Old.Server))  ->  new $($New.Time) ($($New.Server))"))
    [void]$sb.AppendLine((L "Bewertung: $($Old.Assessment.Grade) $($Old.Assessment.Score)/100  ->  $($New.Assessment.Grade) $($New.Assessment.Score)/100  (Δ $($New.Assessment.Score - $Old.Assessment.Score))" "Rating: $(Get-SsyLabel $Old.Assessment.Grade) $($Old.Assessment.Score)/100  ->  $(Get-SsyLabel $New.Assessment.Grade) $($New.Assessment.Score)/100  (Δ $($New.Assessment.Score - $Old.Assessment.Score))"))
    [void]$sb.AppendLine((L "Kritisch $($Old.Assessment.Critical) -> $($New.Assessment.Critical), Warnungen $($Old.Assessment.Warnings) -> $($New.Assessment.Warnings), Hinweise $($Old.Assessment.Infos) -> $($New.Assessment.Infos)" "Critical $($Old.Assessment.Critical) -> $($New.Assessment.Critical), warnings $($Old.Assessment.Warnings) -> $($New.Assessment.Warnings), infos $($Old.Assessment.Infos) -> $($New.Assessment.Infos)"))
    $newBad = @($nc.Keys | Where-Object { $nc[$_].Rank -ge 1 -and (-not $oc.ContainsKey($_) -or [int]$oc[$_].Rank -lt [int]$nc[$_].Rank) } | Sort-Object)
    $fixed = @($oc.Keys | Where-Object { [int]$oc[$_].Rank -ge 1 -and (-not $nc.ContainsKey($_) -or [int]$nc[$_].Rank -lt [int]$oc[$_].Rank) } | Sort-Object)
    [void]$sb.AppendLine(''); [void]$sb.AppendLine((L "=== Neu oder schlechter ($($newBad.Count)) ===" "=== New or worse ($($newBad.Count)) ==="))
    foreach ($k in $newBad) { $n = $nc[$k]; $was = if ($oc.ContainsKey($k)) { Get-SsyLabel $oc[$k].Status } else { L 'neu' 'new' }; [void]$sb.AppendLine("[$was -> $(Get-SsyLabel $n.Status)] $(Get-SsyLabel $n.Category) / $(Get-SsyLabel $n.Check) / $($n.Object): $($n.Result)") }
    [void]$sb.AppendLine(''); [void]$sb.AppendLine((L "=== Behoben oder besser ($($fixed.Count)) ===" "=== Fixed or better ($($fixed.Count)) ==="))
    foreach ($k in $fixed) { $o = $oc[$k]; $now = if ($nc.ContainsKey($k)) { Get-SsyLabel $nc[$k].Status } else { L 'entfällt' 'gone' }; [void]$sb.AppendLine("[$(Get-SsyLabel $o.Status) -> $now] $(Get-SsyLabel $o.Category) / $(Get-SsyLabel $o.Check) / $($o.Object): $(L 'war' 'was'): $($o.Result)") }
    [void]$sb.AppendLine(''); [void]$sb.AppendLine((L '=== Leistung (Server) ===' '=== Performance (servers) ==='))
    $om = @{}; foreach ($x in @($Old.Measurements | Where-Object Kind -eq 'Server')) { $om[$x.Name] = $x }
    foreach ($x in @($New.Measurements | Where-Object Kind -eq 'Server')) {
        $o = $om[$x.Name]
        $f = { param($p) $a = if ($o) { $o.$p } else { '-' }; "${p}: $a -> $($x.$p)" }
        [void]$sb.AppendLine("$($x.Name): " + ((@('FeIOPS', 'FeLatMs', 'MirrorIOPS', 'MirrorLatMs', 'PoolLatMs', 'CacheWriteHitPct') | ForEach-Object { & $f $_ }) -join ' | '))
    }
    $sb.ToString()
}

function ConvertTo-SsyHtml($Result) {
    $enc = { param($s) [System.Net.WebUtility]::HtmlEncode("$s") }
    $a = $Result.Assessment
    $color = @{ 'Rot' = '#c0392b'; 'Gelb' = '#d4a017'; 'Grün' = '#2e8b57' }[$a.Grade]
    $cc = @{ Kritisch = '#c0392b'; Warnung = '#d4a017'; Info = '#3b7dd8'; OK = '#2e8b57' }
    $css = 'body{font-family:Segoe UI,Arial,sans-serif;margin:24px;color:#222;background:#fff}h1{margin:0 0 4px}small{color:#666}' +
    '.grade{display:inline-block;padding:14px 22px;border-radius:8px;color:#fff;font-size:22px;font-weight:600;margin:14px 0}' +
    '.tiles{display:flex;flex-wrap:wrap;gap:8px;margin:8px 0 16px}.tile{border-left:6px solid #999;background:#f6f6f6;padding:6px 10px;border-radius:4px;font-size:13px;min-width:150px}' +
    'pre{background:#f6f6f6;padding:12px;border-radius:6px;white-space:pre-wrap;font-family:Consolas,monospace;font-size:12px;overflow-x:auto}' +
    'table{border-collapse:collapse;width:100%;font-size:13px}th,td{border:1px solid #ddd;padding:5px 7px;text-align:left;vertical-align:top}th{background:#f0f0f0;position:sticky;top:0}' +
    'tr.Kritisch{background:#f8d7da}tr.Warnung{background:#fff3cd}tr.Info{background:#e7f1ff}tr.OK{background:#eef8f0}details{margin:6px 0}' +
    '@media (prefers-color-scheme:dark){body{background:#1e1e1e;color:#ddd}pre,.tile{background:#2a2a2a}th{background:#333}th,td{border-color:#444}tr.Kritisch{background:#5a2328}tr.Warnung{background:#5a4a1a}tr.Info{background:#1f3550}tr.OK{background:#1f3a28}#flt input,#flt select{background:#2a2a2a;color:#ddd;border-color:#555}}' +
    '.tile{cursor:pointer}#flt{display:flex;flex-wrap:wrap;gap:12px;align-items:center;margin:8px 0;font-size:13px}#flt input[type=search]{min-width:220px}#flt input,#flt select{padding:3px 6px;border:1px solid #bbb;border-radius:4px}tr.acc td{font-style:italic}' +
    '@media print{#flt{display:none}}'
    # Filter im Bericht: Status, Bereich, Volltext; Kachel-Klick wählt den Bereich. Ohne JavaScript bleiben alle Zeilen sichtbar.
    $js = 'function f(){var s={};document.querySelectorAll("#flt input[type=checkbox]").forEach(function(c){s[c.value]=c.checked});var k=document.getElementById("fcat").value,q=document.getElementById("fq").value.toLowerCase(),n=0,t=0;' +
    'document.querySelectorAll("#bef tr[data-st]").forEach(function(r){t++;var v=s[r.getAttribute("data-st")]&&(!k||r.getAttribute("data-cat")===k)&&(!q||r.textContent.toLowerCase().indexOf(q)>=0);r.style.display=v?"":"none";if(v)n++});' +
    'document.getElementById("fn").textContent=n+"' + (L ' von ' ' of ') + '"+t+"' + (L ' Befunden' ' findings') + '"}' +
    'function fc(c){document.getElementById("fcat").value=c;document.querySelectorAll("#flt input[type=checkbox]").forEach(function(x){x.checked=true});f();document.getElementById("bef").scrollIntoView()}' +
    'document.addEventListener("DOMContentLoaded",f);window.addEventListener("pageshow",f);'
    $tiles = foreach ($t in $a.Categories) { "<div class='tile' data-cat='$(& $enc $t.Category)' onclick='fc(this.getAttribute(&quot;data-cat&quot;))' title='$(L 'Befunde dieses Bereichs zeigen' 'Show the findings of this category')' style='border-left-color:$($cc[$t.Worst])'><b>$(& $enc (Get-SsyLabel $t.Category))</b><br>$($t.Critical) $(L 'K' 'C') · $($t.Warnings) W · $($t.Infos) I · $($t.Ok) OK</div>" }
    $catOpts = ($a.Categories | ForEach-Object { "<option value='$(& $enc $_.Category)'>$(& $enc (Get-SsyLabel $_.Category))</option>" }) -join ''
    $stBoxes = ('Kritisch', 'Warnung', 'Info', 'OK' | ForEach-Object { "<label><input type='checkbox' value='$_'$(if ($_ -ne 'OK') { ' checked' }) onchange='f()'> $(Get-SsyLabel $_)</label>" }) -join ' '
    $filter = "<div id='flt'>$stBoxes <select id='fcat' onchange='f()'><option value=''>$(L 'Alle Bereiche' 'All categories')</option>$catOpts</select> <input type='search' id='fq' placeholder='$(L 'Suche …' 'Search …')' oninput='f()'> <span id='fn'></span></div>"
    $rows = foreach ($c in $Result.Checks) { "<tr class='$($c.Status)$(if ($c.Accepted) { ' acc' })' data-st='$($c.Status)' data-cat='$(& $enc $c.Category)'><td>$(& $enc (Get-SsyLabel $c.Status))</td><td>$(& $enc $c.Points)</td><td>$(& $enc (Get-SsyLabel $c.Category))</td><td>$(& $enc (Get-SsyLabel $c.Check))</td><td>$(& $enc $c.Object)</td><td>$(& $enc $c.Result)$(if ($c.Details) { "<details><summary>Details</summary><pre>$(& $enc $c.Details)</pre></details>" })</td><td>$(& $enc $c.Recommendation)</td></tr>" }
    $cmp = if ($Result.Comparison) { "<h2>$(L 'Vergleich mit früherem Bericht' 'Comparison with earlier report')</h2><pre>$(& $enc $Result.Comparison)</pre>" } else { '' }
    @"
<!DOCTYPE html><html lang="$(L 'de' 'en')"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>SANsymphony Diagnose $(& $enc $Result.Server)</title><style>$css</style></head><body>
<h1>SANsymphony Diagnose</h1><small>Server $(& $enc $Result.Server) · $(L 'Gruppe' 'Group') $(& $enc $Result.Group) · $(& $enc $Result.Time) · $(L 'Messdauer' 'Measurement') $($Result.Seconds) s · Tool $(& $enc $Result.ToolVersion)</small><br>
<div class="grade" style="background:$color">$(& $enc (Get-SsyLabel $a.Grade)) - $($a.Score)/100</div>
<div class="tiles">$($tiles -join '')</div>
<pre>$(& $enc $a.Summary)</pre>
$cmp
$(if ($script:Lang -eq 'en') { '<h2>Findings</h2>' + $filter + '<table id="bef"><tr><th>Status</th><th title="Points gained by fixing or accepting this check (all objects)">Points</th><th>Category</th><th>Check</th><th>Object</th><th>Result</th><th>Recommendation</th></tr>' } else { '<h2>Befunde</h2>' + $filter + '<table id="bef"><tr><th>Status</th><th title="Punkte, die das Beheben oder Akzeptieren dieser Prüfung (alle Objekte) bringt">Punkte</th><th>Bereich</th><th>Prüfung</th><th>Objekt</th><th>Ergebnis</th><th>Empfehlung</th></tr>' })
$($rows -join "`n")
</table>
<script>$js</script>
<h2>$(L 'Messwerte' 'Measurements')</h2><pre>$(& $enc $Result.MeasurementText)</pre>
<h2>$(L 'Bestand' 'Inventory')</h2><pre>$(& $enc $Result.InventoryText)</pre>
</body></html>
"@
}

function Invoke-SsyDiagnosis([int]$Seconds = 60, [switch]$SkipPerformance, [switch]$DeepAnalysis, [string]$ToolVersion = '', $Compare = $null, [string]$ExportRaw, [string]$ImportRaw, [string]$ConfigPath) {
    $script:Checks = New-Object System.Collections.Generic.List[object]
    $script:Inventory = New-Object System.Text.StringBuilder
    $script:PerfNarrative = ''
    $script:PerfFailures = New-Object System.Collections.Generic.List[string]
    $script:ReplUnknown = $false
    $script:Raw = $null; $script:RawPhase = 'Check'; $script:RefTime = $null
    Import-SsyConfig $ConfigPath
    try {
        if ($ImportRaw) {
            Write-SsyProgress 2 (L 'Lade Rohdaten für die Offline-Analyse …' 'Loading raw data for offline analysis …'); Import-SsyRawData $ImportRaw
            $m0 = $script:Raw.Meta; $SkipPerformance = ([int]$m0.Seconds -eq 0); $Seconds = [int]$m0.Seconds; $DeepAnalysis = $false
        } elseif ($ExportRaw) {
            Write-SsyProgress 1 (L 'Lade DataCore-Cmdlets und starte Aufzeichnung …' 'Loading DataCore cmdlets and starting recording …'); Import-SsyCmdlets; Enable-SsyRawRecording -Seconds $Seconds -SkipPerformance:$SkipPerformance -ToolVersion $ToolVersion
        }
        Write-SsyProgress 2 (L 'Verbinde mit DataCore und lese Konfiguration …' 'Connecting to DataCore and reading configuration …'); Initialize-Ssy; Test-SsySchema
        if (Test-SsyOffline) {
            Add-SsyCheck 'Tool' 'Offline-Analyse' "$($script:Raw.Meta.Computer)" 'Info' (L "Auswertung aufgezeichneter Rohdaten von $($script:Raw.Meta.Computer) vom $($script:RefTime.ToString('dd.MM.yyyy HH:mm')) (aufgezeichnet mit Tool $($script:Raw.Meta.ToolVersion)) - Windows-, Netzwerk-, Spiegelstrecken- und Zeitprüfungen entfallen, sie brauchen den Server selbst" "Analysis of recorded raw data from $($script:Raw.Meta.Computer) of $($script:RefTime.ToString('yyyy-MM-dd HH:mm')) (recorded with tool $($script:Raw.Meta.ToolVersion)) - Windows, network, mirror link and time checks are skipped, they need the server itself") (L 'Für diese Prüfungen das Tool direkt auf dem Server ausführen' 'Run the tool directly on the server for these checks')
        }
        Write-SsyProgress 8 (L 'Prüfe Gruppe, Lizenz, Server, Zeit, Sicherung, Alarmierung …' 'Checking group, license, servers, time, backup, alerting …'); Test-SsyGroupAndServers
        Write-SsyProgress 16 (L 'Prüfe Pools und Disks …' 'Checking pools and disks …'); Test-SsyPoolsDisks
        Write-SsyProgress 22 (L 'Prüfe virtuelle Disks und Spiegel …' 'Checking virtual disks and mirrors …'); Test-SsyVirtualDisks
        Write-SsyProgress 28 (L 'Prüfe Host-Pfade und Spiegelpfade …' 'Checking host paths and mirror paths …'); Test-SsyHostPaths; Test-SsyFabric
        Write-SsyProgress 33 (L 'Prüfe Replikation, Snapshots, Monitore und Alarme …' 'Checking replication, snapshots, monitors and alerts …'); Test-SsyProtection; Test-SsyMonitorsAlerts
        if (-not (Test-SsyOffline)) {
            Write-SsyProgress 40 (L 'Prüfe Windows (Dienste, Energie, CPU, Ereignisse, Sicherheit) …' 'Checking Windows (services, power, CPU, events, security) …'); Test-SsyHostOs
            Write-SsyProgress 46 (L 'Prüfe Netzwerk und Spiegelstrecke (Ping-/MTU-Tests) …' 'Checking network and mirror link (ping/MTU tests) …'); Test-SsyNetwork
        }
        if ($DeepAnalysis) { Write-SsyProgress 52 (L 'Tiefenanalyse: Paketmitschnitt iSCSI (20 s) …' 'Deep analysis: iSCSI packet capture (20 s) …'); Invoke-SsyDeepAnalysis -Seconds 20 }
        $m = @()
        if (-not $SkipPerformance) { Write-SsyProgress 55 (L "Messe Leistung ($Seconds s) …" "Measuring performance ($Seconds s) …"); $m = @(Measure-SsyPerformance -Seconds $Seconds); Write-SsyProgress 92 (L 'Bewerte Leistung …' 'Assessing performance …'); Test-SsyPerformance $m }
        else { $script:PerfNarrative = (L 'Leistungsmessung übersprungen.' 'Performance measurement skipped.') }
        if ($script:PerfFailures.Count) {
            Add-SsyCheck 'Tool' 'Leistungszähler' $script:Group.Caption 'Info' (L "Für $($script:PerfFailures.Count) Objekt(e) waren keine Leistungszähler lesbar - Kapazitäts-, Resync-, Replikations- und Leistungswerte fehlen dort" "No performance counters were readable for $($script:PerfFailures.Count) object(s) - capacity, resync, replication and performance values are missing there") (L 'Dienst DataCore Executive prüfen; ggf. Messung wiederholen' 'Check the DataCore Executive service; repeat the measurement if needed') ((L "Objekt-IDs (max. 20):`r`n" "Object IDs (max. 20):`r`n") + (($script:PerfFailures | Select-Object -First 20) -join "`r`n"))
        }
        Set-SsyExceptions
        $checks =@($script:Checks.ToArray() | Sort-Object @{ e = 'Rank'; Descending = $true }, Category, Check, Object)
        $off = Test-SsyOffline
        $res = [pscustomobject]@{
            Time = $(if ($off) { "$($script:RefTime.ToString((L 'dd.MM.yyyy HH:mm' 'yyyy-MM-dd HH:mm'))) $(L '(offline ausgewertet)' '(analyzed offline)')" } else { (Get-Date).ToString((L 'dd.MM.yyyy HH:mm' 'yyyy-MM-dd HH:mm')) })
            Server = $(if ($off) { "$($script:Raw.Meta.Computer)" } else { $env:COMPUTERNAME }); Group = $script:Group.Caption; Seconds = $(if ($SkipPerformance) { 0 } else { $Seconds }); ToolVersion = $ToolVersion
            Checks = $checks; Measurements = $m; MeasurementText = $(if ($m.Count) { Format-SsyMeasurement $m } else { (L 'Keine Leistungsmessung.' 'No performance measurement.') }); InventoryText = $script:Inventory.ToString()
            Assessment = (Get-SsyAssessment); Comparison = $null; PerfNarrative = $script:PerfNarrative
        }
        if ($Compare) { try { $res.Comparison = Compare-SsyResult $Compare $res } catch { $res.Comparison = (L "Vergleich nicht möglich: $($_.Exception.Message)" "Comparison not possible: $($_.Exception.Message)") } }
        if ($ExportRaw -and -not $ImportRaw) {
            Write-SsyProgress 96 (L 'Speichere Rohdaten …' 'Saving raw data …')
            try { Save-SsyRawData $ExportRaw; Write-SsyLog (L "Rohdaten gespeichert: $ExportRaw" "Raw data saved: $ExportRaw") }
            catch { Write-SsyLog (L "Rohdaten konnten nicht gespeichert werden: $($_.Exception.Message)" "Raw data could not be saved: $($_.Exception.Message)"); if ($sync) { $sync.RawError = "$($_.Exception.Message)" } else { Write-Warning (L "Rohdaten konnten nicht gespeichert werden: $($_.Exception.Message)" "Raw data could not be saved: $($_.Exception.Message)") } }
        }
        if ($sync) { $sync.Result = $res }
        Write-SsyProgress 100 (L "Fertig: $($checks.Count) Prüfergebnisse." "Done: $($checks.Count) check results.")
        $res
    } catch { if ($sync) { $sync.Error = "$($_.Exception.Message)" }; throw }
    finally {
        if ($script:Conn) { try { Disconnect-DcsServer -Connection $script:Conn | Out-Null } catch {}; $script:Conn = $null }
        Remove-SsyRawFunctions
        if ($sync) { $sync.Done = $true }
    }
}

function New-SsyDemoResult([string]$ToolVersion = '') {
    # Frei erfundene Beispieldaten - keine echte Umgebung. Für Demo, Schulung und Vorschaubilder.
    $script:Checks = New-Object System.Collections.Generic.List[object]
    $script:Inventory = New-Object System.Text.StringBuilder
    $script:Group = [pscustomobject]@{ Caption = 'DEMO-GROUP' }
    $c = @(
        @('Lizenz & Software', 'Lizenzablauf', 'DEMO-GROUP', 'Warnung', (L 'Nächster Ablauf: in 21 Tagen' 'Next expiry: in 21 days'), (L 'Lizenz rechtzeitig verlängern - abgelaufene Lizenz stoppt Server' 'Renew the license in time - an expired license stops the servers')),
        @('Lizenz & Software', 'Lizenz-Compliance', 'DEMO-GROUP', 'OK', (L 'Lizenztyp: Standard' 'License type: Standard'), ''),
        @('Lizenz & Software', 'Gleicher Versionsstand', 'DEMO-GROUP', 'OK', (L 'Alle Server auf 10.0 PSP 22 (Build 15.0.2200.53414)' 'All servers on 10.0 PSP 22 (Build 15.0.2200.53414)'), ''),
        @('Verfügbarkeit', 'Serverstatus', 'SDS-A', 'OK', 'Online', ''), @('Verfügbarkeit', 'Serverstatus', 'SDS-B', 'OK', 'Online', ''),
        @('Verfügbarkeit', 'Witness (Split-Brain-Schutz)', 'DEMO-GROUP', 'Info', (L 'Kein Witness konfiguriert' 'No witness configured'), (L 'Bei zwei Servern einen Witness einrichten, damit bei Verbindungsverlust automatisch die richtige Seite aktiv bleibt' 'With two servers, set up a witness so that the correct side automatically stays active if the connection is lost')),
        @('Verfügbarkeit', 'Host erreicht beide Spiegelseiten', 'esx02.demo.local / VD-SQL01', 'Warnung', (L 'Aktive Pfade nur zu: SDS-A' 'Active paths only to: SDS-A'), (L 'Fällt dieser Server aus, verliert der Host die vDisk - Pfade zum zweiten Server herstellen' 'If this server fails, the host loses the vDisk - establish paths to the second server')),
        @('Server & Cache', 'Schreib-Cache-Modus', 'SDS-A', 'OK', 'WritebackGlobal', ''), @('Server & Cache', 'Schreib-Cache-Modus', 'SDS-B', 'OK', 'WritebackGlobal', ''),
        @('Server & Cache', 'Freier Arbeitsspeicher', 'SDS-B', 'Warnung', (L '1.4 GB von 64 GB frei (2.2 %)' '1.4 GB of 64 GB free (2.2 %)'), (L 'RAM erweitern oder Speicherverbraucher begrenzen' 'Add RAM or limit memory consumers')),
        @('Server & Cache', 'Cache-Größe', 'SDS-A', 'OK', (L '38.4 GB Cache (60 % des RAM)' '38.4 GB cache (60 % of RAM)'), ''),
        @('Pools & Disks', 'Freie Kapazität', 'Pool1 on SDS-A', 'Warnung', (L '14 % frei (2.1 TB von 15.0 TB)' '14 % free (2.1 TB of 15.0 TB)'), (L 'Kapazitätserweiterung planen' 'Plan a capacity expansion')),
        @('Pools & Disks', 'Freie Kapazität', 'Pool1 on SDS-B', 'OK', (L '41 % frei (6.2 TB von 15.0 TB)' '41 % free (6.2 TB of 15.0 TB)'), ''),
        @('Pools & Disks', 'S.M.A.R.T.', 'Disk 7 on SDS-B', 'Kritisch', 'SMART: PredictFailure', (L 'Disk vorsorglich ersetzen' 'Replace the disk as a precaution')),
        @('vDisks & Spiegel', 'Spiegel-Resynchronisation', 'VD-FILE01 on SDS-B', 'Warnung', (L 'Resync läuft: 312.4 GB offen (63 %)' 'Resync running: 312.4 GB outstanding (63 %)'), (L 'Während des Resync ist die Redundanz eingeschränkt' 'Redundancy is reduced during the resync')),
        @('vDisks & Spiegel', 'vDisk-Status', 'VD-SQL01', 'OK', 'Online, MultiPathMirrored, 2048.0 GB', ''),
        @('Host-Pfade', 'Aktive Pfade je vDisk', 'esx01.demo.local / VD-SQL01', 'OK', (L '4 von 4 Pfaden aktiv' '4 of 4 paths active'), ''),
        @('Host-Pfade', 'Aktive Pfade je vDisk', 'esx02.demo.local / VD-SQL01', 'Warnung', (L '2 von 4 Pfaden aktiv; ohne Verbindung: SDS-B-FE1 on SDS-B, SDS-B-FE2 on SDS-B' '2 of 4 paths active; not connected: SDS-B-FE1 on SDS-B, SDS-B-FE2 on SDS-B'), (L 'Fehlende iSCSI-Sessions herstellen (Netz, Subnetze, VMkernel-Ports/Initiator-IPs, Discovery, Rescan)' 'Establish the missing iSCSI sessions (network, subnets, VMkernel ports/initiator IPs, discovery, rescan)')),
        @('Host-Pfade', 'Initiator-IPs des Hosts', 'esx02.demo.local', 'Warnung', (L 'Alle Sessions kommen von einer einzigen IP (10.20.1.12)' 'All sessions come from a single IP (10.20.1.12)'), (L 'Zweiten iSCSI-Netzwerkport (z. B. VMkernel) im zweiten Netz anlegen' 'Create a second iSCSI network port (e.g. VMkernel) in the second network')),
        @('Replikation & Schutz', 'Replikationsstatus', 'VD-SQL01', 'OK', (L 'Status: Replicating; Übertragung: Enabled; Fehler: keine' 'Status: Replicating; transfer: Enabled; failure: none'), ''),
        @('Replikation & Schutz', 'Replikationsrückstand', 'VD-FILE01', 'Warnung', (L 'Zeitversatz 42.5 min' 'Time lag 42.5 min'), (L 'Bandbreite zur DR-Seite und Puffer prüfen - bei Ausfall gingen diese Daten verloren' 'Check the bandwidth to the DR site and the buffer - this data would be lost in a failure')),
        @('Replikation & Schutz', 'Snapshots/CDP/Rollbacks', 'DEMO-GROUP', 'OK', (L '6 Snapshot(s), 2 vDisk-Seite(n) mit CDP, 0 Rollback(s)' '6 snapshot(s), 2 vDisk side(s) with CDP, 0 rollback(s)'), ''),
        @('Monitore & Alarme', 'Alarme letzte 24 h', 'DEMO-GROUP', 'Warnung', (L '12 Fehler, 31 Warnungen' '12 errors, 31 warnings'), (L 'Häufigste Fehler prüfen (Details)' 'Check the most frequent errors (details)')),
        @('Monitore & Alarme', 'I/O latency', 'I/O latency of Virtual Disk VD-SQL01', 'Warnung', 'The I/O latency is >= 120ms', (L 'Siehe DataCore-Konsole, Bereich Monitore' 'See the DataCore console, Monitors section')),
        @('Betrieb', 'Alarmierung (E-Mail/Syslog)', 'DEMO-GROUP', 'Warnung', (L 'Weder E-Mail- noch Syslog-Benachrichtigung eingerichtet' 'Neither e-mail nor syslog notification configured'), (L 'SMTP oder Syslog einrichten, damit Ausfälle und Warnungen jemand erfährt' 'Set up SMTP or syslog so that someone learns about failures and warnings')),
        @('Betrieb', 'Uhrzeit synchron', 'SDS-B', 'OK', (L 'Abweichung zu diesem Server: 0.4 s' 'Offset to this server: 0.4 s'), ''),
        @('Betrieb', 'Konfigurationssicherung', 'SDS-A', 'Warnung', (L 'Letzte Sicherung: BACKUP_SDS-A.zip vor 38 Tag(en)' 'Last backup: BACKUP_SDS-A.zip 38 day(s) ago'), (L 'Konfiguration nach jeder Änderung und regelmäßig sichern' 'Back up the configuration after every change and regularly')),
        @('Windows', 'Energiesparplan', 'SDS-A', 'OK', (L 'Höchstleistung' 'High performance'), ''),
        @('Windows', 'Virenschutz-Ausnahmen', 'SDS-A', 'Warnung', (L 'Defender-Echtzeitschutz aktiv, keine Ausnahme für DataCore-Ordner' 'Defender real-time protection active, no exclusion for DataCore folders'), (L 'Ausnahmen gemäß DataCore-Empfehlung setzen' 'Set exclusions according to the DataCore recommendation')),
        @('Windows', 'CPU-Auslastung', 'SDS-A', 'OK', (L '16 logische CPUs, Auslastung 38 %; 2 für DataCore-Poller reserviert' '16 logical CPUs, load 38 %; 2 reserved for DataCore pollers'), ''),
        @('Netzwerk', 'Getrennte Subnetze je Pfad', 'SDS-A', 'Warnung', (L 'Mehrere Karten liegen im selben IP-Netz: MR1 10.30.0.0/16 <-> MR2 10.30.0.0/16' 'Several adapters are in the same IP network: MR1 10.30.0.0/16 <-> MR2 10.30.0.0/16'), (L 'Jedem Pfad ein eigenes Subnetz geben (z. B. /24 je Netz) - auf allen Servern UND auf den Hosts' 'Give each path its own subnet (e.g. /24 per network) - on all servers AND on the hosts')),
        @('Netzwerk', 'Netzwerkkarten-Typ', 'MR1 (SDS-A-MR1, 10.30.1.11/16)', 'Warnung', (L 'Emulierte/ältere NIC: Intel(R) 82574L Gigabit Network Connection' 'Emulated/older NIC: Intel(R) 82574L Gigabit Network Connection'), (L 'Im Hypervisor auf VMXNET3 (paravirtualisiert) umstellen' 'Switch to VMXNET3 (paravirtualized) in the hypervisor')),
        @('Netzwerk', 'Energiesparen der Karte', 'FE1 (SDS-A-FE1, 10.20.1.11/24)', 'Warnung', (L 'Windows darf die Karte zum Energiesparen abschalten' 'Windows may turn off the adapter to save power'), (L 'In den Karteneigenschaften die Energiesparoption deaktivieren' 'Disable the power saving option in the adapter properties')),
        @('Netzwerk', 'DataCore-Verwaltungsport 3793', 'SDS-B', 'OK', (L 'sds-b.demo.local (10.10.0.12) erreichbar' 'sds-b.demo.local (10.10.0.12) reachable'), ''),
        @('Spiegelstrecke', 'Pfadtrennung Spiegel-Sessions', 'SDS-A', 'Warnung', (L 'Alle ausgehenden Spiegel-Sessions (10.30.1.12, 10.30.2.12) nutzen dieselbe Quell-IP 10.30.1.11 - die zweite Spiegelkarte sendet nicht' 'All outgoing mirror sessions (10.30.1.12, 10.30.2.12) use the same source IP 10.30.1.11 - the second mirror adapter does not send'), (L 'Spiegelnetze in getrennte Subnetze legen, damit jeder Spiegelpfad seine eigene Karte nutzt' 'Put the mirror networks in separate subnets so that each mirror path uses its own adapter')),
        @('Spiegelstrecke', 'Netzlaufzeit', '10.30.1.11 -> 10.30.1.12', 'OK', (L 'TCP-Verbindungsaufbau Port 3260: Median 0.21 ms, max 0.48 ms (20 Messungen); Ping Ø < 1 ms' 'TCP connection setup port 3260: median 0.21 ms, max 0.48 ms (20 samples); ping avg < 1 ms'), ''),
        @('Spiegelstrecke', 'MTU Ende-zu-Ende', '10.30.1.11 -> 10.30.1.12', 'OK', (L 'MTU 9000 durchgängig' 'MTU 9000 end-to-end'), ''),
        @('Spiegelstrecke', 'Fehlschlagende Anmeldeversuche', '10.20.1.12 -> 10.20.2.11 (FE2)', 'Warnung', (L 'Initiator 10.20.1.12 versucht sich anzumelden, liegt aber nicht im Subnetz der Zielkarte' 'Initiator 10.20.1.12 tries to log in but is not in the subnet of the target adapter'), (L 'Auf der Initiator-Seite einen Netzwerkport im passenden Subnetz verwenden (z. B. ESXi: VMkernel-Port mit /24 im Zielnetz)' 'On the initiator side, use a network port in the matching subnet (e.g. ESXi: VMkernel port with /24 in the target network)')),
        @('Leistung', 'Antwortzeit für Hosts', 'SDS-A', 'Warnung', (L '14.8 ms bei 412 IOPS / 51.5 MB/s' '14.8 ms at 412 IOPS / 51.5 MB/s'), (L 'Wahrscheinliche Ursache: Spiegelziel SDS-B braucht 9.6 ms pro Spiegel-Schreibvorgang' 'Probable cause: mirror target SDS-B needs 9.6 ms per mirror write')),
        @('Leistung', 'Spiegel-Schreiblatenz', 'SDS-B', 'Warnung', (L '9.6 ms bei 288 Spiegel-IOPS (jeder Host-Schreibvorgang wartet darauf)' '9.6 ms at 288 mirror IOPS (every host write waits for this)'), (L 'Cache (99 % Treffer) und Pool (1.2 ms) auf SDS-B sind unauffällig - die Zeit geht auf der Spiegelstrecke verloren' 'Cache (99 % hits) and pool (1.2 ms) on SDS-B are fine - the time is lost on the mirror link')),
        @('Leistung', 'Pool-Backend-Latenz', 'SDS-A', 'OK', '1.1 ms', '')
    )
    foreach ($x in $c) { Add-SsyCheck $x[0] $x[1] $x[2] $x[3] $x[4] $x[5] }
    ($script:Checks | Where-Object Check -eq 'Alarme letzte 24 h').Details = "7× The I/O latency of Virtual Disk VD-SQL# from DEMO-GROUP is >= #ms`r`n3× Connection to server {#} has been lost.`r`n2× Mirror path to SDS-B is down"
    $script:PerfNarrative = L "SDS-A: 412 IOPS von Hosts, mittlere Antwortzeit 14.8 ms - zu hoch. Wahrscheinliche Ursache: Spiegelziel SDS-B braucht 9.6 ms pro Spiegel-Schreibvorgang.`r`nReplikation VD-FILE01: 18.2 MB/s übertragen, 9 830 MB ausstehend." "SDS-A: 412 IOPS from hosts, average response time 14.8 ms - too high. Probable cause: mirror target SDS-B needs 9.6 ms per mirror write.`r`nReplication VD-FILE01: 18.2 MB/s transferred, 9,830 MB pending."
    Add-SsyInventory (L 'Servergruppe DEMO-GROUP - Server' 'Server group DEMO-GROUP - servers') @(
        [pscustomobject]@{ Server = 'SDS-A'; Status = 'Online'; Version = '10.0 PSP 22'; Cache = 'WritebackGlobal'; RAM = '64 GB'; Frei = '9.8 GB'; CacheGröße = '38.4 GB'; CPU = (L '16 Kerne' '16 cores') },
        [pscustomobject]@{ Server = 'SDS-B'; Status = 'Online'; Version = '10.0 PSP 22'; Cache = 'WritebackGlobal'; RAM = '64 GB'; Frei = '1.4 GB'; CacheGröße = '38.4 GB'; CPU = (L '16 Kerne' '16 cores') })
    Add-SsyInventory (L 'Disk-Pools' 'Disk pools') @(
        [pscustomobject]@{ Pool = 'Pool1 on SDS-A'; Status = 'Running'; Tiering = $true; Tiers = '1,2,3'; Disks = 12; Frei = '14 %'; Gesamt = '15 360 GB' },
        [pscustomobject]@{ Pool = 'Pool1 on SDS-B'; Status = 'Running'; Tiering = $true; Tiers = '1,2,3'; Disks = 12; Frei = '41 %'; Gesamt = '15 360 GB' })
    Add-SsyInventory (L 'Virtuelle Disks' 'Virtual disks') @(
        [pscustomobject]@{ vDisk = 'VD-SQL01'; Typ = 'MultiPathMirrored'; Größe = '2048 GB'; Status = 'Online'; Ausgeliefert = $true; Seiten = 'SDS-A:UpToDate, SDS-B:UpToDate' },
        [pscustomobject]@{ vDisk = 'VD-FILE01'; Typ = 'MultiPathMirrored'; Größe = '4096 GB'; Status = 'Online'; Ausgeliefert = $true; Seiten = 'SDS-A:UpToDate, SDS-B:Recovering' })
    Add-SsyInventory (L 'Host-Pfade: esx02.demo.local' 'Host paths: esx02.demo.local') @(
        [pscustomobject]@{ vDisk = 'VD-SQL01'; Ziel = 'SDS-A-FE1 on SDS-A'; Aktiv = $true; Verbindung = '10.20.1.12->10.20.1.11' },
        [pscustomobject]@{ vDisk = 'VD-SQL01'; Ziel = 'SDS-A-FE2 on SDS-A'; Aktiv = $true; Verbindung = '10.20.2.12->10.20.2.11' },
        [pscustomobject]@{ vDisk = 'VD-SQL01'; Ziel = 'SDS-B-FE1 on SDS-B'; Aktiv = $false; Verbindung = '' },
        [pscustomobject]@{ vDisk = 'VD-SQL01'; Ziel = 'SDS-B-FE2 on SDS-B'; Aktiv = $false; Verbindung = '' })
    $m = @(
        [pscustomobject]@{ Kind = 'Server'; Name = 'SDS-A'; IntervalSec = 60; FeIOPS = 412; FeLatMs = 14.8; MirrorIOPS = 3.1; MirrorLatMs = 1.2; PoolIOPS = 96; PoolLatMs = 1.1; MBps = 51.5; CacheWriteHitPct = 99.2; CacheReadHitPct = 71.4; PollerLoad = 22; ReplMBToSend = 9830 },
        [pscustomobject]@{ Kind = 'Server'; Name = 'SDS-B'; IntervalSec = 60; FeIOPS = 0; FeLatMs = $null; MirrorIOPS = 288; MirrorLatMs = 9.6; PoolIOPS = 81; PoolLatMs = 1.2; MBps = 36.0; CacheWriteHitPct = 99.0; CacheReadHitPct = $null; PollerLoad = 18; ReplMBToSend = 0 },
        [pscustomobject]@{ Kind = 'Pool'; Name = 'Pool1 on SDS-A'; IntervalSec = 60; IOPS = 96; ReadIOPS = 41; WriteIOPS = 55; MBps = 38.2; LatMs = 1.1; ReadLatMs = 0.9; WriteLatMs = 1.3 },
        [pscustomobject]@{ Kind = 'Port'; Name = 'SDS-A-FE1 on SDS-A'; IntervalSec = 60; Role = 'Frontend'; IOPS = 208; MBps = 26.0; LatMs = 14.5; ErrorsDelta = 0; BusyDelta = 0 },
        [pscustomobject]@{ Kind = 'Port'; Name = 'SDS-B-MR1 on SDS-B'; IntervalSec = 60; Role = 'Mirror'; IOPS = 288; MBps = 36.0; LatMs = 9.4; ErrorsDelta = 0; BusyDelta = 0 },
        [pscustomobject]@{ Kind = 'Replication'; Name = 'VD-FILE01 from DEMO-GROUP'; IntervalSec = 60; MBps = 18.2; MBToSend = 9830; TimeLagSec = 2550; InitPct = $null; BufferFreePct = 64 }
    )
    $checks = @($script:Checks.ToArray() | Sort-Object @{ e = 'Rank'; Descending = $true }, Category, Check, Object)
    [pscustomobject]@{ Time = (Get-Date).ToString((L 'dd.MM.yyyy HH:mm' 'yyyy-MM-dd HH:mm')); Server = 'SDS-A'; Group = 'DEMO-GROUP'; Seconds = 60; ToolVersion = "$ToolVersion (Demo)"
        Checks = $checks; Measurements = $m; MeasurementText = (Format-SsyMeasurement $m); InventoryText = $script:Inventory.ToString(); Assessment = (Get-SsyAssessment); Comparison = $null; PerfNarrative = $script:PerfNarrative }
}

# Gruppenbericht: führt die JSON-Berichte mehrerer Server einer Gruppe zusammen. Gruppenweite Befunde (DataCore) erscheinen einmal
# (bei Abweichung der schlechtere), serverlokale Befunde (Windows, Netzwerk, Spiegelstrecke) mit vorangestelltem Servernamen.
function Merge-SsyResults($Results, [string]$ToolVersion = '') {
    $local = 'Windows', 'Netzwerk', 'Spiegelstrecke'
    $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
    $rs = @($Results | Where-Object { $_ })
    if ($rs.Count -lt 1) { throw (L 'Keine Berichte zum Zusammenführen.' 'No reports to merge.') }
    $groups = @($rs | ForEach-Object { "$($_.Group)" } | Sort-Object -Unique)
    $seen = @{}
    foreach ($r in $rs) {
        foreach ($c in (Get-SsyArray $r.Checks)) {
            if (-not $c) { continue }
            $obj = "$($c.Object)"
            if ($local -contains $c.Category -and $obj -notmatch [regex]::Escape("$($r.Server)")) { $obj = "$($r.Server): $obj" }
            $key = "$($c.Category)|$($c.Check)|$obj"
            $n = [pscustomobject]@{ Status = "$($c.Status)"; Rank = [int]$c.Rank; Category = "$($c.Category)"; Check = "$($c.Check)"; Object = $obj; Result = "$($c.Result)"
                Recommendation = "$($c.Recommendation)"; Details = "$($c.Details)"; Key = $key; Accepted = "$($c.Accepted)" }
            if ($seen.ContainsKey($key)) {
                if ($n.Rank -gt $seen[$key].Rank) { $i = $script:Checks.IndexOf($seen[$key]); $script:Checks[$i] = $n; $seen[$key] = $n }
                continue
            }
            $seen[$key] = $n; $script:Checks.Add($n)
        }
    }
    if ($groups.Count -gt 1) { Add-SsyCheck 'Tool' 'Gruppenbericht' ($groups -join ', ') 'Info' (L "Berichte aus verschiedenen Servergruppen zusammengeführt: $($groups -join ', ')" "Reports from different server groups merged: $($groups -join ', ')") (L 'Nur Berichte derselben Gruppe zusammenführen' 'Merge only reports of the same group') }
    $first = $rs[0]
    $script:PerfNarrative = (L "Gruppenbericht aus $($rs.Count) Server-Berichten ($((@($rs | ForEach-Object { $_.Server })) -join ', ')). Messwerte aus dem Bericht von $($first.Server); die DataCore-Zähler gelten gruppenweit." "Group report from $($rs.Count) server reports ($((@($rs | ForEach-Object { $_.Server })) -join ', ')). Measurements from the report of $($first.Server); the DataCore counters apply group-wide.")
    $checks = @($script:Checks.ToArray() | Sort-Object @{ e = 'Rank'; Descending = $true }, Category, Check, Object)
    [pscustomobject]@{
        Time = ((@($rs | ForEach-Object { "$($_.Server) $($_.Time)" })) -join ' / '); Server = ((@($rs | ForEach-Object { "$($_.Server)" } | Sort-Object -Unique)) -join ' + '); Group = ($groups -join ', ')
        Seconds = $first.Seconds; ToolVersion = $ToolVersion; Checks = $checks; Measurements = @(Get-SsyArray $first.Measurements); MeasurementText = "$($first.MeasurementText)"
        InventoryText = ((@($rs | ForEach-Object { "########## $(L 'Bestand laut' 'Inventory according to') $($_.Server) ##########`r`n$($_.InventoryText)" })) -join "`r`n"); Assessment = (Get-SsyAssessment); Comparison = $null; PerfNarrative = $script:PerfNarrative
    }
}

# CSV für Menschen: Status, Bereich und Prüfung in der eingestellten Sprache (JSON behält die internen Schlüssel)
function ConvertTo-SsyCsvRows {
    process { $_ | Select-Object @{ n = 'Status'; e = { Get-SsyLabel $_.Status } }, Points, @{ n = 'Category'; e = { Get-SsyLabel $_.Category } }, @{ n = 'Check'; e = { Get-SsyLabel $_.Check } }, Object, Result, Recommendation, Details }
}
# Status für den Server-Eye-Sensor (status.json): Exit-Code und fertige Meldung, wichtigste Information in der ersten Zeile.
# Exit-Codes: 0 Grün, 1 Gelb, 2 Rot, 3 Ergebnis unvollständig (sonst Grün) oder Diagnose nicht möglich.
function New-SsyMonitorStatus($Result, [string]$ErrorText = '', [string]$HtmlPath = '', [string]$JsonPath = '', [string]$ToolVersion = '') {
    $lines = New-Object System.Collections.Generic.List[string]
    $grade = $null; $score = $null; $complete = $false; $group = ''
    if ($Result) {
        $a = $Result.Assessment; $grade = "$($a.Grade)"; $score = $a.Score; $complete = [bool]$a.Complete; $group = "$($Result.Group)"
        $code = if ($grade -eq 'Rot') { 2 } elseif ($grade -eq 'Gelb') { 1 } elseif (-not $complete) { 3 } else { 0 }
        $head = "SANsymphony $($group): $(Get-SsyLabel $grade) $score/100 - $($a.Critical) $(L 'kritisch' 'critical'), $($a.Warnings) $(L 'Warnung(en)' 'warning(s)')"
        if (-not $complete) { $head += L " - UNVOLLSTÄNDIG: $($a.ToolGaps) Prüfung(en) nicht möglich" " - INCOMPLETE: $($a.ToolGaps) check(s) not possible" }
        $lines.Add($head)
        $bad = @($Result.Checks | Where-Object { [int]$_.Rank -ge 2 -and $_.Category -ne 'Tool' } | Sort-Object @{ e = { [int]$_.Rank }; Descending = $true })
        foreach ($c in @($bad | Select-Object -First 8)) { $lines.Add("[$(Get-SsyLabel $c.Status)] $(Get-SsyLabel $c.Check) - $($c.Object): $(Get-SsyShort "$($c.Result)" 160)") }
        if ($bad.Count -gt 8) { $lines.Add((L "... und $($bad.Count - 8) weitere" "... and $($bad.Count - 8) more")) }
    } else {
        $code = 3
        $lines.Add((L "SANsymphony Diagnose nicht möglich: $ErrorText" "SANsymphony diagnosis not possible: $ErrorText"))
    }
    if ($Result -and $ErrorText) { $lines.Add((L "Hinweis: $ErrorText" "Note: $ErrorText")) }
    if ($HtmlPath) { $lines.Add((L "Bericht: $HtmlPath" "Report: $HtmlPath")) }
    [pscustomobject]@{ Format = 1; ToolVersion = $ToolVersion; Language = $script:Lang; Time = (Get-Date).ToString('o'); Computer = $env:COMPUTERNAME; Group = $group
        ExitCode = $code; Grade = $grade; Score = $score; Complete = $complete; Message = [string[]]$lines.ToArray(); ReportHtml = $HtmlPath; ReportJson = $JsonPath }
}
function ConvertTo-SsyJson($Result) {
    # Windows PowerShell 5.1 schreibt Arrays sonst als {"value":[...],"Count":n}
    Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue
    $Result | Select-Object Time, Server, Group, Seconds, ToolVersion,
    @{ n = 'Checks'; e = { $_.Checks | Select-Object Status, Rank, Category, Check, Object, Result, Recommendation, Details, Accepted, Points } },
    @{ n = 'Measurements'; e = { $_.Measurements } }, @{ n = 'Assessment'; e = { $_.Assessment } }, MeasurementText, InventoryText, Comparison | ConvertTo-Json -Depth 6
}
#endregion
'@

# ============================================================================
#  Oberfläche
# ============================================================================
function Show-SsyGui([switch]$NoShow, $Result = $null, [string]$CaptureDir) {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    . ([scriptblock]::Create($CoreScript))   # für Bericht/Vergleich im Vordergrund
    $font = New-Object System.Drawing.Font('Segoe UI', 9); $mono = New-Object System.Drawing.Font('Consolas', 9)
    $colors = @{ Kritisch = [System.Drawing.Color]::FromArgb(248, 215, 218); Warnung = [System.Drawing.Color]::FromArgb(255, 243, 205); Info = [System.Drawing.Color]::FromArgb(231, 241, 255); OK = [System.Drawing.Color]::FromArgb(232, 245, 233) }
    # Ausgewählte Zeile: kräftigerer Ton der eigenen Statusfarbe statt Windows-Blau - sonst sah der automatisch markierte
    # schwerste Befund nach der Diagnose blau und damit wie ein Hinweis aus (Feldtest)
    $selColors = @{ Kritisch = [System.Drawing.Color]::FromArgb(236, 160, 166); Warnung = [System.Drawing.Color]::FromArgb(250, 216, 120); Info = [System.Drawing.Color]::FromArgb(176, 203, 245); OK = [System.Drawing.Color]::FromArgb(176, 222, 186) }
    $strong = @{ Kritisch = [System.Drawing.Color]::FromArgb(192, 57, 43); Warnung = [System.Drawing.Color]::FromArgb(212, 160, 23); Info = [System.Drawing.Color]::FromArgb(59, 125, 216); OK = [System.Drawing.Color]::FromArgb(46, 139, 87) }
    $gradeColors = @{ 'Rot' = $strong.Kritisch; 'Gelb' = $strong.Warnung; 'Grün' = $strong.OK }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "SANsymphony Diagnose $ToolVersion - $(if ($Result) { "$($Result.Server) (Demo)" } else { $env:COMPUTERNAME })"; $form.Size = New-Object System.Drawing.Size(1320, 900); $form.MinimumSize = New-Object System.Drawing.Size(1000, 650)
    $form.StartPosition = 'CenterScreen'; $form.Font = $font

    # --- Werkzeugleiste
    $top = New-Object System.Windows.Forms.FlowLayoutPanel; $top.Dock = 'Top'; $top.Height = 44; $top.Padding = '8,8,8,0'; $top.WrapContents = $false
    $mk = { param($type, $text, $w) $c = New-Object $type; $c.Text = $text; if ($w) { $c.Width = $w }; $c.Margin = '0,0,8,0'; $c }
    $btnRun = & $mk System.Windows.Forms.Button (L 'Diagnose starten' 'Start diagnosis') 130; $btnRun.Height = 28
    $btnStop = & $mk System.Windows.Forms.Button (L 'Abbrechen' 'Cancel') 85; $btnStop.Height = 28; $btnStop.Enabled = $false
    $lblSec = & $mk System.Windows.Forms.Label (L 'Messdauer:' 'Duration:') 70; $lblSec.TextAlign = 'MiddleRight'; $lblSec.Height = 28
    $cmbSec = & $mk System.Windows.Forms.ComboBox '' 70; $cmbSec.DropDownStyle = 'DropDownList'; [void]$cmbSec.Items.AddRange(@('15 s', '30 s', '60 s', '120 s', '300 s')); $cmbSec.SelectedIndex = 2
    $chkPerf = & $mk System.Windows.Forms.CheckBox (L 'Leistung messen' 'Measure performance') 140; $chkPerf.Checked = $true; $chkPerf.Height = 28
    $chkDeep = & $mk System.Windows.Forms.CheckBox (L 'Tiefenanalyse (20 s)' 'Deep analysis (20 s)') 145; $chkDeep.Height = 28
    $chkRaw = & $mk System.Windows.Forms.CheckBox (L 'Rohdaten speichern' 'Save raw data') 125; $chkRaw.Height = 28
    $btnOff = & $mk System.Windows.Forms.Button (L 'Offline-Analyse …' 'Offline analysis …') 125; $btnOff.Height = 28
    $btnSave = & $mk System.Windows.Forms.Button (L 'Bericht speichern …' 'Save report …') 130; $btnSave.Height = 28; $btnSave.Enabled = $false
    $btnCmp = & $mk System.Windows.Forms.Button (L 'Mit früherem vergleichen …' 'Compare with earlier …') 170; $btnCmp.Height = 28; $btnCmp.Enabled = $false
    # Sprache: baut die Oberfläche neu auf (Ergebnis bleibt; dessen Texte wechseln erst beim nächsten Lauf, die Demo sofort)
    $cmbLang = & $mk System.Windows.Forms.ComboBox '' 90; $cmbLang.DropDownStyle = 'DropDownList'; [void]$cmbLang.Items.AddRange(@('Deutsch', 'English')); $cmbLang.SelectedIndex = $(if ($script:Lang -eq 'en') { 1 } else { 0 })
    $top.Controls.AddRange(@($btnRun, $btnStop, $lblSec, $cmbSec, $chkPerf, $chkDeep, $chkRaw, $btnSave, $btnCmp, $btnOff, $cmbLang))
    $script:LastRaw = $null; $script:PendingRaw = $null
    $tip = New-Object System.Windows.Forms.ToolTip
    $tip.SetToolTip($chkDeep, (L 'Schneidet 20 s lang iSCSI-Verbindungsaufbauten mit (pktmon) und erkennt Initiatoren, die sich mit falscher Quell-IP anmelden. Läuft nur, wenn kein anderer Mitschnitt aktiv ist.' 'Captures iSCSI connection setups for 20 s (pktmon) and detects initiators logging in with a wrong source IP. Runs only if no other capture is active.'))
    $tip.SetToolTip($chkRaw, (L 'Zeichnet alle Antworten der DataCore-Cmdlets dieses Laufs auf. Nach dem Lauf unter »Bericht speichern« als ZIP sichern und später mit »Offline-Analyse …« erneut auswerten. Enthält die komplette Konfiguration - wie Kundendaten behandeln.' 'Records all DataCore cmdlet responses of this run. After the run, save them as ZIP via »Save report« and analyze them again later with »Offline analysis …«. Contains the complete configuration - treat it like customer data.'))
    $tip.SetToolTip($btnOff, (L 'Wertet gespeicherte Rohdaten aus - ohne SANsymphony, auch mit neuerer Tool-Version. Windows-, Netzwerk- und Spiegelstrecken-Prüfungen entfallen dabei.' 'Analyzes saved raw data - without SANsymphony, also with a newer tool version. Windows, network and mirror link checks are skipped.'))
    $tip.SetToolTip($btnCmp,(L 'Lädt einen früher gespeicherten JSON-Bericht und zeigt, was neu, behoben oder schlechter ist.' 'Loads an earlier saved JSON report and shows what is new, fixed or worse.'))

    $statusBar = New-Object System.Windows.Forms.Panel; $statusBar.Dock = 'Top'; $statusBar.Height = 26; $statusBar.Padding = '8,2,8,2'
    $prog = New-Object System.Windows.Forms.ProgressBar; $prog.Dock = 'Left'; $prog.Width = 300
    $lblStatus = New-Object System.Windows.Forms.Label; $lblStatus.Dock = 'Fill'; $lblStatus.TextAlign = 'MiddleLeft'; $lblStatus.Padding = '10,0,0,0'; $lblStatus.Text = (L 'Bereit. Das Tool prüft nur und ändert nichts.' 'Ready. The tool only checks and changes nothing.')
    $statusBar.Controls.Add($lblStatus); $statusBar.Controls.Add($prog)

    # --- Bewertung + Kategorien
    $assess = New-Object System.Windows.Forms.Panel; $assess.Dock = 'Top'; $assess.Height = 175; $assess.Padding = '8,4,8,4'
    $lblGrade = New-Object System.Windows.Forms.Label; $lblGrade.Dock = 'Left'; $lblGrade.Width = 170; $lblGrade.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
    $lblGrade.TextAlign = 'MiddleCenter'; $lblGrade.BackColor = [System.Drawing.Color]::Gainsboro; $lblGrade.Text = (L 'Noch keine Diagnose' 'No diagnosis yet')
    $sp1 = New-Object System.Windows.Forms.Panel; $sp1.Dock = 'Left'; $sp1.Width = 8
    $txtSummary = New-Object System.Windows.Forms.TextBox; $txtSummary.Multiline = $true; $txtSummary.ReadOnly = $true; $txtSummary.ScrollBars = 'Vertical'; $txtSummary.Dock = 'Fill'
    $txtSummary.Font = New-Object System.Drawing.Font('Segoe UI', 9.5); $txtSummary.BackColor = [System.Drawing.Color]::White
    $txtSummary.Text = (L "Diagnose starten prüft rund 100 Punkte in 13 Bereichen: Verfügbarkeit, Lizenz, Server & Cache, Pools & Disks, vDisks & Spiegel, Host-Pfade, Replikation & Schutz, Monitore & Alarme, Betrieb (Zeit, Sicherung, Alarmierung), Windows, Netzwerk, Spiegelstrecke und Leistung - und bewertet alles mit Ursachenkette." "Start diagnosis checks about 100 points in 13 categories: availability, license, server & cache, pools & disks, vDisks & mirrors, host paths, replication & protection, monitors & alerts, operations (time, backup, alerting), Windows, network, mirror link and performance - and assesses everything with a cause chain.")
    $assess.Controls.Add($txtSummary); $assess.Controls.Add($sp1); $assess.Controls.Add($lblGrade)
    $tiles = New-Object System.Windows.Forms.FlowLayoutPanel; $tiles.Dock = 'Top'; $tiles.Height = 104; $tiles.Padding = '8,2,8,2'; $tiles.AutoScroll = $true

    # --- Reiter
    $tabs = New-Object System.Windows.Forms.TabControl; $tabs.Dock = 'Fill'
    $tpF = New-Object System.Windows.Forms.TabPage; $tpF.Text = (L 'Befunde' 'Findings')
    $tpI = New-Object System.Windows.Forms.TabPage; $tpI.Text = (L 'Bestand' 'Inventory')
    $tpM = New-Object System.Windows.Forms.TabPage; $tpM.Text = (L 'Messwerte' 'Measurements')
    $tpC = New-Object System.Windows.Forms.TabPage; $tpC.Text = (L 'Vergleich' 'Comparison')
    $tpL = New-Object System.Windows.Forms.TabPage; $tpL.Text = (L 'Protokoll' 'Log')
    $filter = New-Object System.Windows.Forms.FlowLayoutPanel; $filter.Dock = 'Top'; $filter.Height = 32; $filter.Padding = '4,4,4,0'; $filter.WrapContents = $false
    $cmbCat = New-Object System.Windows.Forms.ComboBox; $cmbCat.DropDownStyle = 'DropDownList'; $cmbCat.Width = 180; [void]$cmbCat.Items.Add((L 'Alle Bereiche' 'All categories')); $cmbCat.SelectedIndex = 0; $script:CatKeys = @()
    $cmbSt = New-Object System.Windows.Forms.ComboBox; $cmbSt.DropDownStyle = 'DropDownList'; $cmbSt.Width = 160; [void]$cmbSt.Items.AddRange(@((L 'Alle Status' 'All statuses'), (L 'Nur Auffälligkeiten' 'Issues only'), (Get-SsyLabel 'Kritisch'), (Get-SsyLabel 'Warnung'), 'Info', 'OK')); $cmbSt.SelectedIndex = 1
    $lblSearch = New-Object System.Windows.Forms.Label; $lblSearch.Text = (L 'Suche:' 'Search:'); $lblSearch.Width = 45; $lblSearch.TextAlign = 'MiddleRight'; $lblSearch.Height = 24
    $txtSearch = New-Object System.Windows.Forms.TextBox; $txtSearch.Width = 220
    $lblCount = New-Object System.Windows.Forms.Label; $lblCount.Width = 260; $lblCount.TextAlign = 'MiddleLeft'; $lblCount.Height = 24
    $btnAcc = New-Object System.Windows.Forms.Button; $btnAcc.Text = (L 'Akzeptieren …' 'Accept …'); $btnAcc.Width = 110; $btnAcc.Height = 24; $btnAcc.Enabled = $false
    $filter.Controls.AddRange(@($cmbCat, $cmbSt, $lblSearch, $txtSearch, $btnAcc, $lblCount))
    $split = New-Object System.Windows.Forms.SplitContainer; $split.Dock = 'Fill'; $split.Orientation = 'Horizontal'; $split.SplitterDistance = 330
    $grid = New-Object System.Windows.Forms.DataGridView
    $grid.Dock = 'Fill'; $grid.ReadOnly = $true; $grid.AllowUserToAddRows = $false; $grid.AllowUserToDeleteRows = $false; $grid.RowHeadersVisible = $false; $grid.MultiSelect = $false
    $grid.SelectionMode = 'FullRowSelect'; $grid.AutoSizeColumnsMode = 'Fill'; $grid.AutoSizeRowsMode = 'AllCells'; $grid.BackgroundColor = [System.Drawing.Color]::White
    $grid.DefaultCellStyle.WrapMode = 'True'; $grid.DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black; $grid.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::LightSteelBlue
    foreach ($c in @(@('Status', 7), @((L 'Punkte' 'Points'), 6), @((L 'Bereich' 'Category'), 11), @((L 'Prüfung' 'Check'), 15), @((L 'Objekt' 'Object'), 20), @((L 'Ergebnis' 'Result'), 25), @((L 'Empfehlung' 'Recommendation'), 28))) { $col = New-Object System.Windows.Forms.DataGridViewTextBoxColumn; $col.HeaderText = $c[0]; $col.Name = $c[0]; $col.FillWeight = $c[1]; [void]$grid.Columns.Add($col) }
    $txtDetail = New-Object System.Windows.Forms.TextBox; $txtDetail.Multiline = $true; $txtDetail.ReadOnly = $true; $txtDetail.ScrollBars = 'Vertical'; $txtDetail.Dock = 'Fill'; $txtDetail.Font = New-Object System.Drawing.Font('Segoe UI', 9.5); $txtDetail.BackColor = [System.Drawing.Color]::White
    $txtDetail.Text = (L 'Befund auswählen, um Details und Empfehlung zu sehen.' 'Select a finding to see details and recommendation.')
    $split.Panel1.Controls.Add($grid); $split.Panel2.Controls.Add($txtDetail)
    $tpF.Controls.Add($split); $tpF.Controls.Add($filter)
    $newText = { $t = New-Object System.Windows.Forms.TextBox; $t.Multiline = $true; $t.ReadOnly = $true; $t.ScrollBars = 'Both'; $t.WordWrap = $false; $t.Dock = 'Fill'; $t.Font = $mono; $t.BackColor = [System.Drawing.Color]::White; $t }
    $txtInv = & $newText; $tpI.Controls.Add($txtInv)
    $txtMeas = & $newText; $tpM.Controls.Add($txtMeas)
    $txtCmp = & $newText; $txtCmp.Text = (L 'Nach einer Diagnose: »Mit früherem vergleichen …« und einen gespeicherten JSON-Bericht wählen.' 'After a diagnosis: choose »Compare with earlier …« and a saved JSON report.'); $tpC.Controls.Add($txtCmp)
    $txtLog = & $newText; $tpL.Controls.Add($txtLog)
    [void]$tabs.TabPages.AddRange(@($tpF, $tpI, $tpM, $tpC, $tpL))

    # Beim Reiterwechsel keinen Text vollständig markiert anzeigen
    $tabs.Add_SelectedIndexChanged({ foreach ($tb in @($txtInv, $txtMeas, $txtCmp, $txtLog)) { $tb.SelectionStart = 0; $tb.SelectionLength = 0 } })
    $form.Controls.Add($tabs); $form.Controls.Add($tiles); $form.Controls.Add($assess); $form.Controls.Add($statusBar); $form.Controls.Add($top)

    $script:GuiResult = $null; $script:Job = $null; $script:LogIndex = 0; $script:Visible = @()

    # Detailansicht: Befund hängt direkt an der Zeile (Tag), keine Index-Zuordnung
    $showDetail = {
        if ($grid.SelectedRows.Count -eq 0) { return }
        $c = $grid.SelectedRows[0].Tag; if (-not $c) { return }
        $btnAcc.Enabled = ($c.Rank -ge 1 -and $c.Category -ne 'Tool')
        $txtDetail.Text = "$(if ($c.Accepted) { "$(L 'AKZEPTIERT' 'ACCEPTED') ($(L 'war' 'was') $(Get-SsyLabel $c.Accepted))`r`n`r`n" })[$(Get-SsyLabel $c.Status)] $(Get-SsyLabel $c.Category) / $(Get-SsyLabel $c.Check)`r`n$(L 'Objekt' 'Object'): $($c.Object)$(if ($c.Points) { "`r`n$(L 'Punkte beim Beheben' 'Points when fixed'): $($c.Points)" })`r`n`r`n$(L 'Ergebnis' 'Result'):`r`n$($c.Result)`r`n`r`n$(L 'Empfehlung' 'Recommendation'):`r`n$(if ($c.Recommendation) { $c.Recommendation } else { '-' })$(if ($c.Details) { "`r`n`r`nDetails:`r`n$($c.Details -replace "`r?`n", "`r`n")" })"
    }
    $fillGrid = {
        $grid.Rows.Clear(); $script:Visible = @()
        if (-not $script:GuiResult) { return }
        $ci = $cmbCat.SelectedIndex; $cat = if ($ci -ge 1) { $script:CatKeys[$ci - 1] } else { '' }
        $st = @('', '', 'Kritisch', 'Warnung', 'Info', 'OK')[[math]::Max(0, $cmbSt.SelectedIndex)]; $q = $txtSearch.Text.Trim()
        foreach ($c in $script:GuiResult.Checks) {
            if ($cat -and $c.Category -ne $cat) { continue }
            if ($cmbSt.SelectedIndex -eq 1 -and $c.Rank -eq 0) { continue }
            if ($st -and $c.Status -ne $st) { continue }
            if ($q -and -not ("$($c.Check) $(Get-SsyLabel $c.Check) $($c.Object) $($c.Result) $($c.Recommendation) $($c.Details)" -like "*$q*")) { continue }
            $i = $grid.Rows.Add((Get-SsyLabel $c.Status), $c.Points, (Get-SsyLabel $c.Category), (Get-SsyLabel $c.Check), $c.Object, $c.Result, $c.Recommendation)
            $grid.Rows[$i].Tag = $c; $grid.Rows[$i].DefaultCellStyle.BackColor = $colors[$c.Status]; $grid.Rows[$i].DefaultCellStyle.SelectionBackColor = $selColors[$c.Status]; $grid.Rows[$i].DefaultCellStyle.SelectionForeColor = [System.Drawing.Color]::Black; $script:Visible += $c
        }
        $lblCount.Text = (L "$($script:Visible.Count) von $(@($script:GuiResult.Checks).Count) Prüfergebnissen" "$($script:Visible.Count) of $(@($script:GuiResult.Checks).Count) check results")
        if ($grid.Rows.Count) { $grid.ClearSelection(); $grid.Rows[0].Selected = $true; & $showDetail } else { $txtDetail.Text = (L 'Keine Befunde für diesen Filter.' 'No findings for this filter.') }
    }
    $cmbCat.Add_SelectedIndexChanged($fillGrid); $cmbSt.Add_SelectedIndexChanged($fillGrid); $txtSearch.Add_TextChanged($fillGrid)
    $grid.Add_SelectionChanged({ & $showDetail })

    # --- Befund akzeptieren: schreibt eine Ausnahme in die Konfigurationsdatei und bewertet das aktuelle Ergebnis sofort neu
    # Ohne Konfiguration: bei eingerichteter Überwachung deren Konfiguration (akzeptierte Befunde wirken dann auch dort), sonst neben dem Skript
    $cfgPath = { if ($ConfigPath) { $ConfigPath } elseif (Test-Path (Join-Path $MonitoringDir 'SsyDiagnose.ps1')) { Join-Path $MonitoringDir 'SsyDiagnose.config.json' } else { Join-Path $PSScriptRoot 'SsyDiagnose.config.json' } }
    # Dialog getrennt aufgebaut, damit -BuildFormOnly (CI) ihn unsichtbar mitprüfen kann. Die Handler greifen über Tag/Absender
    # auf die Steuerelemente zu, nicht über Variablen - die Funktion ist beim Klick bereits beendet.
    $newAcceptDialog = {
        param($c, [string]$p)
        $mkc = { param($type, [string]$text, [int]$x, [int]$y, [int]$w, [int]$h) $o = New-Object $type; $o.Text = $text; $o.Location = New-Object System.Drawing.Point($x, $y); $o.Size = New-Object System.Drawing.Size($w, $h); $o }
        $d = New-Object System.Windows.Forms.Form; $d.Text = (L 'Befund akzeptieren' 'Accept finding'); $d.ClientSize = New-Object System.Drawing.Size(560, 300); $d.StartPosition = 'CenterParent'
        $d.FormBorderStyle = 'FixedDialog'; $d.MaximizeBox = $false; $d.MinimizeBox = $false; $d.ShowInTaskbar = $false; $d.Font = $font
        $l1 = & $mkc System.Windows.Forms.Label ('[' + (Get-SsyLabel $c.Status) + '] ' + (Get-SsyLabel $c.Category) + ' / ' + (Get-SsyLabel $c.Check) + "`r`n" + (Get-SsyShort "$($c.Object)" 80)) 12 10 536 40; $l1.UseMnemonic = $false
        $l2 = & $mkc System.Windows.Forms.Label (L 'Grund (Pflicht, erscheint im Bericht):' 'Reason (required, appears in the report):') 12 56 536 20
        $tb = & $mkc System.Windows.Forms.TextBox '' 12 78 536 24
        $rb1 = & $mkc System.Windows.Forms.RadioButton ((L 'Nur dieses Objekt: ' 'Only this object: ') + (Get-SsyShort "$($c.Object)" 60)) 12 112 536 22; $rb1.Checked = $true; $rb1.UseMnemonic = $false
        $rb2 = & $mkc System.Windows.Forms.RadioButton ((L 'Alle Objekte der Prüfung: ' 'All objects of the check: ') + (Get-SsyLabel $c.Check)) 12 136 536 22; $rb2.UseMnemonic = $false
        $cb = & $mkc System.Windows.Forms.CheckBox (L 'Gültig bis' 'Valid until') 12 172 100 22
        $dtp = New-Object System.Windows.Forms.DateTimePicker; $dtp.Location = New-Object System.Drawing.Point(116, 170); $dtp.Width = 140; $dtp.Format = 'Short'; $dtp.Value = (Get-Date).AddDays(180); $dtp.Enabled = $false
        $cb.Tag = $dtp; $cb.Add_CheckedChanged({ param($s, $e) $s.Tag.Enabled = $s.Checked })
        $l3 = & $mkc System.Windows.Forms.Label ((L "Wird gespeichert in:`r`n" "Will be saved in:`r`n") + $p) 12 206 536 36; $l3.ForeColor = [System.Drawing.Color]::DimGray; $l3.UseMnemonic = $false
        $ok = & $mkc System.Windows.Forms.Button (L 'Akzeptieren' 'Accept') 352 258 96 28; $ok.DialogResult = 'OK'
        $cancel = & $mkc System.Windows.Forms.Button (L 'Abbrechen' 'Cancel') 456 258 92 28; $cancel.DialogResult = 'Cancel'
        $ok.Tag = $tb; $ok.Add_Click({ param($s, $e) if (-not $s.Tag.Text.Trim()) { [void][System.Windows.Forms.MessageBox]::Show((L 'Bitte einen Grund angeben - er erscheint im Bericht.' 'Please enter a reason - it appears in the report.'), (L 'Befund akzeptieren' 'Accept finding'), 'OK', 'Information'); $s.FindForm().DialogResult = 'None' } })
        $d.Controls.AddRange(@($l1, $l2, $tb, $rb1, $rb2, $cb, $dtp, $l3, $ok, $cancel)); $d.AcceptButton = $ok; $d.CancelButton = $cancel
        @{ Form = $d; Reason = $tb; OnlyObject = $rb1; HasUntil = $cb; Until = $dtp }
    }
    $acceptFinding = {
        $c = if ($grid.SelectedRows.Count) { $grid.SelectedRows[0].Tag }
        if (-not $c -or $c.Rank -lt 1 -or $c.Category -eq 'Tool') { return }
        $p = & $cfgPath
        $dlg = & $newAcceptDialog $c $p
        try {
            if ($dlg.Form.ShowDialog($form) -ne 'OK') { return }
            Add-SsyConfigException -Path $p -Check $c.Check -Category $c.Category -Object $(if ($dlg.OnlyObject.Checked) { $c.Object } else { '' }) -Reason $dlg.Reason.Text -Until $(if ($dlg.HasUntil.Checked) { $dlg.Until.Value.Date } else { $null })
            $script:ConfigPath = $p   # weitere Läufe in dieser Sitzung nutzen dieselbe Datei
            [void](Update-SsyResultExceptions $script:GuiResult $p)
            & $showResult
            $lblStatus.Text = (L "Befund akzeptiert - gespeichert in $p" "Finding accepted - saved in $p")
        } catch { [void][System.Windows.Forms.MessageBox]::Show((L "Ausnahme konnte nicht gespeichert werden:`r`n$($_.Exception.Message)" "Exception could not be saved:`r`n$($_.Exception.Message)"), (L 'Befund akzeptieren' 'Accept finding'), 'OK', 'Warning') }
        finally { $dlg.Form.Dispose() }
    }
    $ctx = New-Object System.Windows.Forms.ContextMenuStrip
    $miAccept = $ctx.Items.Add((L 'Befund akzeptieren …' 'Accept finding …')); $miCfg = $ctx.Items.Add((L 'Konfigurationsdatei öffnen' 'Open configuration file'))
    $ctx.Add_Opening({ $c = if ($grid.SelectedRows.Count) { $grid.SelectedRows[0].Tag }; $miAccept.Enabled = [bool]($c -and $c.Rank -ge 1 -and $c.Category -ne 'Tool') })
    $miAccept.Add_Click({ & $acceptFinding }); $btnAcc.Add_Click({ & $acceptFinding })
    $miCfg.Add_Click({ $p = & $cfgPath; if (Test-Path $p) { Start-Process -FilePath notepad.exe -ArgumentList "`"$p`"" } else { [void][System.Windows.Forms.MessageBox]::Show((L "Es gibt noch keine Konfigurationsdatei.`r`nSie wird beim ersten akzeptierten Befund angelegt:`r`n$p" "There is no configuration file yet.`r`nIt is created with the first accepted finding:`r`n$p"), (L 'Konfiguration' 'Configuration'), 'OK', 'Information') } })
    $grid.ContextMenuStrip = $ctx
    $grid.Add_CellMouseDown({ param($s, $e) if ($e.Button -eq 'Right' -and $e.RowIndex -ge 0) { $grid.ClearSelection(); $grid.Rows[$e.RowIndex].Selected = $true } })

    $buildTiles = {
        $tiles.Controls.Clear()
        foreach ($t in $script:GuiResult.Assessment.Categories) {
            $b = New-Object System.Windows.Forms.Button; $b.Width = 140; $b.Height = 46; $b.FlatStyle = 'Flat'; $b.Margin = '0,0,5,4'; $b.UseMnemonic = $false
            $b.Font = New-Object System.Drawing.Font('Segoe UI', 8.5)
            $b.FlatAppearance.BorderColor = $strong[$t.Worst]; $b.FlatAppearance.BorderSize = 2; $b.BackColor = $colors[$t.Worst]
            $b.Text = "$(Get-SsyLabel $t.Category)`r`n$($t.Critical) $(L 'K' 'C') · $($t.Warnings) W · $($t.Infos) I · $($t.Ok) OK"; $b.Tag = $t.Category
            $b.Add_Click({ param($s, $e) $idx = [array]::IndexOf($script:CatKeys, $s.Tag); if ($idx -ge 0) { $cmbCat.SelectedIndex = $idx + 1 }; $cmbSt.SelectedIndex = 0; $tabs.SelectedTab = $tpF })
            $tiles.Controls.Add($b)
        }
    }
    $showResult = {
        $a = $script:GuiResult.Assessment
        $lblGrade.Text = "$(Get-SsyLabel $a.Grade)`r`n$($a.Score) / 100"; $lblGrade.BackColor = $gradeColors[$a.Grade]; $lblGrade.ForeColor = [System.Drawing.Color]::White
        $txtSummary.Text = ($a.Summary -replace "`r?`n", "`r`n")
        $txtMeas.Text = ($script:GuiResult.MeasurementText -replace "`r?`n", "`r`n"); $txtInv.Text = ($script:GuiResult.InventoryText -replace "`r?`n", "`r`n")
        $cmbCat.Items.Clear(); [void]$cmbCat.Items.Add((L 'Alle Bereiche' 'All categories')); $script:CatKeys = @($a.Categories | ForEach-Object { "$($_.Category)" }); foreach ($k in $script:CatKeys) { [void]$cmbCat.Items.Add((Get-SsyLabel $k)) }; $cmbCat.SelectedIndex = 0
        & $buildTiles; & $fillGrid
        $btnSave.Enabled = $true; $btnCmp.Enabled = $true
        $lblStatus.Text = (L "Fertig: $($a.Critical) kritisch, $($a.Warnings) Warnungen, $($a.Infos) Hinweise, $($a.Ok) OK$(if ($a.ToolGaps) { " - UNVOLLSTÄNDIG: $($a.ToolGaps) Prüfung(en) nicht möglich (Bereich Tool)" })" "Done: $($a.Critical) critical, $($a.Warnings) warnings, $($a.Infos) infos, $($a.Ok) OK$(if ($a.ToolGaps) { " - INCOMPLETE: $($a.ToolGaps) check(s) not possible (category Tool)" })")
    }

    $timer = New-Object System.Windows.Forms.Timer; $timer.Interval = 300
    $timer.Add_Tick({
            $s = $script:Job.Sync
            $prog.Value = [math]::Min(100, [math]::Max(0, [int]$s.Progress)); if ($s.Status) { $lblStatus.Text = $s.Status }
            while ($script:LogIndex -lt $s.Log.Count) { $txtLog.AppendText($s.Log[$script:LogIndex] + "`r`n"); $script:LogIndex++ }
            $state = "$($script:Job.PS.InvocationStateInfo.State)"
            if ($s.Done -or $state -in 'Completed', 'Failed', 'Stopped') {
                $timer.Stop()
                try { if ($state -ne 'Stopped') { [void]$script:Job.PS.EndInvoke($script:Job.Handle) } } catch {}
                foreach ($e in $script:Job.PS.Streams.Error) { $txtLog.AppendText((L "Fehler: $e`r`n" "Error: $e`r`n")) }
                try { $script:Job.PS.Dispose(); $script:Job.RS.Close() } catch {}
                $btnRun.Enabled = $true; $btnStop.Enabled = $false; $cmbSec.Enabled = $true; $chkPerf.Enabled = $true; $chkDeep.Enabled = $true; $chkRaw.Enabled = $true; $btnOff.Enabled = $true
                if ($script:PendingRaw -and (Test-Path $script:PendingRaw)) { $script:LastRaw = $script:PendingRaw } elseif ($s.RawError) { $txtLog.AppendText((L "Rohdaten nicht gespeichert: $($s.RawError)`r`n" "Raw data not saved: $($s.RawError)`r`n")) }
                $script:PendingRaw = $null
                if ($state -eq 'Stopped') { $lblGrade.Text = (L 'Abgebrochen' 'Cancelled'); $lblGrade.BackColor = [System.Drawing.Color]::DimGray; $lblGrade.ForeColor = [System.Drawing.Color]::White; $lblStatus.Text = (L 'Abgebrochen.' 'Cancelled.'); $txtSummary.Text = (L 'Diagnose wurde abgebrochen. Mit »Diagnose starten« neu beginnen.' 'Diagnosis was cancelled. Start again with »Start diagnosis«.'); return }
                if ($s.Error -or -not $s.Result) {
                    $lblGrade.Text = (L 'Fehler' 'Error'); $lblGrade.BackColor = [System.Drawing.Color]::DimGray; $lblGrade.ForeColor = [System.Drawing.Color]::White
                    $txtSummary.Text = "$(L 'Die Diagnose konnte nicht abgeschlossen werden:' 'The diagnosis could not be completed:')`r`n$($s.Error)`r`n`r`n$(if ($script:Job.Offline) { L 'Rohdaten-Datei prüfen (mit »Rohdaten speichern« bzw. -ExportRaw erzeugt?).' 'Check the raw data file (created with »Save raw data« or -ExportRaw?).' } else { L 'Tool als Administrator auf einem SANsymphony-Server starten; Dienst DataCore Executive muss laufen.' 'Start the tool as administrator on a SANsymphony server; the DataCore Executive service must be running.' })"
                    $lblStatus.Text = (L 'Fehler - siehe Protokoll' 'Error - see log'); return
                }
                $script:GuiResult = $s.Result; & $showResult
            }
        })

    $quote = { param($p) "'" + ("$p" -replace "'", "''") + "'" }
    $startJob = {
        param([string]$ArgText, [bool]$Offline)
        $btnRun.Enabled = $false; $btnStop.Enabled = $true; $cmbSec.Enabled = $false; $chkPerf.Enabled = $false; $chkDeep.Enabled = $false; $chkRaw.Enabled = $false; $btnOff.Enabled = $false; $btnSave.Enabled = $false; $btnCmp.Enabled = $false
        $grid.Rows.Clear(); $txtLog.Clear(); $txtMeas.Clear(); $txtInv.Clear(); $tiles.Controls.Clear(); $script:LogIndex = 0; $script:GuiResult = $null
        $txtDetail.Text = ''; $lblGrade.Text = (L 'Läuft …' 'Running …'); $lblGrade.BackColor = [System.Drawing.Color]::Gainsboro; $lblGrade.ForeColor = [System.Drawing.Color]::Black
        $txtSummary.Text = $(if ($Offline) { (L 'Offline-Analyse läuft (aufgezeichnete Rohdaten).' 'Offline analysis running (recorded raw data).') } else { (L 'Diagnose läuft. Die Oberfläche bleibt währenddessen bedienbar.' 'Diagnosis running. The window stays usable meanwhile.') })
        $sync = [hashtable]::Synchronized(@{ Progress = 0; Status = (L 'Starte …' 'Starting …'); Done = $false; Result = $null; Error = $null; RawError = $null; Log = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList)) })
        $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.Open(); $rs.SessionStateProxy.SetVariable('sync', $sync)
        $ps = [powershell]::Create(); $ps.Runspace = $rs
        $cfgArg = if ($ConfigPath) { " -ConfigPath $(& $quote $ConfigPath)" } else { '' }
        [void]$ps.AddScript("`$script:Lang = '$($script:Lang)'`n" + $CoreScript + "`nInvoke-SsyDiagnosis -ToolVersion '$ToolVersion' $ArgText$cfgArg | Out-Null")
        $script:Job = @{ PS = $ps; RS = $rs; Sync = $sync; Handle = $ps.BeginInvoke(); Offline = $Offline }
        $timer.Start()
    }
    $btnRun.Add_Click({
            $sec = [int](($cmbSec.SelectedItem -replace '\D', ''))
            $a = "-Seconds $sec" + $(if (-not $chkPerf.Checked) { ' -SkipPerformance' }) + $(if ($chkDeep.Checked) { ' -DeepAnalysis' })
            $script:PendingRaw = $null
            if ($chkRaw.Checked) { $script:PendingRaw = Join-Path $env:TEMP "SsyRohdaten_$($env:COMPUTERNAME)_$(Get-Date -Format yyyyMMdd_HHmm).zip"; $a += " -ExportRaw $(& $quote $script:PendingRaw)" }
            & $startJob $a $false
        })
    $btnOff.Add_Click({
            $dlg = New-Object System.Windows.Forms.OpenFileDialog; $dlg.Filter = (L 'Rohdaten (*.zip)|*.zip' 'Raw data (*.zip)|*.zip'); $dlg.Title = (L 'Aufgezeichnete Rohdaten für die Offline-Analyse wählen' 'Choose recorded raw data for the offline analysis')
            if ($dlg.ShowDialog() -eq 'OK') { $script:PendingRaw = $null; & $startJob "-ImportRaw $(& $quote $dlg.FileName)" $true }
        })
    $btnStop.Add_Click({ if ($script:Job) { $btnStop.Enabled = $false; $lblStatus.Text = (L 'Breche ab …' 'Cancelling …'); [void]$script:Job.PS.BeginStop($null, $null) } })

    $btnSave.Add_Click({
            if (-not $script:GuiResult) { return }
            $dlg = New-Object System.Windows.Forms.SaveFileDialog
            $dlg.Filter = (L 'HTML-Bericht (*.html)|*.html|JSON für späteren Vergleich (*.json)|*.json|CSV-Befunde (*.csv)|*.csv' 'HTML report (*.html)|*.html|JSON for later comparison (*.json)|*.json|CSV findings (*.csv)|*.csv') + $(if ($script:LastRaw -and (Test-Path $script:LastRaw)) { L '|Rohdaten für Offline-Analyse (*.zip)|*.zip' '|Raw data for offline analysis (*.zip)|*.zip' })
            $dlg.FileName = "SsyDiagnose_$($script:GuiResult.Server)_$(Get-Date -Format yyyyMMdd_HHmm)"
            if ($dlg.ShowDialog() -eq 'OK') {
                $utf8 = New-Object Text.UTF8Encoding $true
                switch ($dlg.FilterIndex) {
                    2 { [IO.File]::WriteAllText($dlg.FileName, (ConvertTo-SsyJson $script:GuiResult), $utf8) }
                    4 { Copy-Item -Path $script:LastRaw -Destination $dlg.FileName -Force }
                    3 { $script:GuiResult.Checks | ConvertTo-SsyCsvRows | Export-Csv -Path $dlg.FileName -NoTypeInformation -Delimiter ';' -Encoding UTF8 }
                    default { [IO.File]::WriteAllText($dlg.FileName, (ConvertTo-SsyHtml $script:GuiResult), $utf8) }
                }
                $lblStatus.Text = (L "Gespeichert: $($dlg.FileName)" "Saved: $($dlg.FileName)")
            }
        })
    $btnCmp.Add_Click({
            if (-not $script:GuiResult) { return }
            $dlg = New-Object System.Windows.Forms.OpenFileDialog; $dlg.Filter = (L 'JSON-Bericht (*.json)|*.json' 'JSON report (*.json)|*.json')
            if ($dlg.ShowDialog() -eq 'OK') {
                try {
                    $old = Get-Content $dlg.FileName -Raw -Encoding UTF8 | ConvertFrom-Json
                    $script:GuiResult.Comparison = Compare-SsyResult $old $script:GuiResult
                    $txtCmp.Text = ($script:GuiResult.Comparison -replace "`r?`n", "`r`n"); $tabs.SelectedTab = $tpC
                } catch { [void][System.Windows.Forms.MessageBox]::Show((L "Vergleich nicht möglich:`r`n$($_.Exception.Message)" "Comparison not possible:`r`n$($_.Exception.Message)"), (L 'Vergleich' 'Comparison'), 'OK', 'Warning') }
            }
        })
    $cmbLang.Add_SelectedIndexChanged({ $nl = @('de', 'en')[$cmbLang.SelectedIndex]; if ($nl -ne $script:Lang -and -not ($script:Job -and $btnStop.Enabled)) { $script:Lang = $nl; $script:GuiRestart = @{ Result = $script:GuiResult }; $form.Close() } })
    $form.Add_FormClosing({ $timer.Stop(); if ($script:Job -and "$($script:Job.PS.InvocationStateInfo.State)" -eq 'Running') { try { $script:Job.PS.Stop() } catch {} } })

    if ($NoShow) {
        # Auch die erst beim Klick erzeugten Dialoge einmal unsichtbar aufbauen - mit Sonderzeichen im Namen (Feldtest: Absturz)
        $probe = [pscustomobject]@{ Status = 'Warnung'; Category = 'Betrieb'; Check = 'Alarmierung (E-Mail/Syslog) [x] *'; Object = 'Server Group'; Rank = 2 }
        $dlg = & $newAcceptDialog $probe 'C:\Temp\SsyDiagnose.config.json'; $n = $dlg.Form.Controls.Count; $dlg.Form.Dispose()
        (L "Oberfläche aufgebaut: $($form.Controls.Count) Hauptbereiche, $($grid.Columns.Count) Spalten, $($tabs.TabPages.Count) Reiter, Filter und Detailbereich; Dialog 'Befund akzeptieren' mit $n Elementen" "Window built: $($form.Controls.Count) main areas, $($grid.Columns.Count) columns, $($tabs.TabPages.Count) tabs, filter and detail area; dialog 'Accept finding' with $n elements"); $form.Dispose(); return
    }
    if ($Result) {
        # Vorab geladenes Ergebnis (Demo): sofort anzeigen; »Diagnose starten« bleibt für echte Läufe verfügbar
        $form.Add_Shown({ $script:GuiResult = $Result; & $showResult; $lblStatus.Text = (L 'Demo-Modus: frei erfundene Beispieldaten.' 'Demo mode: made-up sample data.') })
    } elseif ($script:GuiPreload) {
        # Nach Sprachwechsel: vorhandenes Ergebnis wieder anzeigen
        $pre = $script:GuiPreload; $script:GuiPreload = $null
        $form.Add_Shown({ $script:GuiResult = $pre; & $showResult })
    }
    if ($CaptureDir) {
        # Vorschaubilder ohne sichtbares Fenster rendern
        New-Item -ItemType Directory -Path $CaptureDir -Force | Out-Null
        $form.StartPosition = 'Manual'; $form.Location = New-Object System.Drawing.Point(-4000, -4000); $form.Size = New-Object System.Drawing.Size(1400, 960); $form.ShowInTaskbar = $false
        $form.Show(); [System.Windows.Forms.Application]::DoEvents()
        $snap = { param($name) [System.Windows.Forms.Application]::DoEvents(); foreach ($tb in @($txtInv, $txtMeas, $txtCmp, $txtLog, $txtSummary)) { $tb.SelectionStart = 0; $tb.SelectionLength = 0 }; $btnRun.Focus() | Out-Null
            Start-Sleep -Milliseconds 300; [System.Windows.Forms.Application]::DoEvents()
            $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height); $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
            $bmp.Save((Join-Path $CaptureDir $name), [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose(); "Bild: $name" }
        $idx = 0; for ($k = 0; $k -lt $grid.Rows.Count; $k++) { if ($grid.Rows[$k].Tag.Check -eq 'Pfadtrennung Spiegel-Sessions') { $idx = $k } }
        if ($grid.Rows.Count) { $grid.ClearSelection(); $grid.Rows[$idx].Selected = $true; $grid.FirstDisplayedScrollingRowIndex = 0; & $showDetail }
        & $snap '01-uebersicht-befunde.png'
        $cmbCat.SelectedIndex = [math]::Max(0, [array]::IndexOf($script:CatKeys, 'Host-Pfade') + 1); $cmbSt.SelectedIndex = 0
        if ($grid.Rows.Count -gt 1) { $grid.ClearSelection(); $grid.Rows[1].Selected = $true; & $showDetail }
        & $snap '02-filter-host-pfade.png'
        $cmbCat.SelectedIndex = 0; $cmbSt.SelectedIndex = 1
        $tabs.SelectedTab = $tpI; & $snap '03-bestand.png'
        $tabs.SelectedTab = $tpM; & $snap '04-messwerte.png'
        $form.Close(); $form.Dispose(); return
    }
    [void]$form.ShowDialog(); $form.Dispose()
}

# Sprachwechsel in der Oberfläche schließt das Fenster und baut es in der neuen Sprache neu auf. Die Demo wird neu erzeugt,
# ein echtes Ergebnis bleibt erhalten (Bereichs-, Status- und Prüfungsnamen wechseln sofort, Ergebnistexte erst beim nächsten Lauf).
function Show-SsyGuiLoop($Result = $null, [switch]$Demo) {
    do {
        $script:GuiRestart = $null
        if ($Demo) { Show-SsyGui -Result $Result } else { $script:GuiPreload = $Result; Show-SsyGui }
        if ($script:GuiRestart) {
            . ([scriptblock]::Create($CoreScript))
            $Result = if ($Demo) { New-SsyDemoResult -ToolVersion $ToolVersion } else { $script:GuiRestart.Result }
        }
    } while ($script:GuiRestart)
}

# ============================================================================
#  Start
# ============================================================================
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($BuildFormOnly) { Show-SsyGui -NoShow; return }

$taskName = 'SsyDiagnose Monitoring'
if ($InstallMonitoring -or $UninstallMonitoring) {
    # Geplante Aufgabe für die Überwachung (Server-Eye) einrichten oder entfernen; Exit-Code 0 = erledigt, 3 = Fehler
    if (-not $isAdmin) { Write-Host (L 'FEHLER: Das Einrichten der Überwachung benötigt Administratorrechte.' 'ERROR: setting up monitoring needs administrator rights.') -ForegroundColor Red; exit 3 }
    try {
        if ($UninstallMonitoring) {
            if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false; L "Geplante Aufgabe '$taskName' entfernt." "Scheduled task '$taskName' removed." }
            else { L "Geplante Aufgabe '$taskName' ist nicht eingerichtet." "Scheduled task '$taskName' is not set up." }
            L "Berichte, status.json und Konfiguration in $MonitoringDir bleiben erhalten (bei Bedarf von Hand löschen)." "Reports, status.json and configuration in $MonitoringDir are kept (delete manually if needed)."
            exit 0
        }
        New-Item -ItemType Directory -Path (Join-Path $MonitoringDir 'Berichte') -Force | Out-Null
        # Tool und Sensor in den Überwachungsordner kopieren: die Aufgabe hängt so nicht am Ablageort des ZIPs (z. B. Downloads)
        $full = { param($p) [IO.Path]::GetFullPath($p) }
        $target = Join-Path $MonitoringDir 'SsyDiagnose.ps1'
        if ((& $full $PSCommandPath) -ne (& $full $target)) { Copy-Item -Path $PSCommandPath -Destination $target -Force }
        $sensorSrc = Join-Path $PSScriptRoot 'SsyServerEye.ps1'; $sensor = Join-Path $MonitoringDir 'SsyServerEye.ps1'
        if ((Test-Path $sensorSrc) -and (& $full $sensorSrc) -ne (& $full $sensor)) { Copy-Item -Path $sensorSrc -Destination $sensor -Force }
        $cfgTarget = Join-Path $MonitoringDir 'SsyDiagnose.config.json'
        if ($ConfigPath -and (Test-Path $ConfigPath) -and -not (Test-Path $cfgTarget)) { Copy-Item -Path $ConfigPath -Destination $cfgTarget }
        $argText = "-NoProfile -ExecutionPolicy Bypass -File `"$target`" -Monitor -MonitoringDir `"$MonitoringDir`" -Seconds $Seconds" + $(if ($SkipPerformance) { ' -SkipPerformance' }) + $(if ($Language) { " -Language $Language" })
        $action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe') -Argument $argText -WorkingDirectory $MonitoringDir
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2) -RepetitionInterval (New-TimeSpan -Hours $IntervalHours)
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
        $settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit (New-TimeSpan -Minutes 30) -MultipleInstances IgnoreNew -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
        Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force `
            -Description (L 'SANsymphony Diagnose für die Überwachung (Server-Eye): schreibt Berichte und status.json' 'SANsymphony Diagnose for monitoring (Server-Eye): writes reports and status.json') | Out-Null
        L "Geplante Aufgabe '$taskName' eingerichtet: alle $IntervalHours h als SYSTEM, erster Lauf in etwa 2 Minuten." "Scheduled task '$taskName' set up: every $IntervalHours h as SYSTEM, first run in about 2 minutes."
        L "Ordner: $MonitoringDir (Berichte\, status.json$(if (Test-Path $cfgTarget) { ', SsyDiagnose.config.json' }))" "Folder: $MonitoringDir (Berichte\, status.json$(if (Test-Path $cfgTarget) { ', SsyDiagnose.config.json' }))"
        L "Server-Eye: Sensor 'Erweiterte PowerShell Skriptüberprüfung' mit dem Inhalt von $sensor, positiver Exit-Code 0 (Gelb nicht melden: 0 und 1)." "Server-Eye: sensor 'Advanced PowerShell script check' with the content of $sensor, positive exit code 0 (do not alert on yellow: 0 and 1)."
        L "Sofort ausführen: Start-ScheduledTask -TaskName '$taskName'" "Run now: Start-ScheduledTask -TaskName '$taskName'"
        exit 0
    } catch { Write-Host (L "FEHLER: Überwachung nicht eingerichtet: $($_.Exception.Message)" "ERROR: monitoring not set up: $($_.Exception.Message)") -ForegroundColor Red; exit 3 }
}

if ($Monitor) {
    # Lauf der geplanten Aufgabe: HTML-/JSON-Bericht und status.json für den Server-Eye-Sensor. Exit-Code wie status.json.
    . ([scriptblock]::Create($CoreScript))
    $repDir = Join-Path $MonitoringDir 'Berichte'; $statusPath = Join-Path $MonitoringDir 'status.json'
    $utf8 = New-Object Text.UTF8Encoding $true
    New-Item -ItemType Directory -Path $repDir -Force | Out-Null
    $r = $null; $err = ''; $html = ''; $json = ''
    try {
        if (-not $isAdmin) { throw (L 'Administratorrechte fehlen' 'administrator rights missing') }
        $r = Invoke-SsyDiagnosis -Seconds $Seconds -SkipPerformance:$SkipPerformance -ToolVersion $ToolVersion -ConfigPath $ConfigPath
    } catch { $err = "$($_.Exception.Message)" }
    if ($r) {
        $base = Join-Path $repDir "SsyDiagnose_$($env:COMPUTERNAME)_$(Get-Date -Format yyyyMMdd_HHmm)"
        try { [IO.File]::WriteAllText("$base.html", (ConvertTo-SsyHtml $r), $utf8); $html = "$base.html"; [IO.File]::WriteAllText("$base.json", (ConvertTo-SsyJson $r), $utf8); $json = "$base.json" }
        catch { $err = L "Bericht nicht gespeichert: $($_.Exception.Message)" "Report not saved: $($_.Exception.Message)" }
        # Aufräumen: je Format die letzten 42 Berichte behalten (eine Woche bei 4 h)
        foreach ($ext in 'html', 'json') { Get-ChildItem -Path $repDir -Filter "SsyDiagnose_*.$ext" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -Skip 42 | Remove-Item -Force -ErrorAction SilentlyContinue }
    }
    $st = New-SsyMonitorStatus -Result $r -ErrorText $err -HtmlPath $html -JsonPath $json -ToolVersion $ToolVersion
    # Erst vollständig in eine temporäre Datei schreiben, dann ersetzen: der Sensor liest nie eine halbe Datei
    Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue
    $tmp = "$statusPath.tmp"; [IO.File]::WriteAllText($tmp, ($st | ConvertTo-Json -Depth 3), $utf8); Move-Item -Path $tmp -Destination $statusPath -Force
    $st.Message -join "`r`n"
    exit $st.ExitCode
}

if ($Demo -or $CaptureDir) {
    # Demo-Modus: braucht weder SANsymphony noch Administratorrechte
    . ([scriptblock]::Create($CoreScript))
    $demoResult = New-SsyDemoResult -ToolVersion $ToolVersion
    $utf8 = New-Object Text.UTF8Encoding $true
    if ($ReportPath) { [IO.File]::WriteAllText($ReportPath, (ConvertTo-SsyHtml $demoResult), $utf8); (L "Demo-Bericht gespeichert: $ReportPath" "Demo report saved: $ReportPath") }
    if ($JsonPath) { [IO.File]::WriteAllText($JsonPath, (ConvertTo-SsyJson $demoResult), $utf8); (L "Demo-JSON gespeichert: $JsonPath" "Demo JSON saved: $JsonPath") }
    if ($NoGui) { $demoResult.Assessment.Summary; return }
    if ($CaptureDir) { Show-SsyGui -Result $demoResult -CaptureDir $CaptureDir; return }
    Show-SsyGuiLoop -Result $demoResult -Demo; return
}

if ($MergeReports) {
    # Gruppenbericht aus den JSON-Berichten mehrerer Server (braucht weder SANsymphony noch Adminrechte); Exit-Code wie -NoGui
    . ([scriptblock]::Create($CoreScript))
    try {
        $list = @(foreach ($f in $MergeReports) { foreach ($p in ("$f" -split ',')) { if ($p.Trim()) { Get-Content -Path $p.Trim() -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } } })
        $r = Merge-SsyResults $list $ToolVersion
    } catch { Write-Host (L "FEHLER: Gruppenbericht nicht möglich: $($_.Exception.Message)" "ERROR: group report not possible: $($_.Exception.Message)") -ForegroundColor Red; exit 3 }
    ''; $r.Assessment.Summary; ''
    $utf8 = New-Object Text.UTF8Encoding $true
    if ($ReportPath) { [IO.File]::WriteAllText($ReportPath, (ConvertTo-SsyHtml $r), $utf8); (L "Gruppenbericht gespeichert: $ReportPath" "Group report saved: $ReportPath") }
    if ($JsonPath) { [IO.File]::WriteAllText($JsonPath, (ConvertTo-SsyJson $r), $utf8); (L "JSON gespeichert: $JsonPath" "JSON saved: $JsonPath") }
    exit $(switch ($r.Assessment.Grade) { 'Grün' { 0 } 'Gelb' { 1 } default { 2 } })
}

if ($ImportRaw) { $NoGui = $true }   # Offline-Analyse in der Konsole (in der Oberfläche: Schaltfläche »Offline-Analyse …«)
if ($NoGui) {
    # Exit-Codes: 0 = Grün, 1 = Gelb, 2 = Rot, 3 = Diagnose nicht möglich (keine Adminrechte, keine DataCore-Cmdlets, Fehler)
    # Offline-Analyse braucht weder SANsymphony noch Administratorrechte
    if (-not $isAdmin -and -not $ImportRaw) { Write-Host (L 'FEHLER: Das Tool benötigt Administratorrechte (PowerShell als Administrator starten).' 'ERROR: the tool needs administrator rights (start PowerShell as administrator).') -ForegroundColor Red; exit 3 }
    . ([scriptblock]::Create($CoreScript))
    $old = $null
    if ($CompareWith) { try { $old = Get-Content $CompareWith -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch { Write-Host (L "Vergleichsdatei nicht lesbar: $($_.Exception.Message)" "Comparison file not readable: $($_.Exception.Message)") -ForegroundColor Yellow } }
    try { $r = Invoke-SsyDiagnosis -Seconds $Seconds -SkipPerformance:$SkipPerformance -DeepAnalysis:$DeepAnalysis -ToolVersion $ToolVersion -Compare $old -ExportRaw $ExportRaw -ImportRaw $ImportRaw -ConfigPath $ConfigPath; if ($ExportRaw -and (Test-Path $ExportRaw)) { (L "Rohdaten gespeichert: $ExportRaw" "Raw data saved: $ExportRaw") } }
    catch { Write-Host (L "FEHLER: Diagnose nicht möglich: $($_.Exception.Message)" "ERROR: diagnosis not possible: $($_.Exception.Message)") -ForegroundColor Red; exit 3 }
    ''; $r.Assessment.Summary; ''
    ($r.Assessment.Categories | Select-Object @{ n = 'Category'; e = { Get-SsyLabel $_.Category } }, @{ n = 'Worst'; e = { Get-SsyLabel $_.Worst } }, Critical, Warnings, Infos, Ok | Format-Table -AutoSize | Out-String).TrimEnd(); ''
    $r.Checks | Where-Object Rank -gt 0 | Select-Object @{ n = 'Status'; e = { Get-SsyLabel $_.Status } }, @{ n = 'Category'; e = { Get-SsyLabel $_.Category } }, @{ n = 'Check'; e = { Get-SsyLabel $_.Check } }, Object, Result | Format-Table -AutoSize -Wrap | Out-String -Width 250
    if ($r.Comparison) { $r.Comparison }
    $utf8 = New-Object Text.UTF8Encoding $true
    if ($ReportPath) { [IO.File]::WriteAllText($ReportPath, (ConvertTo-SsyHtml $r), $utf8); (L "Bericht gespeichert: $ReportPath" "Report saved: $ReportPath") }
    if ($JsonPath) { [IO.File]::WriteAllText($JsonPath, (ConvertTo-SsyJson $r), $utf8); (L "JSON gespeichert: $JsonPath" "JSON saved: $JsonPath") }
    exit $(switch ($r.Assessment.Grade) { 'Grün' { 0 } 'Gelb' { 1 } default { 2 } })
}

if (-not $isAdmin) {
    try { Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-Language', $script:Lang) }
    catch { Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.MessageBox]::Show((L "Das Tool benötigt Administratorrechte.`r`n$($_.Exception.Message)" "The tool needs administrator rights.`r`n$($_.Exception.Message)"), 'SANsymphony Diagnose', 'OK', 'Warning') }
    return
}
try { Show-SsyGuiLoop }
catch { Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.MessageBox]::Show((L "Unerwarteter Fehler:`r`n$($_.Exception.Message)" "Unexpected error:`r`n$($_.Exception.Message)"), 'SANsymphony Diagnose', 'OK', 'Error') }
