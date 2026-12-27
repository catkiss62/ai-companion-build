"""Check group overlap, the catch-all pass, and retries without invoking Flutter."""
import os
from pathlib import Path
from subprocess import CalledProcessError
from tempfile import TemporaryDirectory
from unittest import TestCase, main
from unittest.mock import patch

from run_flutter_group import run_group


class SelectionTest(TestCase):
    def setUp(self):
        root = TemporaryDirectory()
        self.addCleanup(root.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(root.name)
        Path('test/nested').mkdir(parents=True)
        self.files = ['test/a_test.dart', 'test/b_test.dart', 'test/nested/c_test.dart']
        for name in self.files:
            Path(name).touch()
        self.report = Path('passed.txt')

    @patch('run_flutter_group.subprocess.run')
    def test_overlap_and_nested_files(self, runner):
        a, b, c = self.files
        for group in [[a, a], [b, a], [a, b]]:
            run_group(['flutter', 'test'], group, self.report)
        run_group(['flutter', 'test'], [], self.report, remaining=True)
        self.assertEqual([args.args[0][2:] for args in runner.call_args_list], [[a], [b], [c]])
        self.assertEqual(set(self.report.read_text().splitlines()), set(self.files))

    @patch('run_flutter_group.subprocess.run')
    def test_retry_failed_group_and_fail_on_missing_file(self, runner):
        runner.side_effect = [CalledProcessError(1, 'flutter'), None]
        with self.assertRaises(CalledProcessError):
            run_group(['flutter'], self.files, self.report)
        self.assertFalse(self.report.exists())
        run_group(['flutter'], self.files, self.report)
        self.assertEqual(runner.call_args_list[0], runner.call_args_list[1])
        with self.assertRaises(ValueError):
            run_group(['flutter'], ['test/missing*_test.dart'], self.report)
        with self.assertRaises(ValueError):
            run_group(['flutter'], [], self.report)


if __name__ == '__main__':
    main()
