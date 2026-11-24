# --- STEP 1: CAPTURE ALL LISTENING PORTS (THE INVENTORY) ---
Write-Host "Capturing listening inventory..." -ForegroundColor Cyan
$RawInventory = Get-NetTCPConnection -State Listen | Select-Object LocalPort, OwningProcess

# --- STEP 2: RESOLVE PROCESSES FROM THE CAPTURED LIST ---
$FinalReport = foreach ($Entry in $RawInventory) {
    $ProcessID = $Entry.OwningProcess
    $Port = $Entry.LocalPort

    # Try to find the process matching this ID from the inventory
    $ProcMatch = Get-Process -Id $ProcessID -ErrorAction SilentlyContinue

    if ($ProcMatch) {
        [PSCustomObject]@{
            Port        = $Port
            PID         = $ProcessID
            ProcessName = $ProcMatch.ProcessName
            FilePath    = $ProcMatch.Path
        }
    } else {
        # Fallback for System/Idle processes or those that closed
        [PSCustomObject]@{
            Port        = $Port
            PID         = $ProcessID
            ProcessName = "System/Protected"
            FilePath    = "N/A (Kernel/Admin Protected)"
        }
    }
}

# --- OUTPUT TO FILE ---
$OutputPath = "$env:USERPROFILE\Desktop\Full_Inventory.txt"
$FinalReport | Sort-Object Port | Format-Table -AutoSize | Out-String | Out-File $OutputPath

Write-Host "Success! Resolved $($FinalReport.Count) ports." -ForegroundColor Green
Write-Host "Check Full_Inventory.txt on your desktop."