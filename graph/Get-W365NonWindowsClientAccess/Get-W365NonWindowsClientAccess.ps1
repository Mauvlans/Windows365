#requires -Version 5.1
#requires -Modules Microsoft.Graph.Authentication

# Copyright (c) 2026 Adam Nichols. MIT License.

<#
.SYNOPSIS
    Reports which users connect to Windows 365 Cloud PCs from macOS, iOS/iPadOS and Android clients.

.DESCRIPTION
    Read-only. Makes no changes to the tenant.

    Data sources (Microsoft Graph):
      1. Cloud PC inventory           GET  beta/deviceManagement/virtualEndpoint/cloudPCs
      2. Entra sign-in logs           GET  beta/auditLogs/signIns  (interactive + non-interactive, successful only)
         - resource "Azure Virtual Desktop" (9cdead84-a844-4324-93f2-b2e6bb768d07): Windows App feed/broker
         - resource "Windows Cloud Login"   (270efc09-cd0d-444b-a71f-39af4910ec45): per-connection SSO token
         filtered server-side to client OS macOS / iOS / iPadOS / Android (deviceDetail.operatingSystem).
      3. Cloud PC connection history  POST beta/deviceManagement/virtualEndpoint/reports/getRemoteConnectionHistoricalReports
         The report's ActivityId equals the correlationId of the Windows Cloud Login sign-in for that
         connection, so each session is joined to its client OS exactly when SSO is enabled.
         Without SSO the script falls back to user + client IP + time window and labels the row "Inferred".

    Output (CSV, in -OutputFolder):
      UserSummary.csv  one row per user: platforms, client apps, OS versions, Cloud PCs connected, first/last seen
      Sessions.csv     Cloud PC sessions attributed to a non-Windows client (exact or inferred)
      SignIns.csv      every non-Windows sign-in event used as evidence

    Limits:
      - Sign-in log retention is 30 days (Entra ID P1/P2), so -Days is capped at 30.
      - Client OS is what Entra records for the token request. Safari on iPad requests the desktop site and
        can report as macOS when using the Windows App web client.
      - The "Azure Virtual Desktop" resource is shared with AVD. By default only users who own a Cloud PC
        are reported; use -IncludeUsersWithoutCloudPc to see everyone.

    Permissions:
      Delegated: AuditLog.Read.All, CloudPC.Read.All, Directory.Read.All
                 plus an Entra role that can read sign-in logs (e.g. Reports Reader, Security Reader, Global Reader).
      App-only : AuditLog.Read.All, CloudPC.Read.All, Directory.Read.All (application).

.PARAMETER Days
    Look-back window in days (1-30). Default 30.

.PARAMETER Platform
    Client platforms to report. Default: macOS, iOS, Android.

.PARAMETER OutputFolder
    Folder for CSV output. Created if missing.

.PARAMETER IncludeUsersWithoutCloudPc
    Also report users with non-Windows AVD sign-ins who do not own a Cloud PC (pure AVD users).

.PARAMETER InferenceWindowMinutes
    For sessions with no exact SSO match: how many minutes before session start a matching
    client sign-in (same user, same client IP) may occur. Default 15.

.PARAMETER TenantId
    Tenant to connect to.

.PARAMETER ClientId
    App registration (client) ID for app-only auth with -CertificateThumbprint.

.PARAMETER CertificateThumbprint
    Certificate thumbprint (CurrentUser\My or LocalMachine\My) for app-only auth.

.PARAMETER UseExistingConnection
    Reuse the current Connect-MgGraph session (client secret, managed identity, etc.) instead of connecting.

.EXAMPLE
    .\Get-W365NonWindowsClientAccess.ps1
    Interactive delegated sign-in, last 30 days, macOS/iOS/Android, CSVs in a timestamped folder.

.EXAMPLE
    .\Get-W365NonWindowsClientAccess.ps1 -Days 7 -Platform macOS

