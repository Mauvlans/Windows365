# Windows 365 Cloud PC provisioning wait (Microsoft Graph)

Polls Microsoft Graph until a Windows 365 Cloud PC is provisioned, then returns.

- `Wait-CloudPcProvisioning.ps1`: runner script. Handles Graph auth and sets exit codes.
- `CloudPcProvisioning.psm1`: reusable functions (`Get-W365CloudPc`, `Wait-W365CloudPcProvisioning`, `Get-W365ProvisioningOutcome`).

## Requirements

- `Microsoft.Graph.Authentication` module (`Install-Module Microsoft.Graph.Authentication -Scope CurrentUser`)
- Graph permission `CloudPC.Read.All` (delegated or application). For delegated sign-in, the user also needs a Windows 365 / Intune admin role that can read Cloud PCs.

> Cloud PC `status` and `statusDetail` are only available on the Graph **beta** endpoint (v1.0 no longer returns them), so this calls
> `GET /beta/deviceManagement/virtualEndpoint/cloudPCs` with `Prefer: include-unknown-enum-members` so newer states like `preparing` and `movingRegion` come back.

## Usage

```powershell
# Interactive sign-in; wait for a user's Cloud PC
.\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com

# Scope to one provisioning policy, fail on warnings, poll every 2 min for up to 3 h
.\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com -ProvisioningPolicyId <policyId> `
    -FailOnWarnings -PollIntervalSeconds 120 -TimeoutMinutes 180

# App-only (certificate) for pipelines / Azure Automation
.\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com `
    -TenantId contoso.onmicrosoft.com -ClientId <appId> -CertificateThumbprint <thumbprint>

# Managed identity, or reuse an existing Connect-MgGraph session
.\Wait-CloudPcProvisioning.ps1 -CloudPcId <cloudPcId> -UseManagedIdentity
.\Wait-CloudPcProvisioning.ps1 -CloudPcId <cloudPcId> -UseExistingConnection
```

Client secrets are also supported: `-TenantId -ClientId -ClientSecret (Read-Host -AsSecureString)`. Use `-Environment USGov` for GCC High / US Gov L4.

## Behavior

| Status | Result |
| --- | --- |
| `provisioned`, `provisionedWithWarnings` | **Ready** (warnings count as failed with `-FailOnWarnings`) |
| `failed` | **Failed**; `statusDetail` code and message are returned |
| Cloud PC not found yet, `notProvisioned`, `pendingProvision`, `provisioning`, `preparing`, and other states | Keep polling |
| `inGracePeriod`, `deprovisioning` | By user: ignored (the old device during a resize or license swap). By id: **Failed** |

- By user, it waits until **every** active Cloud PC that matches is ready.
- Transient Graph errors are retried. The script gives up after `-MaxConsecutiveErrors` (5) failures in a row.
- Exit codes: `0` Ready, `1` Failed, `2` TimedOut, `3` Error (auth, Graph, or parameters).

Output object:

```powershell
$r = .\Wait-CloudPcProvisioning.ps1 -UserPrincipalName adele@contoso.com
$r.Outcome        # Ready | Failed | TimedOut
$r.CloudPCs       # Id, DisplayName, Status, StatusDetailCode/Message, ManagedDeviceName, ProvisioningPolicyName, Region, ProvisionedDateTime, ...
```

Using the module directly:

```powershell
Connect-MgGraph -Scopes CloudPC.Read.All
Import-Module .\CloudPcProvisioning.psm1
Get-W365CloudPc -UserPrincipalName adele@contoso.com        # one-shot status check
Wait-W365CloudPcProvisioning -UserPrincipalName adele@contoso.com
```
