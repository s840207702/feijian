# 在 Windows 上一次跑完全部端到端测试（需要窗口，所以要在已登录的桌面会话里跑）。
#
# 用法（在测试机上）：
#   powershell -ExecutionPolicy Bypass -File tools\windows_e2e.ps1 -Out D:\dev\e2e [-Flutter D:\dev\flutter-3.50.1\bin] [-Models D:\dev\e2e-models] [-Speech D:\dev\e2e-input\我的口播.mp4] [-Only tidy,tongbu]
# 通过 SSH 远程跑时加 -Desktop：脚本会登记一个“交互式”计划任务，在已登录的桌面会话里重新运行自己，
# 跑完在 -Out 里写 summary.txt 和 done.txt，各测试的日志在 -Out\logs。
#
# - 运行前从 PATH 里去掉别处的 ffmpeg，确认用的是随包的那份（先跑 tools\prepare_ffmpeg_windows.ps1）。
# - 没给 -Video 时用随包 ffmpeg 生成一段 18 秒、三个镜头、带声音的样片（路径带中文和空格）。
# - -Models 目录里放应用下载好的模型（asr-v1、sound-v1 两个文件夹，从设置目录的 models 拷来）时，才跑字幕、觅音的降噪和人声分离、
#   审片的口播检查；没有就跳过字幕、本地识别，其余照跑。
# - -Speech 是一条真人口播：给了就用在觅音、审片、本地识别、混剪“穿插”里。
# - -Recording 是一段录屏：给了就在运镜里多走一遍录屏。
# - -Only 只跑列出的几个（逗号隔开）。
param(
    [Parameter(Mandatory = $true)][string]$Out,
    [string]$Flutter = '',
    [string]$Video = '',
    [string]$Models = '',
    [string]$Speech = '',
    [string]$Recording = '',
    [string]$Only = '',
    [switch]$Desktop
)
$ErrorActionPreference = 'Continue'
$root = Split-Path -Parent $PSScriptRoot

