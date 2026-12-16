#!/usr/bin/env python3
"""发版时把要传的东西一次备齐：网站上的 version.json、GitHub 用的整包、一键更新用的小包。

用法（两个平台的整包先打好，见 package_macos.sh、package_windows.ps1）：
  python3 tools/version_json.py \
    --full-url https://github.com/…/releases/download/v5.51.0 \
    --note '第一条更新说明' --note '第二条' [--min 5.49.0] \
    --base 旧版的整包.zip [--base 再旧一版的整包.zip …] \
    dist/非丨剪-5.51.0-macos-M芯片.zip dist/非丨剪-5.51.0-macos-Intel.zip dist/非丨剪-5.51.0-windows-x64.zip

在 dist/发版-<版本>/ 里放好：
  GitHub/       整包，名字换成英文（GitHub 会去掉中文），传到 --full-url 那个发布页
  小包/         只有改动过的文件，传到 --patch-url（付费加速，所以只放小的）
  version.json  最后再传到网站 feijian/ 下面：前两样能下载了才传它
网盘传原来那三个中文名的整包就行。

小包：软件拿它和电脑上现有的那份拼出新版。--base 给哪几个旧版，从那几个版本就能用小包更新；里面放的是和其中任何一个
不一样的文件，所以隔几版没更新也能用。别的版本、拼不出来的，软件会自己改下整包。
换了 ffmpeg 一类的大文件时小包会很大，超过 --max-patch-mb 就不放，那一版都走整包（免费的）。

少给了哪个平台的包，就当它的新版还没出：用 --keep 旧的version.json 把它原来的那份带过来。
"""
import argparse
import datetime
import hashlib
import json
import pathlib
import re
import shutil
import stat
import sys
import unicodedata
import urllib.parse
import zipfile

# GitHub 上的文件名 → version.json 里的名字（软件按后一个认自己，见 app_update.dart 的 currentPlatform）。
PLATFORMS = {'macos-arm64': 'macos', 'macos-intel': 'macos-intel', 'windows-x64': 'windows'}
# 整包的中文名 → GitHub 上的文件名。5.50.1 和更早的 Mac 包只支持 Apple 芯片，名字里没写芯片。
NAMES = {'macos-M芯片': 'macos-arm64', 'macos-Intel': 'macos-intel', 'windows-x64': 'windows-x64', 'macos': 'macos-arm64'}


def name_of(path):
    m = re.fullmatch(r'非丨剪-(\d+\.\d+\.\d+)-(.+)\.zip', unicodedata.normalize('NFC', path.name))
    if not m or m[2] not in NAMES:
        sys.exit(f'文件名认不出来：{path.name}')
    return m[1], NAMES[m[2]]


def inner(info):
    """压缩包里一个文件的位置，去掉最外面那层文件夹；不是软件里的东西返回空。"""
    name = info.filename
    if not info.flag_bits & 0x800:  # Mac 的 ditto 不标明文件名是 UTF-8，Python 会当成老编码读
        name = name.encode('cp437').decode('utf-8')
    name = name.replace('\\', '/')  # Windows 打的包用反斜杠分隔
    return '' if name.endswith('/') or name.startswith('__MACOSX/') else name.partition('/')[2]


def files_of(path):
    """整包里的每个文件：位置（去掉最外面那层文件夹） → 大小、SHA-256、能不能执行、快捷方式指向哪。"""
    out = {}
    with zipfile.ZipFile(path) as z:
        for info in z.infolist():
            rel = inner(info)
            if not rel:
                continue
            mode, data = info.external_attr >> 16, z.read(info)
            if stat.S_ISLNK(mode):
                out[rel] = {'path': rel, 'link': data.decode()}
                continue
            out[rel] = {'path': rel, 'size': len(data), 'sha256': hashlib.sha256(data).hexdigest()}
            if mode & 0o100:
                out[rel]['x'] = True
    return out


def make_patch(full, bases, version, out):
    """打小包。放进去的是和任何一个旧版对不上的文件。"""
    new = files_of(full)
    olds = [files_of(b) for b in bases]
    changed = {
        e['sha256']: rel
        for rel, e in new.items()
        if 'sha256' in e and any(old.get(rel, {}).get('sha256') != e['sha256'] for old in olds)
    }
    manifest = {'format': 'feijian-update/0.1', 'version': version, 'files': list(new.values())}
    with zipfile.ZipFile(full) as src, zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        z.writestr('manifest.json', json.dumps(manifest, ensure_ascii=False, separators=(',', ':')))
        for info in src.infolist():
            rel = inner(info)
            sha = new.get(rel, {}).get('sha256')
            if sha and changed.get(sha) == rel:
                z.writestr(f'files/{sha}', src.read(info))
    return sorted(changed.values())


