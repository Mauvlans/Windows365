<#
.SYNOPSIS
    Waits for a Windows 365 Cloud PC to finish provisioning via Microsoft Graph and returns when it's ready.

.DESCRIPTION
    Connects to Microsoft Graph (CloudPC.Read.All), polls
    GET /beta/deviceManagement/virtualEndpoint/cloudPCs, and returns a result object once the
    Cloud PC reaches 'provisioned' (or 'provisionedWithWarnings'), fails, or the timeout is hit.

    Exit codes: 0 = Ready, 1 = Failed, 2 = TimedOut, 3 = Error (auth / Graph / parameters).

.EXAMPLE
    # Interactive (delegated) sign-in, wait on a user's Cloud PC
    .\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com

.EXAMPLE
    # App-only with a certificate, scoped to one provisioning policy, for automation
    .\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com `
        -ProvisioningPolicyId 7ed725ad-0a00-4117-b557-d965c373ffff `
        -TenantId contoso.onmicrosoft.com -ClientId <appId> -CertificateThumbprint <thumbprint>

.EXAMPLE
    # Reuse an existing Connect-MgGraph session and wait on a specific Cloud PC id
    .\Wait-CloudPcProvisioning.ps1 -CloudPcId 662009bc-7732-4f6f-8726-25883518ffff -UseExistingConnection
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

    # Treat 'provisionedWithWarnings' as a failure instead of ready.
    [switch]$FailOnWarnings,

    # --- Authentication (pick one; default is interactive delegated sign-in) ---
    [string]$TenantId,
    [string]$ClientId,
    [string]$CertificateThumbprint,
    [securestring]$ClientSecret,
    [switch]$UseManagedIdentity,
    [switch]$UseExistingConnection,

    # Graph cloud, e.g. Global or USGov (Windows 365 Graph APIs are available in Global and US Gov L4).
    [string]$Environment = 'Global',

    # Disconnect from Graph when finished (ignored with -UseExistingConnection).
    [switch]$Disconnect
)

$ErrorActionPreference = 'Stop'
$requiredScope = 'CloudPC.Read.All'

function Connect-CloudPcGraph {
    if ($UseExistingConnection) {
        if (-not (Get-MgContext)) { throw 'No existing Microsoft Graph connection. Run Connect-MgGraph first or drop -UseExistingConnection.' }
        return
    }

    $connect = @{ Environment = $Environment; NoWelcome = $true }
    if ($UseManagedIdentity) {
        $connect.Identity = $true
        if ($ClientId) { $connect.ClientId = $ClientId }  # user-assigned managed identity
    }
    elseif ($CertificateThumbprint) {
        if (-not $TenantId -or -not $ClientId) { throw '-CertificateThumbprint requires -TenantId and -ClientId.' }
        $connect.TenantId = $TenantId
        $connect.ClientId = $ClientId
        $connect.CertificateThumbprint = $CertificateThumbprint
    }
    elseif ($ClientSecret) {
        if (-not $TenantId -or -not $ClientId) { throw '-ClientSecret requires -TenantId and -ClientId.' }
        $connect.TenantId = $TenantId
        $connect.ClientSecretCredential = New-Object System.Management.Automation.PSCredential($ClientId, $ClientSecret)
    }
    else {
        $connect.Scopes = @($requiredScope)
        if ($TenantId) { $connect.TenantId = $TenantId }
        if ($ClientId) { $connect.ClientId = $ClientId }
    }
    Connect-MgGraph @connect | Out-Null
}

$exitCode = 3
try {
    if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
        throw 'Microsoft.Graph.Authentication module not found. Install it with: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser'
    }
    Import-Module Microsoft.Graph.Authentication
    Import-Module (Join-Path $PSScriptRoot 'CloudPcProvisioning.psm1') -Force

    Connect-CloudPcGraph

    $ctx = Get-MgContext
    if ($ctx.AuthType -eq 'Delegated' -and $ctx.Scopes -and
        -not ($ctx.Scopes | Where-Object { $_ -in @('CloudPC.Read.All', 'CloudPC.ReadWrite.All') })) {
        Write-Warning "Current Graph session lacks $requiredScope; calls will likely return 403."
    }

    $wait = @{
        TimeoutMinutes      = $TimeoutMinutes
        PollIntervalSeconds = $PollIntervalSeconds
        FailOnWarnings      = $FailOnWarnings
    }
    if ($PSCmdlet.ParameterSetName -eq 'ById') { $wait.CloudPcId = $CloudPcId }
    else {
        $wait.UserPrincipalName = $UserPrincipalName
        if ($ProvisioningPolicyId) { $wait.ProvisioningPolicyId = $ProvisioningPolicyId }
    }

    $result = Wait-W365CloudPcProvisioning @wait

    switch ($result.Outcome) {
        'Ready' {
            Write-Host ("Cloud PC ready after {0} min." -f $result.ElapsedMinutes) -ForegroundColor Green
            $exitCode = 0
        }
        'Failed' {
            foreach ($pc in $result.CloudPCs) {
                Write-Host ("{0}: {1} {2} {3}" -f $pc.DisplayName, $pc.Status, $pc.StatusDetailCode, $pc.StatusDetailMessage) -ForegroundColor Red
            }
            $exitCode = 1
        }
        'TimedOut' {
            Write-Host ("Timed out after {0} min; Cloud PC not ready yet." -f $result.ElapsedMinutes) -ForegroundColor Yellow
            $exitCode = 2
        }
    }
    $result
}
catch {
    Write-Error $_ -ErrorAction Continue
    $exitCode = 3
}
finally {
    if ($Disconnect -and -not $UseExistingConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}

exit $exitCode