.EXAMPLE
    .\Get-W365NonWindowsClientAccess.ps1 -TenantId contoso.onmicrosoft.com -ClientId <appId> -CertificateThumbprint <thumb>
    App-only (unattended) run.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 30)]
    [int]$Days = 30,

    [ValidateSet('macOS', 'iOS', 'Android')]
    [string[]]$Platform = @('macOS', 'iOS', 'Android'),

    [string]$OutputFolder = (Join-Path -Path (Get-Location) -ChildPath ('W365ClientOS-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))),

    [switch]$IncludeUsersWithoutCloudPc,

    [ValidateRange(1, 120)]
    [int]$InferenceWindowMinutes = 15,

    [string]$TenantId,
    [string]$ClientId,
    [string]$CertificateThumbprint,
    [Alias('SkipConnect')]
    [switch]$UseExistingConnection
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$GraphBeta = 'https://graph.microsoft.com/beta'
$Resources = @{
    '9cdead84-a844-4324-93f2-b2e6bb768d07' = 'Azure Virtual Desktop'
    '270efc09-cd0d-444b-a71f-39af4910ec45' = 'Windows Cloud Login'
}
$WindowsCloudLoginId = '270efc09-cd0d-444b-a71f-39af4910ec45'

# startswith() on deviceDetail/operatingSystem is case-insensitive; eq is not (MacOs vs macOS).
$OsPrefixes = @{
    'macOS'   = @('mac')
    'iOS'     = @('ios', 'ipad')
    'Android' = @('android')
}

#region helpers
function Get-Prop {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $null }
    return $p.Value
}

function Invoke-GraphWithRetry {
    param([string]$Method, [string]$Uri, $Body, [string]$OutputFilePath)
    $attempt = 0
    while ($true) {
        $attempt++
        try {
            $params = @{ Method = $Method; Uri = $Uri; ErrorAction = 'Stop' }
            if ($null -ne $Body) { $params.Body = ($Body | ConvertTo-Json -Depth 6 -Compress); $params.ContentType = 'application/json' }
            if ($OutputFilePath) { $params.OutputFilePath = $OutputFilePath } else { $params.OutputType = 'PSObject' }
            return Invoke-MgGraphRequest @params
        }
        catch {
            $msg = $_.Exception.Message
            # Sign-in log queries intermittently return 500 "Please try again after some time".
            $transient = $msg -match '(InternalServerError|ServiceUnavailable|GatewayTimeout|try again|\b50[034]\b|TooManyRequests|\b429\b)'
            if (-not $transient -or $attempt -ge 4) { throw }
            $delay = [math]::Pow(2, $attempt) * 2
            Write-Warning "Transient Graph error (attempt $attempt): $msg. Retrying in $delay s."
            Start-Sleep -Seconds $delay
        }
    }
}

function Get-GraphPaged {
    param([string]$Uri)
    while ($Uri) {
        $resp = Invoke-GraphWithRetry -Method GET -Uri $Uri
        $value = Get-Prop $resp 'value'
        if ($null -eq (Get-Prop $resp '@odata.context') -and $null -eq $value) {
            throw "Unexpected Graph response shape from $Uri"
        }
        foreach ($v in @($value)) { if ($null -ne $v) { $v } }
        $Uri = Get-Prop $resp '@odata.nextLink'
    }
}

function Get-CloudPcReport {
    param([string]$Action, [string]$Filter, [string[]]$Select)
    $top = 500; $skip = 0
    $rows = [System.Collections.Generic.List[object]]::new()
    do {
        $tmp = [System.IO.Path]::GetTempFileName()
        try {
            $body = @{ filter = $Filter; select = $Select; top = $top; skip = $skip }
            Invoke-GraphWithRetry -Method POST -Uri "$GraphBeta/deviceManagement/virtualEndpoint/reports/$Action" -Body $body -OutputFilePath $tmp | Out-Null
            $raw = Get-Content -LiteralPath $tmp -Raw
        }
        finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
        $json = $raw | ConvertFrom-Json
        $schema = @(Get-Prop $json 'Schema')
        $values = @(Get-Prop $json 'Values')
        if ($schema.Count -eq 0) { throw "Report $Action returned no schema" }
        $cols = @($schema | ForEach-Object { $_.Column })
        foreach ($v in $values) {
            if ($null -eq $v) { continue }
            $o = [ordered]@{}
            for ($i = 0; $i -lt $cols.Count; $i++) { $o[$cols[$i]] = $v[$i] }
            $rows.Add([pscustomobject]$o)
        }
        $total = [int](Get-Prop $json 'TotalRowCount')
        $skip += $top
    } while ($values.Count -eq $top -and $skip -lt $total)
    return , $rows.ToArray()
}

function ConvertTo-UtcDate {
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) {
        # Report timestamps are UTC without a 'Z'; ConvertFrom-Json may yield Unspecified kind.
        if ($Value.Kind -eq [DateTimeKind]::Local) { return $Value.ToUniversalTime() }
        return [datetime]::SpecifyKind($Value, [DateTimeKind]::Utc)
    }
    $s = "$Value"
    if ($s -notmatch '(Z|[+-]\d\d:\d\d)$') { $s += 'Z' }
    return ([datetimeoffset]::Parse($s, [Globalization.CultureInfo]::InvariantCulture)).UtcDateTime
}

