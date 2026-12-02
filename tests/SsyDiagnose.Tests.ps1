#requires -Version 5.1
<#
    Pester-5-Tests für SANsymphony Diagnose. Laufen ohne SANsymphony (nachgebildete DataCore-Cmdlets, siehe FakeDataCore.ps1).
    Lokal:  Invoke-Pester -Path .\tests -Output Detailed
    Die Kernlogik ($CoreScript in src\SsyDiagnose.ps1) wird als dynamisches Modul geladen, damit alle Funktionen
    denselben Zustand ($script:) teilen und die Tests ihn über "& $Core { … }" prüfen können.
#>

BeforeAll {
    $script:Root = Split-Path $PSScriptRoot -Parent
    $script:ScriptPath = Join-Path $script:Root 'src\SsyDiagnose.ps1'
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:ScriptPath, [ref]$tokens, [ref]$errs)
    $script:ParseErrors = @($errs)
    $assign = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$CoreScript' }, $false)
    $script:CoreText = $assign.Right.Expression.Value
    Get-Module SsyCore | Remove-Module -Force
    $script:Core = New-Module -Name SsyCore -ScriptBlock ([scriptblock]::Create($script:CoreText + "`nExport-ModuleMember -Function *")) | Import-Module -PassThru -Force -DisableNameChecking
    . (Join-Path $PSScriptRoot 'FakeDataCore.ps1')

    function Invoke-SsyTool([string[]]$ToolArgs) {
        # Startet das Tool wie ein Anwender in eigener Windows PowerShell; liefert Ausgabe und Exit-Code
        # Ohne -Language richtet sich das Tool nach der Windows-Sprache (CI: Englisch) - die Tests erwarten Deutsch, außer sie geben die Sprache vor
        if ($ToolArgs -notcontains '-Language') { $ToolArgs = @($ToolArgs) + @('-Language', 'de') }
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:ScriptPath @ToolArgs 2>&1 | Out-String
        [pscustomobject]@{ Output = $out; ExitCode = $LASTEXITCODE }
    }
    # Prüfungen, die vom Rechner abhängen, auf dem der Test läuft - im Vergleich Live/Offline ausgeklammert
    $script:LocalCategories = 'Windows', 'Netzwerk', 'Spiegelstrecke', 'Tool'
}

AfterAll {
    Remove-SsyFakeDataCore
    Get-Module SsyCore | Remove-Module -Force
}

Describe 'Skriptdatei' {
    It 'hat keine Syntaxfehler' { $script:ParseErrors | Should -BeNullOrEmpty }
    It 'enthält die Kernlogik' { $script:CoreText.Length | Should -BeGreaterThan 10000 }
    It 'enthält keine typografischen Anführungszeichen (PowerShell wertet sie als Stringgrenzen)' {
        # Feldtest: ein Text mit deutschen Anführungszeichen um $x wurde mitten im Text beendet und in Argumente zerlegt -> Absturz im Dialog
        $bad = [char[]](0x201C, 0x201D, 0x201E, 0x2018, 0x2019, 0x201A)
        $lines = @(Get-Content $script:ScriptPath -Encoding UTF8 | Select-String -Pattern ('[' + (-join $bad) + ']') | ForEach-Object { "Zeile $($_.LineNumber)" })
        $lines | Should -BeNullOrEmpty
    }
    It 'ist UTF-8 mit BOM (Umlaute in Windows PowerShell 5.1)' {
        $b = [IO.File]::ReadAllBytes($script:ScriptPath)[0..2]
        ($b -join ',') | Should -Be '239,187,191'
    }
}

Describe 'Ping-Auswertung (sprachunabhängig)' {
    It 'wertet <Name> aus' -TestCases @(
        @{ Name = 'Deutsch'; Lines = @('Antwort von 10.0.1.2: Bytes=32 Zeit<1ms TTL=128', 'Antwort von 10.0.1.2: Bytes=32 Zeit=3ms TTL=128', 'Zeitüberschreitung der Anforderung.', 'Antwort von 10.0.1.2: Bytes=32 Zeit=1ms TTL=128', '    (25% Verlust),'); Count = 4; Replies = 3; Loss = 25; Max = 3 }
        @{ Name = 'Englisch'; Lines = @('Reply from 10.0.1.2: bytes=32 time=12ms TTL=64', 'Reply from 10.0.1.2: bytes=32 time=10ms TTL=64'); Count = 2; Replies = 2; Loss = 0; Max = 12 }
        @{ Name = 'Französisch'; Lines = @('Réponse de 10.0.1.2 : octets=32 temps<1ms TTL=128', "Délai d'attente de la demande dépassé."); Count = 2; Replies = 1; Loss = 50; Max = 0 }
        @{ Name = 'Russisch'; Lines = @('Ответ от 10.0.1.2: число байт=32 время=2мс TTL=128', 'Ответ от 10.0.1.2: число байт=32 время=4мс TTL=128'); Count = 2; Replies = 2; Loss = 0; Max = 4 }
    ) {
        $r = ConvertFrom-SsyPingOutput -Lines $Lines -Count $Count
        $r.Replies | Should -Be $Replies
        $r.LossPct | Should -Be $Loss
        $r.MaxMs | Should -Be $Max
    }
    It 'zeigt Laufzeiten unter 1 ms als "< 1 ms" statt "0 ms"' {
        Format-SsyPingMs 0 | Should -Be '< 1 ms'
        Format-SsyPingMs 0.4 | Should -Be '< 1 ms'
        Format-SsyPingMs 3 | Should -Be '3 ms'
        Format-SsyPingMs $null | Should -Be '?'
    }
    It 'erkennt "Fragmentierung nötig" (MTU)' {
        (ConvertFrom-SsyPingOutput -Lines @('Paket müsste fragmentiert werden, DF-Flag ist jedoch gesetzt.') -Count 1).FragmentNeeded | Should -BeTrue
        (ConvertFrom-SsyPingOutput -Lines @('Packet needs to be fragmented but DF set.') -Count 1).FragmentNeeded | Should -BeTrue
    }
    It 'wertet "Zielhost nicht erreichbar" als Verlust' {
        (ConvertFrom-SsyPingOutput -Lines @('Antwort von 10.0.1.254: Zielhost nicht erreichbar.') -Count 1).LossPct | Should -Be 100
    }
    It 'liest echte ping.exe-Ausgabe dieses Rechners' {
        $r = ConvertFrom-SsyPingOutput -Lines @(& ping.exe -n 2 -w 1000 127.0.0.1) -Count 2
        $r.Replies | Should -Be 2
        $r.AvgMs | Should -Not -BeNullOrEmpty
    }
}

