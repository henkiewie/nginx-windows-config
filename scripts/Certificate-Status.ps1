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
Version 1.2.7 - adds the exact next simple-acme task check, New York/UTC/Bangkok
time conversion, renewal-inventory validation, and the latest renewal outcome.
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

function Format-OperationalTime {
    param([Parameter(Mandatory)][datetime]$Value)

    $utc = $Value.ToUniversalTime()
    $newYorkZone = [TimeZoneInfo]::FindSystemTimeZoneById('Eastern Standard Time')
    $bangkokZone = [TimeZoneInfo]::FindSystemTimeZoneById('SE Asia Standard Time')
    $newYork = [TimeZoneInfo]::ConvertTimeFromUtc($utc, $newYorkZone)
    $bangkok = [TimeZoneInfo]::ConvertTimeFromUtc($utc, $bangkokZone)

    return ('New York {0} | UTC {1}Z | Bangkok {2}' -f
        $newYork.ToString('yyyy-MM-dd HH:mm:ss'),
        $utc.ToString('yyyy-MM-dd HH:mm:ss'),
        $bangkok.ToString('yyyy-MM-dd HH:mm:ss'))
}

function Get-RenewalNames {
    param([Parameter(Mandatory)]$Renewal)

    $names = @()
    foreach ($propertyName in @('TargetPluginOptions', 'SourcePluginOptions')) {
        $optionsProperty = $Renewal.PSObject.Properties[$propertyName]
        if ($null -eq $optionsProperty -or $null -eq $optionsProperty.Value) {
            continue
        }
        $options = $optionsProperty.Value
        $commonNameProperty = $options.PSObject.Properties['CommonName']
        if ($null -ne $commonNameProperty -and $commonNameProperty.Value) {
            $names += [string]$commonNameProperty.Value
        }
        $alternativeNamesProperty = $options.PSObject.Properties['AlternativeNames']
        if ($null -ne $alternativeNamesProperty -and $alternativeNamesProperty.Value) {
            $names += @($alternativeNamesProperty.Value | ForEach-Object { [string]$_ })
        }
    }

    $lastFriendlyNameProperty = $Renewal.PSObject.Properties['LastFriendlyName']
    if ($null -ne $lastFriendlyNameProperty -and
        [string]$lastFriendlyNameProperty.Value -match '\[Manual\]\s+(.+)$') {
        $names += $Matches[1]
    }

    return @($names | Where-Object { $_ } | Sort-Object -Unique)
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

$expectedAcmeExecutable = 'C:\tools\simple-acme\wacs.exe'
$expectedAcmeBaseUri = 'https://acme-v02.api.letsencrypt.org/'
$simpleAcmeTask = [PSCustomObject]@{
    Found      = $false
    Name       = $null
    State      = 'Not readable'
    LastResult = $null
    LastRun    = $null
    NextRun    = $null
    Detail     = $null
}
try {
    $acmeTaskMatches = @()
    foreach ($candidateTask in @(Get-ScheduledTask -ErrorAction Stop)) {
        $actionsProperty = $candidateTask.PSObject.Properties['Actions']
        if ($null -eq $actionsProperty) {
            continue
        }
        foreach ($candidateAction in @($actionsProperty.Value)) {
            if ($null -eq $candidateAction) {
                continue
            }
            $executeProperty = $candidateAction.PSObject.Properties['Execute']
            if ($null -eq $executeProperty) {
                continue
            }
            $candidateExecutable = ([string]$executeProperty.Value).Trim().Trim('"').Replace('/', '\')
            if ([IO.Path]::GetFileName($candidateExecutable) -ine 'wacs.exe') {
                continue
            }
            $argumentsProperty = $candidateAction.PSObject.Properties['Arguments']
            $candidateArguments = if ($null -ne $argumentsProperty) {
                [string]$argumentsProperty.Value
            }
            else {
                ''
            }
            if ($candidateArguments -match '(?i)(^|\s)--renew(\s|$)' -and
                $candidateArguments -match [regex]::Escape($expectedAcmeBaseUri)) {
                $acmeTaskMatches += $candidateTask
            }
        }
    }

    $acmeTaskMatches = @($acmeTaskMatches | Sort-Object TaskPath, TaskName -Unique)
    if ($acmeTaskMatches.Count -ne 1) {
        throw "Expected one production simple-acme renewal task, found $($acmeTaskMatches.Count)."
    }
    $acmeTaskObject = $acmeTaskMatches[0]
    $acmeTaskInfo = Get-ScheduledTaskInfo -InputObject $acmeTaskObject -ErrorAction Stop
    $simpleAcmeTask = [PSCustomObject]@{
        Found      = $true
        Name       = $acmeTaskObject.TaskName
        State      = [string]$acmeTaskObject.State
        LastResult = [long]$acmeTaskInfo.LastTaskResult
        LastRun    = $acmeTaskInfo.LastRunTime
        NextRun    = $acmeTaskInfo.NextRunTime
        Detail     = $null
    }
}
catch {
    $simpleAcmeTask.Detail = $_.Exception.Message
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

$renewalConfigFolder = 'C:\ProgramData\simple-acme\acme-v02.api.letsencrypt.org'
$renewalInventory = @()
$renewalInventoryDetail = $null
try {
    foreach ($renewalFile in @(Get-ChildItem -LiteralPath $renewalConfigFolder -Filter '*.renewal.json' -File -ErrorAction Stop)) {
        $renewalJson = Get-Content -LiteralPath $renewalFile.FullName -Raw | ConvertFrom-Json
        $renewalNames = @(Get-RenewalNames -Renewal $renewalJson)
        $historyProperty = $renewalJson.PSObject.Properties['History']
        $history = if ($null -ne $historyProperty) { @($historyProperty.Value) } else { @() }
        $latestHistory = @($history | Where-Object { $_ } | Sort-Object Date | Select-Object -Last 1)
        $orderResults = @($history | ForEach-Object {
            $orderProperty = $_.PSObject.Properties['OrderResults']
            if ($null -ne $orderProperty) { $orderProperty.Value }
        })
        $recordedThumbprints = @(
            $orderResults | ForEach-Object {
                $thumbprintProperty = $_.PSObject.Properties['Thumbprint']
                if ($null -ne $thumbprintProperty -and $thumbprintProperty.Value) {
                    [string]$thumbprintProperty.Value
                }
            }
        )
        $latestDate = $null
        $latestSuccess = $null
        $latestErrors = @()
        if ($latestHistory.Count -eq 1) {
            $dateProperty = $latestHistory[0].PSObject.Properties['Date']
            if ($null -ne $dateProperty -and $dateProperty.Value) {
                $latestDate = [datetime]$dateProperty.Value
            }
            $successProperty = $latestHistory[0].PSObject.Properties['Success']
            if ($null -ne $successProperty) {
                $latestSuccess = [bool]$successProperty.Value
            }
            $latestOrderProperty = $latestHistory[0].PSObject.Properties['OrderResults']
            if ($null -ne $latestOrderProperty) {
                $latestErrors = @(
                    @($latestOrderProperty.Value) | ForEach-Object {
                        $errorsProperty = $_.PSObject.Properties['ErrorMessages']
                        if ($null -ne $errorsProperty) { @($errorsProperty.Value) }
                    }
                )
            }
        }
        $renewalInventory += [PSCustomObject]@{
            File                    = $renewalFile
            Names                   = $renewalNames
            HistoryCount            = @($history | Where-Object { $_ }).Count
            ActiveThumbprintMatched = $recordedThumbprints -contains $certificate.Thumbprint
            LatestDate              = $latestDate
            LatestSuccess           = $latestSuccess
            LatestErrors            = @($latestErrors | Where-Object { $_ })
        }
    }
}
catch {
    $renewalInventoryDetail = $_.Exception.Message
}

$productionRenewals = @($renewalInventory | Where-Object { 'remote.selfip.net' -in $_.Names })
$renewalInventoryOkay = (
    -not $renewalInventoryDetail -and
    $renewalInventory.Count -eq 1 -and
    $productionRenewals.Count -eq 1 -and
    $productionRenewals[0].ActiveThumbprintMatched
)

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
$simpleAcmeScheduleOkay = (
    $simpleAcmeTask.Found -and
    $simpleAcmeTask.State -ne 'Disabled' -and
    $null -ne $simpleAcmeTask.NextRun -and
    $simpleAcmeTask.NextRun -gt $now
)
$simpleAcmeLastResultOkay = $simpleAcmeTask.Found -and $simpleAcmeTask.LastResult -eq 0
$simpleAcmeLastResultPredatesCertificate = (
    $simpleAcmeTask.Found -and
    $null -ne $simpleAcmeTask.LastRun -and
    $simpleAcmeTask.LastRun -lt $certificate.NotBefore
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
Write-Host 'Certificate renewal readiness - status script v1.2.7' -ForegroundColor Cyan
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
    Write-CheckResult 'INFO' ("Renewal eligibility in operator time zones: {0}." -f (Format-OperationalTime -Value $renewalWindowStart))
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
}
else {
    Write-CheckResult 'INFO' 'The configured renewal window could not be calculated from settings.json.'
}

if ($renewalInventoryOkay) {
    $productionRenewal = $productionRenewals[0]
    Write-CheckResult 'OK' ("simple-acme has exactly one active renewal: {0} -> remote.selfip.net; its history contains the active certificate thumbprint." -f $productionRenewal.File.Name)
    if ($null -ne $productionRenewal.LatestDate) {
        $latestOutcome = if ($productionRenewal.LatestSuccess) { 'successful' } else { 'failed' }
        $latestOutcomeText = "Latest renewal operation was $latestOutcome at $((Format-OperationalTime -Value $productionRenewal.LatestDate))."
        if ($productionRenewal.LatestSuccess) {
            Write-CheckResult 'OK' $latestOutcomeText
        }
        else {
            $errorSuffix = if ($productionRenewal.LatestErrors.Count -gt 0) {
                ' Errors: ' + ($productionRenewal.LatestErrors -join '; ')
            }
            else {
                ''
            }
            Write-CheckResult 'ERROR' ($latestOutcomeText + $errorSuffix)
        }
    }
}
else {
    $inventoryDescription = if ($renewalInventoryDetail) {
        $renewalInventoryDetail
    }
    elseif ($renewalInventory.Count -eq 0) {
        'No renewal records were found.'
    }
    else {
        ($renewalInventory | ForEach-Object {
            "{0} -> {1}" -f $_.File.Name, ($_.Names -join ', ')
        }) -join '; '
    }
    Write-CheckResult 'ERROR' ("simple-acme renewal inventory is not the expected single remote.selfip.net record with a matching active thumbprint. {0}" -f $inventoryDescription)
}

if ($simpleAcmeScheduleOkay) {
    Write-CheckResult 'OK' ("Next simple-acme automatic check: {0}." -f (Format-OperationalTime -Value $simpleAcmeTask.NextRun))
    if ($null -ne $renewalWindowStart -and $simpleAcmeTask.NextRun -lt $renewalWindowStart) {
        Write-CheckResult 'INFO' 'That check is before the configured renewal eligibility date, so it should verify state without replacing the certificate.'
    }
    elseif ($null -ne $renewalWindowStart) {
        Write-CheckResult 'INFO' 'That check is inside the configured renewal period and may request a certificate; ARI can still adjust the server-approved timing.'
    }
    Write-CheckResult 'INFO' 'The next check time is exact; the final successful issuance time cannot be guaranteed in advance.'
}
elseif ($simpleAcmeTask.Found) {
    Write-CheckResult 'ERROR' ("The simple-acme task is not ready for a future run. State: {0}; next run: {1}." -f $simpleAcmeTask.State, $simpleAcmeTask.NextRun)
}
else {
    Write-CheckResult 'ERROR' ("The production simple-acme renewal task could not be identified. Detail: {0}" -f $simpleAcmeTask.Detail)
}

if ($simpleAcmeTask.Found -and $null -ne $simpleAcmeTask.LastRun) {
    $lastRunText = Format-OperationalTime -Value $simpleAcmeTask.LastRun
    if ($simpleAcmeLastResultOkay) {
        Write-CheckResult 'OK' ("Last scheduled simple-acme check: {0}; result 0." -f $lastRunText)
    }
    elseif ($simpleAcmeLastResultPredatesCertificate) {
        Write-CheckResult 'INFO' ("Last scheduled simple-acme result was {0} at {1}, but it predates the active certificate and will be replaced by the next scheduled result." -f $simpleAcmeTask.LastResult, $lastRunText)
    }
    else {
        Write-CheckResult 'ERROR' ("Last scheduled simple-acme check failed with result {0} at {1}." -f $simpleAcmeTask.LastResult, $lastRunText)
    }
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

$hasError = (
    (-not $certificateOkay) -or
    (-not $healthTaskOkay) -or
    (-not $reconciliationTaskOkay) -or
    (-not $renewalInventoryOkay) -or
    (-not $simpleAcmeScheduleOkay) -or
    (
        $simpleAcmeTask.Found -and
        (-not $simpleAcmeLastResultOkay) -and
        (-not $simpleAcmeLastResultPredatesCertificate)
    ) -or
    ($portStatus.Result -eq 'FAIL')
)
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
