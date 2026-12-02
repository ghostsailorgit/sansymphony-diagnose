#requires -Version 5.1
<#
    Nachgebildete DataCore-Umgebung für die Tests - frei erfundene Daten, keine echte Umgebung.
    Stellt globale Funktionen mit den Namen der DataCore-Cmdlets bereit (Connect-DcsServer, Get-Dcs*), damit das Tool
    ohne SANsymphony vollständig durchläuft. Beschriftungsformate entsprechen einer echten Aufzeichnung (10.0 PSP 22):
      LUN:            "<Initiator-Port> | <Ziel-Port> | LUN n"
      Port-Verbindung: "<Ziel-Port> to <Initiator-Port>"
      Pool-Id:        "<ServerId>:{<Guid>}"

    Eingebaute Fehler (die Tests erwarten genau diese Befunde):
      - SDS-B arbeitet im Write-Through                      -> Schreib-Cache-Modus kritisch
      - Pool1 on SDS-B hat 15 % frei + DataCore-Monitor      -> Freie Kapazität Warnung mit Monitor-Text
      - VD-2 ist zu SDS-B nicht freigegeben                  -> Aktive Pfade je vDisk Warnung, Host erreicht beide Spiegelseiten Warnung
      - SDS-B hat keinen Sicherungsordner                    -> Konfigurationssicherung Warnung
      - Microsoft-iSCSI-Initiator nicht verbunden, ungenutzt -> Monitor nur als Hinweis
      - Leistungszähler AverageQueueLength = 9000            -> darf KEINE Warteschlangen-Warnung auslösen

    Variante -Hci (hyperkonvergent, nachgebildet nach einem iSCSI-HCI-Feldtest): keine registrierten Hosts, die vDisks werden an
    die Microsoft-iSCSI-Initiatoren der Server selbst ausgeliefert (Port-Verbindungen in beiden Schreibrichtungen), zusätzlich
    Spiegel-LUNs (Typ Mirror) und ein ungenutzter Port ohne Rolle mit DataCore-Monitor "Link down".
#>

function global:New-SsyFake([hashtable]$h) { [pscustomobject]$h }   # global: wird auch aus den Cmdlet-Nachbildungen gerufen

