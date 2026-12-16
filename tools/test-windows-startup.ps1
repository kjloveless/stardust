param([string] $Executable = './zig-out/Stardust-windows-x64/Stardust.exe')

$ErrorActionPreference = 'Stop'
# --smoke-browser bypasses the Win32 window and control creation path.
$app = Start-Process -FilePath (Resolve-Path $Executable).Path -PassThru
try {
    $timeout = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($app.WaitForExit(250)) {
            throw ('Stardust exited during startup (0x{0:X8})' -f $app.ExitCode)
        }
        $app.Refresh()
        if ($app.MainWindowHandle -ne 0 -and $app.MainWindowTitle -like '*Stardust*' -and
            $app.Responding -and $app.WaitForInputIdle(1000)) {
            if (!$app.CloseMainWindow() -or !$app.WaitForExit(10000) -or $app.ExitCode -ne 0) {
                throw 'Stardust did not exit cleanly after closing its window.'
            }
            Write-Host 'Stardust opened a responsive window and closed cleanly.'
            return
        }
    } while ($timeout.Elapsed.TotalSeconds -lt 20)
    throw 'Stardust did not open a responsive window within 20 seconds.'
} finally {
    if (!$app.HasExited) { $app.Kill() }
    $app.Dispose()
}