Describe 'Konfigurationssicherung erkennen' {
    It 'findet die neueste DataCore-Sicherung am Namen und ignoriert andere Dateien' {
        $d = Join-Path $TestDrive 'backup'; New-Item -ItemType Directory $d | Out-Null
        'x' | Set-Content (Join-Path $d 'BACKUP_2026_11_30_13_56_14_NODE1-1')
        New-Item -ItemType Directory (Join-Path $d 'BACKUP_2026_10_01_08_00_00_NODE1-1') | Out-Null
        'x' | Set-Content (Join-Path $d 'notiz.txt')                       # neuer, aber keine Sicherung
        'x' | Set-Content (Join-Path $d 'BACKUP_kaputt_NODE1-1')
        $b = Get-SsyLatestBackup $d
        $b.Name | Should -Be 'BACKUP_2026_11_30_13_56_14_NODE1-1'
        $b.Time | Should -Be (Get-Date -Year 2026 -Month 11 -Day 30 -Hour 13 -Minute 56 -Second 14 -Millisecond 0)
    }
    It 'liefert nichts, wenn keine Sicherung im Ordner liegt' {
        $d = Join-Path $TestDrive 'leer'; New-Item -ItemType Directory $d | Out-Null
        'x' | Set-Content (Join-Path $d 'notiz.txt')
        Get-SsyLatestBackup $d | Should -BeNullOrEmpty
    }
}

Describe 'Netz-Hilfsfunktionen' {
    It 'Portlisten: <L> enthält <P> = <E>' -TestCases @(
        @{ L = @('3260'); P = 3260; E = $true }, @{ L = @('80,3260'); P = 3260; E = $true }, @{ L = @('3000-4000'); P = 3793; E = $true }
        @{ L = @('Any'); P = 3260; E = $true }, @{ L = @('32600', 'RPC'); P = 3260; E = $false }
    ) { Test-SsyPortInList $L $P | Should -Be $E }
    It 'Subnetze' {
        $a = Get-SsySubnet '10.20.1.11' 24
        Test-SsyInSubnet '10.20.1.200' $a | Should -BeTrue
        Test-SsyInSubnet '10.20.2.1' $a | Should -BeFalse
        Test-SsySubnetOverlap (Get-SsySubnet '10.30.1.11' 16) (Get-SsySubnet '10.30.2.11' 16) | Should -BeTrue
        Test-SsySubnetOverlap (Get-SsySubnet '10.30.1.11' 24) (Get-SsySubnet '10.30.2.11' 24) | Should -BeFalse
    }
}

Describe 'Firewall-Auswertung' {
    BeforeAll {
        $mk = { param($id, $ports, $prog, $owner, $svc) @{ Rule = [pscustomobject]@{ InstanceID = $id; Owner = $owner }
                Port = [pscustomobject]@{ InstanceID = $id; Protocol = 'TCP'; LocalPort = $ports }; App = [pscustomobject]@{ InstanceID = $id; Program = $prog; Package = $null }
                Svc = [pscustomobject]@{ InstanceID = $id; Service = $svc } } }
        $script:FwRules = @(
            (& $mk 'r1' @('3260') 'Any' $null 'Any')                        # echte Freigabe 3260
            (& $mk 'r2' @('Any') 'Any' 'S-1-5-18' 'Any')                    # App-/Benutzerregel - zählt nicht
            (& $mk 'r3' @('Any') 'C:\Windows\svchost.exe' $null 'Any')      # Programmregel - zählt nicht
            (& $mk 'r4' @('Any') 'Any' $null 'WinRM')                       # Dienstregel - zählt nicht
        )
        Mock -ModuleName SsyCore Get-NetFirewallRule { $script:FwRules | ForEach-Object { $_.Rule } }
        Mock -ModuleName SsyCore Get-NetFirewallPortFilter { $script:FwRules | ForEach-Object { $_.Port } }
        Mock -ModuleName SsyCore Get-NetFirewallApplicationFilter { $script:FwRules | ForEach-Object { $_.App } }
        Mock -ModuleName SsyCore Get-NetFirewallServiceFilter { $script:FwRules | ForEach-Object { $_.Svc } }
    }
    It 'meldet nur den Port ohne wirksame Freigabe' { (@(Get-SsyFirewallGap -Ports 3260, 3793) -join ',') | Should -Be '3793' }
    It 'zählt eine DataCore-Programmregel mit Port Any' {
        $script:FwRules += (& $mk 'r5' @('Any') 'C:\Program Files\DataCore\SANsymphony\DcsExec.exe' $null 'Any')
        (@(Get-SsyFirewallGap -Ports 3260, 3793) -join ',') | Should -Be ''
    }
}

Describe 'Rohdaten-Umwandlung' {
    It 'speichert Aufzählungswerte als Text und stellt Objekt-Texte wieder her' {
        $ip = [System.Net.IPAddress]::Parse('10.20.1.12')
        $obj = [pscustomobject]@{ State = [System.DayOfWeek]::Monday; Conn = @([pscustomobject]@{ Ip = $ip; Mode = [System.IO.FileAccess]::Read }); Size = [uint64]42 }
        $plain = & $script:Core { param($o) ConvertTo-SsyRawValue $o } $obj
        $f = Join-Path $TestDrive 'rt.clixml'; $plain | Export-Clixml $f -Depth 14; $back = Import-Clixml $f
        & $script:Core { param($o) Restore-SsyRawText $o } $back
        "$($back.State)" | Should -Be 'Monday'
        "$($back.Conn[0].Ip)" | Should -Be '10.20.1.12'
        "$($back.Conn[0].Mode)" | Should -Be 'Read'
        $back.Size | Should -Be 42
    }
}

