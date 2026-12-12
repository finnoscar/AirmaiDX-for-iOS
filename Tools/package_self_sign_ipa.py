#!/usr/bin/env python3
"""Export a built AirmaiDX app with entitlement hints for a development re-signer."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import zipfile
from verify_localization import catalog, mod_help, verify_bundle

ROOT = Path(__file__).resolve().parents[1]
NFC_FORMATS = 'com.apple.developer.nfc.readersession.formats'
FELICA_SYSTEM_CODES = 'com.apple.developer.nfc.readersession.felica.systemcodes'
NETWORK_EXTENSION = 'com.apple.developer.networking.networkextension'


def run(*args):
    return subprocess.run(args, check=True, capture_output=True)


def signature_entitlements(bundle):
    data = run('codesign', '-d', '--entitlements', '-', '--xml', str(bundle)).stdout
    return plistlib.loads(data) if data else {}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('app', type=Path)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--variant', choices=('personal', 'nfc'), required=True)
    args = parser.parse_args()
    app, output = args.app.resolve(), args.output.resolve()
    if output.exists():
        parser.error('Refusing to overwrite an existing IPA: ' + str(output))
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    personal = info.get('AirmaiSigningFlavor') == 'personal'
    tunnel = (app / 'PlugIns/AirmaiJITTunnel.appex').is_dir()
    if args.variant == 'personal' and (not personal or tunnel):
        parser.error('Personal export requires a Personal build with the Airmai Card loopback proxy.')
    if args.variant == 'nfc' and (personal or not tunnel):
        parser.error('NFC export requires the standard build with the bundled JIT tunnel.')
    required = ['AirmaiDX', 'Assets.car', 'airmai-local-jit.js', 'arm64ec-windows/ntdll.dll',
                'prefix-template.tar.gz', 'PlugIns/AirmaiJITHelper.appex/AirmaiJITHelper',
                'PlugIns/AirmaiJITHelper.appex/Frameworks/StikJIT.framework/StikJIT']
    for name in required:
        if not (app / name).is_file():
            parser.error('Missing runtime component: ' + name)
    # Stop incomplete translations or old catalogs before creating an export.
    try:
        mod_help()
        verify_bundle(app, catalog('Localizable'), catalog('InfoPlist'))
    except (AssertionError, KeyError, ValueError, FileNotFoundError) as error:
        parser.error('Localization check failed: ' + str(error))
    entitlement_file = ROOT / 'Sources/App' / (
        'AirmaiDXPersonal.entitlements' if personal else
        'AirmaiDXTunnel.entitlements' if tunnel else 'AirmaiDXiOS.entitlements')
    entitlements = plistlib.loads(entitlement_file.read_bytes())
    entitlements['get-task-allow'] = True
    if personal:
        if set(entitlements) != {'get-task-allow', 'com.apple.developer.kernel.increased-memory-limit'}:
            parser.error('Unexpected entitlement in the Personal build.')
    else:
        if ('TAG' not in entitlements.get(NFC_FORMATS, []) or not info.get('NFCReaderUsageDescription')
                or '88B4' not in info.get(FELICA_SYSTEM_CODES, [])):
            parser.error('NFC build is missing the Aime/FeliCa card reader configuration.')
        if 'packet-tunnel-provider' not in entitlements.get(NETWORK_EXTENSION, []):
            parser.error('NFC build is missing the app-side JIT tunnel entitlement.')
        tunnel_entitlements = plistlib.loads((ROOT / 'Sources/JITTunnel/NetworkExtension.entitlements').read_bytes())
        if tunnel_entitlements != {NETWORK_EXTENSION: ['packet-tunnel-provider']}:
            parser.error('NFC build is missing the provider-side JIT tunnel entitlement.')
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='airmai-self-sign-', dir=output.parent) as temporary:
        stage = Path(temporary)
        payload = stage / 'Payload'
        staged_app = payload / app.name
        shutil.copytree(app, staged_app, symlinks=True)
        # Only change the staging copy; installed and Xcode-built apps are untouched.
        for path in staged_app.rglob('embedded.mobileprovision'):
            path.unlink()
        for path in staged_app.rglob('_CodeSignature'):
            if path.is_dir():
                shutil.rmtree(path)
        for bundle in [staged_app, *staged_app.glob('PlugIns/*.appex')]:
            child = plistlib.loads((bundle / 'Info.plist').read_bytes())
            if child.get('CFBundleVersion') != info['CFBundleVersion']:
                raise SystemExit('Extension and app build numbers differ: ' + bundle.name)
            if bundle != staged_app and not child['CFBundleIdentifier'].startswith(info['CFBundleIdentifier'] + '.'):
                raise SystemExit('Extension bundle ID is outside the parent app: ' + bundle.name)
        ent_path = stage / 'entitlements.plist'
        ent_path.write_bytes(plistlib.dumps(entitlements))
        nested = [*staged_app.rglob('*.dylib'), *staged_app.rglob('*.framework'), *staged_app.rglob('*.appex')]
        tunnel_bundle = staged_app / 'PlugIns/AirmaiJITTunnel.appex'
        for bundle in sorted(nested, key=lambda p: len(p.parts), reverse=True):
            options = []
            if tunnel and bundle == tunnel_bundle:
                path = stage / 'tunnel-entitlements.plist'
                path.write_bytes(plistlib.dumps(tunnel_entitlements))
                options = ['--generate-entitlement-der', '--entitlements', str(path)]
            run('codesign', '--force', '--sign', '-', '--timestamp=none', *options, str(bundle))
        run('codesign', '--force', '--sign', '-', '--timestamp=none', '--generate-entitlement-der',
            '--entitlements', str(ent_path), str(staged_app))
        actual = signature_entitlements(staged_app)
        if actual != entitlements:
            raise SystemExit('Packaged signature does not preserve the requested entitlements.')
        if tunnel and signature_entitlements(tunnel_bundle) != tunnel_entitlements:
            raise SystemExit('Packaged tunnel signature does not preserve its entitlement.')
        run('codesign', '--verify', '--deep', '--strict', str(staged_app))
        archive = stage / 'package.ipa'
        run('ditto', '-c', '-k', '--keepParent', '--norsrc', str(payload), str(archive))
        with zipfile.ZipFile(archive) as ipa:
            if ipa.testzip() is not None:
                raise SystemExit('IPA archive integrity check failed.')
            if any(name.endswith('embedded.mobileprovision') for name in ipa.namelist()):
                raise SystemExit('A provisioning profile was left in the export.')
        archive.replace(output)
    receipt = {'ipa': output.name, 'version': info['CFBundleShortVersionString'],
               'build': info['CFBundleVersion'], 'signingFlavor': 'personal' if personal else 'standard',
               'builtInTunnel': tunnel, 'bytes': output.stat().st_size,
               'sha256': hashlib.sha256(output.read_bytes()).hexdigest(),
               'requestedEntitlements': entitlements,
               'tunnelEntitlements': tunnel_entitlements if tunnel else {},
               'signature': 'ad-hoc; development re-signing required',
               'personalTeamDeviceTest': 'not performed by this packaging tool'}
    output.with_suffix('.json').write_text(json.dumps(receipt, indent=2) + '\n')
    print(json.dumps(receipt, indent=2))


if __name__ == '__main__':
    main()
