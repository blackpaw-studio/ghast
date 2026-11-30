#!/usr/bin/env bash
# Embed Markdown release notes in a Sparkle appcast.
# Usage: embed-release-notes.sh <appcast.xml> <notes.md> <full-notes-url>
# Replaces <sparkle:releaseNotesLink> (and any earlier embedded notes) in the
# single <item> with <description sparkle:format="markdown"> plus
# <sparkle:fullReleaseNotesLink>. Idempotent; leaves the file alone when the
# notes are empty after extraction; that case exits 3 so callers can skip
# the upload. Only the "What's New" section (up to the next "## " heading) is
# embedded; with no such heading the whole body is used.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <appcast.xml> <notes.md> <full-notes-url>" >&2
  exit 2
fi

exec python3 -I - "$@" <<'PY'
import re
import subprocess
import sys
from xml.sax.saxutils import escape

EXIT_UNCHANGED = 3  # appcast left as it was (no notes to embed)
appcast_path, notes_path, url = sys.argv[1:4]

with open(notes_path, encoding="utf-8") as f:
    notes = f.read()
notes = re.sub(r"<!--.*?-->", "", notes, flags=re.S)

# Keep only the "What's New" section (heading dropped) when there is one;
# otherwise the whole body.
heading = re.search(r"^##[ \t]+what[\'\u2019]s new[ \t]*$", notes, flags=re.I | re.M)
if heading:
    rest = notes[heading.end():]
    following = re.search(r"^## ", rest, flags=re.M)
    notes = rest[: following.start()] if following else rest
notes = re.sub(r"\n{3,}", "\n\n", notes).strip()
if not notes:
    print("Release notes are empty; appcast left unchanged.")
    sys.exit(EXIT_UNCHANGED)
if "]]>" in notes:
    sys.exit("error: release notes contain ']]>', which can't be embedded in CDATA")

with open(appcast_path, encoding="utf-8") as f:
    xml = f.read()

items = list(re.finditer(r"<item>.*?</item>", xml, flags=re.S))
if len(items) != 1:
    sys.exit(f"error: expected exactly one <item> in {appcast_path}, found {len(items)}")
item = items[0].group(0)

for tag in ("sparkle:releaseNotesLink", "sparkle:fullReleaseNotesLink", "description"):
    item = re.sub(rf"[ \t]*<{tag}\b[^>]*>.*?</{tag}>[ \t]*\n?", "", item, flags=re.S)

m = re.search(r"^([ \t]*)<enclosure\b", item, flags=re.M)
indent = m.group(1) if m else "      "
block = (
    f'{indent}<description sparkle:format="markdown"><![CDATA[{notes}]]></description>\n'
    f"{indent}<sparkle:fullReleaseNotesLink>{escape(url)}</sparkle:fullReleaseNotesLink>\n"
)
if m:
    item = item[: m.start()] + block + item[m.start():]
else:
    item = item.replace("</item>", block + "</item>")

out = xml[: items[0].start()] + item + xml[items[0].end():]
tmp = appcast_path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(out)
check = subprocess.run(["xmllint", "--noout", tmp], capture_output=True, text=True)
if check.returncode != 0:
    sys.exit("error: result is not well-formed XML:\n" + check.stderr)
import os
os.replace(tmp, appcast_path)
print(f"Embedded {len(notes)} characters of release notes in {appcast_path}.")
PY
