# Windows 365 Cloud PC provisioning helpers (Microsoft Graph).
# Cloud PC 'status' and 'statusDetail' are only exposed on the Graph beta endpoint.

$script:CloudPcBaseUri = 'beta/deviceManagement/virtualEndpoint/cloudPCs'
$script:CloudPcSelect = @(
    'id', 'displayName', 'status', 'statusDetail', 'userPrincipalName',
    'managedDeviceName', 'managedDeviceId', 'aadDeviceId',
    'provisioningPolicyId', 'provisioningPolicyName', 'servicePlanName',
    'imageDisplayName', 'deviceRegionName', 'provisionedDateTime', 'lastModifiedDateTime'
) -join ','
# Required to receive evolvable enum members such as 'preparing' or 'movingRegion'.
$script:GraphHeaders = @{ Prefer = 'include-unknown-enum-members' }

$script:ReadyStatuses = @('provisioned', 'provisionedWithWarnings')
# Cloud PCs on their way out; ignored when waiting on a user's (new) Cloud PC.
$script:RetiringStatuses = @('inGracePeriod', 'deprovisioning')

function Get-PropertyValue {
    param($InputObject, [string]$Name)
    if ($null -eq $InputObject) { return $null }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject[$Name] }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Test-GraphNotFound {
    param([System.Management.Automation.ErrorRecord]$ErrorRecord)
    $response = Get-PropertyValue $ErrorRecord.Exception 'Response'
    $statusCode = Get-PropertyValue $response 'StatusCode'
    if ($statusCode -and ([int]$statusCode -eq 404)) { return $true }
    return ($ErrorRecord.ToString() -match '\b404\b|NotFound|ResourceNotFound')
}

function ConvertTo-CloudPcSummary {
    param([Parameter(Mandatory)]$CloudPc)
    $detail = Get-PropertyValue $CloudPc 'statusDetail'
    [pscustomobject]@{
        Id                     = Get-PropertyValue $CloudPc 'id'
        DisplayName            = Get-PropertyValue $CloudPc 'displayName'
        Status                 = Get-PropertyValue $CloudPc 'status'
        StatusDetailCode       = Get-PropertyValue $detail 'code'
        StatusDetailMessage    = Get-PropertyValue $detail 'message'
        UserPrincipalName      = Get-PropertyValue $CloudPc 'userPrincipalName'
        ManagedDeviceName      = Get-PropertyValue $CloudPc 'managedDeviceName'
        ManagedDeviceId        = Get-PropertyValue $CloudPc 'managedDeviceId'
        AadDeviceId            = Get-PropertyValue $CloudPc 'aadDeviceId'
        ProvisioningPolicyId   = Get-PropertyValue $CloudPc 'provisioningPolicyId'
        ProvisioningPolicyName = Get-PropertyValue $CloudPc 'provisioningPolicyName'
        ServicePlanName        = Get-PropertyValue $CloudPc 'servicePlanName'
        ImageDisplayName       = Get-PropertyValue $CloudPc 'imageDisplayName'
        Region                 = Get-PropertyValue $CloudPc 'deviceRegionName'
        ProvisionedDateTime    = Get-PropertyValue $CloudPc 'provisionedDateTime'
        LastModifiedDateTime   = Get-PropertyValue $CloudPc 'lastModifiedDateTime'
    }
}

