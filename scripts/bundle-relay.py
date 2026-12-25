"""Build an allow-listed, private host runtime. Never copy relay/data or the user's node_modules."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parents[1]
VERSION = '24.24.0'
DIGESTS = {
    'darwin-arm64.tar.gz': 'a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14',
    'darwin-x64.tar.gz': '584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272',
    'win-x64.zip': '97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc',
}


def runtime(variant, stage, executable_name='node'):
    name = f'node-v{VERSION}-{variant}'
    cache = ROOT / 'build/verified-runtimes'
    cache.mkdir(parents=True, exist_ok=True)
    archive = cache / name
    if not archive.exists() or hashlib.sha256(archive.read_bytes()).hexdigest() != DIGESTS[variant]:
        subprocess.run(['curl', '-fsSL', '--retry', '3', '--proto', '=https', '-o', str(archive),
                        f'https://nodejs.org/dist/v{VERSION}/{name}'], check=True)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != DIGESTS[variant]:
            raise RuntimeError('Node runtime checksum mismatch')
    if variant.endswith('.zip'):
        with zipfile.ZipFile(archive) as z:
            for item in ['node.exe', 'LICENSE']:
                (stage / item).write_bytes(z.read(name[:-4] + '/' + item))
    else:
        with tarfile.open(archive) as tar:
            executable = tar.extractfile(name[:-7] + '/bin/node').read()
            (stage / executable_name).write_bytes(executable)
            (stage / 'LICENSE').write_bytes(tar.extractfile(name[:-7] + '/LICENSE').read())


def bundle(target):
    windows = target == 'windows'
    output = ROOT / ('windows/src-tauri/relay' if windows else 'build/Agent Workbench.app/Contents/Resources/relay')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        root = Path(temp)
        stage = root / 'relay'
        (stage / 'public').mkdir(parents=True)
        for item in ('config.js', 'desktop.js', 'host.js', 'phone.js', 'public/channel.js', 'package.json'):
            shutil.copyfile(ROOT / 'relay' / item, stage / item)
        for item in ('package.json', 'package-lock.json'):
            shutil.copyfile(ROOT / 'relay' / item, root / item)
        subprocess.run([shutil.which('npm.cmd' if os.name == 'nt' else 'npm'), 'ci', '--omit=dev', '--ignore-scripts', '--no-fund', '--no-audit'],
                       cwd=root, check=True)
        deps = stage / 'node_modules'
        shutil.copytree(root / 'node_modules/ws', deps / 'ws')
        qr = deps / 'qrcode-generator'
        (qr / 'dist').mkdir(parents=True)
        for item in ('package.json', 'dist/qrcode.mjs'):
            shutil.copyfile(root / 'node_modules/qrcode-generator' / item, qr / item)
        (qr / 'LICENSE').write_text("""Copyright (c) 2009 Kazuhiko Arase

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
""")
        if windows:
            runtime('win-x64.zip', stage)
        else:
            slices = []
            for variant, executable_name in (
                ('darwin-arm64.tar.gz', 'node-arm64'),
                ('darwin-x64.tar.gz', 'node-x64'),
            ):
                runtime(variant, root, executable_name)
                slices.append(root / executable_name)
            shutil.copyfile(root / 'LICENSE', stage / 'LICENSE')
            subprocess.run(['lipo', '-create', *slices, '-output', stage / 'node'], check=True)
            (stage / 'node').chmod(0o755)
            subprocess.run(['codesign', '--force', '--sign', '-', stage / 'node'], check=True)
        if output.exists():
            output.rename(root / 'previous')
        stage.rename(output)


if __name__ == '__main__':
    if sys.argv[1:] not in (['windows'], ['macos']):
        raise SystemExit('Usage: bundle-relay.py windows|macos')
    bundle(sys.argv[1])