function Initialize-SsyFakeDataCore([switch]$Hci) {
    $now = Get-Date
    $g = New-SsyFake @{ Caption = 'TEST-GROUP'; Id = 'G1'; OurGroup = $true; OutOfCompliance = $false; LicenseType = 'Standard'; NextExpirationDate = $now.AddDays(200)
        State = 'Present'; DefaultWitness = $null; SmtpSettings = $null; SyslogSettings = $null; TelemetryStatusInfo = $null; Telemetry = 'Disabled' }
    $srv = foreach ($s in @(@{ C = 'SDS-A'; I = 'S1'; Cache = 'WritebackGlobal' }, @{ C = 'SDS-B'; I = 'S2'; Cache = 'WriteThroughGlobal' })) {
        New-SsyFake @{ Caption = $s.C; HostName = "$($s.C).test.local"; Id = $s.I; GroupId = 'G1'; State = 'Online'; MaintenanceModeEnabled = $false; CacheState = $s.Cache
            PowerState = 'ACOnline'; LogStatus = 'Operational'; LicenseExceeded = $false; OutOfCompliance = $false; TotalSystemMemory = [uint64]64GB; AvailableSystemMemory = [uint64]20GB
            ProductVersion = '10.0 PSP 22'; ProductBuild = '15.0.2200.1'; IsVirtualMachine = $false; ProcessorInfo = (New-SsyFake @{ NumberCores = 16 }); IpAddresses = @('10.0.0.1') }
    }
    $pools = foreach ($p in @(@{ S = 'S1'; N = 'SDS-A' }, @{ S = 'S2'; N = 'SDS-B' })) {
        New-SsyFake @{ Caption = 'Pool1'; ExtendedCaption = "Pool1 on $($p.N)"; Id = "$($p.S):{P1}"; ServerId = $p.S; PoolStatus = 'Running'; PoolMode = 'ReadWrite'; Type = 'Dynamic'
            ChunkSize = '128 MiB'; AutoTieringEnabled = $true; DeduplicationState = 'Disabled'; HasEncryption = $false }
    }
    $members = foreach ($p in $pools) { foreach ($i in 1, 2) { New-SsyFake @{ Caption = "Disk $i"; ExtendedCaption = "Pool disk Disk $i on $(($p.ExtendedCaption -split ' on ')[1])"; DiskPoolId = $p.Id; MemberState = 'Healthy'; DiskTier = 1 } } }
    $pdisks = foreach ($s in $srv) { foreach ($i in 1, 2) {
            New-SsyFake @{ Caption = "Disk $i"; ExtendedCaption = "Disk $i on $($s.Caption)"; Id = "$($s.Id)-D$i"; HostId = $s.Id; Type = 'Pool'; PoolMemberId = "M$i"; DiskStatus = 'Online'
                SmartStatus = 'Healthy'; PresenceStatus = 'Present'; Size = (New-SsyFake @{ Value = [uint64]4TB }); BusType = 'RAID'; IsSolidState = $true; InquiryData = 'TEST DISK'; IsBootDisk = $false; InUse = $true; Partitioned = $false } } }
    $vdisks = foreach ($v in 'VD-1', 'VD-2') {
        New-SsyFake @{ Caption = $v; Id = "V$($v[-1])"; Type = 'MultiPathMirrored'; DiskStatus = 'Online'; WriteThrough = $false; IsServed = $true; Offline = $false; Disabled = $false
            Size = (New-SsyFake @{ Value = [uint64]1TB }); ManualRecovery = $false; StorageProfileId = 'SP1'; RecoveryPriority = 'Regular' }
    }
    $ldisks = foreach ($v in $vdisks) { foreach ($s in $srv) {
            New-SsyFake @{ Caption = "$($v.Caption) on $($s.Caption)"; ExtendedCaption = "$($v.Caption) on $($s.Caption)"; Id = "L$($v.Id)$($s.Id)"; VirtualDiskId = $v.Id; DataStatus = 'UpToDate'
                Failure = 'Healthy'; PresenceStatus = 'Present'; StreamState = 'NotPresent'; MirrorAccessDisabled = $false; WitnessContactFailed = $false } } }
    $mkPort = { param($cap, $hostId, $type, $mode, $role, $conn) New-SsyFake @{ Caption = ($cap -split ' on ')[0]; ExtendedCaption = $cap; Id = "P-$cap"; HostId = $hostId; PortType = $type; PortMode = $mode; Connected = $conn
            ServerPortProperties = $(if ($role) { New-SsyFake @{ Role = $role; IScsiPortalsConfig = $null } } else { $null }) } }
    $ports = @(
        & $mkPort 'FE1 on SDS-A' 'S1' 'FibreChannel' 'Target' 'Frontend' $true
        & $mkPort 'FE1 on SDS-B' 'S2' 'FibreChannel' 'Target' 'Frontend' $true
        & $mkPort 'MR1 on SDS-A' 'S1' 'FibreChannel' 'Target' 'Mirror' $true
        & $mkPort 'MR1 on SDS-B' 'S2' 'FibreChannel' 'Target' 'Mirror' $true
        & $mkPort 'Microsoft iSCSI Initiator on SDS-A' 'S1' 'iSCSI' 'Initiator' 'Mirror' $false
        & $mkPort 'Microsoft iSCSI Initiator on SDS-B' 'S2' 'iSCSI' 'Initiator' 'Mirror' $false
        & $mkPort 'FC Port 1 on esx01' 'C1' 'FibreChannel' 'Initiator' $null $true
        & $mkPort 'FC Port 2 on esx01' 'C1' 'FibreChannel' 'Initiator' $null $true
    )
    $portConns = @(
        New-SsyFake @{ Caption = 'FE1 on SDS-A to FC Port 1 on esx01'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
        New-SsyFake @{ Caption = 'FE1 on SDS-B to FC Port 2 on esx01'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
        New-SsyFake @{ Caption = 'MR1 on SDS-A to MR1 on SDS-B'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
    )
    $clients = @(New-SsyFake @{ Caption = 'esx01'; ExtendedCaption = 'esx01'; Id = 'C1'; MpioCapable = $true; AluaSupport = $true; PathPolicy = 'PreferredServer'; State = 'PortsConnected'
            Type = 'VMWareESX'; Description = ''; InMaintenanceMode = $false })
    $vluns = foreach ($v in $vdisks) {
        New-SsyFake @{ Caption = "FC Port 1 on esx01 | FE1 on SDS-A | LUN $($v.Id[-1])"; Type = 'Client'; LogicalDiskId = "L$($v.Id)S1"; Enabled = $true; Lun = 0; Access = 'ReadWrite' }
        New-SsyFake @{ Caption = "FC Port 2 on esx01 | FE1 on SDS-B | LUN $($v.Id[-1])"; Type = 'Client'; LogicalDiskId = "L$($v.Id)S2"; Enabled = ($v.Caption -ne 'VD-2'); Lun = 0; Access = 'ReadWrite' }
    }
    $mon = @(1..10 | ForEach-Object { New-SsyFake @{ Caption = 'Status'; ExtendedCaption = "Status of Thing $_"; State = 'Healthy'; MessageText = 'OK'; TimeStamp = $now.AddDays(-3) } })
    $mon += New-SsyFake @{ Caption = 'Connection State'; ExtendedCaption = 'Connection State of Server Microsoft iSCSI Initiator Port Microsoft iSCSI Initiator on SDS-A'; State = 'Attention'; MessageText = 'Not-connected'; TimeStamp = $now.AddDays(-20) }
    $mon += New-SsyFake @{ Caption = 'Available space'; ExtendedCaption = 'Available space of Disk Pool Pool1 on SDS-B'; State = 'Attention'; MessageText = 'Available space <= 30%'; TimeStamp = $now.AddDays(-5) }
    if ($Hci) {
        $ports = @($ports | Where-Object { $_.ExtendedCaption -notmatch 'esx01|Microsoft iSCSI Initiator' })
        $ports += & $mkPort 'Microsoft iSCSI Initiator on SDS-A' 'S1' 'iSCSI' 'Initiator' 'Backend, Mirror' $true
        $ports += & $mkPort 'Microsoft iSCSI Initiator on SDS-B' 'S2' 'iSCSI' 'Initiator' 'Backend, Mirror' $true
        $ports += & $mkPort 'Server iSCSI Port 13 on SDS-B' 'S2' 'iSCSI' 'Target' 'None' $false
        $portConns = @(
            New-SsyFake @{ Caption = 'FE1 on SDS-A to Microsoft iSCSI Initiator on SDS-A'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
            New-SsyFake @{ Caption = 'Microsoft iSCSI Initiator on SDS-A to FE1 on SDS-B'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
            New-SsyFake @{ Caption = 'FE1 on SDS-B to Microsoft iSCSI Initiator on SDS-B'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
            New-SsyFake @{ Caption = 'Microsoft iSCSI Initiator on SDS-B to FE1 on SDS-A'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
            New-SsyFake @{ Caption = 'MR1 on SDS-A to MR1 on SDS-B'; Connected = $true; PortADescriptor = $null; PortBDescriptor = $null }
        )
        $clients = @()
        $vluns = foreach ($v in $vdisks) { foreach ($i in 'SDS-A', 'SDS-B') { foreach ($t in @(@{ P = 'FE1 on SDS-A'; S = 'S1' }, @{ P = 'FE1 on SDS-B'; S = 'S2' })) {
                    New-SsyFake @{ Caption = "Microsoft iSCSI Initiator on $i | $($t.P) | LUN $($v.Id[-1])"; Type = 'Client'; LogicalDiskId = "L$($v.Id)$($t.S)"; Enabled = $true; Lun = 0; Access = 'ReadWrite' } } }
            New-SsyFake @{ Caption = "Microsoft iSCSI Initiator on SDS-A | MR1 on SDS-B | LUN $($v.Id[-1])"; Type = 'Mirror'; LogicalDiskId = "L$($v.Id)S2"; Enabled = $true; Lun = 0; Access = 'ReadWrite' }
        }
        $mon = @($mon | Where-Object { $_.ExtendedCaption -notmatch 'Microsoft iSCSI Initiator' })
        $mon += New-SsyFake @{ Caption = 'State'; ExtendedCaption = 'State of Server iSCSI Port Server iSCSI Port 13 on SDS-B'; State = 'Critical'; MessageText = 'Link down'; TimeStamp = $now.AddDays(-40) }
    }
    $mirrors = foreach ($v in $vdisks) { New-SsyFake @{ Caption = "from $($v.Caption) on SDS-A to $($v.Caption) on SDS-B"; VirtualDiskId = $v.Id; DataStatus = 'UpToDate'; FirstRecovery = 'NoRecoveryNeeded'; SecondRecovery = 'NoRecoveryNeeded' } }

    $global:SsyFake = @{ Group = $g; Servers = @($srv); Pools = @($pools); Members = @($members); PDisks = @($pdisks); VDisks = @($vdisks); LDisks = @($ldisks); Ports = $ports
        PortConns = $portConns; Clients = $clients; VLuns = @($vluns); Monitors = $mon; Mirrors = @($mirrors); PerfCalls = @{}; Start = $now }

    # --- Cmdlet-Nachbildungen (global, damit sie aus allen Bereichen gefunden werden; [CmdletBinding()] für -ErrorAction)
    function global:Connect-DcsServer { [CmdletBinding()] param() New-SsyFake @{ Server = 'localhost' } }
    function global:Disconnect-DcsServer { [CmdletBinding()] param($Connection) }
    function global:Get-DcsServerGroup { [CmdletBinding()] param() $global:SsyFake.Group }
    function global:Get-DcsServer { [CmdletBinding()] param() $global:SsyFake.Servers }
    function global:Get-DcsPort { [CmdletBinding()] param() $global:SsyFake.Ports }
    function global:Get-DcsPortConnection { [CmdletBinding()] param() $global:SsyFake.PortConns }
    function global:Get-DcsVirtualDisk { [CmdletBinding()] param() $global:SsyFake.VDisks }
    function global:Get-DcsLogicalDisk { [CmdletBinding()] param() $global:SsyFake.LDisks }
    function global:Get-DcsPool { [CmdletBinding()] param() $global:SsyFake.Pools }
    function global:Get-DcsPoolMember { [CmdletBinding()] param() $global:SsyFake.Members }
    function global:Get-DcsPhysicalDisk { [CmdletBinding()] param() $global:SsyFake.PDisks }
    function global:Get-DcsReplication { [CmdletBinding()] param() }
    function global:Get-DcsMonitor { [CmdletBinding()] param() $global:SsyFake.Monitors }
    function global:Get-DcsAlert { [CmdletBinding()] param() }
    function global:Get-DcsWitness { [CmdletBinding()] param() }
    function global:Get-DcsConfigurationState { [CmdletBinding()] param() New-SsyFake @{ State = 'Synchronized' } }
    function global:Get-DcsServerCacheSize { [CmdletBinding()] param($Server) [uint64]32GB }
    function global:Get-DcsServerTime { [CmdletBinding()] param($Server) Get-Date }
    function global:Get-DcsBackUpFolder { [CmdletBinding()] param($Server) if ($Server -eq 'SDS-A') { 'D:\DataCoreBackup' } else { '' } }
    function global:Get-DcsSMTPSettings { [CmdletBinding()] param() New-SsyFake @{ SmtpServer = 'mail.test.local' } }
    function global:Get-DcsSyslogSettings { [CmdletBinding()] param() }
    function global:Get-DcsStorageProfile { [CmdletBinding()] param() New-SsyFake @{ Id = 'SP1'; Caption = 'Normal' } }
    function global:Get-DcsMirror { [CmdletBinding()] param() $global:SsyFake.Mirrors }
    function global:Get-DcsClient { [CmdletBinding()] param() $global:SsyFake.Clients }
    function global:Get-DcsVirtualLogicalUnit { [CmdletBinding()] param() $global:SsyFake.VLuns }
    function global:Get-DcsSnapshot { [CmdletBinding()] param() }
    function global:Get-DcsRollback { [CmdletBinding()] param() }
    function global:Get-DcsReplicationBufferFolder { [CmdletBinding()] param($Server) '' }
    # Leistungszähler: jeder Aufruf je Objekt liefert höhere Zählerstände und eine um 10 s spätere Erfassungszeit
    # -> 100 Ops/s, 0,2 ms Pool-/Disk-Latenz, 0,3 ms Host-Latenz. Pool-Kapazität: SDS-A 41 %, SDS-B 15 % frei.
    function global:Get-DcsPerformanceCounter {
        [CmdletBinding()] param($Object)
        $id = "$Object"; $n = [int]$global:SsyFake.PerfCalls[$id] + 1; $global:SsyFake.PerfCalls[$id] = $n
        $free = if ($id -like 'S2:*') { 15 } else { 41 }
        # Optional eine einzelne Latenzspitze für SDS-A ab dem 3. Abruf: Intervall 2->3 hat ~25 ms, das Mittel über 3 Intervalle ~8,6 ms
        $spike = if ($global:SsyFake.Spike -and $id -eq 'S1' -and $n -ge 3) { 25000 } else { 0 }
        New-SsyFake @{ CollectionTime = $global:SsyFake.Start.AddSeconds(10 * $n)
            TotalOperations = [uint64](1000 * $n); TotalReads = [uint64](400 * $n); TotalWrites = [uint64](600 * $n); TotalBytesTransferred = [uint64](1000 * $n * 8KB)
            TotalOperationsTime = [uint64](200 * $n); TotalReadTime = [uint64](80 * $n); TotalWriteTime = [uint64](120 * $n); TotalReadsTime = [uint64](80 * $n); TotalWritesTime = [uint64](120 * $n)
            FrontEndTargetOperations = [uint64](1000 * $n); FrontEndTargetTotalOperationsTime = [uint64](300 * $n + $spike); MirrorTargetOperations = [uint64](500 * $n); MirrorTargetTotalOperationsTime = [uint64](50 * $n)
            PoolOperations = [uint64](800 * $n); PoolTotalOperationsTime = [uint64](160 * $n); TargetBytesTransferred = [uint64](1000 * $n * 8KB); TargetOperations = [uint64](1000 * $n); TargetTotalOperationsTime = [uint64](300 * $n)
            CacheWriteHits = [uint64](990 * $n); CacheWriteMisses = [uint64](10 * $n); CacheReadHits = [uint64](900 * $n); CacheReadMisses = [uint64](100 * $n)
            CacheBackendTotalOperations = [uint64](500 * $n); CacheBackendTotalOperationsTime = [uint64](100 * $n)
            PollerLoad = 20; PollerDedicatedCPUs = 2; ReplicationBytesToSend = [uint64]0; PendingClientIOsToMirror = 0; AverageQueueLength = 9000; BytesToRecover = [uint64]0; PercentRecovered = 100
            PercentAvailable = $free; BytesTotal = [uint64]10TB; BytesAvailable = [uint64](10TB * $free / 100); BytesOverSubscribed = [uint64]0
            LinkFailureCount = 0; LossOfSyncCount = 0; LossOfSignalCount = 0; PrimitiveSeqProtocolErrCount = 0; InvalidTransmissionWordCount = 0; InvalidCrcCount = 0; BusyCount = 0 }
    }
}

function Remove-SsyFakeDataCore {
    Get-ChildItem function: | Where-Object { $_.Name -match '^(Get|Connect|Disconnect)-Dcs' } | ForEach-Object { Remove-Item "function:global:$($_.Name)" -ErrorAction SilentlyContinue }
    Remove-Variable -Name SsyFake -Scope Global -ErrorAction SilentlyContinue
}
