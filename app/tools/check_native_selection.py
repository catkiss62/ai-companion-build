"""Fail early when a production JUnit class has no release selector."""
from fnmatch import fnmatchcase
from pathlib import Path
import re

APP = Path(__file__).resolve().parents[1]


def main():
    workflow = (APP.parent / '.github/workflows/build-apk.yml').read_text()
    command = workflow.split('./gradlew :app:testDebugUnitTest', 1)[1].split('\n\n', 1)[0]
    filters = re.findall(r"--tests '([^']+)'", command)
    classes = set()
    for path in (APP / 'android/app/src/test').rglob('*'):
        if path.suffix not in {'.kt', '.java'}:
            continue
        source = path.read_text()
        if not re.search(r'@(?:org\.junit\.)?Test\b', source):
            continue
        package = re.search(r'(?m)^package\s+([.\w]+)', source)[1]
        names = re.findall(r'(?m)^(?:internal |public |open |final )*class\s+(\w+Test)\b', source)
        if not names:
            raise SystemExit(f'Check unrecognized JUnit source {path.name}')
        classes.update(f'{package}.{name}' for name in names)
    missing = sorted(c for c in classes if not any(fnmatchcase(c, f) for f in filters))
    if missing or not classes:
        raise SystemExit(f'Unselected native JUnit suites: {missing or "no classes discovered"}')
    print(f'All {len(classes)} Android app JUnit classes have a release selector')


if __name__ == '__main__':
    main()
