r"""Check the packaged private Node host. No device is accessed by default.

Run from app/ after building with the normal JNI assets.
    python3 tools/fishbowl/verify_device.py build/app/outputs/flutter-apk/app-release.apk

For a dedicated, empty ARM64 lab device, build the matching local test pair
from app/android/. Then run the verifier from app/.
    ./gradlew :app:assembleDebug :app:assembleDebugAndroidTest -Ptarget-platform=android-arm64
    python3 tools/fishbowl/verify_device.py build/app/outputs/apk/debug/app-debug.apk \
        --dedicated-serial SERIAL \
        --test-apk build/app/outputs/apk/androidTest/debug/app-debug-androidTest.apk

Never point this at a personal phone. The fixture uses a random workspace,
fake island responses and a fake model. A debug pair proves the real app
process path on that device, not execution of the signed release.
"""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import re
import shutil
import subprocess
from xml.etree import ElementTree as ET

APP = 'com.aicompanion.localfirst'
TEST = APP + '.test'
CASE = APP + '.FishbowlNodeDeviceTest'
RUNNER = 'androidx.test.runner.AndroidJUnitRunner'
SERVICE = 'com.aicompanion.fishbowl.PrivateNodeService'
CONNECTION = 'com.aicompanion.fishbowl.NodeConnection'
ATTR = '{http://schemas.android.com/apk/res/android}'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sdk_tool(name):
    path = shutil.which(name)
    if path:
        return path
    root = Path(os.environ.get('ANDROID_HOME') or os.environ['ANDROID_SDK_ROOT'])
    for folder in ('cmdline-tools/latest/bin', 'platform-tools', 'build-tools/*', 'cmdline-tools/*/bin'):
        for path in sorted(root.glob(f'{folder}/{name}'), reverse=True):
            if path.is_file():
                return str(path)
    raise FileNotFoundError(f'Missing Android SDK tool {name}')


def run(*args):
    return subprocess.check_output(args, text=True, timeout=240)


def manifest(apk):
    return ET.fromstring(run(sdk_tool('apkanalyzer'), 'manifest', 'print', apk))


def verify_service(root):
    require(root.get('package') == APP, 'Unexpected application ID')
    services = [s for s in root.findall('application/service') if s.get(ATTR+'name') == SERVICE]
    require(len(services) == 1, 'Expected exactly one packaged private Node service')
    service = services[0]
    require(service.get(ATTR+'exported') == 'false', 'Node service must not be exported')
    require(service.get(ATTR+'process') == ':fishbowlJs', 'Unexpected Node process')
    for item in (root.find('application'), service):
        require(item.get(ATTR+'enabled', 'true') == 'true', 'Disabled app or service')
    require(service.get(ATTR+'isolatedProcess', 'false') == 'false', 'Node must share the app UID')


def verify_dex(apk, name, methods):
    text = run(sdk_tool('apkanalyzer'), 'dex', 'code', '--class', name, apk)
    descriptor = 'L' + name.replace('.', '/') + ';'
    require(re.search(r'(?m)^\.class\s+[^\n]*' + re.escape(descriptor), text),
            f'Missing DEX definition for {name}')
    for method in methods:
        require(re.search(r'(?m)^\.method\s+[^\n]*\b' + re.escape(method) + r'\(', text),
                f'Missing DEX method {name}.{method}')


def signer(apk):
    text = run(sdk_tool('apksigner'), 'verify', '--print-certs', apk)
    certs = re.findall(r'(?m)^Signer #\d+ certificate SHA-256 digest: ([0-9a-fA-F]{64})$', text)
    require(len(certs) == 1, 'Expected a single APK signing certificate')
    return certs[0].lower()


def exercise(apk, test_apk, serial):
    require(signer(apk) == signer(test_apk), 'Application and instrumentation must be signed together')
    test = manifest(test_apk)
    registrations = test.findall('instrumentation')
    require(test.get('package') == TEST and len(registrations) == 1
            and registrations[0].get(ATTR+'name') == RUNNER
            and registrations[0].get(ATTR+'targetPackage') == APP, 'Wrong instrumentation target')
    verify_dex(test_apk, CASE, ['bundledScriptsStartTurnCancelAndRestartInPrivateProcess'])

    def adb(*args):
        return run(sdk_tool('adb'), '-s', serial, *args)

    require(adb('shell', 'getprop', 'ro.product.cpu.abi').strip() == 'arm64-v8a',
            'A dedicated ARM64 device is required')
    users = adb('shell', 'pm', 'list', 'users')
    require(re.findall(r'UserInfo\{(\d+):', users) == ['0'], 'Expected only the lab owner profile')
    packages = set(adb('shell', 'pm', 'list', 'packages', '-u').splitlines())
    require('package:android' in packages and not {f'package:{APP}', f'package:{TEST}'} & packages,
            'No changes made. A fresh test device without app or retained data is required.')
    def cleanup(package):
        require('Success' in adb('uninstall', package).splitlines(), f'Cleanup failed for {package}')

    with ExitStack() as installed:
        for package, path in ((APP, apk), (TEST, test_apk)):
            # -R refuses replacement even if another install raced the check.
            require('Success' in adb('install', '-R', '-t', str(path)).splitlines(),
                    f'Install failed for {package}')
            installed.callback(cleanup, package)
        report = adb('shell', 'am', 'instrument', '-w', '-r', '-e', 'class', CASE, f'{TEST}/{RUNNER}')
        lines = set(report.splitlines())
        require({f'INSTRUMENTATION_STATUS: class={CASE}', 'INSTRUMENTATION_STATUS_CODE: 0',
                 'INSTRUMENTATION_CODE: -1', 'OK (1 test)'} <= lines and 'FAILURES' not in report,
                'Expected exactly one successful Fishbowl instrumentation test')
    print('ARM64 device test passed: private PID, mock turn, cancel and process restart.')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('apk', type=Path)
    parser.add_argument('--dedicated-serial')
    parser.add_argument('--test-apk', type=Path)
    args = parser.parse_args()
    if bool(args.dedicated_serial) != bool(args.test_apk):
        parser.error('Specify both --dedicated-serial and --test-apk or neither')
    verify_service(manifest(args.apk))
    verify_dex(args.apk, SERVICE, ['onBind', 'runNode'])
    verify_dex(args.apk, CONNECTION, ['bind', 'send', 'close'])
    print('Fishbowl static APK check passed: private service, process, JNI and connection declarations.')
    if args.dedicated_serial:
        exercise(args.apk, args.test_apk, args.dedicated_serial)
    else:
        print('ARM64 device test NOT RUN. Run --help for dedicated device instructions.')


if __name__ == '__main__':
    main()