Describe 'Bewertung' {
    It 'zählt Tool-Befunde nicht zur Punktzahl, meldet aber "unvollständig"' {
        $a = & $script:Core {
            $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
            Add-SsyCheck 'Betrieb' 'X' 'o' 'OK' 'gut'
            Add-SsyCheck 'Tool' 'Abfrage: Y' 'o' 'Info' 'gescheitert'
            Get-SsyAssessment
        }
        $a.Grade | Should -Be 'Grün'
        $a.Score | Should -Be 100
        $a.ToolGaps | Should -Be 1
        $a.Summary | Should -Match 'unvollständig'
        $a.Summary | Should -Match 'Punkte: 100 \(keine Abzüge\)'
        $a.Summary | Should -Not -Match '100 = 100'
    }
    It 'schlüsselt die Punkte auf und nennt, was das Beheben bringt (Beispiel HCI-Feldtest: 66 Punkte)' {
        $a = & $script:Core {
            $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
            Add-SsyCheck 'Monitore & Alarme' 'Port-Status' 'Port 13' 'Kritisch' 'Link down'
            foreach ($w in 'Alarmierung', 'Sicherung', 'Virenschutz') { Add-SsyCheck 'Betrieb' $w 'o' 'Warnung' 'x' 'y' }
            foreach ($i in 1..7) { Add-SsyCheck 'Betrieb' "Hinweis $i" 'o' 'Info' 'x' }
            Add-SsyCheck 'Betrieb' 'Hinweis 1' 'zweites Objekt' 'Info' 'x'
            Add-SsyCheck 'Betrieb' 'Akzeptiert' 'o' 'OK' 'x'
            $as = Get-SsyAssessment
            $script:PtChecks = $script:Checks.ToArray()
            $as
        }
        $pts = & $script:Core { $script:PtChecks }
        ($pts | Where-Object Check -eq 'Port-Status').Points | Should -Be '+20'
        ($pts | Where-Object Check -eq 'Alarmierung').Points | Should -Be '+3'
        @($pts | Where-Object Check -eq 'Hinweis 1' | ForEach-Object Points | Sort-Object -Unique) | Should -Be '0 (Obergrenze)'
        ($pts | Where-Object Check -eq 'Akzeptiert').Points | Should -Be ''
        $a.Score | Should -Be 66
        $p = $a.ScoreBreakdown | Where-Object Check -eq 'Port-Status'
        $p.Gain | Should -Be 20; $p.ScoreAfter | Should -Be 86; $p.GradeAfter | Should -Be 'Gelb'
        $w = $a.ScoreBreakdown | Where-Object Check -eq 'Alarmierung'
        $w.Gain | Should -Be 3; $w.GradeAfter | Should -Be 'Rot'
        ($a.ScoreBreakdown | Where-Object Check -eq 'Hinweis 1').Objects | Should -Be 2
        @($a.ScoreBreakdown | Where-Object { $_.Status -eq 'Info' -and $_.Gain -ne 0 }) | Should -BeNullOrEmpty -Because '7 Hinweis-Prüfungen, Abzug höchstens 5'
        $a.ScoreBreakdown[0].Check | Should -Be 'Port-Status' -Because 'größter Gewinn zuerst'
        $a.Summary | Should -Match 'Punkte: 100 - 20 \(1 Prüfung\(en\) kritisch\) - 9 \(3 Prüfung\(en\) mit Warnung\) - 5 \(7 Prüfung\(en\) mit Hinweis, höchstens 5\) = 66'
        $a.Summary | Should -Match '\+20 -> 86 Punkte, Ampel Gelb: \[Kritisch\] Port-Status'
        $a.Summary | Should -Match 'Hinweise: 7 Prüfungen, aber höchstens 5 Punkte Abzug - .*sobald höchstens 5 Prüfungen mit Hinweis übrig sind \(Hinweis'
    }
    It 'fasst Warnungen ohne Gewinn (Obergrenze erreicht) in einer Zeile zusammen statt sie einzeln aufzulisten' {
        $a = & $script:Core {
            $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
            foreach ($w in 1..20) { Add-SsyCheck 'Betrieb' "Warnung $w" 'o' 'Warnung' 'x' 'y' }
            Get-SsyAssessment
        }
        $a.Score | Should -Be 55
        $a.Summary | Should -Not -Match 'Obergrenze für'
        @($a.Summary -split "`r?`n" | Where-Object { $_ -match '^\s+(\+\d+ ->|Warnungen:)' }).Count | Should -Be 1 -Because 'nur die Sammelzeile, keine Einzelzeilen'
        $a.Summary | Should -Match 'Warnungen: 20 Prüfungen, aber höchstens 45 Punkte Abzug - .*sobald höchstens 15 Prüfungen mit Warnung übrig sind'
    }
    It 'zeigt den Gewinn einzelner Hinweise unterhalb der Obergrenze' {
        $a = & $script:Core {
            $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
            foreach ($i in 1..3) { Add-SsyCheck 'Betrieb' "Hinweis $i" 'o' 'Info' 'x' }
            Get-SsyAssessment
        }
        $a.Score | Should -Be 97
        @($a.ScoreBreakdown | Where-Object Gain -eq 1).Count | Should -Be 3
        $a.Summary | Should -Match '\+1 -> 98 Punkte, Ampel Grün: \[Info\] Hinweis 1'
    }
    It 'nennt bei mehreren Objekten einer Prüfung, dass alle behoben sein müssen' {
        $pts = & $script:Core {
            $script:Checks = New-Object System.Collections.Generic.List[object]; $script:PerfNarrative = ''
            Add-SsyCheck 'Pools & Disks' 'Disks im Pool' 'Pool1' 'Info' 'x'; Add-SsyCheck 'Pools & Disks' 'Disks im Pool' 'Pool2' 'Info' 'x'
            $null = Get-SsyAssessment; $script:Checks.ToArray()
        }
        @($pts | ForEach-Object Points | Sort-Object -Unique) | Should -Be '+1 (alle 2 Objekte)'
    }
}

Describe 'Vollständiger Lauf gegen nachgebildetes DataCore' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $script:Res = & $script:Core { Invoke-SsyDiagnosis -Seconds 1 -ToolVersion 'test' }
        $script:Find = { param($cat, $check, $obj) $script:Res.Checks | Where-Object { $_.Category -eq $cat -and $_.Check -eq $check -and ($null -eq $obj -or $_.Object -eq $obj) } }
    }
    It 'liefert ein Ergebnis mit Bewertung' { $script:Res.Assessment.Grade | Should -Be 'Rot' }
    It 'hat keine gescheiterten DataCore-Abfragen und keine Datenmodell-Lücken' {
        @($script:Res.Checks | Where-Object { $_.Category -eq 'Tool' -and $_.Check -match '^Abfrage|Datenmodell|Leistungszähler' }) | Should -BeNullOrEmpty
    }
    It 'erkennt Write-Through auf SDS-B als kritisch' { (& $script:Find 'Server & Cache' 'Schreib-Cache-Modus' 'SDS-B').Status | Should -Be 'Kritisch' }
    It 'bewertet SDS-A (Write-Back) als OK' { (& $script:Find 'Server & Cache' 'Schreib-Cache-Modus' 'SDS-A').Status | Should -Be 'OK' }
    It 'meldet den knappen Pool mit DataCore-Monitor' {
        $c = & $script:Find 'Pools & Disks' 'Freie Kapazität' 'Pool1 on SDS-B'
        $c.Status | Should -Be 'Warnung'
        $c.Result | Should -Match 'DataCore-Monitor'
    }
    It 'meldet den Pool-Monitor nicht doppelt' { @(& $script:Find 'Monitore & Alarme' 'Available space' $null) | Should -BeNullOrEmpty }
    It 'stuft den ungenutzten iSCSI-Initiator als Hinweis ein' { (& $script:Find 'Monitore & Alarme' 'Connection State' $null).Status | Should -Be 'Info' }
    It 'erkennt den fehlenden Pfad von VD-2' {
        (& $script:Find 'Host-Pfade' 'Aktive Pfade je vDisk' 'esx01 / VD-2').Status | Should -Be 'Warnung'
        (& $script:Find 'Verfügbarkeit' 'Host erreicht beide Spiegelseiten' 'esx01 / VD-2').Status | Should -Be 'Warnung'
        (& $script:Find 'Host-Pfade' 'Aktive Pfade je vDisk' 'esx01 / VD-1').Status | Should -Be 'OK'
    }
    It 'meldet "ein Pfad je Server" einmal je Host' { @(& $script:Find 'Host-Pfade' 'Pfade je Server' $null).Count | Should -Be 1 }
    It 'erkennt den fehlenden Sicherungsordner' { (& $script:Find 'Betrieb' 'Konfigurationssicherung' 'SDS-B').Status | Should -Be 'Warnung' }
    It 'warnt bei nur einem Spiegelpfad zwischen den Servern' {
        $c = & $script:Find 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' 'SDS-A <-> SDS-B'
        $c.Status | Should -Be 'Warnung'
        $c.Result | Should -Match 'MR1 on SDS-A to MR1 on SDS-B'
    }
    It 'prüft die Zeitquelle des Servers' { @(& $script:Find 'Windows' 'Zeitquelle' $null).Count | Should -Be 1 }
    It 'misst Leistung (100 IOPS, 0,3 ms)' {
        $s = $script:Res.Measurements | Where-Object { $_.Kind -eq 'Server' -and $_.Name -eq 'SDS-A' }
        $s.FeIOPS | Should -Be 100
        $s.FeLatMs | Should -Be 0.3
    }
    It 'berechnet die Warteschlange nach IOPS x Latenz und ignoriert den Rohzähler' {
        $d = $script:Res.Measurements | Where-Object Kind -eq 'PhysicalDisk' | Select-Object -First 1
        $d.QueueLen | Should -BeLessThan 1
        $d.QueueCounterRaw | Should -Be 9000
        @(& $script:Find 'Leistung' 'Disk-Warteschlange' $null) | Should -BeNullOrEmpty
    }
}

