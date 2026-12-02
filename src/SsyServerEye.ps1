#requires -Version 5.1
<#
.SYNOPSIS
    Server-Eye-Sensor für SANsymphony Diagnose (Sensor "Erweiterte PowerShell Skriptüberprüfung").

.DESCRIPTION
    Liest die status.json, die die geplante Aufgabe "SsyDiagnose Monitoring" nach jedem Lauf schreibt
    (einrichten mit: SsyDiagnose.ps1 -InstallMonitoring), und gibt Meldung und Exit-Code weiter.
    Läuft in unter einer Sekunde und braucht weder DataCore-Cmdlets noch Administratorrechte -
    die eigentliche Diagnose dauert zu lange für einen Sensor (Server-Eye bricht nach etwa 60 s ab).

    Exit-Codes: 0 = Grün, 1 = Gelb, 2 = Rot, 3 = Ergebnis unvollständig oder Diagnose nicht möglich,
                4 = kein aktuelles Ergebnis (Aufgabe läuft nicht?), 5 = Sensorfehler.
    In Server-Eye als positiven Exit-Code 0 eintragen; wer Gelb nicht melden möchte: 0 und 1.
    Die erste Ausgabezeile enthält das Wichtigste (Server-Eye kürzt lange Meldungen).

    Community-Werkzeug, kein offizielles Produkt der DataCore Software Corporation.
#>
param(
    # Überwachungsordner mit status.json (wie -MonitoringDir bei -InstallMonitoring)
    [string]$Dir = (Join-Path $env:ProgramData 'SsyDiagnose'),
    # Älter als das gilt das Ergebnis als veraltet (Standard: zwei Läufe à 4 h plus Reserve)
    [ValidateRange(1, 720)][int]$MaxAgeHours = 10,
    # Sprache der Sensormeldungen; ohne Angabe die des letzten Laufs bzw. die Windows-Sprache
    [ValidateSet('de', 'en')][string]$Language
)
$lang = if ($Language) { $Language } elseif ([Globalization.CultureInfo]::InstalledUICulture.TwoLetterISOLanguageName -eq 'de') { 'de' } else { 'en' }
function T([string]$de, [string]$en) { if ($lang -eq 'en') { $en } else { $de } }
try {
    $p = Join-Path $Dir 'status.json'
    if (-not (Test-Path -LiteralPath $p)) {
        T "SANsymphony Diagnose: kein Ergebnis in $Dir - Überwachung eingerichtet (SsyDiagnose.ps1 -InstallMonitoring)?" "SANsymphony Diagnose: no result in $Dir - is monitoring set up (SsyDiagnose.ps1 -InstallMonitoring)?"
        exit 4
    }
    $s = Get-Content -LiteralPath $p -Raw -Encoding UTF8 | ConvertFrom-Json
    if (-not $Language -and "$($s.Language)" -in 'de', 'en') { $lang = "$($s.Language)" }
    $msg = @(if ($s.Message -and $s.Message.PSObject.Properties['value']) { $s.Message.value } else { $s.Message }) | ForEach-Object { "$_" }
    $t = [datetime]::Parse("$($s.Time)", [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime()
    $when = $t.ToString((T 'dd.MM.yyyy HH:mm' 'yyyy-MM-dd HH:mm'))
    $age = ((Get-Date) - $t).TotalHours
    if ($age -gt $MaxAgeHours) {
        T "SANsymphony Diagnose: letztes Ergebnis ist $([int]$age) h alt ($when) - geplante Aufgabe 'SsyDiagnose Monitoring' prüfen" "SANsymphony Diagnose: last result is $([int]$age) h old ($when) - check the scheduled task 'SsyDiagnose Monitoring'"
        if ($msg.Count) { (T 'Letzter Stand: ' 'Last state: ') + $msg[0] }
        exit 4
    }
    $code = [int]$s.ExitCode
    if ($code -lt 0 -or $code -gt 3) { $code = 5 }
    $msg
    (T "Stand: $when ($($s.Computer), Tool $($s.ToolVersion))" "As of: $when ($($s.Computer), tool $($s.ToolVersion))")
    exit $code
} catch {
    T "SANsymphony Diagnose: Sensorfehler - $($_.Exception.Message)" "SANsymphony Diagnose: sensor error - $($_.Exception.Message)"
    exit 5
}
