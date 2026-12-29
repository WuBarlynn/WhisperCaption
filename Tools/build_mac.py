#!/usr/bin/env python3
"""Build and ad-hoc sign a local arm64 Mac app; no developer account or remote publishing."""
from pathlib import Path
import hashlib
import json
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
RELEASE = json.loads((ROOT / 'Version.json').read_text())
DIST = ROOT / 'dist'
BUILD = ROOT / '.build/mac-product'
DIST.mkdir(exist_ok=True)
config = ROOT / 'WhisperCaption/Local.xcconfig'
if not config.exists():
    shutil.copy2(config.with_name('Local.xcconfig.template'), config)
with (DIST / 'WhisperCaption-build.log').open('w') as log:
    subprocess.run(['xcodebuild', '-project', str(ROOT / 'WhisperCaption/WhisperCaption.xcodeproj'),
        '-scheme', 'WhisperCaption', '-onlyUsePackageVersionsFromResolvedFile', '-configuration', 'Release', '-destination', 'platform=macOS,arch=arm64',
        '-derivedDataPath', str(BUILD), 'CODE_SIGNING_ALLOWED=NO', 'ONLY_ACTIVE_ARCH=YES',
        f"MARKETING_VERSION={RELEASE['preview_version']}", f"CURRENT_PROJECT_VERSION={RELEASE['build']}", 'build'], check=True, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT)
app = DIST / 'WhisperCaption.app'
if app.exists():
    shutil.rmtree(app)
shutil.copytree(BUILD / 'Build/Products/Release/WhisperCaption.app', app, symlinks=True)
subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', '--options', 'runtime',
    '--entitlements', str(ROOT / 'WhisperCaption/WhisperCaption.entitlements'), str(app)], check=True)
subprocess.run(['codesign', '--verify', '--strict', str(app)], check=True)
archive = DIST / f"WhisperCaption-iPhone-{RELEASE['preview_version']}-macOS-arm64.zip"
subprocess.run(['ditto', '-c', '-k', '--norsrc', '--keepParent', str(app), str(archive)], check=True)
digest = hashlib.sha256(archive.read_bytes()).hexdigest()
archive.with_suffix(archive.suffix + '.sha256').write_text(f'{digest}  {archive.name}\n')
print(f'Mac app: {app}\nArchive: {archive}\nSHA-256: {digest}\nSigning: ad hoc, not notarized')
