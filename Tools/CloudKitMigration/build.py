#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 WSurf Agency
# SPDX-License-Identifier: BUSL-1.1

"""Build the two operator-only CloudKit helpers with restricted entitlements."""

import argparse
import os
from pathlib import Path
import plistlib
import runpy
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
TOOLS = ROOT / 'Tools'
CORE = ROOT / 'Packages/WSurfCore/Sources/WSurfCore'


def compile_bridge(scratch):
    exe = scratch / 'Transfer'
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '6', '-warnings-as-errors', '-parse-as-library',
                    '-target', 'arm64-apple-macos26.0', '-module-cache-path', scratch / 'modules',
                    HERE / 'Transfer.swift', CORE / 'SyncEngine.swift', CORE / 'CloudKitRecordMapping.swift',
                    '-o', exe], check=True)
    subprocess.run([exe, 'self-test'], check=True)
    subprocess.run([sys.executable, '-I', '-B', HERE / 'test_migration.py'], check=True)
    return exe


def sign(role, profile_path, identity, exe, output, commit):
    check = runpy.run_path(str(TOOLS / ('check-icloud-' + role.lower() + '-signing.py')))
    profile = check['read_profile'](profile_path)
    check['check_host_profile'](profile)
    app = output / (role + '.app')
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    shutil.copy2(exe, contents / 'MacOS/Transfer')
    shutil.copyfile(profile_path, contents / 'embedded.provisionprofile')
    info = dict(CFBundleIdentifier=check['HOST'], CFBundleExecutable='Transfer', CFBundleName='WSurf Transfer ' + role,
                CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0',
                LSMinimumSystemVersion='26.0', LSBackgroundOnly=True, WSurfTransferCommit=commit)
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
    requested = {k: profile['Entitlements'][k] for k in (check['APP_ID'], check['TEAM_KEY'])}
    requested.update({'com.apple.developer.icloud-services': ['CloudKit'],
                      'com.apple.developer.icloud-container-identifiers': ['iCloud.io.wsagency.wsurf'],
                      'com.apple.developer.icloud-container-environment': role,
                      'com.apple.developer.aps-environment': role.lower()})
    config = exe.parent / (role + '.entitlements')
    config.write_bytes(plistlib.dumps(requested))
    subprocess.run(['codesign', '--sign', identity, '--force', '--options', 'runtime',
                    '--timestamp' if role == 'Production' else '--timestamp=none', '--entitlements', config, app], check=True)
    embedded = check['read_profile'](contents / 'embedded.provisionprofile')
    if embedded['UUID'] != profile['UUID'] or check['signed_entitlements'](app, check['HOST'], embedded) != requested:
        raise ValueError('Transfer identity verification failed')
    subprocess.run([contents / 'MacOS/Transfer', 'self-test'], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('self-test')
    build = commands.add_parser('sign')
    for role in ('development', 'production'):
        build.add_argument(role + '_profile', type=Path)
        build.add_argument(role + '_identity')
    build.add_argument('output', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    scratch_root = ROOT / 'build/cloudkit-migration'
    scratch_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=scratch_root) as tmp:
        exe = compile_bridge(Path(tmp))
        if args.command == 'sign':
            commit = runpy.run_path(str(TOOLS / 'CloudKitTransportProbe/build.py'))['merged_source']()
            output = args.output.resolve()
            if not output.is_relative_to(ROOT / 'build'):
                raise ValueError('Use a new private build directory')
            output.mkdir(mode=0o700)
            for role in ('Development', 'Production'):
                sign(role, getattr(args, role.lower() + '_profile'), getattr(args, role.lower() + '_identity'), exe, output, commit)
            shutil.copyfile(HERE / 'migration.py', output / 'migration.py')
            print('Verified both local transfer helpers for', commit)


if __name__ == '__main__':
    main()