Describe 'Hyperkonvergent (HCI): Server als eigene Hosts' {
    BeforeAll {
        Initialize-SsyFakeDataCore -Hci
        $script:HRes = & $script:Core { Invoke-SsyDiagnosis -Seconds 1 -ToolVersion 'test' }
        $script:HFind = { param($cat, $check, $obj) $script:HRes.Checks | Where-Object { $_.Category -eq $cat -and $_.Check -eq $check -and ($null -eq $obj -or $_.Object -eq $obj) } }
    }
    It 'erkennt die Server als Hosts statt "Keine Hosts registriert"' {
        $c = & $script:HFind 'Host-Pfade' 'Hosts' $null
        $c.Status | Should -Be 'OK'
        $c.Result | Should -Match '\(hyperkonvergent\): SDS-A, SDS-B'
    }
    # "2 von 2": je Server-Initiator ein Frontend-Pfad zu jedem Server; die Spiegel-LUN (Typ Mirror) darf nicht als 3. Pfad zählen
    It 'bewertet die Pfade je Server und vDisk (Port-Verbindungen in beiden Schreibrichtungen)' {
        foreach ($o in 'SDS-A (als Host) / VD-1', 'SDS-A (als Host) / VD-2', 'SDS-B (als Host) / VD-1') {
            $c = & $script:HFind 'Host-Pfade' 'Aktive Pfade je vDisk' $o
            $c.Status | Should -Be 'OK' -Because $o
            $c.Result | Should -Be '2 von 2 Pfaden aktiv'
        }
        @(& $script:HFind 'Verfügbarkeit' 'Host erreicht beide Spiegelseiten' $null) | Should -BeNullOrEmpty
    }
    It 'zählt Frontend-Verbindungen zwischen den Servern nicht als Spiegelpfade' {
        $c = & $script:HFind 'Spiegelstrecke' 'Spiegelpfade zwischen Servern' 'SDS-A <-> SDS-B'
        $c.Status | Should -Be 'Warnung'
        $c.Result | Should -Match 'Nur ein Spiegelpfad verbunden: MR1 on SDS-A to MR1 on SDS-B'
    }
    It 'stuft "Link down" an einem Port ohne Rolle als Hinweis ein' {
        $c = & $script:HFind 'Monitore & Alarme' 'Port-Status' 'State of Server iSCSI Port Server iSCSI Port 13 on SDS-B'
        $c.Status | Should -Be 'Info'
        $c.Result | Should -Match 'Port ohne Rolle'
        @($script:HRes.Checks | Where-Object { $_.Status -eq 'Kritisch' -and $_.Category -eq 'Monitore & Alarme' }) | Should -BeNullOrEmpty
    }
}

Describe 'Monitor an einem genutzten Port' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $global:SsyFake.Monitors += New-SsyFake @{ Caption = 'State'; ExtendedCaption = 'State of Server FC Port MR1 on SDS-B'; State = 'Critical'; MessageText = 'Link down'; TimeStamp = (Get-Date).AddHours(-2) }
        $script:URes = & $script:Core { Invoke-SsyDiagnosis -Seconds 1 -ToolVersion 'test' }
    }
    It 'bleibt kritisch und nennt die Rolle des Ports' {
        $c = $script:URes.Checks | Where-Object { $_.Check -eq 'Port-Status' -and $_.Object -match 'MR1 on SDS-B' }
        $c.Status | Should -Be 'Kritisch'
        $c.Recommendation | Should -Match 'als Mirror genutzt'
    }
}

Describe 'Leistung: Spitzenwerte aus Teilintervallen' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $global:SsyFake.Spike = $true
        $cfg = Join-Path $TestDrive 'sample.config.json'
        @{ Schwellwerte = @{ SampleSec = 1 } } | ConvertTo-Json | Set-Content -Path $cfg -Encoding UTF8
        $script:PerfRes = & $script:Core { param($p) Invoke-SsyDiagnosis -Seconds 3 -ToolVersion 'test' -ConfigPath $p } $cfg
        $script:SrvA = $script:PerfRes.Measurements | Where-Object { $_.Kind -eq 'Server' -and $_.Name -eq 'SDS-A' }
    }
    It 'misst in 3 Teilintervallen' { $script:SrvA.Intervals | Should -Be 3 }
    It 'hält den Mittelwert unter der Warnschwelle' { $script:SrvA.FeLatMs | Should -BeLessThan 10 }
    It 'erfasst die Spitze im schlechtesten Intervall' { $script:SrvA.FeLatMsMax | Should -BeGreaterThan 20 }
    It 'warnt vor Latenzspitzen, obwohl das Mittel unauffällig ist' {
        ($script:PerfRes.Checks | Where-Object { $_.Check -eq 'Antwortzeit für Hosts' -and $_.Object -eq 'SDS-A' }).Status | Should -Be 'OK'
        ($script:PerfRes.Checks | Where-Object { $_.Check -eq 'Latenzspitzen für Hosts' -and $_.Object -eq 'SDS-A' }).Status | Should -Be 'Warnung'
    }
    It 'nennt die vDisks mit der meisten Last' { $script:PerfRes.Assessment.Summary | Should -Match 'Meiste Last \(vDisks\): VD-' }
    It 'zeigt Spitzenwerte in den Messwerten' { $script:PerfRes.MeasurementText | Should -Match 'FeLatMsMax' }
}

