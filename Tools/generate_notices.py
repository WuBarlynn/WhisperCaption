#!/usr/bin/env python3
"""Generate app notices from the exact checked-out build dependencies, without fetching anything."""
from pathlib import Path
import json

ROOT = Path(__file__).resolve().parents[1]
version = json.loads((ROOT / 'Version.json').read_text())['preview_version']
checkouts = ROOT / '.build/mac-product/SourcePackages/checkouts'
pins = {p['identity']: p['state']['version'] for p in json.loads(
    (ROOT / 'WhisperCaption/WhisperCaption.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved').read_text())['pins']}

def notice(name, directory, license_file):
    heading = name + (' ' + pins[name] if name in pins else '')
    result = heading + '\n' + '=' * 72 + '\n' + (directory / license_file).read_text()
    for extra in ('NOTICE.txt', 'NOTICE'):
        if (directory / extra).exists():
            result += '\n\n' + (directory / extra).read_text()
    return result + '\n\n'

transport = f'WhisperCaption / WhisperLAN {version} — Transport Third Party Notices\n\n'
for name in ('swift-certificates', 'swift-asn1', 'swift-crypto'):
    transport += notice(name, checkouts / name, 'LICENSE.txt')
(ROOT / 'WhisperCaption/WhisperCaption/RemoteInference/TransportNotices.txt').write_text(transport)
print('Updated Mac transport notices from pinned dependency checkouts.')
