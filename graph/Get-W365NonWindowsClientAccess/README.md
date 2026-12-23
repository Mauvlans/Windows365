# Who connects to Cloud PCs from macOS, iOS and Android

`Get-W365NonWindowsClientAccess.ps1` reports which users connect to Windows 365 Cloud PCs from non-Windows clients (macOS, iOS/iPadOS, Android), which client app and OS version they used, and which Cloud PC each session went to. It is read-only and changes nothing in the tenant.

## Requirements

- `Microsoft.Graph.Authentication` module (`Install-Module Microsoft.Graph.Authentication -Scope CurrentUser`), PowerShell 5.1 or 7.x
- Graph permissions (delegated or application): `AuditLog.Read.All`, `CloudPC.Read.All`, `Directory.Read.All`
- For delegated sign-in, an Entra role that can read sign-in logs, such as Reports Reader, Security Reader or Global Reader
- Entra ID P1 or P2 for 30 days of sign-in logs (the free tier keeps 7)

## Usage

```powershell
# Interactive sign-in, last 30 days, macOS + iOS + Android
.\Get-W365NonWindowsClientAccess.ps1

# Last 7 days, Macs only, CSVs into a chosen folder
.\Get-W365NonWindowsClientAccess.ps1 -Days 7 -Platform macOS -OutputFolder C:\Reports\W365Clients

# App-only (certificate) for pipelines / Azure Automation
.\Get-W365NonWindowsClientAccess.ps1 -TenantId contoso.onmicrosoft.com -ClientId <appId> -CertificateThumbprint <thumbprint>

# Reuse an existing Connect-MgGraph session (client secret, managed identity, ...)
.\Get-W365NonWindowsClientAccess.ps1 -UseExistingConnection
```

| Parameter | Default | Notes |
| --- | --- | --- |
| `-Days` | `30` | 1-30. Sign-in logs only go back 30 days. |
| `-Platform` | `macOS, iOS, Android` | Any subset. iPadOS is reported as iOS. |
| `-OutputFolder` | `.\W365ClientOS-<timestamp>` | Created if missing. |
| `-IncludeUsersWithoutCloudPc` | off | Also list users with non-Windows AVD sign-ins who don't own a Cloud PC. |
| `-InferenceWindowMinutes` | `15` | Time window for matching sessions when SSO is off (see below). |

## Output

The summary is written to the console and returned as objects. Three CSVs (ISO 8601 UTC timestamps) are written to `-OutputFolder`:

| File | One row per | Key columns |
| --- | --- | --- |
| `UserSummary.csv` | user | Platforms, ClientApps, OsVersions, CloudPcsUsed, SessionsMatched, ExactSessions, FirstSeenUtc, LastSeenUtc, OwnedCloudPcs |
| `Sessions.csv` | Cloud PC session from a non-Windows client | CloudPcName, SessionStartUtc/EndUtc, UsageHours, Platform, OsVersion, ClientApp, ClientIp, Gateway, MatchType |
| `SignIns.csv` | sign-in event used as evidence | TimeUtc, Platform, OsVersion, ClientApp, Resource, IpAddress, City/Country, ClientManaged, ClientCompliant, CorrelationId, UserAgent |

## How it works

The Windows 365 connection reports in Graph don't record the client operating system, so the script combines three sources:

1. **Cloud PC inventory:** `GET /beta/deviceManagement/virtualEndpoint/cloudPCs` gives each Cloud PC and its owner.
2. **Entra sign-in logs:** `GET /beta/auditLogs/signIns`. Successful interactive **and** non-interactive sign-ins (Windows App tokens are almost all non-interactive) to:
   - **Azure Virtual Desktop** (`9cdead84-a844-4324-93f2-b2e6bb768d07`): Windows App feed and broker
   - **Windows Cloud Login** (`270efc09-cd0d-444b-a71f-39af4910ec45`): the per-connection SSO token

   These are filtered server-side on `deviceDetail/operatingSystem`, so only non-Windows clients are downloaded.
3. **Cloud PC connection history:** `POST /beta/deviceManagement/virtualEndpoint/reports/getRemoteConnectionHistoricalReports`, only for Cloud PCs owned by users found in step 2.

**Matching sessions to clients:**
- **Exact (SSO correlationId):** the report's `ActivityId` is the same value as the `correlationId` of the Windows Cloud Login sign-in for that connection. This requires [single sign-on](https://learn.microsoft.com/windows-365/enterprise/configure-single-sign-on) to be enabled on the provisioning policy.
- **Inferred (user + client IP + time):** without SSO there is no Windows Cloud Login token. The script then looks for a non-Windows sign-in by the same user, from the session's client IP, within `-InferenceWindowMinutes` before the session started. Treat these rows as likely rather than certain: a user with a Mac and a Windows PC on the same network can be misattributed.

## Limits

- The client OS is whatever Entra recorded for the token request. If someone uses the Windows App web client in Safari on an iPad, it can show up as macOS.
- macOS versions come from the native app's MSAL user agent. Browser-style user agents always report `10.15.7`, so the script leaves those versions blank.
- The Azure Virtual Desktop resource is shared with AVD host pools. By default only users who own a Cloud PC are reported.
- A sign-in can appear in `SignIns.csv` before its session shows up in the connection history report, which lags behind live connections.
- Users who reached the Cloud PC but whose session isn't in the report window will appear in `UserSummary.csv` with `SessionsMatched = 0`.
