Param(
  [switch]$SkipFfmpeg
)

$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$dist = Join-Path $here 'dist'
$blob = Join-Path $dist 'sea-prep.blob'
$exe = Join-Path $dist 'XuperRelay.exe'
$ffmpeg = Join-Path $dist 'ffmpeg.exe'
$cachedFfmpeg = Join-Path $here 'ffmpeg.exe'
$zip = Join-Path $here 'XuperRelay-win64.zip'

if (Test-Path $dist) {
  Remove-Item -LiteralPath $dist -Recurse -Force
}
New-Item -ItemType Directory -Path $dist | Out-Null
Copy-Item -LiteralPath (Join-Path $here 'server.js') -Destination (Join-Path $dist 'server.js')

if (Test-Path $cachedFfmpeg) {
  Copy-Item -LiteralPath $cachedFfmpeg -Destination $ffmpeg
} elseif (-not $SkipFfmpeg -and -not (Test-Path $ffmpeg)) {
  $url = 'https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip'
  $archive = Join-Path $env:TEMP 'xuperrelay-ffmpeg.zip'
  Write-Host "Descargando ffmpeg..."
  Invoke-WebRequest -Uri $url -OutFile $archive -UseBasicParsing
  $extract = Join-Path $env:TEMP 'xuperrelay-ffmpeg'
  if (Test-Path $extract) {
    Remove-Item -LiteralPath $extract -Recurse -Force
  }
  Expand-Archive -LiteralPath $archive -DestinationPath $extract -Force
  $found = Get-ChildItem -Path $extract -Recurse -Filter 'ffmpeg.exe' | Select-Object -First 1
  if (-not $found) {
    throw 'No se encontro ffmpeg.exe en el paquete descargado'
  }
  Copy-Item -LiteralPath $found.FullName -Destination $ffmpeg
  Copy-Item -LiteralPath $found.FullName -Destination $cachedFfmpeg
  Remove-Item -LiteralPath $archive -Force
  Remove-Item -LiteralPath $extract -Recurse -Force
}

Push-Location $here
try {
  node --experimental-sea-config sea-config.json
  if ($LASTEXITCODE -ne 0) {
    throw 'Fallo la generacion del blob SEA'
  }
  $nodeExe = (Get-Command node).Source
  Copy-Item -LiteralPath $nodeExe -Destination $exe
  npx --yes postject $exe NODE_SEA_BLOB $blob --sentinel-fuse NODE_SEA_FUSE_fce680ab2cc467b6e072b8b5df1996b2
  if ($LASTEXITCODE -ne 0) {
    throw 'Fallo la inyeccion del blob SEA'
  }
}
finally {
  Pop-Location
}

Remove-Item -LiteralPath $blob -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath (Join-Path $dist 'server.js') -Force -ErrorAction SilentlyContinue

if (Test-Path $zip) {
  Remove-Item -LiteralPath $zip -Force
}
Compress-Archive -Path (Join-Path $dist 'XuperRelay.exe'), $ffmpeg -DestinationPath $zip -CompressionLevel Optimal
Write-Host "Listo: $zip"
