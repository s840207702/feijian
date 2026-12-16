# 把 Windows 版打成一个 zip：非丨剪-<版本>-windows-x64.zip，解压后双击 feijian.exe 就能用。
#
# 用法：powershell -ExecutionPolicy Bypass -File tools\package_windows.ps1 [-Build] [-Flutter D:\dev\flutter-3.50.1\bin]
# -Build 时先 flutter build windows --release（版本号读 app\pubspec.yaml）。产物在 dist\。
# 打包前要先运行 tools\prepare_ffmpeg_windows.ps1（随包 FFmpeg 和它的许可证）。
# -Test 只在试更新流程时用（见 tools\update_test.md）：不检查是不是连正式网站的包。
param([switch]$Build, [string]$Flutter = '', [switch]$Test)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.Encoding]::UTF8
$root = Split-Path -Parent $PSScriptRoot
$app = Join-Path $root 'app'

$line = Select-String -Path (Join-Path $app 'pubspec.yaml') -Pattern '^version:\s*(\S+)' | Select-Object -First 1
$full = $line.Matches[0].Groups[1].Value
$name, $number = $full -split '\+'

$ffDir = Join-Path $root 'third_party\ffmpeg\windows'
foreach ($f in 'ffmpeg.exe', 'ffprobe.exe', 'LICENSE.txt') {
    if (-not (Test-Path (Join-Path $ffDir $f))) { throw "缺少 third_party\ffmpeg\windows\$f：先运行 tools\prepare_ffmpeg_windows.ps1" }
}

if ($Build) {
    if ($Flutter) { $env:PATH = "$Flutter;" + $env:PATH }
    Push-Location $app
    & flutter.bat build windows --release "--build-name=$name" "--build-number=$number"
    if ($LASTEXITCODE -ne 0) { Pop-Location; throw 'flutter build windows 失败' }
    Pop-Location
}

$release = Join-Path $app 'build\windows\x64\runner\Release'
$exe = Join-Path $release 'feijian.exe'
if (-not (Test-Path $exe)) { throw "找不到 $exe：加 -Build 先构建" }
$built = (Get-Item $exe).VersionInfo.ProductVersion
if ($built -ne $full) { throw "构建出来的是 $built，pubspec 里是 $full：加 -Build 重新构建" }
foreach ($f in 'ffmpeg.exe', 'ffprobe.exe', 'yunjing.exe', 'vcruntime140.dll', 'msvcp140.dll') {
    if (-not (Test-Path (Join-Path $release $f))) { throw "构建目录里缺 $f" }
}

# 试更新流程的包连的是本机，不能当正式包发出去。
if (-not $Test) {
    $so = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes((Join-Path $release 'data\app.so')))
    if (-not $so.Contains('https://feige177.com/feijian/version.json')) { throw '这是试更新流程的包（不连正式网站）：加 -Build 重新构建' }
}

$dist = Join-Path $root 'dist'
$folder = "非丨剪-$name-windows-x64"
# 里面那层文件夹不带版本号：一键更新是在原来的文件夹里换文件，带着旧版本号会看糊涂。
$stage = Join-Path $dist "$folder\非丨剪"
if (Test-Path $stage) { Remove-Item -Recurse -Force $stage }
New-Item -ItemType Directory -Force $stage | Out-Null
Copy-Item -Recurse -Force (Join-Path $release '*') $stage
Copy-Item -Force (Join-Path $ffDir 'LICENSE.txt') (Join-Path $stage 'FFmpeg-LICENSE.txt')
Copy-Item -Force (Join-Path $root 'LICENSE') (Join-Path $stage 'LICENSE.txt')
New-Item -ItemType Directory -Force (Join-Path $stage 'licenses') | Out-Null
Copy-Item -Force (Join-Path $root 'third_party\licenses\*.txt') (Join-Path $stage 'licenses')
Copy-Item -Force (Join-Path $root 'third_party\第三方软件说明.md') (Join-Path $stage 'licenses\THIRD-PARTY.txt')

@"
非丨剪 $name（Windows 64 位）

双击 feijian.exe 打开。整个文件夹放在哪里都行，不用安装；不要只拷 feijian.exe 一个文件出去。

代码按 GPL-3.0 开源：https://github.com/s840207702/feijian ，许可证全文见同目录的 LICENSE.txt。
用到的第三方软件、各自的许可证和源代码地址见 licenses 文件夹里的 THIRD-PARTY.txt，FFmpeg 的许可证见 FFmpeg-LICENSE.txt。
"@ | Out-File -Encoding utf8 (Join-Path $stage '先看这里.txt')

$zip = Join-Path $dist "$folder.zip"
if (Test-Path $zip) { Remove-Item -Force $zip }
Compress-Archive -Path $stage -DestinationPath $zip -CompressionLevel Optimal
$mb = [math]::Round((Get-Item $zip).Length / 1MB, 1)
Write-Host "已打包 -> $zip（$mb MB）"
