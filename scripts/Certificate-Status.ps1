#Requires -Version 5.1

<#
.SYNOPSIS
Shows certificate automation, renewal, and HTTP port 80 status.

.DESCRIPTION
Designed for the nginx certificate controller (normally 192.168.178.185).
It reports:
  - Certificate Health activity and the Certificate Reconciliation task
  - The active nginx leaf certificate, issue date, expiry, and remaining lifetime
  - The simple-acme daily check schedule and configured renewal window
  - An end-to-end external test of the HTTP-01 renewal path on port 80

.NOTES
Version 1.2.6 - reports renewal timing from simple-acme settings and verifies
the active certificate, health, reconciliation, and public HTTP-01 path. The
normal non-elevated check does not inspect the SYSTEM-owned simple-acme task.
Check-Host is used automatically when the primary external test is unavailable.
#>

[CmdletBinding()]
param(
    [string]$CertificatePath,
    [string]$CertificateHost,
    [ValidateRange(5, 30)]
    [int]$TimeoutSeconds = 10
)

$ErrorActionPreference = 'Stop'

function Get-LeafCertificate {
    param([Parameter(Mandatory)][string]$Path)

    $pem = Get-Content -LiteralPath $Path -Raw
    $match = [regex]::Match(
        $pem,
        '-----BEGIN CERTIFICATE-----(?<Body>.*?)-----END CERTIFICATE-----',
        [System.Text.RegularExpressions.RegexOptions]::Singleline
    )

    if (-not $match.Success) {
        throw "No PEM certificate was found in $Path"
    }

    $base64 = $match.Groups['Body'].Value -replace '\s', ''
    $bytes = [Convert]::FromBase64String($base64)
    return New-Object System.Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (,$bytes)
}

