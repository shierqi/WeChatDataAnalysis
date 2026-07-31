param(
  [switch]$Debug,
  [switch]$GenerateEphemeralSigningKey
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
$crate = Join-Path $repo 'native\wce_integrity'
$outDir = Join-Path $repo 'src\wechat_decrypt_tool\native'
$profile = if ($Debug) { 'debug' } else { 'release' }
$targetDir = Join-Path $crate 'target-package'
$cargoArgs = @('build')
if (-not $Debug) { $cargoArgs += '--release' }

$providedSigningKey = [string]$env:WCE_SIGNING_KEY_HEX
if ($GenerateEphemeralSigningKey -and -not [string]::IsNullOrWhiteSpace($providedSigningKey)) {
  throw '不能同时设置 WCE_SIGNING_KEY_HEX 和 -GenerateEphemeralSigningKey。'
}
if (-not $GenerateEphemeralSigningKey -and [string]::IsNullOrWhiteSpace($providedSigningKey)) {
  throw '缺少 WCE_SIGNING_KEY_HEX。请注入新的 P-256 私钥，或显式使用 -GenerateEphemeralSigningKey。'
}

$previousSigningKey = $env:WCE_SIGNING_KEY_HEX
$ephemeralKeyBytes = $null
$ephemeralEcdsa = $null
if ($GenerateEphemeralSigningKey) {
  $ephemeralEcdsa = [System.Security.Cryptography.ECDsa]::Create(
    [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
  )
  $ephemeralKeyBytes = $ephemeralEcdsa.ExportParameters($true).D
  $env:WCE_SIGNING_KEY_HEX = ([BitConverter]::ToString($ephemeralKeyBytes)).Replace('-', '').ToLowerInvariant()
}

try {
  Push-Location $crate
  try {
    $previousTargetDir = $env:CARGO_TARGET_DIR
    try {
      $env:CARGO_TARGET_DIR = $targetDir
      cargo @cargoArgs
      if ($LASTEXITCODE -ne 0) {
        throw "cargo build failed with exit code $LASTEXITCODE"
      }
    } finally {
      $env:CARGO_TARGET_DIR = $previousTargetDir
    }
  } finally {
    Pop-Location
  }
} finally {
  $env:WCE_SIGNING_KEY_HEX = $previousSigningKey
  if ($null -ne $ephemeralKeyBytes) {
    [Array]::Clear($ephemeralKeyBytes, 0, $ephemeralKeyBytes.Length)
  }
  if ($null -ne $ephemeralEcdsa) {
    $ephemeralEcdsa.Dispose()
  }
}

$dll = Join-Path $targetDir "$profile\wce_integrity.dll"
if (-not (Test-Path $dll)) {
  throw "未找到构建产物：$dll"
}
New-Item -ItemType Directory -Force $outDir | Out-Null
$pyd = Join-Path $outDir 'wce_integrity.pyd'
try {
  Copy-Item -Force $dll $pyd
} catch [System.IO.IOException] {
  throw '标准 wce_integrity.pyd 正被运行中的后端占用。请仅停止本项目后端后重新构建。'
}
$artifactHash = (Get-FileHash -LiteralPath $pyd -Algorithm SHA256).Hash
Write-Host "wce_integrity.pyd -> $pyd"
Write-Host "SHA256: $artifactHash"

$python = Join-Path $repo '.venv\Scripts\python.exe'
if (-not (Test-Path -LiteralPath $python)) {
  throw "未找到项目虚拟环境 Python：$python"
}
$previousPythonPath = $env:PYTHONPATH
try {
  $env:PYTHONPATH = Join-Path $repo 'src'
  $preflightScript = @'
from pathlib import Path

from wechat_decrypt_tool.export_integrity import load_wce_integrity_native

native = load_wce_integrity_native()
css = native.export_css("chat")
compact = "".join(css.split())
expected = (Path.cwd() / "src" / "wechat_decrypt_tool" / "native" / "wce_integrity.pyd").resolve()
actual = Path(native.__file__).resolve()
assert actual == expected, f"loaded unexpected native module: {actual}"
assert ".wechat-voice-transcript" in css
assert ".wechat-voice-wrapper{display:flex;flex-direction:column" in compact
print(f"wce_integrity loaded from: {native.__file__}")
'@
  $preflightScript | & $python -
  if ($LASTEXITCODE -ne 0) {
    throw "wce_integrity CSS 预检失败，退出码：$LASTEXITCODE"
  }
} finally {
  $env:PYTHONPATH = $previousPythonPath
}
