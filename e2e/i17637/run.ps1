param([Parameter(Mandatory)] [string] $Case)
# #17637 e2e: pkg\rustdesk.exe (official 1.5.5) is installed as the host (service, console
# session). ftclient.py logs in over direct IP as a file-transfer controller and downloads one
# large file, reading the socket at a set rate. sample.ps1 records every rustdesk.exe's private
# commit while it runs.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
function Step($n) { Write-Output "`n===== $n  $(Get-Date -Format o)" }

Step "setup: $Case image=$env:ImageOS $env:ImageVersion os=$((Get-CimInstance Win32_OperatingSystem).Caption) $([Environment]::OSVersion.Version)"
$out = 'C:\e2e-out'
New-Item -ItemType Directory -Force $out | Out-Null
$sysRoot = 'C:\Windows\ServiceProfiles\LocalService\AppData\Roaming\RustDesk'
$env:RD_PW = 'Rd' + [guid]::NewGuid().ToString('N').Substring(0, 16)
Write-Output "::add-mask::$env:RD_PW"
$utf8 = New-Object System.Text.UTF8Encoding($false)
foreach ($cfg in "$sysRoot\config", "$env:APPDATA\RustDesk\config") {
    New-Item -ItemType Directory -Force $cfg | Out-Null
    [IO.File]::WriteAllText("$cfg\RustDesk.toml", "password = '$env:RD_PW'`n", $utf8)
    [IO.File]::WriteAllText("$cfg\RustDesk2.toml", @"
[options]
direct-server = 'Y'
custom-rendezvous-server = '127.0.0.1:1'
verification-method = 'use-permanent-password'
approve-mode = 'password'
"@, $utf8)
}

Step "big file"
$big = 'C:\e2e-big\big.zip'
New-Item -ItemType Directory -Force (Split-Path $big) | Out-Null
python -c "import os,sys; f=open(sys.argv[1],'wb'); [f.write(os.urandom(64<<20)) for _ in range(48)]; f.close()" $big
"big file: $((Get-Item $big).Length) bytes"

Step "install"
$p = Start-Process -FilePath (Resolve-Path pkg\rustdesk.exe) -ArgumentList '--silent-install' -PassThru
if (-not $p.WaitForExit(240000)) { Write-Output 'silent install still running after 240 s' }
$deadline = (Get-Date).AddSeconds(180)
while ((Get-Date) -lt $deadline -and -not (Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue)) { Start-Sleep 3 }
if (-not (Get-NetTCPConnection -LocalPort 21118 -State Listen -ErrorAction SilentlyContinue)) { throw 'RustDesk is not listening on 21118' }
Start-Sleep 10

Step "sampler"
$sampler = Start-Process powershell -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "$PSScriptRoot\sample.ps1", "$out\samples.csv", '2' -PassThru -WindowStyle Hidden
Start-Sleep 6

Step "client"
$ErrorActionPreference = 'Continue'
switch ($Case) {
    'dl-slow' { $rate = 1MB; $secs = 240 }
    'dl-fast' { $rate = 0; $secs = 240 }
    default { throw "unknown case $Case" }
}
python e2e\i17637\ftclient.py --path $big --rate $rate --secs $secs 2>&1 | Tee-Object "$out\client.txt"

Step "after the client closed"
Start-Sleep 60
Stop-Process -Id $sampler.Id -Force -ErrorAction SilentlyContinue

Step "summary"
$rows = Import-Csv "$out\samples.csv"
foreach ($role in '--server', '--cm') {
    $r = @($rows | Where-Object { $_.role -eq $role })
    if (-not $r) { "$role`: no samples"; continue }
    $max = ($r | Measure-Object -Property private_mb -Maximum).Maximum
    "{0}: first {1} MB, max {2} MB, last {3} MB ({4} samples)" -f $role, $r[0].private_mb, $max, $r[-1].private_mb, $r.Count
}

Step "RustDesk log lines"
$lines = foreach ($d in "$sysRoot\log", "$env:APPDATA\RustDesk\log") {
    if (Test-Path -LiteralPath $d) {
        Get-ChildItem -LiteralPath $d -Recurse -File -Force | ForEach-Object {
            Select-String -LiteralPath $_.FullName -Pattern 'file|File|job|Job|block|cm|CM|ipc|IPC|Connection|close|Close' |
                Select-Object -Last 200 |
                ForEach-Object { "$($_.Path.Substring($d.Length)): $($_.Line -replace '\b\d{9,10}\b', '<id>')" }
        }
    }
}
$lines | Out-File -Encoding utf8 "$out\log-lines.txt"
$lines | Select-Object -Last 80