Describe 'Konfigurationsdatei und Ausnahmeliste' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $cfg = Join-Path $TestDrive 'test.config.json'
        @{
            Schwellwerte = @{ PoolFreeWarnPct = 50; GibtEsNicht = 1 }
            Ausnahmen    = @(
                @{ Pruefung = 'Konfigurationssicherung'; Objekt = 'SDS-B'; Grund = 'Sicherung läuft extern' }
                @{ Pruefung = 'Connection State'; Grund = 'Initiator wird nicht gebraucht' }
                @{ Pruefung = 'Schreib-Cache-Modus'; Grund = 'abgelaufene Ausnahme'; Bis = '2020-01-01' }
                @{ Pruefung = 'Ohne Grund' }
            )
        } | ConvertTo-Json -Depth 4 | Set-Content -Path $cfg -Encoding UTF8
        $script:CfgRes = & $script:Core { param($p) Invoke-SsyDiagnosis -SkipPerformance -ToolVersion 'test' -ConfigPath $p } $cfg
        $script:F = { param($cat, $check, $obj) $script:CfgRes.Checks | Where-Object { $_.Category -eq $cat -and $_.Check -eq $check -and ($null -eq $obj -or $_.Object -eq $obj) } }
    }
    It 'wendet geänderte Schwellwerte an (41 % frei < 50 % = Warnung)' { (& $script:F 'Pools & Disks' 'Freie Kapazität' 'Pool1 on SDS-A').Status | Should -Be 'Warnung' }
    It 'meldet unbekannte Schwellwerte' { (& $script:F 'Tool' 'Konfigurationsdatei' $null).Result | Should -Match 'GibtEsNicht' }
    It 'akzeptiert einen Befund per Ausnahme' {
        $c = & $script:F 'Betrieb' 'Konfigurationssicherung' 'SDS-B'
        $c.Status | Should -Be 'OK'
        $c.Accepted | Should -Match 'Warnung'
        $c.Result | Should -Match 'Sicherung läuft extern'
    }
    It 'lässt abgelaufene Ausnahmen nicht greifen und meldet sie' {
        (& $script:F 'Server & Cache' 'Schreib-Cache-Modus' 'SDS-B').Status | Should -Be 'Kritisch'
        @(& $script:F 'Betrieb' 'Ausnahme abgelaufen' $null).Count | Should -Be 1
    }
    It 'zählt akzeptierte Monitor-Befunde in der Monitor-Übersicht als akzeptiert' {
        (& $script:F 'Monitore & Alarme' 'DataCore-Monitore' $null).Result | Should -Match '1 auffällig \(akzeptiert\)'
    }
    It 'meldet unvollständige Ausnahmen' { (& $script:F 'Tool' 'Ausnahmeliste' $null).Result | Should -Match '1 Ausnahme' }
    It 'nennt akzeptierte Befunde in der Zusammenfassung' { $script:CfgRes.Assessment.Summary | Should -Match 'akzeptiert' }
    It 'setzt die Schwellwerte beim nächsten Lauf ohne Konfiguration zurück' {
        $r = & $script:Core { Invoke-SsyDiagnosis -SkipPerformance -ToolVersion 'test' }
        ($r.Checks | Where-Object { $_.Check -eq 'Freie Kapazität' -and $_.Object -eq 'Pool1 on SDS-A' }).Status | Should -Be 'OK'
    }
    It 'Beispiel-Konfiguration im Repository ist gültig' {
        $ex = Join-Path $script:Root 'src\SsyDiagnose.config.example.json'
        $r = & $script:Core { param($p) $script:Checks = New-Object System.Collections.Generic.List[object]; Import-SsyConfig $p; @{ T = $script:T; E = @($script:Exceptions); C = @($script:Checks.ToArray()) } } $ex
        $r.C | Should -BeNullOrEmpty
        $r.E.Count | Should -Be 2
        $r.T.PoolFreeWarnPct | Should -Be 25
    }
}

Describe 'Befund akzeptieren (Oberfläche: Kontextmenü)' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $script:AccCfg = Join-Path $TestDrive 'akzeptieren.json'
        # vorhandene Datei mit Schwellwert: muss beim Hinzufügen erhalten bleiben
        @{ Schwellwerte = @{ PoolFreeWarnPct = 20 } } | ConvertTo-Json | Set-Content -Path $script:AccCfg -Encoding UTF8
        $script:AccRes = & $script:Core { Invoke-SsyDiagnosis -SkipPerformance -ToolVersion 'test' }
        $script:Find2 = { param($check, $obj) $script:AccRes.Checks | Where-Object { $_.Check -eq $check -and ($null -eq $obj -or $_.Object -eq $obj) } }
    }
    It 'verlangt einen Grund' {
        { & $script:Core { param($p) Add-SsyConfigException -Path $p -Check 'X' -Reason '  ' } $script:AccCfg } | Should -Throw '*Grund*'
    }
    It 'schreibt die Ausnahme und lässt den Rest der Datei stehen' {
        & $script:Core { param($p) Add-SsyConfigException -Path $p -Check 'Konfigurationssicherung' -Category 'Betrieb' -Object 'SDS-B' -Reason 'Sicherung extern' -Until (Get-Date).AddDays(30) } $script:AccCfg
        $j = Get-Content $script:AccCfg -Raw -Encoding UTF8 | ConvertFrom-Json
        $j.Schwellwerte.PoolFreeWarnPct | Should -Be 20
        @($j.Ausnahmen).Count | Should -Be 1
        @($j.Ausnahmen)[0].Objekt | Should -Be 'SDS-B'
        @($j.Ausnahmen)[0].Bis | Should -Match '^\d{4}-\d{2}-\d{2}$'
    }
    It 'maskiert Platzhalterzeichen im Namen' {
        & $script:Core { param($p) Add-SsyConfigException -Path $p -Check 'Test [A]' -Object 'Port*1' -Reason 'r' } $script:AccCfg
        $e = @((Get-Content $script:AccCfg -Raw -Encoding UTF8 | ConvertFrom-Json).Ausnahmen)[1]
        'Test [A]' -like $e.Pruefung | Should -BeTrue
        'Test A' -like $e.Pruefung | Should -BeFalse
        'Port21' -like $e.Objekt | Should -BeFalse
    }
    It 'wendet die Ausnahme sofort auf das vorhandene Ergebnis an' {
        (& $script:Find2 'Konfigurationssicherung' 'SDS-B').Status | Should -Be 'Warnung'
        $r = & $script:Core { param($res, $p) Update-SsyResultExceptions $res $p } $script:AccRes $script:AccCfg
        $c = $r.Checks | Where-Object { $_.Check -eq 'Konfigurationssicherung' -and $_.Object -eq 'SDS-B' }
        $c.Status | Should -Be 'OK'
        $c.Result | Should -Match 'Sicherung extern'
        $r.Assessment.Summary | Should -Match 'akzeptiert'
    }
    It 'verdoppelt Konfigurationshinweise beim erneuten Anwenden nicht' {
        & $script:Core { param($p) Add-SsyConfigException -Path $p -Check 'Witness (Split-Brain-Schutz)' -Reason 'nicht gewünscht' } $script:AccCfg
        $r = & $script:Core { param($res, $p) Update-SsyResultExceptions $res $p } $script:AccRes $script:AccCfg
        $r = & $script:Core { param($res, $p) Update-SsyResultExceptions $res $p } $r $script:AccCfg
        @($r.Checks | Where-Object { $_.Check -eq 'Konfigurationssicherung' -and $_.Object -eq 'SDS-B' }).Count | Should -Be 1
        ($r.Checks | Where-Object Check -eq 'Witness (Split-Brain-Schutz)').Status | Should -Be 'OK'
    }
    It 'überschreibt eine unlesbare Konfigurationsdatei nicht' {
        $bad = Join-Path $TestDrive 'kaputt.json'; 'kein { json' | Set-Content $bad
        { & $script:Core { param($p) Add-SsyConfigException -Path $p -Check 'X' -Reason 'r' } $bad } | Should -Throw
        Get-Content $bad -Raw | Should -Match 'kein \{ json'
    }
}