function Get-ClientPlatform {
    param([string]$Os)
    if (-not $Os) { return $null }
    $o = $Os.ToLowerInvariant()
    if ($o.StartsWith('mac')) { return 'macOS' }
    if ($o.StartsWith('ios') -or $o.StartsWith('ipad')) { return 'iOS' }
    if ($o.StartsWith('android')) { return 'Android' }
    return $null
}

function Get-ClientOsVersion {
    param([string]$UserAgent)
    if (-not $UserAgent) { return $null }
    $m = [regex]::Match($UserAgent, 'Mac OS X (\d+(?:[_.]\d+)*)')
    if ($m.Success) {
        $v = $m.Groups[1].Value -replace '_', '.'
        # WebKit/browser UAs freeze macOS at 10.15.7; only MSAL (native app) UAs carry the real version.
        if ($v -eq '10.15.7' -and $UserAgent -match '^Mozilla/') { return $null }
        return $v
    }
    $m = [regex]::Match($UserAgent, '(?:iPhone OS|CPU OS|iOS|iPadOS)[ /](\d+(?:[_.]\d+)*)')
    if ($m.Success) { return $m.Groups[1].Value -replace '_', '.' }
    $m = [regex]::Match($UserAgent, 'Android[ /](\d+(?:\.\d+)*)')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}
#endregion

#region connect
if (-not $UseExistingConnection) {
    $connect = @{ NoWelcome = $true }
    if ($TenantId) { $connect.TenantId = $TenantId }
    if ($ClientId -or $CertificateThumbprint) {
        if (-not ($ClientId -and $CertificateThumbprint -and $TenantId)) {
            throw 'App-only auth needs -TenantId, -ClientId and -CertificateThumbprint together.'
        }
        $connect.ClientId = $ClientId
        $connect.CertificateThumbprint = $CertificateThumbprint
    }
    else {
        $connect.Scopes = @('AuditLog.Read.All', 'CloudPC.Read.All', 'Directory.Read.All')
    }
    Connect-MgGraph @connect | Out-Null
}
$ctx = Get-MgContext
if ($null -eq $ctx) { throw 'Not connected to Microsoft Graph. Run Connect-MgGraph or omit -UseExistingConnection.' }
Write-Host ("Connected: tenant {0} as {1} ({2})" -f $ctx.TenantId, $(if ($ctx.Account) { $ctx.Account } else { $ctx.ClientId }), $ctx.AuthType)
#endregion

$startUtc = [datetime]::UtcNow.AddDays(-$Days)
$startIso = $startUtc.ToString('yyyy-MM-ddTHH:mm:ssZ')

#region 1. Cloud PC inventory
Write-Host 'Reading Cloud PC inventory...'
$cloudPcs = @(Get-GraphPaged -Uri "$GraphBeta/deviceManagement/virtualEndpoint/cloudPCs?`$select=id,managedDeviceName,userPrincipalName,status,servicePlanName,provisioningType")
$cloudPcs = @($cloudPcs | Where-Object { (Get-Prop $_ 'managedDeviceName') -and (Get-Prop $_ 'userPrincipalName') })
$cpcByUser = @{}   # PowerShell hashtables are case-insensitive: Adam@X.Net == adam@x.net
foreach ($c in $cloudPcs) {
    $u = $c.userPrincipalName
    if (-not $cpcByUser.ContainsKey($u)) { $cpcByUser[$u] = [System.Collections.Generic.List[object]]::new() }
    $cpcByUser[$u].Add($c)
}
Write-Host ("  {0} Cloud PCs across {1} users" -f $cloudPcs.Count, $cpcByUser.Count)
#endregion

#region 2. Sign-in logs (non-Windows clients)
$prefixes = @($Platform | ForEach-Object { $OsPrefixes[$_] } | Select-Object -Unique)
$osFilter = '(' + (($prefixes | ForEach-Object { "startswith(deviceDetail/operatingSystem,'$_')" }) -join ' or ') + ')'
$resFilter = '(' + (($Resources.Keys | ForEach-Object { "resourceId eq '$_'" }) -join ' or ') + ')'