def entry(path, url):
    return {
        'url': url.rstrip('/') + '/' + urllib.parse.quote(path.name),
        'size': path.stat().st_size,
        'sha256': hashlib.sha256(path.read_bytes()).hexdigest(),
    }


def main():
    a = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    a.add_argument('zips', nargs='+', type=pathlib.Path, help='新版的整包')
    a.add_argument('--full-url', required=True, help='整包放在哪（GitHub 发布页的下载地址）')
    a.add_argument('--patch-url', default='https://download.feige177.com/feijian', help='小包放在哪')
    a.add_argument('--base', action='append', default=[], type=pathlib.Path, help='旧版的整包，可以写几次')
    a.add_argument('--max-patch-mb', type=float, default=40)
    a.add_argument('--note', action='append', default=[])
    a.add_argument('--min', help='低于这个版本的会自动弹窗催更新')
    a.add_argument('--keep', type=pathlib.Path)
    a.add_argument('--out', type=pathlib.Path, help='默认 dist/发版-<版本>')
    a = a.parse_args()

    if not a.note:
        sys.exit('至少写一条 --note（更新窗口里“这次更新”那几条）')
    if len(a.note) > 8 or any(len(n) > 120 for n in a.note):
        sys.exit('更新说明最多 8 条，每条最多 120 个字')
    versions = {name_of(z)[0] for z in a.zips}
    if len(versions) != 1:
        sys.exit(f'几个包的版本不一样：{sorted(versions)}')
    version = versions.pop()
    out = a.out or pathlib.Path(__file__).resolve().parent.parent / 'dist' / f'发版-{version}'
    if out.exists():
        sys.exit(f'{out} 已经有了：先删掉或者用 --out 换个地方')
    (out / 'GitHub').mkdir(parents=True)

    bases = {}
    for b in a.base:
        v, plat = name_of(b)
        if v == version:
            sys.exit(f'--base 要给旧版的包：{b.name}')
        bases.setdefault(plat, {})[v] = b

    platforms = {}
    for z in a.zips:
        plat = name_of(z)[1]
        full = out / 'GitHub' / f'feijian-{version}-{plat}.zip'
        shutil.copyfile(z, full)
        platforms[PLATFORMS[plat]] = p = {'latest': version, 'package': entry(full, a.full_url)}
        olds = bases.get(plat)
        if not olds:
            print(f'{plat}：整包 {full.stat().st_size / 1e6:.0f} MB；没给 --base，不打小包')
            continue
        (out / '小包').mkdir(exist_ok=True)
        patch = out / '小包' / f'feijian-{version}-{plat}-update.zip'
        changed = make_patch(z, olds.values(), version, patch)
        mb = patch.stat().st_size / 1e6
        said = f'{plat}：整包 {full.stat().st_size / 1e6:.0f} MB，小包 {mb:.1f} MB（{len(changed)} 个文件）'
        if mb > a.max_patch_mb:
            patch.unlink()
            print(f'{said}——太大，不放，这一版走整包。改动的有：{"、".join(changed[:8])}')
            continue
        p['patch'] = {**entry(patch, a.patch_url), 'from': sorted(olds, key=lambda v: [int(n) for n in v.split('.')])}
        print(f'{said}，能从 {"、".join(p["patch"]["from"])} 更新')

    missing = set(PLATFORMS.values()) - set(platforms)
    if missing:
        old = json.loads(a.keep.read_text('utf-8')) if a.keep else {}
        for name in missing:
            kept = old.get('platforms', {}).get(name)
            if not kept:
                sys.exit(f'没给 {name} 的包：一起给，或者用 --keep 带上原来的 version.json')
            platforms[name] = kept
    info = {
        'format': 'feijian-version/0.1',
        'latest': version,
        'released': datetime.date.today().isoformat(),
        'notes': a.note,
        'platforms': platforms,
    }
    if a.min:
        info['minSupported'] = a.min
    (out / 'version.json').write_text(json.dumps(info, ensure_ascii=False, indent=2) + '\n', 'utf-8')
    print(f'备齐了 -> {out}')


main()