Describe 'Rohdaten: Aufzeichnen und offline auswerten' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $script:RawZip = Join-Path $TestDrive 'rohdaten.zip'
        $global:SsyFake.Spike = $true   # mit mehreren Teilintervallen, damit auch deren Wiedergabe geprüft wird
        $script:RawCfg = Join-Path $TestDrive 'raw.config.json'
        @{ Schwellwerte = @{ SampleSec = 1 } } | ConvertTo-Json | Set-Content -Path $script:RawCfg -Encoding UTF8
        $script:Live = & $script:Core { param($p, $c) $script:RawCmdTypes = 'Function'; try { Invoke-SsyDiagnosis -Seconds 3 -ToolVersion 'test' -ExportRaw $p -ConfigPath $c } finally { $script:RawCmdTypes = 'Cmdlet' } } $script:RawZip $script:RawCfg
        Remove-SsyFakeDataCore   # offline darf nichts mehr von den Nachbildungen benutzt werden
        $script:Off = & $script:Core { param($p, $c) Invoke-SsyDiagnosis -ToolVersion 'test' -ImportRaw $p -ConfigPath $c } $script:RawZip $script:RawCfg
        $script:Key = { param($c) "$($c.Category)|$($c.Check)|$($c.Object)|$($c.Status)|$($c.Result)" }
    }
    It 'schreibt eine Rohdaten-ZIP' { Test-Path $script:RawZip | Should -BeTrue }
    It 'kennzeichnet die Offline-Auswertung' {
        $script:Off.Time | Should -Match 'offline'
        @($script:Off.Checks | Where-Object Check -eq 'Offline-Analyse').Count | Should -Be 1
    }
    It 'liefert offline dieselben DataCore-Befunde wie live' {
        $sel = { param($r) @($r.Checks | Where-Object { $script:LocalCategories -notcontains $_.Category -and $_.Check -ne 'Uhrzeit synchron' } | ForEach-Object { & $script:Key $_ } | Sort-Object) }
        $l = & $sel $script:Live; $o = & $sel $script:Off
        $l.Count | Should -BeGreaterThan 10
        Compare-Object $l $o | Should -BeNullOrEmpty
    }
    It 'liefert offline dieselben Messwerte' {
        $j = { param($r) @($r.Measurements | Sort-Object Kind, Name | ForEach-Object { $_ | ConvertTo-Json -Compress }) }
        Compare-Object (& $j $script:Live) (& $j $script:Off) | Should -BeNullOrEmpty
    }
    It 'räumt die Stellvertreter-Funktionen nach Aufzeichnung und Wiedergabe auf' {
        & $script:Core { @(Get-ChildItem function: | Where-Object { $_.Name -like '*-Dcs*' -and $_.ScriptBlock.ToString() -match 'Get-SsyRawReplay|RawCmds' }) } | Should -BeNullOrEmpty
    }
    It 'übernimmt die aufgezeichnete Messdauer' { $script:Off.Seconds | Should -Be $script:Live.Seconds }
    It 'lehnt Rohdaten im alten Format ab' {
        $f = Join-Path $TestDrive 'alt'; New-Item -ItemType Directory $f | Out-Null
        [pscustomobject]@{ Meta = [pscustomobject]@{ Format = 1; ToolVersion = 'alt'; CaptureTime = (Get-Date).ToString('o'); Commands = @() }; Entries = @() } | Export-Clixml (Join-Path $f 'rohdaten.clixml')
        Compress-Archive -Path (Join-Path $f 'rohdaten.clixml') -DestinationPath (Join-Path $TestDrive 'alt.zip')
        { & $script:Core { param($p) Import-SsyRawData $p } (Join-Path $TestDrive 'alt.zip') } | Should -Throw '*Vorabversion*'
    }
    It 'wertet die Rohdaten auch über die Kommandozeile aus (Exit-Code nach Ampel)' {
        $json = Join-Path $TestDrive 'offline.json'
        $r = Invoke-SsyTool @('-ImportRaw', $script:RawZip, '-JsonPath', $json)
        $r.ExitCode | Should -Be 2 -Because $r.Output
        (Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json).Assessment.Grade | Should -Be 'Rot'
    }
}

Describe 'Gruppenbericht aus mehreren Server-Berichten' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        $a = & $script:Core { Invoke-SsyDiagnosis -SkipPerformance -ToolVersion 'test' }
        $b = & $script:Core { Invoke-SsyDiagnosis -SkipPerformance -ToolVersion 'test' }
        $b.Server = 'ANDERER-SERVER'   # zweiter Bericht "von einem anderen Server" derselben Gruppe
        $script:JA = Join-Path $TestDrive 'a.json'; $script:JB = Join-Path $TestDrive 'b.json'
        $utf8 = New-Object Text.UTF8Encoding $true
        [IO.File]::WriteAllText($script:JA, (& $script:Core { param($r) ConvertTo-SsyJson $r } $a), $utf8)
        [IO.File]::WriteAllText($script:JB, (& $script:Core { param($r) ConvertTo-SsyJson $r } $b), $utf8)
        $script:MJ = Join-Path $TestDrive 'gruppe.json'; $script:MH = Join-Path $TestDrive 'gruppe.html'
        $script:MR = Invoke-SsyTool @('-MergeReports', "$($script:JA),$($script:JB)", '-JsonPath', $script:MJ, '-ReportPath', $script:MH)
        $script:M = Get-Content $script:MJ -Raw -Encoding UTF8 | ConvertFrom-Json
        $script:A = $a
    }
    It 'endet mit Exit-Code nach Ampel' { $script:MR.ExitCode | Should -Be 2 -Because $script:MR.Output }
    It 'führt gruppenweite Befunde nicht doppelt' {
        @($script:M.Checks | Where-Object { $_.Check -eq 'Schreib-Cache-Modus' -and $_.Object -eq 'SDS-B' }).Count | Should -Be 1
    }
    It 'führt serverlokale Befunde je Server mit Servernamen' {
        @($script:M.Checks | Where-Object { $_.Category -eq 'Windows' -and $_.Check -eq 'Zeitquelle' }).Count | Should -Be 2
        @($script:M.Checks | Where-Object { $_.Category -eq 'Windows' -and $_.Object -like 'ANDERER-SERVER*' }).Count | Should -BeGreaterThan 0
    }
    It 'nennt beide Server' { $script:M.Server | Should -Match 'ANDERER-SERVER' }
    It 'schreibt einen HTML-Gruppenbericht' { Get-Content $script:MH -Raw -Encoding UTF8 | Should -Match 'Gruppenbericht aus 2 Server-Berichten' }
}

