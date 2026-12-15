param([string] $Csv, [double] $Interval = 2)
# Appends one row per rustdesk.exe every $Interval seconds: its role (first argument), private
# commit (PrivatePageCount) and working set in MB, threads and handles.
"t,pid,ppid,session,role,private_mb,ws_mb,threads,handles" | Out-File -Encoding ascii $Csv
$t0 = Get-Date
while ($true) {
    $t = [math]::Round(((Get-Date) - $t0).TotalSeconds, 1)
    Get-CimInstance Win32_Process -Filter "Name='rustdesk.exe'" | ForEach-Object {
        $role = ''
        if ($_.CommandLine -match '"?[^"]*rustdesk\.exe"?\s+(--[a-z-]+)') { $role = $Matches[1] }
        "{0},{1},{2},{3},{4},{5},{6},{7},{8}" -f $t, $_.ProcessId, $_.ParentProcessId, $_.SessionId, $role,
            [math]::Round($_.PrivatePageCount / 1MB, 1), [math]::Round($_.WorkingSetSize / 1MB, 1),
            $_.ThreadCount, $_.HandleCount
    } | Out-File -Encoding ascii -Append $Csv
    Start-Sleep -Milliseconds ([int]($Interval * 1000))
}