function Test-AcmePort80Reachability {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][int]$TimeoutSeconds
    )

    $listenerJob = $null
    try {
        # Windows PowerShell 5.1 may otherwise negotiate an obsolete TLS version.
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

        $publicIpSource = 'networktools.dev'
        try {
            $publicAddress = Invoke-RestMethod `
                -Uri 'https://api.networktools.dev/v1/ip' `
                -UseBasicParsing `
                -TimeoutSec $TimeoutSeconds
        }
        catch {
            $publicIpSource = 'Check-Host fallback'
            $publicAddress = Invoke-RestMethod `
                -Uri 'https://api.check-host.cc/myip' `
                -UseBasicParsing `
                -TimeoutSec $TimeoutSeconds
        }

        if (-not $publicAddress.ip) {
            throw 'The external test service did not return the public IP address.'
        }

        $dnsAddresses = @(
            Resolve-DnsName -Name $HostName -Type A -DnsOnly -ErrorAction Stop |
                Where-Object IPAddress |
                Select-Object -ExpandProperty IPAddress -Unique
        )
        if ([string]$publicAddress.ip -notin $dnsAddresses) {
            return [PSCustomObject]@{
                Result      = 'FAIL'
                HostName    = $HostName
                PublicIP    = $publicAddress.ip
                Explanation = "$HostName resolves to $($dnsAddresses -join ', '), but this network uses public IP $($publicAddress.ip). Let's Encrypt would reach the wrong address."
            }
        }

        # This temporary listener imitates the simple-acme self-hosting listener.
        # It exists only for this test and is always removed in the finally block.
        # Leave enough time for the fallback service to dispatch a remote node.
        $listenerJob = Start-Job -ArgumentList ($TimeoutSeconds + 15) -ScriptBlock {
            param($WaitSeconds)
            $listener = $null
            $client = $null
            try {
                $listener = New-Object System.Net.Sockets.TcpListener(
                    [System.Net.IPAddress]::Any,
                    80
                )
                $listener.Start()
                [PSCustomObject]@{ Event = 'Listening'; Detail = 'Temporary listener started.' }

                $pending = $listener.BeginAcceptTcpClient($null, $null)
                if (-not $pending.AsyncWaitHandle.WaitOne($WaitSeconds * 1000, $false)) {
                    [PSCustomObject]@{ Event = 'Timeout'; Detail = 'No external connection arrived.' }
                    return
                }

                $client = $listener.EndAcceptTcpClient($pending)
                $remoteAddress = [string]$client.Client.RemoteEndPoint
                $body = 'Certificate renewal port 80 test succeeded.'
                $response = "HTTP/1.1 200 OK`r`nContent-Type: text/plain`r`nContent-Length: $([Text.Encoding]::ASCII.GetByteCount($body))`r`nConnection: close`r`n`r`n$body"
                $bytes = [Text.Encoding]::ASCII.GetBytes($response)
                $stream = $client.GetStream()
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush()

                [PSCustomObject]@{
                    Event  = 'Connected'
                    Detail = "External connection received from $remoteAddress"
                }
            }
            catch {
                [PSCustomObject]@{ Event = 'ListenFailed'; Detail = $_.Exception.Message }
            }
            finally {
                if ($client) { $client.Dispose() }
                if ($listener) { $listener.Stop() }
            }
        }

        Start-Sleep -Milliseconds 750
        $initialEvents = @(Receive-Job -Job $listenerJob -Keep)
        $listenFailure = $initialEvents | Where-Object Event -EQ 'ListenFailed' | Select-Object -First 1
        if ($listenFailure) {
            return [PSCustomObject]@{
                Result      = 'FAIL'
                HostName    = $HostName
                PublicIP    = $publicAddress.ip
                Explanation = "Port 80 could not be reserved for simple-acme: $($listenFailure.Detail)"
            }
        }

        $probeSource = 'networktools.dev'
        try {
            $probeUri = 'https://api.networktools.dev/v1/port-test?port=80&ip=' +
                [Uri]::EscapeDataString([string]$publicAddress.ip)
            $probe = Invoke-RestMethod -Uri $probeUri -UseBasicParsing -TimeoutSec ($TimeoutSeconds + 5)
        }
        catch {
            $probeSource = 'Check-Host fallback'
            $probeBody = @{
                target  = $HostName
                port    = 80
                region  = @('DE')
                timeout = (($TimeoutSeconds + 5) * 1000)
            } | ConvertTo-Json
            $probe = Invoke-RestMethod `
                -Uri 'https://api.check-host.cc/tcp' `
                -Method Post `
                -ContentType 'application/json' `
                -Body $probeBody `
                -UseBasicParsing `
                -TimeoutSec ($TimeoutSeconds + 5)
            if (-not $probe.uuid) {
                throw 'Check-Host did not accept the external port test.'
            }
        }

        $null = Wait-Job -Job $listenerJob -Timeout ($TimeoutSeconds + 17)
        $listenerEvents = @(Receive-Job -Job $listenerJob -Keep)
        $connection = $listenerEvents | Where-Object Event -EQ 'Connected' | Select-Object -First 1

        if ($connection) {
            return [PSCustomObject]@{
                Result      = 'PASS'
                HostName    = $HostName
                PublicIP    = $publicAddress.ip
                Explanation = "The public Internet reached this computer on port 80 through $probeSource. HTTP-01 renewal can use this route. Public IP was checked through $publicIpSource."
            }
        }

        $externalStatus = if ($probe.status) { [string]$probe.status } else { 'UNKNOWN' }
        return [PSCustomObject]@{
            Result      = 'FAIL'
            HostName    = $HostName
            PublicIP    = $publicAddress.ip
            Explanation = "External result: $externalStatus. No connection reached this computer. Check router TCP 80 forwarding to 192.168.178.185 and Windows Firewall."
        }
    }
    catch {
        return [PSCustomObject]@{
            Result      = 'UNABLE TO TEST'
            HostName    = $HostName
            PublicIP    = '-'
            Explanation = "The external test service could not be used: $($_.Exception.Message)"
        }
    }
    finally {
        if ($listenerJob) {
            Stop-Job -Job $listenerJob -ErrorAction SilentlyContinue
            Remove-Job -Job $listenerJob -Force -ErrorAction SilentlyContinue
        }
    }
}

$healthLogPath = 'C:\nginx\logs\certificate-health.log'
$healthLogFile = Get-Item -LiteralPath $healthLogPath -ErrorAction SilentlyContinue
$healthLogLatest = 'No health log entry found.'
$healthLogAgeMinutes = $null
$healthLogIsRecent = $false

if ($healthLogFile) {
    $healthLogAgeMinutes = [Math]::Floor(((Get-Date) - $healthLogFile.LastWriteTime).TotalMinutes)
    $healthLogIsRecent = $healthLogAgeMinutes -le 15
    $healthLogLines = @(
        Get-Content -LiteralPath $healthLogPath -Tail 8 -ErrorAction SilentlyContinue
    )
    $latestNonEmptyLine = $healthLogLines |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        Select-Object -Last 1
    if ($latestNonEmptyLine) {
        $healthLogLatest = $latestNonEmptyLine.Trim()
    }
}

try {
    $task = Get-ScheduledTask -TaskName 'Certificate Reconciliation' -ErrorAction Stop
    $info = Get-ScheduledTaskInfo -TaskName 'Certificate Reconciliation' -ErrorAction Stop
    $reconciliationTask = [PSCustomObject]@{
        State      = $task.State
        LastResult = $info.LastTaskResult
        NextRun    = $info.NextRunTime
    }
}
catch {
    $reconciliationTask = [PSCustomObject]@{
        State      = 'Not readable'
        LastResult = '-'
        NextRun    = $null
    }
}

