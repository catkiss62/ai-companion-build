#!/usr/bin/env bash
# Source from the repository root at the exact workflow commit.
VERSION="$(python3 - <<'PY'
from pathlib import Path
import re
entries = [line for line in Path('app/pubspec.yaml').read_text().splitlines()
           if line.startswith('version:')]
if len(entries) != 1 or not (match := re.fullmatch(r'version:\s*(\d+\.\d+\.\d+\+[1-9]\d*)\s*', entries[0])):
    raise SystemExit('Expected one application version and a positive build code')
print(match[1])
PY
)" || return 1
VERSION_NAME="${VERSION%+*}"
VERSION_CODE="${VERSION#*+}"
TAG="v${VERSION_NAME}-companion-test"
PREFIX="AI-Companion-v${VERSION_NAME}-${VERSION_CODE}-Companion"
ARTIFACT_NAME="${PREFIX}-APK"
APK_NAME="${ARTIFACT_NAME}.apk"
SHA_NAME="${APK_NAME}.sha256"
CI_NAME="${PREFIX}-CI-Monitor.txt"
DRAFT_TITLE="AI Companion v${VERSION} Companion Logic"
DRAFT_NOTES="小鲸鱼 v${VERSION} 测试构建 · 源码 ${GITHUB_SHA} · ${GITHUB_SERVER_URL}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
# Existing readers poll this fixed endpoint. Its path is independent of the release.
MONITOR_BRANCH='ci-monitor-v0345'
MONITOR_PATH='.ci/v042185-monitor.txt'