$signIns = [System.Collections.Generic.List[object]]::new()
foreach ($eventType in 'interactiveUser', 'nonInteractiveUser') {
    $filter = "createdDateTime ge $startIso and $resFilter and $osFilter and status/errorCode eq 0 and signInEventTypes/any(t:t eq '$eventType')"
    $uri = "$GraphBeta/auditLogs/signIns?`$filter=" + [uri]::EscapeDataString($filter) + '&$top=999'
    Write-Host "Reading $eventType sign-ins (this can take a minute)..."
    $n = 0
    foreach ($s in Get-GraphPaged -Uri $uri) {
        $dd = Get-Prop $s 'deviceDetail'
        $os = Get-Prop $dd 'operatingSystem'
        $plat = Get-ClientPlatform $os
        if (-not $plat -or $Platform -notcontains $plat) { continue }   # defensive: re-check server filter
        $loc = Get-Prop $s 'location'
        $signIns.Add([pscustomobject][ordered]@{
                TimeUtc           = ConvertTo-UtcDate (Get-Prop $s 'createdDateTime')
                UserPrincipalName = Get-Prop $s 'userPrincipalName'
                UserDisplayName   = Get-Prop $s 'userDisplayName'
                Platform          = $plat
                OperatingSystem   = $os
                OsVersion         = Get-ClientOsVersion (Get-Prop $s 'userAgent')
                ClientApp         = Get-Prop $s 'appDisplayName'
                ClientAppId       = Get-Prop $s 'appId'
                ClientAppUsed     = Get-Prop $s 'clientAppUsed'
                Resource          = $Resources[(Get-Prop $s 'resourceId')]
                EventType         = $eventType
                IpAddress         = Get-Prop $s 'ipAddress'
                City              = Get-Prop $loc 'city'
                Country           = Get-Prop $loc 'countryOrRegion'
                ClientDeviceName  = Get-Prop $dd 'displayName'
                ClientDeviceId    = Get-Prop $dd 'deviceId'
                ClientManaged     = Get-Prop $dd 'isManaged'
                ClientCompliant   = Get-Prop $dd 'isCompliant'
                ClientTrustType   = Get-Prop $dd 'trustType'
                CorrelationId     = Get-Prop $s 'correlationId'
                UserAgent         = Get-Prop $s 'userAgent'
                HasCloudPc        = $false
            })
        $n++
    }
    Write-Host "  $n events"
}
foreach ($s in $signIns) { $s.HasCloudPc = [bool]($s.UserPrincipalName -and $cpcByUser.ContainsKey($s.UserPrincipalName)) }
if (-not $IncludeUsersWithoutCloudPc) {
    $signIns = [System.Collections.Generic.List[object]]@($signIns | Where-Object { $_.HasCloudPc })
}
#endregion

#region 3. Join to Cloud PC sessions
$wclByCorrelation = @{}
foreach ($s in $signIns) {
    if ($s.Resource -eq $Resources[$WindowsCloudLoginId] -and $s.CorrelationId) { $wclByCorrelation[$s.CorrelationId] = $s }
}
$signInsByUser = @{}
foreach ($s in $signIns) {
    if (-not $signInsByUser.ContainsKey($s.UserPrincipalName)) { $signInsByUser[$s.UserPrincipalName] = [System.Collections.Generic.List[object]]::new() }
    $signInsByUser[$s.UserPrincipalName].Add($s)
}

$sessions = [System.Collections.Generic.List[object]]::new()
$usersToCheck = @($signInsByUser.Keys | Where-Object { $cpcByUser.ContainsKey($_) })
Write-Host ("Reading connection history for {0} Cloud PCs owned by {1} matching users..." -f (@($usersToCheck | ForEach-Object { $cpcByUser[$_] }).Count), $usersToCheck.Count)
$reportSelect = @('CloudPcId', 'ManagedDeviceName', 'ActivityId', 'SignInDateTime', 'SignOutDateTime', 'UsageInHour', 'ConnectionClientIP', 'ConnectionGateway', 'ConnectionProtocol')
foreach ($upn in $usersToCheck) {
    $userSignIns = $signInsByUser[$upn]
    foreach ($cpc in $cpcByUser[$upn]) {
        $filter = "CloudPcId eq '$($cpc.id)' and SignInDateTime gt datetime'$startIso'"
        $rows = Get-CloudPcReport -Action 'getRemoteConnectionHistoricalReports' -Filter $filter -Select $reportSelect
        foreach ($r in $rows) {
            $start = ConvertTo-UtcDate $r.SignInDateTime
            $match = $null; $how = $null
            if ($r.ActivityId -and $wclByCorrelation.ContainsKey($r.ActivityId)) {
                $match = $wclByCorrelation[$r.ActivityId]; $how = 'Exact (SSO correlationId)'
            }
            elseif ($r.ConnectionClientIP -and $start) {
                $lo = $start.AddMinutes(-$InferenceWindowMinutes); $hi = $start.AddMinutes(2)
                $match = $userSignIns |
                    Where-Object { $_.IpAddress -eq $r.ConnectionClientIP -and $_.TimeUtc -ge $lo -and $_.TimeUtc -le $hi } |
                    Sort-Object TimeUtc -Descending | Select-Object -First 1
                if ($match) { $how = 'Inferred (user + client IP + time)' }
            }
            if (-not $match) { continue }
            $sessions.Add([pscustomobject][ordered]@{
                    UserPrincipalName = $upn
                    CloudPcName       = $r.ManagedDeviceName
                    CloudPcId         = $r.CloudPcId
                    ServicePlan       = Get-Prop $cpc 'servicePlanName'
                    SessionStartUtc   = $start
                    SessionEndUtc     = ConvertTo-UtcDate $r.SignOutDateTime
                    UsageHours        = if ($null -ne $r.UsageInHour) { [math]::Round([double]$r.UsageInHour, 2) } else { $null }
                    Platform          = $match.Platform
                    OsVersion         = $match.OsVersion
                    ClientApp         = $match.ClientApp
                    ClientIp          = $r.ConnectionClientIP
                    Gateway           = $r.ConnectionGateway
                    Protocol          = $r.ConnectionProtocol
                    MatchType         = $how
                    ActivityId        = $r.ActivityId
                })
        }
    }
}
#endregion

