# graph

Microsoft Graph scripts for Windows 365 automation. These are run from an admin workstation, pipeline or Azure Automation, not deployed to devices.

| Folder | What it does |
|---|---|
| [Wait-CloudPcProvisioning](Wait-CloudPcProvisioning) | Polls Graph until a Cloud PC is provisioned, fails, or times out. Exit codes: `0` Ready, `1` Failed, `2` TimedOut, `3` Error. |
