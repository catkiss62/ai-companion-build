#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
src=android/app/src/main/java/com/dsh/eye
# Only the diagnostic log in CallSheet needs Android. No camera or model.
cat > "$out/Log.java" <<'JAVA'
package android.util;
public class Log { public static int w(String tag, String text) { return 0; } }
JAVA
java -m jdk.compiler/com.sun.tools.javac.Main -encoding UTF-8 -d "$out" "$out/Log.java" \
  "$src"/{CallCapture,CallSheet,CallStream,Cuts,Packer,Pipeline,Tiers,Tokens}.java \
  test/native/R16LensReplay.java
java -Xmx256m -cp "$out" com.dsh.eye.R16LensReplay