Describe 'Englische Ausgabe' {
    BeforeAll {
        Initialize-SsyFakeDataCore
        # Deutsche Reste: Umlaute oder typische deutsche Wörter in Texten, die der Anwender liest
        $script:German = '[äöüÄÖÜß]|\b(nicht|und|oder|keine?|prüfen|Prüfung|Bereich|Fehler|mit|für|bei|von|Objekt|Empfehlung)\b'
        $cfg = Join-Path $TestDrive 'en.config.json'
        @{ Thresholds = @{ PoolFreeWarnPct = 50 }; Exceptions = @(@{ Check = 'Configuration backup'; Object = 'SDS-B'; Reason = 'external backup' }) } | ConvertTo-Json -Depth 4 | Set-Content -Path $cfg -Encoding UTF8
        $script:EnRes = & $script:Core { param($p) $script:Lang = 'en'; try { Invoke-SsyDiagnosis -Seconds 1 -ToolVersion 'test' -ConfigPath $p } finally { $script:Lang = 'de' } } $cfg
        $script:EnLabels = & $script:Core { param($r) $script:Lang = 'en'; try { @($r.Checks | ForEach-Object { Get-SsyLabel $_.Check; Get-SsyLabel $_.Category; Get-SsyLabel $_.Status }) + @($r.Assessment.Categories | ForEach-Object { Get-SsyLabel $_.Category }) | Sort-Object -Unique } finally { $script:Lang = 'de' } } $script:EnRes
    }
    It 'behält die internen Schlüssel (Status, Ampel, Bereiche)' {
        $script:EnRes.Assessment.Grade | Should -Be 'Rot'
        @($script:EnRes.Checks | Where-Object Status -eq 'Kritisch').Count | Should -BeGreaterThan 0
    }
    It 'hat für jede Prüfung, jeden Bereich und Status einen englischen Anzeigenamen' {
        @($script:EnLabels | Where-Object { $_ -match $script:German }) | Should -BeNullOrEmpty
    }
    It 'liefert Ergebnis- und Empfehlungstexte ohne deutsche Reste' {
        @($script:EnRes.Checks | Where-Object { "$($_.Result) $($_.Recommendation)" -match $script:German } | ForEach-Object { "$($_.Check): $($_.Result) / $($_.Recommendation)" }) | Should -BeNullOrEmpty
    }
    It 'liefert Zusammenfassung, Messwerte und Bestand ohne deutsche Reste' {
        $script:EnRes.Assessment.Summary | Should -Match 'Overall rating: Red'
        @(($script:EnRes.Assessment.Summary, $script:EnRes.MeasurementText, $script:EnRes.InventoryText) -split "`r?`n" | Where-Object { $_ -match $script:German }) | Should -BeNullOrEmpty
    }
    It 'versteht englische Konfigurationsschlüssel und Prüfungsnamen in Ausnahmen' {
        $c = $script:EnRes.Checks | Where-Object { $_.Check -eq 'Konfigurationssicherung' -and $_.Object -eq 'SDS-B' }
        $c.Status | Should -Be 'OK'
        $c.Result | Should -Match 'accepted.*external backup'
        ($script:EnRes.Checks | Where-Object { $_.Check -eq 'Freie Kapazität' -and $_.Object -eq 'Pool1 on SDS-A' }).Status | Should -Be 'Warnung'
    }
    It 'Demo-Bericht auf Englisch (Kommandozeile)' {
        $json = Join-Path $TestDrive 'demo-en.json'; $html = Join-Path $TestDrive 'demo-en.html'
        $r = Invoke-SsyTool @('-Demo', '-NoGui', '-Language', 'en', '-JsonPath', $json, '-ReportPath', $html)
        $r.Output | Should -Match 'Overall rating'
        $r.Output | Should -Not -Match 'Gesamtbewertung'
        $h = Get-Content $html -Raw -Encoding UTF8
        $h | Should -Match '<html lang="en">'
        $h | Should -Match '<th title="Points gained[^"]*">Points</th>'
        $h | Should -Match "<td>Warning</td><td>0 \(cap\)</td>"
        # Attribute (data-st, data-cat, value) tragen absichtlich die internen deutschen Schlüssel
        $visible = $h -replace "(data-st|data-cat|value)='[^']*'", ''
        @($visible -split "`n" | Where-Object { $_ -match $script:German }) | Should -BeNullOrEmpty
        (Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json).Assessment.Grade | Should -Be 'Rot'
    }
    It 'baut die Oberfläche auf Englisch auf' {
        $r = Invoke-SsyTool @('-BuildFormOnly', '-Language', 'en')
        $r.Output | Should -Match "Window built: .*dialog 'Accept finding' with 10 elements" -Because $r.Output
    }
}