if ($Desktop) {
    $args = "-NoProfile -ExecutionPolicy Bypass -File `"$PSCommandPath`" -Out `"$Out`""
    if ($Flutter) { $args += " -Flutter `"$Flutter`"" }
    if ($Video) { $args += " -Video `"$Video`"" }
    if ($Models) { $args += " -Models `"$Models`"" }
    if ($Speech) { $args += " -Speech `"$Speech`"" }
    if ($Recording) { $args += " -Recording `"$Recording`"" }
    if ($Only) { $args += " -Only `"$Only`"" }
    New-Item -ItemType Directory -Force $Out | Out-Null
    Remove-Item (Join-Path $Out 'done.txt') -ErrorAction SilentlyContinue
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $args
    $principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive
    Register-ScheduledTask -TaskName feijian_e2e -Action $action -Principal $principal -Force | Out-Null
    Start-ScheduledTask -TaskName feijian_e2e
    Write-Host "已在桌面会话里开始，跑完看 $Out\summary.txt（任务名 feijian_e2e，用完可删：Unregister-ScheduledTask feijian_e2e）"
    exit 0
}

$env:PATH = (($env:PATH -split ';') | Where-Object { $_ -and -not (Test-Path (Join-Path $_ 'ffmpeg.exe')) }) -join ';'
if ($Flutter) { $env:PATH = "$Flutter;" + $env:PATH }
New-Item -ItemType Directory -Force (Join-Path $Out 'logs') | Out-Null
$summary = Join-Path $Out 'summary.txt'
Remove-Item $summary, (Join-Path $Out 'done.txt') -ErrorAction SilentlyContinue
function Note($s) { $s | Out-File -Append -Encoding utf8 $summary }

$ff = Join-Path $root 'third_party\ffmpeg\windows\ffmpeg.exe'
if (-not (Test-Path $ff)) { Note '缺少随包 ffmpeg：先运行 tools\prepare_ffmpeg_windows.ps1'; 'done' | Out-File (Join-Path $Out 'done.txt'); exit 1 }
if (-not $Video) {
    $Video = Join-Path $Out '样片 测试.mp4'
    if (-not (Test-Path $Video)) {
        & $ff -y -loglevel error -f lavfi -i 'testsrc2=s=1280x720:r=30:d=6' -f lavfi -i 'smptebars=s=1280x720:r=30:d=6' `
            -f lavfi -i 'testsrc=s=1280x720:r=30:d=6' -f lavfi -i 'sine=f=440:d=18' `
            -filter_complex '[0:v][1:v][2:v]concat=n=3:v=1:a=0[v]' -map '[v]' -map 3:a -c:v libx264 -pix_fmt yuv420p -c:a aac -shortest $Video
    }
}

$withVideo = 'miyin', 'split', 'convert', 'protect', 'montage', 'watermark'
$tests = 'gallery', 'dialog_gallery', 'update', 'model_setup', 'split', 'montage', 'filter', 'tongbu', 'watermark', 'protect', 'yunjing', 'tidy', 'convert', 'miyin', 'review'
$asr = if ($Models) { Join-Path $Models 'asr-v1' } else { '' }
if ($asr -and (Test-Path $asr)) { $tests += 'subtitle' } else { $asr = ''; Note '没给识别模型（-Models）：跳过 subtitle、local_asr，审片不查口播' }
if ($Speech) {
    $tests += 'montage_smart'
    # 混剪“穿插”的素材：样片和口播放一个文件夹。
    $smart = Join-Path $Out '混剪素材'
    New-Item -ItemType Directory -Force $smart | Out-Null
    Copy-Item -Force $Video, $Speech $smart
    if ($asr) {
        $tests += 'local_asr'
        & $ff -y -loglevel error -i $Speech -vn -ac 1 -ar 16000 -f s16le (Join-Path $Out 'voice.pcm')
    }
}
if ($Only) { $tests = $Only -split ',' }

Set-Location (Join-Path $root 'app')
foreach ($t in $tests) {
    $defs = @("--dart-define=FEIJIAN_E2E_OUT=$(Join-Path $Out $t)")
    if ($withVideo -contains $t) { $defs += "--dart-define=FEIJIAN_E2E_VIDEO=$Video" }
    if ($t -eq 'miyin' -and $Speech -and $Models -and (Test-Path (Join-Path $Models 'sound-v1'))) {
        $quiet = Join-Path $Out '太轻的录音.wav'
        & $ff -y -loglevel error -i $Speech -vn -af volume=-12dB -c:a pcm_s16le $quiet
        $defs += "--dart-define=FEIJIAN_E2E_AUDIO=$quiet", "--dart-define=FEIJIAN_E2E_MIX=$Speech"
        $defs += "--dart-define=FEIJIAN_E2E_MODELS=$(Join-Path $Models 'sound-v1')"
    }
    if ($t -eq 'yunjing' -and $Recording) { $defs += "--dart-define=FEIJIAN_E2E_VIDEO=$Recording" }
    if ($t -eq 'review' -and $asr) { $defs += "--dart-define=FEIJIAN_ASR_DIR=$asr" }
    if ($t -eq 'subtitle') { $defs += "--dart-define=FEIJIAN_ASR_MODELS=$asr" }
    if ($t -eq 'local_asr') { $defs += "--dart-define=FEIJIAN_ASR_MODELS=$asr", "--dart-define=FEIJIAN_ASR_PCM=$(Join-Path $Out 'voice.pcm')" }
    if ($t -eq 'montage_smart') { $defs += "--dart-define=FEIJIAN_E2E_DIR=$smart", '--dart-define=FEIJIAN_E2E_TARGET=12' }
    $log = Join-Path $Out "logs\$t.txt"
    $t0 = Get-Date
    & flutter.bat test "integration_test\${t}_e2e_test.dart" -d windows @defs *> $log
    $ok = Select-String -Path $log -Pattern 'All tests passed' -Quiet
    Note ("{0}: {1} ({2}s)" -f $t, $(if ($ok) { 'PASS' } else { 'FAIL' }), [int]((Get-Date) - $t0).TotalSeconds)
}
'done' | Out-File (Join-Path $Out 'done.txt')