if (-not $CertificatePath) {
    $CertificatePath = 'C:\nginx\certstore\remote.selfip.net-chain.pem'
    if (-not (Test-Path -LiteralPath $CertificatePath)) {
        throw "The active nginx certificate was not found at $CertificatePath. Use -CertificatePath only after confirming the path in conf\sites-enabled."
    }
}

$certificate = Get-LeafCertificate -Path $CertificatePath
$now = Get-Date
$daysUntilExpiry = [Math]::Ceiling(($certificate.NotAfter.ToUniversalTime() - $now.ToUniversalTime()).TotalDays)
$validityDays = [Math]::Round(($certificate.NotAfter.ToUniversalTime() - $certificate.NotBefore.ToUniversalTime()).TotalDays, 1)

$renewalDays = $null
$renewalDaysRange = 0
$renewalMinimumValidDays = 7
$renewalWindowStart = $null
$renewalWindowEnd = $null
$daysUntilRenewalWindow = $null
$renewalSafetyMargin = $null
$startBoundary = $null
$randomDelay = $null
$serverScheduleEnabled = $true
$settingsPath = 'C:\tools\simple-acme\settings.json'

if (Test-Path -LiteralPath $settingsPath) {
    $settings = Get-Content -LiteralPath $settingsPath -Raw | ConvertFrom-Json
    if ($null -ne $settings.ScheduledTask.RenewalDays) {
        $renewalDays = [int]$settings.ScheduledTask.RenewalDays
        if ($null -ne $settings.ScheduledTask.RenewalDaysRange) {
            $renewalDaysRange = [Math]::Max(0, [int]$settings.ScheduledTask.RenewalDaysRange)
        }
        if ($null -ne $settings.ScheduledTask.RenewalMinimumValidDays) {
            $renewalMinimumValidDays = [int]$settings.ScheduledTask.RenewalMinimumValidDays
        }
        $renewalWindowEnd = $certificate.NotBefore.AddDays($renewalDays)
        $renewalWindowStart = $renewalWindowEnd.AddDays(-$renewalDaysRange)
        $daysUntilRenewalWindow = [Math]::Ceiling(($renewalWindowStart.ToUniversalTime() - $now.ToUniversalTime()).TotalDays)
        $renewalSafetyMargin = [Math]::Round(($certificate.NotAfter.ToUniversalTime() - $renewalWindowEnd.ToUniversalTime()).TotalDays, 1)
    }
    $startBoundary = [string]$settings.ScheduledTask.StartBoundary
    $randomDelay = [string]$settings.ScheduledTask.RandomDelay
    $serverScheduleEnabled = -not [bool]$settings.ScheduledTask.RenewalDisableServerSchedule
}

if (-not $CertificateHost) {
    $CertificateHost = $certificate.GetNameInfo(
        [System.Security.Cryptography.X509Certificates.X509NameType]::DnsName,
        $false
    )
}

$portStatus = Test-AcmePort80Reachability -HostName $CertificateHost -TimeoutSeconds $TimeoutSeconds

$certificateOkay = $daysUntilExpiry -ge 14
$healthTaskOkay = $healthLogIsRecent
$reconciliationTaskOkay = (
    $reconciliationTask.State -ne 'Not readable' -and
    $reconciliationTask.LastResult -eq 0
)

