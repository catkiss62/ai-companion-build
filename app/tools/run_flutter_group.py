"""Run ordered CI groups once per test file, within one sequential job only."""
import argparse
import os
from pathlib import Path
import subprocess


def run_group(command, files, completed, *, remaining=False):
    # Never count a missing glob, failed invocation or a previous run as success.
    requested = list(dict.fromkeys(map(Path, files)))
    if remaining:
        if requested:
            raise ValueError('The final pass must cover all remaining files')
        requested = sorted(Path('test').rglob('*_test.dart'))
    if not requested:
        raise ValueError('Empty Flutter test selection')
    for path in requested:
        if (not path.is_relative_to('test') or '..' in path.parts or
                not path.name.endswith('_test.dart') or not path.is_file()):
            raise ValueError(f'Missing or invalid Flutter test: {path}')
    passed = set(map(Path, completed.read_text().splitlines())) if completed.exists() else set()
    pending = [p for p in requested if p not in passed]
    print(f'Flutter files: {len(pending)} pending, {len(requested)-len(pending)} already passed', flush=True)
    if pending:
        subprocess.run([*command, *map(str, pending)], check=True)
        passed.update(pending)
        temporary = completed.with_suffix('.tmp')
        temporary.write_text(''.join(f'{p}\n' for p in sorted(passed)))
        temporary.replace(completed)
    if remaining:
        print(f'Full Flutter selection complete: {len(requested)} files')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--timeout')
    parser.add_argument('--remaining', action='store_true')
    parser.add_argument('files', nargs='*')
    args = parser.parse_args()
    # Unique per runner/job/attempt. The separate island-server fixture uses
    # the native flutter command with its own environment, outside this list.
    key = '-'.join(os.environ[k] for k in
                   ('GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT', 'GITHUB_JOB', 'GITHUB_SHA'))
    completed = Path(os.environ['RUNNER_TEMP']) / f'flutter-passed-{key}.txt'
    command = ['flutter', 'test', '--no-pub', '--reporter', 'expanded']
    if args.timeout:
        command.extend(['--timeout', args.timeout])
    run_group(command, args.files, completed, remaining=args.remaining)


if __name__ == '__main__':
    main()
