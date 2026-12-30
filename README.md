Adobe Acrobat Reader Automated Installer

Keep Acrobat Reader current without tracking version numbers. This PowerShell script gets the latest 32-bit English release for Windows 11 from Adobe's download page, verifies Adobe's digital signature and installs it silently.

Always current: picks up new versions automatically
Hands-off: installs with no user prompts
Verified: rejects installers without a valid Adobe signature
Traceable: logs each run to C:\Temp

Commands

Download and silently install (run as SYSTEM or administrator):

```powershell
.\Get-AdobeReader.ps1
```

Download only:

```powershell
.\Get-AdobeReader.ps1 -DownloadOnly
```

Save to a different folder:

```powershell
.\Get-AdobeReader.ps1 -Destination "D:\Installers"
```

Unblock the script if Windows flags it as downloaded from the internet:

```powershell
Unblock-File .\Get-AdobeReader.ps1
```

Requires Microsoft Edge. Changes to Adobe's download page may require script updates.
