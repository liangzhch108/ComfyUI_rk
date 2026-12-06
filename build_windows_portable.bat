@echo off
setlocal
set "COMFY_BUILD_SCRIPT=%~f0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "& ([scriptblock]::Create(([IO.File]::ReadAllText($env:COMFY_BUILD_SCRIPT) -split '(?m)^:POWERSHELL_PAYLOAD\r?$',2)[1])) %*"
set "BUILD_EXIT=%ERRORLEVEL%"
if /I not "%~1"=="-Check" if /I not "%~1"=="-NoPause" pause
exit /b %BUILD_EXIT%
:POWERSHELL_PAYLOAD
param([switch]$Check, [switch]$NoPause)
$ErrorActionPreference = 'Stop'

# Build settings. Use a Python release with Windows embeddable binaries.
$PythonVersion = '3.13.14'
$TorchIndex = 'https://download.pytorch.org/whl/cu130'
$SevenZip = 'D:\Program Files\7-Zip\7z.exe'
$Source = Split-Path -Parent $env:COMFY_BUILD_SCRIPT
$BuildRoot = Join-Path (Split-Path -Parent $Source) ((Split-Path -Leaf $Source) + '_build')

function Run-Native {
    param([string]$Exe, [string[]]$Arguments)
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed with exit code $LASTEXITCODE" }
}

