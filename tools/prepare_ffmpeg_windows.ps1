# 把 ffmpeg.exe / ffprobe.exe 放进 third_party\ffmpeg\windows\，构建时 CMake 会装到 feijian.exe 旁边。
#
# 用法：powershell -ExecutionPolicy Bypass -File tools\prepare_ffmpeg_windows.ps1 -Source <含 ffmpeg.exe 的目录>
#
# 要求：不依赖 DLL 的静态构建，例如 https://github.com/BtbN/FFmpeg-Builds/releases 的
# ffmpeg-n9.1-latest-win64-gpl-9.1.zip（解压后的 bin 目录）。带 avcodec-*.dll 的共享构建（-shared）
# 只拷两个 exe 到别人电脑上跑不起来，脚本会先在一个空文件夹里试跑，跑不起来就拒绝。
param(
    [Parameter(Mandatory = $true)][string]$Source
)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$dest = Join-Path $root 'third_party\ffmpeg\windows'

# 先拷到一个只有这两个文件的临时文件夹里试跑（PATH 只留系统目录），确认不缺 DLL。
$probe = Join-Path ([IO.Path]::GetTempPath()) ("feijian_ffmpeg_" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force -Path $probe | Out-Null
try {
    foreach ($bin in 'ffmpeg.exe', 'ffprobe.exe') {
        $src = Join-Path $Source $bin
        if (-not (Test-Path $src)) { throw "找不到 $src" }
        Copy-Item -Force $src (Join-Path $probe $bin)
    }
    $oldPath = $env:PATH
    $env:PATH = "$env:SystemRoot\System32;$env:SystemRoot"
    try {
        foreach ($bin in 'ffmpeg.exe', 'ffprobe.exe') {
            $p = Start-Process -FilePath (Join-Path $probe $bin) -ArgumentList '-hide_banner', '-version' `
                -NoNewWindow -Wait -PassThru -RedirectStandardOutput (Join-Path $probe 'out.txt')
            if ($p.ExitCode -ne 0) { throw "$bin 单独放在空文件夹里跑不起来（退出码 $($p.ExitCode)），多半是依赖 DLL 的共享构建，请换静态构建" }
        }
    } finally { $env:PATH = $oldPath }

    New-Item -ItemType Directory -Force -Path $dest | Out-Null
    foreach ($bin in 'ffmpeg.exe', 'ffprobe.exe') { Copy-Item -Force (Join-Path $probe $bin) (Join-Path $dest $bin) }
    # 许可证一起留着（打包时放进安装包，GPL 要求随附）：BtbN 的构建在 bin 的上一层。
    $license = @((Join-Path $Source 'LICENSE.txt'), (Join-Path (Split-Path -Parent $Source) 'LICENSE.txt')) | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($license) { Copy-Item -Force $license (Join-Path $dest 'LICENSE.txt') } else { Write-Warning '没找到 FFmpeg 的 LICENSE.txt，打包前请手动放到 third_party\ffmpeg\windows\' }
} finally {
    Remove-Item -Recurse -Force $probe -ErrorAction SilentlyContinue
}
& (Join-Path $dest 'ffmpeg.exe') -hide_banner -version | Select-Object -First 1
Write-Host "已准备好 -> $dest"
