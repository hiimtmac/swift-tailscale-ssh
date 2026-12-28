#!/usr/bin/env python3
"""Run only the focused EOF reproducer against the pinned provider or candidate patch.

The candidate is an isolated development checkout. Production resolution is
never changed. Run serially in the standard bounded scope.
"""
from pathlib import Path
import sys
import argparse
import json
import os
import subprocess


# The owning swift-tailscale-ssh package; the probe uses its settings. The
# package tracks no lockfile, so pins come from the one a local build left or
# else the core's reviewed lockfile beside it (the monorepo and CI layout).
ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT.parent / 'swift-tailscale'

# Apple main after 0.15.5; the fork adds two commits.
REVISION = '562fcd454e9750654d7313fac7a5bbb918e011a1'
FORK = 'b5ec5b2a4de9293e4076c0df8c6d026d15508ed3'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--patched', action='store_true')
    parser.add_argument('--fork', action='store_true', help='Check the exact production fork commit')
    args = parser.parse_args()
    if args.fork and args.patched:
        parser.error('Choose --fork or --patched')
    directory = ROOT / '.build/ssh/provider-probe'
    checkout = directory / ('fork/swift-nio-ssh' if args.fork else 'stock/swift-nio-ssh')
    revision = FORK if args.fork else REVISION
    url = 'https://github.com/hiimtmac/swift-nio-ssh.git' if args.fork else 'https://github.com/apple/swift-nio-ssh.git'
    package = checkout.parent / 'probe'
    package.mkdir(parents=True, exist_ok=True)
    if not checkout.exists():
        subprocess.run(['git', 'clone', '--no-checkout', url, str(checkout)], check=True)
        subprocess.run(['git', '-C', str(checkout), 'checkout', '--detach', revision], check=True)
    actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    if actual != revision:
        # The pin moved since this cached checkout was made. Follow it only from a clean
        # checkout, so an applied candidate patch is never discarded.
        if subprocess.check_output(['git', '-C', str(checkout), 'status', '--porcelain'], text=True).strip():
            sys.exit(f'{checkout} is at {actual[:12]} with local changes, not the pinned {revision[:12]}; '
                     'remove it to start over')
        subprocess.run(['git', '-C', str(checkout), 'fetch', 'origin', revision], check=True)
        subprocess.run(['git', '-C', str(checkout), 'checkout', '--detach', revision], check=True)
        # The probe's lockfile was derived from the owner's pins when the checkout was made.
        (package / 'Package.resolved').unlink(missing_ok=True)
        actual = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD'], text=True).strip()
    assert actual == revision
    patch = Path(__file__).resolve().parent / 'nio-ssh-half-close.patch'
    if args.fork:
        base = subprocess.check_output(['git', '-C', str(checkout), 'rev-parse', 'HEAD~2'], text=True).strip()
        assert base == REVISION
        changes = subprocess.check_output(['git', '-C', str(checkout), 'diff', '--numstat', REVISION, FORK], text=True).strip()
        # The source correction plus the upstream EOF regression tests added with it.
        assert changes == ('2\t2\tSources/NIOSSH/Child Channels/ChildChannelStateMachine.swift\n'
                           '139\t0\tTests/NIOSSHTests/ChildChannelMultiplexerTests.swift')
        subprocess.run(['git', '-C', str(checkout), 'apply', '--reverse', '--check', str(patch)], check=True)
    diff = subprocess.check_output(['git', '-C', str(checkout), 'diff'], text=True)
    if args.patched and not diff:
        subprocess.run(['git', '-C', str(checkout), 'apply', str(patch)], check=True)
    elif not args.patched and diff:
        subprocess.run(['git', '-C', str(checkout), 'apply', '--reverse', '--check', str(patch)], check=True)
        subprocess.run(['git', '-C', str(checkout), 'apply', '--reverse', str(patch)], check=True)
    if args.patched:
        subprocess.run(['git', '-C', str(checkout), 'apply', '--reverse', '--check', str(patch)], check=True)
    source = (ROOT / 'Package.swift').read_text()
    settings = source[source.index('let applePlatforms:'):source.index('let package = Package(')]
    manifest = '// swift-tools-version: 6.4\nimport PackageDescription\n' + settings + '''let package = Package(name: "SSHProviderProbe", dependencies: [
    .package(path: "../swift-nio-ssh"),
    .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.0"),
    .package(url: "https://github.com/apple/swift-crypto.git", exact: "5.1.1"),
], targets: [.testTarget(name: "SSHProviderProbeTests", dependencies: [
    .product(name: "NIOSSH", package: "swift-nio-ssh")
], swiftSettings: languageSettings + [.define("SSH")])], swiftLanguageModes: [.v6])
'''
    (package / 'Package.swift').write_text(manifest)
    tests = package / 'Tests'
    if not tests.exists(): tests.symlink_to(Path(__file__).resolve().parent / 'Tests', target_is_directory=True)
    if not (package / 'Package.resolved').exists():
        lockfile = ROOT / 'Package.resolved'
        pins = json.loads((lockfile if lockfile.is_file() else CORE / 'Package.resolved').read_text())
        pins.pop('originHash', None)
        pins['pins'] = [p for p in pins['pins'] if p['identity'] != 'swift-nio-ssh']
        (package / 'Package.resolved').write_text(json.dumps(pins, indent=2) + '\n')
    subprocess.run(['swift', 'test', '--package-path', str(package), '--scratch-path', str(directory / 'cache'),
                    '--build-system', 'native', *(['--jobs', os.environ['SWIFT_TAILSCALE_JOBS']] if os.environ.get('SWIFT_TAILSCALE_JOBS') else []), '--no-parallel'], check=True)


if __name__ == '__main__':
    main()
