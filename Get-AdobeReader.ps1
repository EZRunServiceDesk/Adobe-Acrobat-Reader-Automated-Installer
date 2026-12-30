<#
.SYNOPSIS
    Gets the Reader download link from https://get.adobe.com/reader/enterprise/,
    downloads it to C:\Temp and installs it silently.

.DESCRIPTION
    Opens the page in Microsoft Edge (headless), selects Operating system,
    Language and the newest Version, clicks Download and captures the URL the
    page produces. No Selenium or driver is needed. Run as SYSTEM or Administrator.
    A log is written to <Destination>\Get-AdobeReader.log.
    Clicking Download accepts Adobe's Terms and Conditions.

.EXAMPLE
    .\Get-AdobeReader.ps1
.EXAMPLE
    .\Get-AdobeReader.ps1 -DownloadOnly
#>
[CmdletBinding()]
param(
    [string]$OperatingSystem = 'Windows 11',   # text shown in the drop-down
    [string]$Language        = 'English',      # text shown in the drop-down
    [string]$Destination     = 'C:\Temp',
    [switch]$DownloadOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$pageUrl = 'https://get.adobe.com/reader/enterprise/'

if (-not $DownloadOnly) {
    $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Error 'Run this script as Administrator to install (or use -DownloadOnly).'
        exit 1
    }
}

# ---------- Minimal Edge DevTools client ----------
$script:id = 0
$script:downloadUrl = $null

function Receive-Cdp {
    $buffer = New-Object byte[] 65536
    $stream = New-Object IO.MemoryStream
    do {
        $segment = New-Object 'ArraySegment[byte]' -ArgumentList (,$buffer)
        $task = $script:socket.ReceiveAsync($segment, [Threading.CancellationToken]::None)
        if (-not $task.Wait(60000)) { throw 'Edge stopped responding.' }
        $stream.Write($buffer, 0, $task.Result.Count)
    } until ($task.Result.EndOfMessage)

    $message = [Text.Encoding]::UTF8.GetString($stream.ToArray()) | ConvertFrom-Json
    if ($message.method -eq 'Browser.downloadWillBegin') { $script:downloadUrl = $message.params.url }
    $message
}

function Send-Cdp([string]$Method, [hashtable]$Params = @{}, [string]$Session) {
    $script:id++
    $request = @{ id = $script:id; method = $Method; params = $Params }
    if ($Session) { $request.sessionId = $Session }
    $bytes = [Text.Encoding]::UTF8.GetBytes(($request | ConvertTo-Json -Depth 5 -Compress))
    $segment = New-Object 'ArraySegment[byte]' -ArgumentList (,$bytes)
    $null = $script:socket.SendAsync($segment, 'Text', $true, [Threading.CancellationToken]::None).GetAwaiter().GetResult()

    do { $reply = Receive-Cdp } until ($reply.id -eq $script:id)
    if ($reply.error) { throw "$Method failed: $($reply.error.message)" }
    $reply.result
}

# Run JavaScript in the page until it returns something, or time out
function Wait-Page([string]$Script, [string]$Step, [int]$Seconds = 45) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    do {
        try {
            $r = Send-Cdp 'Runtime.evaluate' @{ expression = $Script; returnByValue = $true } $script:session
            if ($r.result.value) { return $r.result.value }
        } catch { Write-Verbose $_.Exception.Message }   # page may still be loading
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    $dump = "JSON.stringify([...document.querySelectorAll('select')].map(s => [...s.options].map(o => o.text).slice(0, 8)))"
    $found = (Send-Cdp 'Runtime.evaluate' @{ expression = $dump; returnByValue = $true } $script:session).result.value
    throw "Timed out on step '$Step'. Drop-downs found on page: $found"
}

# Pick the newest drop-down option matching a regex, and tell the page it changed
function Select-Option([string]$Pattern, [string]$Step, [string]$Exclude = '(?!)') {
    $js = @"
(() => {
  const want = new RegExp($(ConvertTo-Json $Pattern), 'i');
  const skip = new RegExp($(ConvertTo-Json $Exclude), 'i');
  const hits = [...document.querySelectorAll('select')]
    .flatMap(s => [...s.options].map(o => ({ s, o, t: o.text.trim() })))
    .filter(x => want.test(x.t) && !skip.test(x.t) && !x.s.disabled)
    .sort((a, b) => b.t.localeCompare(a.t, undefined, { numeric: true }));
  if (!hits.length) return null;
  const { s, o, t } = hits[0];
  Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value').set.call(s, o.value);
  s.dispatchEvent(new Event('input', { bubbles: true }));
  s.dispatchEvent(new Event('change', { bubbles: true }));
  return t;
})()
"@
    $text = Wait-Page $js $Step
    Write-Host "$Step : $text"
    Start-Sleep -Seconds 3      # let the next drop-down refresh
}

