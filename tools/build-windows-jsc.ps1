[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[a-fA-F0-9]{40}$')]
    [string] $Revision,

    [string] $WorkDirectory = '.zig-cache/windows-jsc',
    [string] $VcpkgRoot = $env:VCPKG_ROOT
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true

if (-not $IsWindows -or $env:VSCMD_ARG_TGT_ARCH -ne 'x64') {
    throw 'Use a PowerShell 7 session in the x64 Visual Studio developer environment.'
}
foreach ($tool in 'git', 'cmake', 'ninja', 'clang-cl', 'python', 'ruby', 'perl', 'dumpbin') {
    $null = Get-Command $tool -ErrorAction Stop
}
if (-not $VcpkgRoot) { $VcpkgRoot = $env:VCPKG_INSTALLATION_ROOT }
if (-not $VcpkgRoot) { $VcpkgRoot = Split-Path (Get-Command vcpkg).Source -Parent }
$toolchain = Join-Path $VcpkgRoot 'scripts/buildsystems/vcpkg.cmake'
if (-not (Test-Path $toolchain -PathType Leaf)) { throw "Missing vcpkg toolchain at $toolchain" }

$null = New-Item -ItemType Directory -Force $WorkDirectory
$root = (Resolve-Path $WorkDirectory).Path
$checkout = Join-Path $root "$Revision/source"
$build = Join-Path $root "$Revision/build"
$runtime = Join-Path $root "$Revision/runtime"
$null = New-Item -ItemType Directory -Force $checkout, $build, $runtime
if (-not (Test-Path (Join-Path $checkout '.git'))) {
    git -C $checkout init -q
    git -C $checkout config core.autocrlf false
    git -C $checkout remote add origin https://github.com/WebKit/WebKit.git
}
git -C $checkout fetch --depth 1 origin $Revision
git -C $checkout checkout --detach FETCH_HEAD
if ((git -C $checkout rev-parse HEAD) -ne $Revision.ToLowerInvariant()) {
    throw 'The fetched WebKit commit does not match the requested revision.'
}

$configure = @(
    '-S', $checkout, '-B', $build, '-G', 'Ninja'
    '-DPORT=JSCOnly', '-DCMAKE_BUILD_TYPE=Release', '-DENABLE_STATIC_JSC=OFF'
    '-DENABLE_TOOLS=OFF', '-DENABLE_JAVASCRIPTCORE_TOOLS=OFF'
    '-DCMAKE_C_COMPILER=clang-cl', '-DCMAKE_CXX_COMPILER=clang-cl'
    "-DCMAKE_TOOLCHAIN_FILE=$toolchain", '-DVCPKG_TARGET_TRIPLET=x64-windows-webkit'
)
cmake @configure
cmake --build $build --target JavaScriptCore

$libraries = @(Get-ChildItem $build -Recurse -File -Filter JavaScriptCore.dll)
if ($libraries.Count -ne 1) { throw "Expected one release JavaScriptCore.dll, found $($libraries.Count)." }
$jsc = $libraries[0]
$searchPaths = @($jsc.DirectoryName, (Join-Path $build 'vcpkg_installed/x64-windows-webkit/bin'))
if ($env:VCToolsRedistDir) {
    $searchPaths += Get-ChildItem (Join-Path $env:VCToolsRedistDir 'x64') -Directory -Filter 'Microsoft.VC*.CRT' |
        Select-Object -ExpandProperty FullName
}

$queue = [System.Collections.Generic.Queue[System.IO.FileInfo]]::new()
$seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$queue.Enqueue($jsc)
while ($queue.Count) {
    $library = $queue.Dequeue()
    if (-not $seen.Add($library.Name)) { continue }
    Copy-Item -LiteralPath $library.FullName -Destination $runtime -Force
    foreach ($line in (dumpbin /nologo /dependents $library.FullName)) {
        if ($line -notmatch '^\s+([A-Za-z0-9_.-]+\.dll)\s*$') { continue }
        $dependency = $Matches[1]
        if ($seen.Contains($dependency)) { continue }
        $file = $null
        foreach ($path in $searchPaths) {
            $candidate = Join-Path $path $dependency
            if (Test-Path $candidate -PathType Leaf) {
                $file = Get-Item -LiteralPath $candidate
                break
            }
        }
        if ($file) {
            $queue.Enqueue($file)
        } elseif ($dependency -notmatch '^(api|ext)-ms-win-' -and
                  -not (Test-Path (Join-Path $env:SystemRoot "System32/$dependency") -PathType Leaf)) {
            throw "Missing dependency $dependency imported by $($library.Name)."
        }
    }
}

$notices = Join-Path $runtime 'notices'
$null = New-Item -ItemType Directory -Force $notices
foreach ($component in 'JavaScriptCore', 'WTF', 'bmalloc') {
    $componentNotices = Join-Path $notices $component
    $null = New-Item -ItemType Directory -Force $componentNotices
    Get-ChildItem (Join-Path $checkout "Source/$component") -File |
        Where-Object Name -Match '^(COPYING|LICENSE|NOTICE)' |
        Copy-Item -Destination $componentNotices -Force
}
$icuNotice = Join-Path $build 'vcpkg_installed/x64-windows-webkit/share/icu/copyright'
if (Test-Path $icuNotice) { Copy-Item $icuNotice (Join-Path $notices 'ICU-copyright.txt') -Force }
Copy-Item (Join-Path $checkout 'vcpkg-configuration.json') (Join-Path $notices 'vcpkg-configuration.json') -Force
Set-Content (Join-Path $notices 'WebKit-revision.txt') $Revision -Encoding ascii
Write-Host "JavaScriptCore runtime staged at $runtime"