try {
    Write-Host "Source: $Source"
    Write-Host "Build root: $BuildRoot"
    Write-Host "Python: $PythonVersion / Torch index: $TorchIndex"
    $Git = (Get-Command git.exe -ErrorAction Stop).Source
    $Curl = (Get-Command curl.exe -ErrorAction Stop).Source
    if (-not (Test-Path -LiteralPath $SevenZip)) {
        $Found = Get-Command 7z.exe -ErrorAction SilentlyContinue
        if ($Found) { $SevenZip = $Found.Source }
        else { throw 'Install 7-Zip, or edit $SevenZip at the top of this file.' }
    }
    Run-Native $Git @('-C', $Source, 'rev-parse', '--show-toplevel')
    if (-not (Test-Path "$Source\main.py")) { throw 'main.py is missing.' }
    if ($Check) {
        Write-Host 'Preflight passed. No downloads or builds were performed.'
        exit 0
    }

    $BuildId = Get-Date -Format 'yyyyMMdd_HHmmss_fff'
    $Job = Join-Path $BuildRoot $BuildId
    if (Test-Path -LiteralPath $Job) { throw 'Build directory already exists.' }
    $Package = Join-Path $Job 'ComfyUI_windows_portable'
    $App = Join-Path $Package 'ComfyUI'
    $Runtime = Join-Path $Package 'python_embeded'
    New-Item -ItemType Directory -Path $App -Force | Out-Null
    Start-Transcript -Path (Join-Path $Job 'build.log') | Out-Null
    $TranscriptStarted = $true
    $env:PIP_CACHE_DIR = Join-Path $BuildRoot 'pip-cache'
    $env:PIP_DISABLE_PIP_VERSION_CHECK = '1'
    $env:PYTHONUTF8 = '1'

    Write-Host '[1/6] Download and configure embedded Python'
    $Zip = Join-Path $Job 'python.zip'
    $PipBootstrap = Join-Path $Job 'get-pip.py'
    Run-Native $Curl @('--fail', '--location', '--retry', '3', '--output', $Zip, "https://www.python.org/ftp/python/$PythonVersion/python-$PythonVersion-embed-amd64.zip")
    Expand-Archive -LiteralPath $Zip -DestinationPath $Runtime
    $PyTag = ($PythonVersion.Split('.')[0..1] -join '')
    @('../ComfyUI', "python$PyTag.zip", '.', 'import site') | Set-Content (Join-Path $Runtime "python$PyTag._pth") -Encoding ascii
    $Python = Join-Path $Runtime 'python.exe'
    Run-Native $Curl @('--fail', '--location', '--retry', '3', '--output', $PipBootstrap, 'https://bootstrap.pypa.io/get-pip.py')
    Run-Native $Python @('-s', $PipBootstrap)

    Write-Host '[2/6] Export tracked working-tree files, including uncommitted edits'
    # No .git, untracked files, ignored files or external symlinks are copied.
    $ExportCode = @'
import pathlib, shutil, subprocess, sys
src, dst = map(pathlib.Path, sys.argv[1:])
paths = subprocess.check_output(['git', '-C', str(src), 'ls-files', '-z']).decode('utf-8').split('\0')
for name in paths:
    if not name:
        continue
    source = src / name
    if source.is_symlink():
        raise RuntimeError('Symlink not supported in portable export: ' + name)
    if source.is_dir():
        raise RuntimeError('Submodule/directory requires explicit packaging: ' + name)
    if not source.exists():
        continue
    target = dst / name
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, target)
'@
    $ExportScript = Join-Path $Job 'export_source.py'
    $ExportCode | Set-Content -LiteralPath $ExportScript -Encoding utf8
    Run-Native $Python @('-s', $ExportScript, $Source, $App)
    Run-Native $Git @('-C', $Source, 'status', '--short')
    Write-Host 'New files must be git-added before building. Untracked files are excluded.'

    Write-Host '[3/6] Install PyTorch and project dependencies'
    Run-Native $Python @('-s', '-m', 'pip', 'install', 'torch', 'torchvision', 'torchaudio', '--index-url', $TorchIndex)
    $Constraints = Join-Path $Job 'torch-constraints.txt'
    $PinCode = 'import importlib.metadata as m, pathlib, sys; pathlib.Path(sys.argv[1]).write_text("\n".join(n + "==" + m.version(n) for n in ("torch", "torchvision", "torchaudio")) + "\n", encoding="utf-8")'
    $PinScript = Join-Path $Job 'pin_torch.py'
    $PinCode | Set-Content -LiteralPath $PinScript -Encoding utf8
    Run-Native $Python @('-s', $PinScript, $Constraints)
    Run-Native $Python @('-s', '-m', 'pip', 'install', '-r', "$App\requirements.txt", '-c', $Constraints)
    Run-Native $Python @('-s', '-m', 'pip', 'check')

    Write-Host '[4/6] Add portable launchers'
    Copy-Item -Path "$App\.ci\windows_nvidia_base_files\*" -Destination $Package -Recurse
    Set-Content -LiteralPath "$App\.comfy_environment" -Value 'local-portable' -Encoding ascii
    # This source snapshot has no Git repository; do not ship Git update scripts.
    @('This package is a source snapshot without Git update support.',
      'Rebuild it with build_windows_portable.bat to update.',
      'Models, personal data and untracked custom nodes are not bundled.') |
        Set-Content -LiteralPath "$Package\BUILD_INFO.txt" -Encoding ascii
    $Freeze = & $Python -s -m pip freeze
    if ($LASTEXITCODE -ne 0) { throw 'pip freeze failed.' }
    $Freeze | Set-Content -LiteralPath "$Package\installed-packages.txt" -Encoding utf8

    Write-Host '[5/6] CPU startup smoke test (not a GPU generation test)'
    Push-Location $Package
    try {
        Run-Native $Python @('-s', 'ComfyUI\main.py', '--quick-test-for-ci', '--cpu')
        Run-Native $Python @('-s', '-c', 'import torch; print(torch.__version__, torch.version.cuda); print(torch.cuda.is_available())')
    } finally { Pop-Location }

    Write-Host '[6/6] Create and verify archive'
    $Archive = Join-Path $Job "ComfyUI_rk_windows_portable_$BuildId.7z"
    Push-Location $Job
    try {
        Run-Native $SevenZip @('a', '-t7z', '-mx=5', $Archive, 'ComfyUI_windows_portable')
        Run-Native $SevenZip @('t', $Archive)
    } finally { Pop-Location }
    Write-Host "SUCCESS: $Archive"
    Write-Host 'Extract into a new folder and test a real GPU workflow before distribution.'
    Stop-Transcript | Out-Null
    exit 0
} catch {
    Write-Host "BUILD FAILED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Existing builds and source files were not deleted. Fix the error and run again.'
    if ($TranscriptStarted) { Stop-Transcript | Out-Null }
    exit 1
}
