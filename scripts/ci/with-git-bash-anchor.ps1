param(
    [Parameter(Mandatory = $true)]
    [string] $TestCommand
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$anchor = $null
$monitor = $null
$readyPath = $null
$errorPath = $null
$anchorStarted = $null
$sleepPath = $null
$imagePath = $null

try {
    $candidates = @()
    if ($env:METACODES_GIT_BASH_PATH -and [System.IO.Path]::IsPathFullyQualified($env:METACODES_GIT_BASH_PATH)) {
        $candidates += $env:METACODES_GIT_BASH_PATH
    }
    $candidates += 'C:\Program Files\Git\bin\bash.exe'
    $candidates += 'C:\Program Files (x86)\Git\bin\bash.exe'
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($git -and [System.IO.Path]::IsPathFullyQualified($git.Source)) {
        $install = Split-Path (Split-Path $git.Source -Parent) -Parent
        $candidates += Join-Path $install 'bin\bash.exe'
    }
    $bash = $candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -First 1
    if (-not $bash) {
        throw 'Git Bash was not found'
    }

    $bin = Split-Path $bash -Parent
    if ((Split-Path $bin -Leaf) -ne 'bin') {
        throw "Cannot locate the Git installation from $bash"
    }
    $parent = Split-Path $bin -Parent
    $install = if ((Split-Path $parent -Leaf) -eq 'usr') { Split-Path $parent -Parent } else { $parent }
    $sleepPath = Join-Path (Join-Path (Join-Path $install 'usr') 'bin') 'sleep.exe'
    if (-not (Test-Path -LiteralPath $sleepPath -PathType Leaf)) {
        throw "Git Bash sleep.exe was not found at $sleepPath"
    }

    $base = Join-Path ([System.IO.Path]::GetTempPath()) "git-bash-anchor-$([guid]::NewGuid().ToString('N'))"
    $readyPath = "$base.ready"
    $errorPath = "$base.stderr"
    $startArgs = @{ FilePath = $sleepPath; ArgumentList = '86400'; NoNewWindow = $true; PassThru = $true }
    $anchorStarted = [DateTimeOffset]::UtcNow
    $anchor = Start-Process @startArgs
    if ($anchor.WaitForExit(1000)) {
        throw "Git Bash sleep.exe exited before readiness with code $($anchor.ExitCode)"
    }
    $imagePath = $sleepPath
    if ($IsWindows) {
        try {
            $moduleName = $anchor.MainModule.FileName
            if ($moduleName) { $imagePath = $moduleName }
        } catch {
            Write-Output "Git Bash anchor image lookup failed, using the start path: $($_.Exception.Message)"
        }
    }
    $probeArgs = @{
        FilePath = $bash
        ArgumentList = @('-c', '"echo ready"')
        RedirectStandardOutput = $readyPath
        RedirectStandardError = $errorPath
        PassThru = $true
    }
    if ($IsWindows) {
        $probeArgs.WindowStyle = 'Hidden'
    }
    $probe = Start-Process @probeArgs
    try {
        $deadline = [DateTimeOffset]::UtcNow.AddSeconds(30)
        while ($true) {
            if ($probe.HasExited) {
                if ($probe.ExitCode -ne 0) {
                    throw "Git Bash readiness probe exited with code $($probe.ExitCode)"
                }
                $ready = Get-Content -LiteralPath $readyPath -Raw -ErrorAction SilentlyContinue
                if ($ready -and $ready.Trim() -eq 'ready') {
                    break
                }
            }
            if ([DateTimeOffset]::UtcNow -ge $deadline) {
                throw 'Git Bash did not report ready and exit within 30 seconds'
            }
            Start-Sleep -Milliseconds 200
        }
    } finally {
        if (-not $probe.HasExited) {
            try {
                if ($IsWindows) { & taskkill.exe /T /F /PID $probe.Id *> $null }
                if (-not $probe.HasExited) { $probe.Kill() }
                $probe.WaitForExit(3000) | Out-Null
            } catch {}
        }
        $probe.Dispose()
    }
    if ($anchor.HasExited) {
        throw "Git Bash sleep.exe exited after readiness with code $($anchor.ExitCode)"
    }
    Write-Output "Git Bash anchor ready: pid $($anchor.Id), image $imagePath"
    $monitor = Start-ThreadJob -ArgumentList $anchor, $anchorStarted -ScriptBlock {
        param($process, $started)
        while (-not $process.WaitForExit(2000)) {}
        [pscustomobject]@{
            ExitTime = [DateTimeOffset]::new($process.ExitTime).ToUniversalTime()
            ExitCode = $process.ExitCode
            ElapsedSeconds = ([DateTimeOffset]::new($process.ExitTime).ToUniversalTime() - $started).TotalSeconds
        }
    }
} catch {
    Write-Output "::warning::Git Bash anchor unavailable: $($_.Exception.Message)"
    if ($anchor -and -not $anchor.HasExited) {
        try {
            $anchor.Kill()
            if (-not $anchor.WaitForExit(3000)) {
                Write-Output "::warning::Git Bash anchor cleanup timed out: pid $($anchor.Id)"
            }
        } catch {}
    }
    if ($anchor) {
        try { $anchor.Dispose() } catch {}
    }
    $anchor = $null
}

$testExitCode = 1
try {
    & $env:ComSpec /d /e:on /v:off /s /c $TestCommand
    $testExitCode = $LASTEXITCODE
} catch {
    Write-Error "Test command could not start: $($_.Exception.Message)" -ErrorAction Continue
} finally {
    if ($anchor) {
        try {
            if ($anchor.HasExited) {
                $record = $null
                if ($monitor) {
                    Wait-Job -Job $monitor -Timeout 3 -ErrorAction SilentlyContinue | Out-Null
                    $record = Receive-Job -Job $monitor -ErrorAction SilentlyContinue | Select-Object -First 1
                }
                if (-not $record) {
                    $exitTime = [DateTimeOffset]::new($anchor.ExitTime).ToUniversalTime()
                    $record = [pscustomobject]@{
                        ExitTime = $exitTime
                        ExitCode = $anchor.ExitCode
                        ElapsedSeconds = ($exitTime - $anchorStarted).TotalSeconds
                    }
                }
                $message = "Git Bash anchor exited during tests: pid $($anchor.Id), image $imagePath, at $($record.ExitTime.ToString('o')), code $($record.ExitCode), after $([math]::Round($record.ElapsedSeconds, 1)) seconds"
                Write-Output "::error::$message"
                if ($env:GITHUB_STEP_SUMMARY) {
                    Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "- $message"
                }
            } else {
                Write-Output "Git Bash anchor still running after tests: pid $($anchor.Id), image $imagePath"
            }
        } catch {
            Write-Output "::warning::Git Bash anchor check failed: $($_.Exception.Message)"
        } finally {
            try {
                if (-not $anchor.HasExited) {
                    $anchor.Kill()
                }
                if (-not $anchor.WaitForExit(3000)) {
                    Write-Output "::warning::Git Bash anchor cleanup timed out: pid $($anchor.Id)"
                }
            } catch {
                Write-Output "::warning::Git Bash anchor cleanup failed: $($_.Exception.Message)"
            }
        }
    }
    if ($monitor) {
        try {
            Stop-Job -Job $monitor -ErrorAction SilentlyContinue
            Remove-Job -Job $monitor -Force -ErrorAction SilentlyContinue
        } catch {}
    }
    if ($anchor) {
        try { $anchor.Dispose() } catch {}
    }
    foreach ($path in @($readyPath, $errorPath)) {
        if ($path) { Remove-Item -LiteralPath $path -Force -ErrorAction SilentlyContinue }
    }
}
[Environment]::Exit($testExitCode)
