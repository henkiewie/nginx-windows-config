param(
    [ValidateSet(8081, 8085)]
    [int]$Port = 8081,

    [string]$NginxRoot = "C:\nginx",

    [string]$LanAddress = "192.168.178.185"
)

$ErrorActionPreference = "Stop"

$nginxExe = Join-Path $NginxRoot "nginx.exe"
if (-not (Test-Path -LiteralPath $nginxExe)) {
    throw "nginx.exe was not found at $nginxExe"
}

Write-Host "Testing nginx configuration..."
& $nginxExe -t -p $NginxRoot -c "conf\nginx.conf"
if ($LASTEXITCODE -ne 0) {
    throw "nginx configuration validation failed. Do not reload."
}

$baseUrl = "https://remote.selfip.net:$Port"
$selfReferer = "$baseUrl/albumart/"

$tests = @(
    [pscustomobject]@{
        Name = "Direct loopback request is allowed for local testing"
        Path = "/albumart/"
        TargetAddress = "127.0.0.1"
        Referer = $null
        Origin = $null
        Expected = 200
    },
    [pscustomobject]@{
        Name = "Direct non-loopback request without Referer is denied"
        Path = "/albumart/"
        TargetAddress = $LanAddress
        Referer = $null
        Origin = $null
        Expected = 403
    },
    [pscustomobject]@{
        Name = "Approved parent iframe entry is allowed"
        Path = "/albumart/"
        TargetAddress = $LanAddress
        Referer = "https://greatamericansongbook.info/"
        Origin = $null
        Expected = 200
    },
    [pscustomobject]@{
        Name = "Approved www parent iframe entry is allowed"
        Path = "/albumart/"
        TargetAddress = $LanAddress
        Referer = "https://www.greatamericansongbook.info/player"
        Origin = $null
        Expected = 200
    },
    [pscustomobject]@{
        Name = "Lookalike parent hostname is denied"
        Path = "/albumart/"
        TargetAddress = $LanAddress
        Referer = "https://greatamericansongbook.info.attacker.example/"
        Origin = $null
        Expected = 403
    },
    [pscustomobject]@{
        Name = "Unexpected Origin is denied"
        Path = "/albumart/"
        TargetAddress = $LanAddress
        Referer = "https://greatamericansongbook.info/"
        Origin = "https://attacker.example"
        Expected = 403
    },
    [pscustomobject]@{
        Name = "Same-service API request is allowed"
        Path = "/albumart/api/sync"
        TargetAddress = $LanAddress
        Referer = $selfReferer
        Origin = $null
        Expected = 200
    },
    [pscustomobject]@{
        Name = "Safari origin-only same-service API request is allowed"
        Path = "/albumart/api/sync"
        TargetAddress = $LanAddress
        Referer = "$baseUrl/"
        Origin = $null
        Expected = 200
    }
)

$failed = $false

foreach ($test in $tests) {
    $arguments = @(
        "--silent",
        "--show-error",
        "--noproxy", "*",
        "--connect-timeout", "5",
        "--max-time", "15",
        "--resolve", "remote.selfip.net:$Port`:$($test.TargetAddress)",
        "--output", "NUL",
        "--write-out", "%{http_code}"
    )

    if ($test.Referer) {
        $arguments += @("--referer", $test.Referer)
    }

    if ($test.Origin) {
        $arguments += @("--header", "Origin: $($test.Origin)")
    }

    $arguments += "$baseUrl$($test.Path)"
    $statusText = (& curl.exe @arguments).Trim()
    $status = 0

    if (-not [int]::TryParse($statusText, [ref]$status)) {
        Write-Host "FAIL: $($test.Name) - curl returned '$statusText'" -ForegroundColor Red
        $failed = $true
        continue
    }

    if ($status -eq $test.Expected) {
        Write-Host "PASS: $($test.Name) - HTTP $status" -ForegroundColor Green
    }
    else {
        Write-Host "FAIL: $($test.Name) - expected $($test.Expected), received $status" -ForegroundColor Red
        $failed = $true
    }
}

if ($failed) {
    throw "One or more AlbumArt hardening tests failed. Review the security log and roll back if the real iframe is affected."
}

Write-Host "All automated tests passed. The real hosted iframe must still be tested manually." -ForegroundColor Green