function Get-W365CloudPc {
    <#
    .SYNOPSIS
        Gets Cloud PC(s) with provisioning status from Microsoft Graph (beta).
    .DESCRIPTION
        Returns nothing (no error) when the Cloud PC does not exist yet, which is normal
        for the first few minutes after a license / provisioning policy assignment.
    #>
    [CmdletBinding(DefaultParameterSetName = 'ByUser')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'ById')]
        [string]$CloudPcId,

        [Parameter(Mandatory, ParameterSetName = 'ByUser')]
        [string]$UserPrincipalName,

        [Parameter(ParameterSetName = 'ByUser')]
        [string]$ProvisioningPolicyId
    )

    if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $uri = '{0}/{1}?$select={2}' -f $script:CloudPcBaseUri, [uri]::EscapeDataString($CloudPcId), $script:CloudPcSelect
        try {
            $pc = Invoke-MgGraphRequest -Method GET -Uri $uri -Headers $script:GraphHeaders -OutputType PSObject -ErrorAction Stop
        }
        catch {
            if (Test-GraphNotFound $_) { return }
            throw
        }
        return (ConvertTo-CloudPcSummary $pc)
    }

    $upn = $UserPrincipalName.Replace("'", "''")
    $filter = [uri]::EscapeDataString("userPrincipalName eq '$upn'").Replace("'", '%27')
    $uri = '{0}?$filter={1}&$select={2}' -f $script:CloudPcBaseUri, $filter, $script:CloudPcSelect

    while ($uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $uri -Headers $script:GraphHeaders -OutputType PSObject -ErrorAction Stop
        foreach ($pc in @(Get-PropertyValue $page 'value')) {
            if ($null -eq $pc) { continue }
            # Graph $filter is case-insensitive for UPN, but keep a client-side guard.
            if ((Get-PropertyValue $pc 'userPrincipalName') -ne $UserPrincipalName) { continue }
            if ($ProvisioningPolicyId -and (Get-PropertyValue $pc 'provisioningPolicyId') -ne $ProvisioningPolicyId) { continue }
            ConvertTo-CloudPcSummary $pc
        }
        $uri = Get-PropertyValue $page '@odata.nextLink'
    }
}

function Get-W365ProvisioningOutcome {
    <#
    .SYNOPSIS
        Classifies a set of Cloud PCs as Ready, Failed, or Pending.
    #>
    [CmdletBinding()]
    param(
        [AllowEmptyCollection()]
        [object[]]$CloudPc = @(),
        [switch]$FailOnWarnings,
        [switch]$TreatRetiringAsFailed
    )

    $ready = if ($FailOnWarnings) { @('provisioned') } else { $script:ReadyStatuses }
    $failed = @('failed')
    if ($FailOnWarnings) { $failed += 'provisionedWithWarnings' }
    if ($TreatRetiringAsFailed) { $failed += $script:RetiringStatuses }

    $items = @($CloudPc | Where-Object { $null -ne $_ })
    if ($items.Count -eq 0) { return 'Pending' }
    if (@($items | Where-Object { $failed -contains $_.Status }).Count -gt 0) { return 'Failed' }
    if (@($items | Where-Object { $ready -notcontains $_.Status }).Count -eq 0) { return 'Ready' }
    return 'Pending'
}