# ---------- Main ----------
$edge = $null
$script:socket = $null
$profileDir = Join-Path $env:TEMP "edge-adobe-$([guid]::NewGuid())"
$exitCode = 0
$isSystem = [Security.Principal.WindowsIdentity]::GetCurrent().IsSystem

New-Item -ItemType Directory -Path $Destination -Force | Out-Null
Start-Transcript -Path (Join-Path $Destination 'Get-AdobeReader.log') -Append | Out-Null

try {
    $edgeExe = "${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe" |
        Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $edgeExe) { throw 'Microsoft Edge was not found.' }

    $edgeArgs = @('--remote-debugging-port=0', "--user-data-dir=`"$profileDir`"", '--no-first-run', '--do-not-de-elevate')
    $edgeArgs += '--headless=new'
    # Edge's sandbox generally can't run as SYSTEM
    if ($isSystem) { $edgeArgs += '--no-sandbox' }
    $edge = Start-Process -FilePath $edgeExe -ArgumentList ($edgeArgs + 'about:blank') -PassThru -RedirectStandardError "$profileDir.log"

    # Edge writes its debugging port to this file
    $portFile = Join-Path $profileDir 'DevToolsActivePort'
    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-Path $portFile)) {
        if ((Get-Date) -gt $deadline) { throw 'Edge did not start remote debugging (it may be blocked by policy).' }
        Start-Sleep -Milliseconds 300
    }
    Start-Sleep -Milliseconds 500
    $port, $path = Get-Content $portFile

    $script:socket = New-Object Net.WebSockets.ClientWebSocket
    $null = $script:socket.ConnectAsync([uri]"ws://127.0.0.1:$port$path", [Threading.CancellationToken]::None).GetAwaiter().GetResult()

    # Report downloads (the URL) but don't let Edge save them
    $null = Send-Cdp 'Browser.setDownloadBehavior' @{ behavior = 'deny'; eventsEnabled = $true }
    $target = Send-Cdp 'Target.createTarget' @{ url = $pageUrl }
    $script:session = (Send-Cdp 'Target.attachToTarget' @{ targetId = $target.targetId; flatten = $true }).sessionId

    Select-Option "^$([regex]::Escape($OperatingSystem))$" 'Operating system'
    Select-Option "^$([regex]::Escape($Language))$" 'Language'

    # Newest 32-bit entry, whatever its version number is
    Select-Option 'Reader.*\d{4}\.\d+\.\d+' 'Version' '64\s*-?\s*bit'

    $click = "(() => { const b = [...document.querySelectorAll('button, a')].find(e => /^download( acrobat( reader)?)?$/i.test(e.textContent.trim()) && !e.disabled); if (!b) return null; b.click(); return true; })()"
    $null = Wait-Page $click 'Download button'

    $deadline = (Get-Date).AddSeconds(60)
    while (-not $script:downloadUrl) {
        if ((Get-Date) -gt $deadline) { throw 'The page did not start a download. See the log for details.' }
        Start-Sleep -Milliseconds 500
        $null = Send-Cdp 'Browser.getVersion'     # also reads pending events
    }

    $url = [uri]$script:downloadUrl
    Write-Host "URL from page: $url"
    if ($url.Scheme -notin 'http', 'https' -or $url.Host -notmatch '(^|\.)adobe\.com$') {
        throw "Unexpected download address: $url"
    }

    $outFile = Join-Path $Destination (Split-Path $url.AbsolutePath -Leaf)
    Invoke-WebRequest -Uri $url -OutFile $outFile -UseBasicParsing

    $signature = Get-AuthenticodeSignature -FilePath $outFile
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'Adobe') {
        Remove-Item $outFile -Force
        throw "Signature check failed ($($signature.Status)). The file was deleted."
    }
    Write-Host "Saved to $outFile" -ForegroundColor Green

    if (-not $DownloadOnly) {
        Write-Host 'Installing silently...'
        $process = Start-Process -FilePath $outFile -ArgumentList '/sAll /rs /msi EULA_ACCEPT=YES' -Wait -PassThru
        $exitCode = $process.ExitCode
        if ($exitCode -eq 0) { Write-Host 'Install complete.' -ForegroundColor Green }
        elseif ($exitCode -in 1641, 3010) { Write-Warning "Installed. Reboot required (exit code $exitCode)." }
        else { throw "Installer failed with exit code $exitCode." }
    }
}
catch {
    Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red
    if ($exitCode -eq 0) { $exitCode = 1 }
}
finally {
    if ($script:socket -and $script:socket.State -eq 'Open') {
        try { $null = Send-Cdp 'Browser.close' } catch { Write-Verbose 'Edge already closed.' }
    }
    if ($edge -and -not $edge.WaitForExit(5000)) { Stop-Process -Id $edge.Id -Force -ErrorAction SilentlyContinue }
    Remove-Item $profileDir, "$profileDir.log" -Recurse -Force -ErrorAction SilentlyContinue
    Stop-Transcript | Out-Null
}
exit $exitCode