#region 4. Summaries + output
$summary = foreach ($upn in ($signInsByUser.Keys | Sort-Object)) {
    $ev = @($signInsByUser[$upn])
    $ses = @($sessions | Where-Object { $_.UserPrincipalName -eq $upn })
    [pscustomobject][ordered]@{
        UserPrincipalName = $upn
        Platforms         = (@($ev.Platform | Sort-Object -Unique) -join '; ')
        ClientApps        = (@($ev.ClientApp | Where-Object { $_ } | Sort-Object -Unique) -join '; ')
        OsVersions        = (@($ev | Where-Object { $_.OsVersion } | ForEach-Object { "$($_.Platform) $($_.OsVersion)" } | Sort-Object -Unique) -join '; ')
        CloudPcsUsed      = (@($ses.CloudPcName | Sort-Object -Unique) -join '; ')
        SessionsMatched   = $ses.Count
        ExactSessions     = @($ses | Where-Object { $_.MatchType -like 'Exact*' }).Count
        SignInEvents      = $ev.Count
        FirstSeenUtc      = ($ev.TimeUtc | Measure-Object -Minimum).Minimum
        LastSeenUtc       = ($ev.TimeUtc | Measure-Object -Maximum).Maximum
        HasCloudPc        = $cpcByUser.ContainsKey($upn)
        OwnedCloudPcs     = if ($cpcByUser.ContainsKey($upn)) { (@($cpcByUser[$upn].managedDeviceName) -join '; ') } else { '' }
    }
}
$summary = @($summary)

function Format-UtcColumns {
    # ISO 8601 UTC strings so CSVs sort correctly and don't depend on the operator's locale.
    process {
        $o = [ordered]@{}
        foreach ($p in $_.PSObject.Properties) {
            $o[$p.Name] = if ($p.Value -is [datetime]) { $p.Value.ToString('yyyy-MM-ddTHH:mm:ssZ') } else { $p.Value }
        }
        [pscustomobject]$o
    }
}

New-Item -ItemType Directory -Path $OutputFolder -Force | Out-Null
$summary | Format-UtcColumns | Export-Csv -LiteralPath (Join-Path $OutputFolder 'UserSummary.csv') -NoTypeInformation -Encoding UTF8
@($sessions | Sort-Object SessionStartUtc -Descending) | Format-UtcColumns | Export-Csv -LiteralPath (Join-Path $OutputFolder 'Sessions.csv') -NoTypeInformation -Encoding UTF8
@($signIns | Sort-Object TimeUtc -Descending | Select-Object * -ExcludeProperty HasCloudPc) | Format-UtcColumns | Export-Csv -LiteralPath (Join-Path $OutputFolder 'SignIns.csv') -NoTypeInformation -Encoding UTF8

Write-Host ''
Write-Host ("Window: last {0} days (since {1} UTC). Platforms: {2}" -f $Days, $startIso, ($Platform -join ', '))
Write-Host ("{0} user(s), {1} sign-in event(s), {2} Cloud PC session(s) attributed ({3} exact)." -f `
        $summary.Count, $signIns.Count, $sessions.Count, @($sessions | Where-Object { $_.MatchType -like 'Exact*' }).Count)
if ($summary.Count -gt 0) {
    $summary | Format-Table UserPrincipalName, Platforms, ClientApps, CloudPcsUsed, SessionsMatched, LastSeenUtc -AutoSize | Out-String -Width 220 | Write-Host
}
Write-Host "CSV output: $OutputFolder"
$summary
#endregion