function Wait-W365CloudPcProvisioning {
    <#
    .SYNOPSIS
        Polls Microsoft Graph until a Cloud PC is provisioned, failed, or the timeout is hit.
    .DESCRIPTION
        By user: waits until every non-retiring Cloud PC for the user (optionally scoped to a
        provisioning policy) is provisioned. Cloud PCs in grace period / deprovisioning are
        ignored so a resize or license swap doesn't block on the old device.
        By id: waits on that specific Cloud PC; grace period / deprovisioning count as failed.

        Returns one result object with Outcome = Ready | Failed | TimedOut.
        Requires an existing Microsoft Graph connection (Connect-MgGraph) with CloudPC.Read.All.
    #>
    [CmdletBinding(DefaultParameterSetName = 'ByUser')]
    param(
        [Parameter(Mandatory, ParameterSetName = 'ById')]
        [string]$CloudPcId,

        [Parameter(Mandatory, ParameterSetName = 'ByUser')]
        [string]$UserPrincipalName,

        [Parameter(ParameterSetName = 'ByUser')]
        [string]$ProvisioningPolicyId,

        [ValidateRange(1, 1440)]
        [int]$TimeoutMinutes = 90,

        [ValidateRange(5, 3600)]
        [int]$PollIntervalSeconds = 60,

        [switch]$FailOnWarnings,

        [ValidateRange(1, 100)]
        [int]$MaxConsecutiveErrors = 5
    )

    $lookup = @{}
    if ($PSCmdlet.ParameterSetName -eq 'ById') {
        $lookup.CloudPcId = $CloudPcId
        $target = "Cloud PC $CloudPcId"
    }
    else {
        $lookup.UserPrincipalName = $UserPrincipalName
        if ($ProvisioningPolicyId) { $lookup.ProvisioningPolicyId = $ProvisioningPolicyId }
        $target = "Cloud PC(s) for $UserPrincipalName"
        if ($ProvisioningPolicyId) { $target += " (policy $ProvisioningPolicyId)" }
    }

    $timeout = [timespan]::FromMinutes($TimeoutMinutes)
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $attempt = 0
    $consecutiveErrors = 0
    $lastSnapshot = $null
    $current = @()

    Write-Host ("[{0:HH:mm:ss}] Waiting for {1} (timeout {2} min, poll every {3}s)" -f (Get-Date), $target, $TimeoutMinutes, $PollIntervalSeconds)

    while ($true) {
        $attempt++
        $polled = $false
        try {
            $all = @(Get-W365CloudPc @lookup)
            $consecutiveErrors = 0
            $polled = $true
        }
        catch {
            $consecutiveErrors++
            Write-Warning ("Graph call failed ({0}/{1}): {2}" -f $consecutiveErrors, $MaxConsecutiveErrors, $_)
            if ($consecutiveErrors -ge $MaxConsecutiveErrors) { throw }
        }

        if ($polled) {
            if ($PSCmdlet.ParameterSetName -eq 'ById') {
                $current = $all
            }
            else {
                $current = @($all | Where-Object { $script:RetiringStatuses -notcontains $_.Status })
            }

            $outcome = Get-W365ProvisioningOutcome -CloudPc $current -FailOnWarnings:$FailOnWarnings `
                -TreatRetiringAsFailed:($PSCmdlet.ParameterSetName -eq 'ById')

            $snapshot = 'not found yet'
            if ($current.Count -gt 0) {
                $snapshot = ($current | ForEach-Object {
                        $name = $_.DisplayName
                        if (-not $name) { $name = $_.Id }
                        '{0}={1}' -f $name, $_.Status
                    }) -join ', '
            }
            if ($snapshot -ne $lastSnapshot) {
                Write-Host ("[{0:HH:mm:ss}] {1}" -f (Get-Date), $snapshot)
                $lastSnapshot = $snapshot
            }
            Write-Verbose ("Poll #{0} -> {1}" -f $attempt, $outcome)

            if ($outcome -ne 'Pending') {
                return New-WaitResult -Outcome $outcome -CloudPc $current -Attempts $attempt -Elapsed (Get-ElapsedTime $stopwatch)
            }
        }

        if (((Get-ElapsedTime $stopwatch) + [timespan]::FromSeconds($PollIntervalSeconds)) -gt $timeout) {
            return New-WaitResult -Outcome 'TimedOut' -CloudPc $current -Attempts $attempt -Elapsed (Get-ElapsedTime $stopwatch)
        }
        Start-Sleep -Seconds $PollIntervalSeconds
    }
}

function Get-ElapsedTime {
    param([System.Diagnostics.Stopwatch]$Stopwatch)
    $Stopwatch.Elapsed
}

function New-WaitResult {
    param([string]$Outcome, [object[]]$CloudPc, [int]$Attempts, [timespan]$Elapsed)
    [pscustomobject]@{
        Outcome        = $Outcome
        Ready          = ($Outcome -eq 'Ready')
        ElapsedMinutes = [math]::Round($Elapsed.TotalMinutes, 1)
        Attempts       = $Attempts
        CloudPCs       = @($CloudPc)
    }
}

Export-ModuleMember -Function Get-W365CloudPc, Get-W365ProvisioningOutcome, Wait-W365CloudPcProvisioning
