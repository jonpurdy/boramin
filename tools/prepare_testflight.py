#!/usr/bin/env python3
"""Archive BoraMin and optionally export a locally saved TestFlight distribution.

Uses Xcode's standard archive/export workflow. Never uploads a build or copies
CloudKit records. The CloudKit Production schema must be deployed separately.
"""
from datetime import datetime
from pathlib import Path
import argparse
import plistlib
import subprocess

root = Path(__file__).resolve().parent.parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('platform', choices=['ios', 'tvos', 'macos'])
parser.add_argument('--export', action='store_true', help='Also export an App Store Connect distribution locally (no upload)')
parser.add_argument('--organizer', action='store_true', help='Save the archive in Xcode Organizer’s default Archives folder')
parser.add_argument('--build-number', type=int, help='Optional positive build number for the archive')
args = parser.parse_args()
if args.build_number is not None and args.build_number < 1:
    parser.error('--build-number must be positive')

project, scheme, destination = {
    'ios': ('BoraMin.xcodeproj', 'BoraMin iOS', 'generic/platform=iOS'),
    'tvos': ('BoraMin.xcodeproj', 'BoraMin tvOS', 'generic/platform=tvOS'),
    'macos': ('BoraMin.xcodeproj', 'BoraMin macOS', 'generic/platform=macOS'),
}[args.platform]
output = root/'build/TestFlight'/args.platform
archive = output/'BoraMin.xcarchive'
if args.organizer:
    now = datetime.now()
    directory = Path.home()/'Library/Developer/Xcode/Archives'/now.strftime('%Y-%m-%d')
    archive = directory/f"{scheme} {now:%H.%M.%S.%f}.xcarchive"
output.mkdir(parents=True, exist_ok=True)
archive.parent.mkdir(parents=True, exist_ok=True)
command = ['xcodebuild', '-project', project, '-scheme', scheme, '-configuration', 'Release',
           '-destination', destination, '-derivedDataPath', str(root/'build/TestFlight/DerivedData'/args.platform),
           '-archivePath', str(archive), '-allowProvisioningUpdates', 'archive']
if args.platform == 'macos':
    # Bundled Mac media libraries support Apple Silicon, not Intel.
    command.extend(['ARCHS=arm64', 'ONLY_ACTIVE_ARCH=YES'])
if args.build_number is not None:
    command.append(f'CURRENT_PROJECT_VERSION={args.build_number}')
subprocess.run(command, cwd=root, check=True)
info = plistlib.loads((archive/'Info.plist').read_bytes())
properties = info['ApplicationProperties']
app = archive / 'Products' / properties['ApplicationPath']
contents = app / 'Contents' if args.platform == 'macos' else app
app_info = plistlib.loads((contents / 'Info.plist').read_bytes())
identity = app_info.get('BoraMinAppBundleIdentifier')
if not identity or identity.startswith('$(') or identity != properties.get('CFBundleIdentifier'):
    raise SystemExit('Archive has the wrong app identity; refusing to export.')
print(f'Archive: {archive}', flush=True)
if args.export:
    options = root/'Config/TestFlightExportOptions.plist'
    settings = plistlib.loads(options.read_bytes())
    if settings.get('destination') != 'export' or settings.get('iCloudContainerEnvironment') != 'Production':
        raise SystemExit('Expected a local export with Production iCloud; refusing to continue.')
    if not properties.get('Team'):
        raise SystemExit('Archive has no signing team; refusing to export.')
    settings['teamID'] = properties['Team']
    options = output/'ExportOptions.plist'
    options.write_bytes(plistlib.dumps(settings))
    subprocess.run(['xcodebuild', '-exportArchive', '-archivePath', str(archive),
                    '-exportPath', str(output/'Export'), '-exportOptionsPlist', str(options),
                    '-allowProvisioningUpdates'], cwd=root, check=True)
    print(f'Local distribution export: {output / "Export"}', flush=True)