function Write-CheckResult {
    param(
        [Parameter(Mandatory)][ValidateSet('OK', 'INFO', 'ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )

    $color = switch ($Level) {
        'OK'    { 'Green' }
        'INFO'  { 'Yellow' }
        'ERROR' { 'Red' }
    }
    Write-Host ("[{0}] " -f $Level) -ForegroundColor $color -NoNewline
    Write-Host $Message
}

Write-Host ''
Write-Host 'Certificate renewal readiness - status script v1.2.5' -ForegroundColor Cyan
Write-Host '=====================================================' -ForegroundColor Cyan

$dateFormat = 'yyyy-MM-dd HH:mm:ss K'
Write-CheckResult 'INFO' ("Active nginx certificate file: {0}" -f $CertificatePath)
Write-CheckResult 'INFO' ("Certificate valid from (issued): {0}" -f $certificate.NotBefore.ToString($dateFormat))
Write-CheckResult 'INFO' ("Certificate expires: {0}; total validity: {1} day(s)." -f $certificate.NotAfter.ToString($dateFormat), $validityDays)

if ($certificateOkay) {
    Write-CheckResult 'OK' ("Certificate has {0} day(s) remaining." -f $daysUntilExpiry)
}
else {
    Write-CheckResult 'ERROR' ("Certificate has only {0} day(s) remaining." -f $daysUntilExpiry)
}

if ($null -ne $renewalWindowStart) {
    if ($renewalDaysRange -gt 0) {
        Write-CheckResult 'INFO' ("Configured renewal window: {0} through {1} ({2}-{3} days after issue)." -f $renewalWindowStart.ToString($dateFormat), $renewalWindowEnd.ToString($dateFormat), ($renewalDays - $renewalDaysRange), $renewalDays)
    }
    else {
        Write-CheckResult 'INFO' ("Configured renewal eligibility date: {0} ({1} days after issue)." -f $renewalWindowStart.ToString($dateFormat), $renewalDays)
    }
    if ($daysUntilRenewalWindow -gt 0) {
        Write-CheckResult 'INFO' ("The configured renewal window begins in {0} day(s), leaving approximately {1} day(s) before expiry." -f $daysUntilRenewalWindow, $renewalSafetyMargin)
    }
    elseif ($daysUntilRenewalWindow -eq 0) {
        Write-CheckResult 'INFO' ("The configured renewal window begins today, leaving approximately {0} day(s) before expiry." -f $renewalSafetyMargin)
    }
    else {
        Write-CheckResult 'INFO' ("The configured renewal window is open; it began {0} day(s) ago." -f [Math]::Abs($daysUntilRenewalWindow))
    }
    Write-CheckResult 'INFO' ("simple-acme checks daily from {0} with random delay up to {1}; minimum remaining validity is {2} day(s)." -f $startBoundary, $randomDelay, $renewalMinimumValidDays)
    if ($serverScheduleEnabled) {
        Write-CheckResult 'INFO' 'ACME Renewal Information (ARI) is enabled, so the server may request renewal before the configured date.'
    }
    else {
        Write-CheckResult 'INFO' 'ACME Renewal Information (ARI) scheduling is disabled in settings.json.'
    }
    Write-CheckResult 'INFO' 'Renewal timing is read from simple-acme settings.json; this normal status check does not query the SYSTEM-owned renewal task.'
}
else {
    Write-CheckResult 'INFO' 'The configured renewal window could not be calculated from settings.json.'
}

if ($healthLogFile) {
    $plainHealthResult = $healthLogLatest `
        -replace '^\s*\[[^\]]+\]\s*', '' `
        -replace '^\s*\[\s*(OK|INFO|WARNING|WARN|ERROR)\s*\]\s*', ''
    $shortHealthResult = if ($plainHealthResult.Length -gt 160) {
        $plainHealthResult.Substring(0, 157) + '...'
    }
    else {
        $plainHealthResult
    }
    if ($healthLogIsRecent) {
        Write-CheckResult 'OK' ("Certificate Health ran {0} minute(s) ago. Latest: {1}" -f $healthLogAgeMinutes, $shortHealthResult)
    }
    else {
        Write-CheckResult 'ERROR' ("Certificate Health log is stale; last updated {0} minute(s) ago at {1}." -f $healthLogAgeMinutes, $healthLogFile.LastWriteTime)
    }
}
else {
    Write-CheckResult 'ERROR' 'Certificate Health log was not found.'
}

if ($reconciliationTaskOkay) {
    Write-CheckResult 'OK' ("Certificate Reconciliation is {0}; last result was 0 and next run is {1}." -f $reconciliationTask.State, $reconciliationTask.NextRun)
}
else {
    Write-CheckResult 'ERROR' ("Certificate Reconciliation is not healthy. State: {0}; last result: {1}." -f $reconciliationTask.State, $reconciliationTask.LastResult)
}

switch ($portStatus.Result) {
    'PASS' {
        Write-CheckResult 'OK' 'Public port 80 reached this computer; the HTTP-01 renewal route is available.'
    }
    'FAIL' {
        Write-CheckResult 'ERROR' $portStatus.Explanation
    }
    default {
        Write-CheckResult 'INFO' $portStatus.Explanation
    }
}

$hasError = (-not $certificateOkay) -or (-not $healthTaskOkay) -or (-not $reconciliationTaskOkay) -or ($portStatus.Result -eq 'FAIL')
$isIncomplete = $portStatus.Result -eq 'UNABLE TO TEST'

Write-Host ''
if ($hasError) {
    Write-Host 'OVERALL: ATTENTION REQUIRED' -ForegroundColor Red
}
elseif ($isIncomplete) {
    Write-Host 'OVERALL: CHECK INCOMPLETE - port 80 could not be tested' -ForegroundColor Yellow
}
else {
    Write-Host 'OVERALL: READY FOR CERTIFICATE RENEWAL' -ForegroundColor Green
}
