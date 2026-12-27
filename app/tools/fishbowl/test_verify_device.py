"""Offline regression tests. No Android SDK, ADB or network connection is used."""
import unittest
from unittest.mock import patch
from xml.etree import ElementTree as ET

import verify_device as check


class DeviceContractTest(unittest.TestCase):
    def test_final_manifest_requires_one_enabled_private_service(self):
        entry = f'<service android:name="{check.SERVICE}" android:process=":fishbowlJs" android:exported="false"/>'
        def parse(service):
            return ET.fromstring(f'<manifest xmlns:android="{check.ATTR[1:-1]}" package="{check.APP}">'
                                 f'<application>{service}</application></manifest>')
        check.verify_service(parse(entry))
        for bad in ('', entry + entry, entry.replace(':fishbowlJs', ':other'),
                    entry.replace('false', 'true'), entry.replace('/>', ' android:enabled="false"/>'),
                    entry.replace('/>', ' android:isolatedProcess="true"/>')):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                check.verify_service(parse(bad))

    def test_class_reference_alone_cannot_pass(self):
        name = check.SERVICE.replace('.', '/')
        smali = f'.class public final L{name};\n.method private final native runNode()I'
        with patch.object(check, 'sdk_tool', return_value='apkanalyzer'), patch.object(check, 'run') as stub:
            stub.return_value = smali
            check.verify_dex('x.apk', check.SERVICE, ['runNode'])
            for bad in (smali.replace('.class', '.field'), smali.replace('runNode', 'runNode2')):
                stub.return_value = bad
                with self.assertRaises(ValueError):
                    check.verify_dex('x.apk', check.SERVICE, ['runNode'])

    def setUp(self):
        self.calls = []
        self.packages = 'package:android\n'
        self.abi = 'arm64-v8a'
        self.result = (f'INSTRUMENTATION_STATUS: class={check.CASE}\nINSTRUMENTATION_STATUS_CODE: 0\n'
                       'OK (1 test)\nINSTRUMENTATION_CODE: -1\n')

    def execute(self):
        registration = ET.fromstring(f'<manifest xmlns:android="{check.ATTR[1:-1]}" package="{check.TEST}">'
                                     f'<instrumentation android:name="{check.RUNNER}" '
                                     f'android:targetPackage="{check.APP}"/></manifest>')
        def adb(*args):
            self.assertEqual(args[:3], ('adb', '-s', 'dedicated'))
            self.calls.append(args[3:])
            if args[3:5] == ('shell', 'getprop'):
                return self.abi
            if args[3:7] == ('shell', 'pm', 'list', 'users'):
                return 'UserInfo{0:Owner:13} running'
            if args[3:7] == ('shell', 'pm', 'list', 'packages'):
                return self.packages
            if args[3:6] == ('shell', 'am', 'instrument'):
                return self.result
            return 'Success\n'
        with patch.object(check, 'signer', return_value='same'), patch.object(check, 'verify_dex'), \
                patch.object(check, 'manifest', return_value=registration), \
                patch.object(check, 'sdk_tool', return_value='adb'), patch.object(check, 'run', adb), \
                patch('builtins.print'):
            check.exercise('app.apk', 'test.apk', 'dedicated')

    def test_incompatible_device_and_existing_data_are_never_touched(self):
        for self.abi, self.packages in [('x86_64', self.packages), ('arm64-v8a', ''),
                                        ('arm64-v8a', f'package:android\npackage:{check.APP}')]:
            with self.assertRaises(ValueError):
                self.execute()
        self.assertTrue(all(c[0] == 'shell' and c[1] != 'am' for c in self.calls))

    def test_different_test_certificate_stops_before_adb(self):
        with patch.object(check, 'signer', side_effect=['app', 'test']), \
                patch.object(check, 'run') as execute, self.assertRaises(ValueError):
            check.exercise('app.apk', 'test.apk', 'dedicated')
        execute.assert_not_called()

    def test_missing_test_not_counted_and_cleanup_on_failure(self):
        self.result = 'OK (0 tests)\nINSTRUMENTATION_CODE: -1'
        with self.assertRaises(ValueError):
            self.execute()
        self.assertEqual(self.calls[-2:], [('uninstall', check.TEST), ('uninstall', check.APP)])

    def test_one_named_test_on_a_dedicated_device(self):
        self.execute()
        self.assertIn(('install', '-R', '-t', 'app.apk'), self.calls)
        self.assertIn(check.CASE, self.calls[-3])


if __name__ == '__main__':
    unittest.main()