Describe 'Server-Eye-Überwachung' {
    BeforeAll {
        $script:Sensor = Join-Path $script:Root 'src\SsyServerEye.ps1'
        function Invoke-SsySensor([string]$Dir, [int]$MaxAgeHours = 10) {
            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:Sensor -Dir $Dir -MaxAgeHours $MaxAgeHours -Language de 2>&1 | Out-String
            [pscustomobject]@{ Output = $out.Trim(); First = (($out.Trim() -split "`r?`n")[0]); ExitCode = $LASTEXITCODE }
        }
        function Save-SsyStatus($Status, [string]$Dir) {
            New-Item -ItemType Directory -Path $Dir -Force | Out-Null
            Remove-TypeData -TypeName System.Array -ErrorAction SilentlyContinue
            [IO.File]::WriteAllText((Join-Path $Dir 'status.json'), ($Status | ConvertTo-Json -Depth 3), (New-Object Text.UTF8Encoding $true))
        }
        $script:DemoStatus = & $script:Core { $r = New-SsyDemoResult -ToolVersion 'test'; New-SsyMonitorStatus -Result $r -HtmlPath 'C:\x\bericht.html' -ToolVersion 'test' }
    }
    It 'Sensor-Skript hat keine Syntaxfehler und ist UTF-8 mit BOM' {
        $errs = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($script:Sensor, [ref]$null, [ref]$errs)
        $errs | Should -BeNullOrEmpty
        ([IO.File]::ReadAllBytes($script:Sensor)[0..2] -join ',') | Should -Be '239,187,191'
        (Get-Content $script:Sensor -Raw -Encoding UTF8) | Should -Not -Match '[\u201C\u201D\u201E\u2018\u2019\u201A]'
    }
    It 'Status aus einem roten Ergebnis: Exit-Code 2, Wichtigstes in der ersten Zeile' {
        $script:DemoStatus.ExitCode | Should -Be 2
        $script:DemoStatus.Message[0] | Should -Match '^SANsymphony DEMO-GROUP: Rot \d+/100 - 1 kritisch, \d+ Warnung'
        $script:DemoStatus.Message[1] | Should -Match '^\[Kritisch\] S\.M\.A\.R\.T\.'
        ($script:DemoStatus.Message -join "`n") | Should -Match '\.\.\. und \d+ weitere'
        $script:DemoStatus.Message[-1] | Should -Be 'Bericht: C:\x\bericht.html'
    }
    It 'Status: Grün, aber unvollständig ergibt Exit-Code 3; kein Ergebnis ebenfalls 3' {
        $s = & $script:Core { $r = [pscustomobject]@{ Group = 'G'; Checks = @(); Assessment = [pscustomobject]@{ Grade = 'Grün'; Score = 100; Critical = 0; Warnings = 0; Complete = $false; ToolGaps = 2 } }; New-SsyMonitorStatus -Result $r }
        $s.ExitCode | Should -Be 3
        $s.Message[0] | Should -Match 'Grün 100/100.*UNVOLLSTÄNDIG: 2'
        $n = & $script:Core { New-SsyMonitorStatus -Result $null -ErrorText 'DataCore-Cmdlets fehlen' }
        $n.ExitCode | Should -Be 3
        $n.Message[0] | Should -Be 'SANsymphony Diagnose nicht möglich: DataCore-Cmdlets fehlen'
    }
    It 'Status auf Englisch' {
        $s = & $script:Core { $script:Lang = 'en'; try { New-SsyMonitorStatus -Result (New-SsyDemoResult) } finally { $script:Lang = 'de' } }
        $s.Message[0] | Should -Match '^SANsymphony DEMO-GROUP: Red \d+/100 - 1 critical'
        $s.Language | Should -Be 'en'
    }
    It 'Sensor gibt Meldung und Exit-Code der Statusdatei weiter' {
        $d = Join-Path $TestDrive 'se-ok'; Save-SsyStatus $script:DemoStatus $d
        $r = Invoke-SsySensor $d
        $r.ExitCode | Should -Be 2 -Because $r.Output
        $r.First | Should -Match '^SANsymphony DEMO-GROUP: Rot'
        $r.Output | Should -Match 'Stand: .*Tool test'
    }
    It 'Sensor meldet veraltetes Ergebnis mit Exit-Code 4' {
        $d = Join-Path $TestDrive 'se-alt'; $s = $script:DemoStatus.PSObject.Copy(); $s.Time = (Get-Date).AddHours(-12).ToString('o'); Save-SsyStatus $s $d
        $r = Invoke-SsySensor $d
        $r.ExitCode | Should -Be 4 -Because $r.Output
        $r.First | Should -Match 'letztes Ergebnis ist 12 h alt'
        $r.Output | Should -Match 'Letzter Stand: SANsymphony DEMO-GROUP'
    }
    It 'Sensor ohne Statusdatei: Exit-Code 4' {
        $r = Invoke-SsySensor (Join-Path $TestDrive 'gibtsnicht')
        $r.ExitCode | Should -Be 4
        $r.First | Should -Match 'kein Ergebnis'
    }
    It 'Sensor bei kaputter Statusdatei: Exit-Code 5' {
        $d = Join-Path $TestDrive 'se-kaputt'; New-Item -ItemType Directory -Path $d -Force | Out-Null; Set-Content -Path (Join-Path $d 'status.json') -Value '{ kaputt'
        $r = Invoke-SsySensor $d
        $r.ExitCode | Should -Be 5
        $r.First | Should -Match 'Sensorfehler'
    }
    It 'Monitor-Lauf ohne SANsymphony schreibt Status mit Exit-Code 3' {
        $d = Join-Path $TestDrive 'mon'
        $r = Invoke-SsyTool @('-Monitor', '-MonitoringDir', $d, '-SkipPerformance')
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $st = Get-Content (Join-Path $d 'status.json') -Raw -Encoding UTF8 | ConvertFrom-Json
        $st.ExitCode | Should -Be 3
        "$($st.Message)" | Should -Match 'Diagnose nicht möglich'
        (Invoke-SsySensor $d).ExitCode | Should -Be 3
    }
    It 'richtet die geplante Aufgabe ein und entfernt sie wieder' {
        $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $isAdmin) { Set-ItResult -Skipped -Because 'braucht Administratorrechte'; return }
        $d = Join-Path $TestDrive 'mon-install'
        try {
            $r = Invoke-SsyTool @('-InstallMonitoring', '-MonitoringDir', $d, '-IntervalHours', '6')
            $r.ExitCode | Should -Be 0 -Because $r.Output
            $r.Output | Should -Match 'alle 6 h als SYSTEM'
            $t = Get-ScheduledTask -TaskName 'SsyDiagnose Monitoring'
            $t.Actions[0].Arguments | Should -Match '-Monitor -MonitoringDir'
            $t.Actions[0].Arguments | Should -Match ([regex]::Escape((Join-Path $d 'SsyDiagnose.ps1')))
            $t.Triggers[0].Repetition.Interval | Should -Be 'PT6H'
            $t.Principal.UserId | Should -Match 'SYSTEM'
            Test-Path (Join-Path $d 'SsyDiagnose.ps1') | Should -BeTrue
            Test-Path (Join-Path $d 'SsyServerEye.ps1') | Should -BeTrue
        } finally {
            $u = Invoke-SsyTool @('-UninstallMonitoring', '-MonitoringDir', $d)
        }
        $u.ExitCode | Should -Be 0 -Because $u.Output
        Get-ScheduledTask -TaskName 'SsyDiagnose Monitoring' -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
}

Describe 'Kommandozeile' {
    It 'Demo-Modus ohne Oberfläche schreibt einen JSON-Bericht' {
        $json = Join-Path $TestDrive 'demo.json'; $html = Join-Path $TestDrive 'demo.html'
        $r = Invoke-SsyTool @('-Demo', '-NoGui', '-JsonPath', $json, '-ReportPath', $html)
        $r.Output | Should -Match 'Gesamtbewertung'
        (Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json).Assessment.Grade | Should -Not -BeNullOrEmpty
        $h = Get-Content $html -Raw -Encoding UTF8
        $h | Should -Match "id='flt'"
        $h | Should -Match 'data-st=.Warnung.'
        $h | Should -Match '<script>function f\(\)'
        $h | Should -Match '<th title="Punkte, die das Beheben[^"]*">Punkte</th>'
        $h | Should -Match "<td>Kritisch</td><td>\+20</td>"
        $h | Should -Match "<td>Warnung</td><td>0 \(Obergrenze\)</td>" -Because 'Demo hat 20 Warnungs-Pruefungen, Abzug hoechstens 45'
        $h | Should -Not -Match 'Obergrenze f'
        $h | Should -Match 'addEventListener\("pageshow",f\)' -Because 'vom Browser wiederhergestellte Filterauswahl muss angewendet werden'
        (Get-Content $json -Raw -Encoding UTF8 | ConvertFrom-Json).Checks[0].PSObject.Properties.Name | Should -Contain 'Points'
    }
    It 'endet ohne SANsymphony mit Exit-Code 3' {
        $r = Invoke-SsyTool @('-NoGui', '-SkipPerformance')
        $r.ExitCode | Should -Be 3 -Because $r.Output
    }
    It 'baut das Release-Paket mit allen Dateien' {
        $ver = [regex]::Match((Get-Content $script:ScriptPath -Raw), "\`$ToolVersion = '([^']+)'").Groups[1].Value
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $script:Root 'build\New-ReleasePackage.ps1') -Version $ver 2>&1 | Out-String
        $zip = Join-Path $script:Root "dist\SsyDiagnose-$ver.zip"
        Test-Path $zip | Should -BeTrue -Because $out
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $z = [IO.Compression.ZipFile]::OpenRead($zip); try { $names = @($z.Entries.Name) | Sort-Object } finally { $z.Dispose() }
        ($names -join ',') | Should -Be 'LICENSE,LIESMICH.txt,SsyDiagnose.config.example.json,SsyDiagnose.ps1,SsyServerEye.ps1,Start-SsyDiagnose.cmd'
    }
    It 'baut die Oberfläche ohne Fehler auf' {
        $r = Invoke-SsyTool @('-BuildFormOnly')
        $r.Output | Should -Match 'Oberfläche aufgebaut'
        $r.Output | Should -Match "Dialog 'Befund akzeptieren' mit 10 Elementen" -Because $r.Output
    }
}
