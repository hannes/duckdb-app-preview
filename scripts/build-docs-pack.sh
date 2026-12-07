#!/usr/bin/env bash
# Builds the documentation pack the assistant searches: build/knowledge/docs.duckdb, from a
# checkout of the DuckDB documentation (github.com/duckdb/duckdb-web, MIT, copyright
# Stichting DuckDB Foundation; see ThirdParty/duckdb-docs/NOTICE.md).
#
#   scripts/build-docs-pack.sh <duckdb-web checkout>
#
# The checkout must be at the pinned commit (or DOCS_COMMIT says which it is). Its directory
# docs/2.0 is read as text only: every page of sql, data, guides, core_extensions,
# operations_manual and connect is cut into passages by its headings (at most 1,500
# characters each), written as JSON lines, and scripts/build-knowledge-pack.sh makes the
# DuckDB file with its full-text index from them. scripts/build-app.sh bundles the result
# at Contents/Resources/Assistant/docs.duckdb. Nothing of the pack is in the repository.
#
# Environment: DUCKDB_CLI (see build-knowledge-pack.sh; INSTALL fts needs the network once,
# or a HOME in which the fts extension of that version is installed already).
set -euo pipefail
PINNED=d849caa9f94dba239e69955e78699ed16826fb23
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${1:?usage: build-docs-pack.sh <duckdb-web checkout>}"
[ -d "$SRC/docs/2.0" ] || { echo "error: $SRC has no docs/2.0" >&2; exit 66; }
COMMIT="${DOCS_COMMIT:-$(git -c core.hooksPath=/dev/null -C "$SRC" rev-parse HEAD 2>/dev/null || true)}"
[ "$COMMIT" = "$PINNED" ] || { echo "error: the checkout is at '${COMMIT:-?}', the pinned commit is $PINNED (set DOCS_COMMIT if you mean it)" >&2; exit 65; }
OUT="$ROOT/build/knowledge"
rm -rf "$OUT/passages"; mkdir -p "$OUT/passages"
/usr/bin/python3 -I - "$SRC/docs/2.0" "$OUT/passages/docs.jsonl" <<'PY'
import json, os, re, sys
base, out = sys.argv[1], sys.argv[2]
PARTS = ["sql", "data", "guides", "core_extensions", "operations_manual", "connect"]
MAX = 1500
def clean(t):
    t = re.sub(r"\{% link docs/2\.0/([^%]*?)\.md %\}", r"/docs/2.0/\1", t)
    t = re.sub(r"\{%.*?%\}", "", t)
    t = re.sub(r"\{:[^}]*\}", "", t)
    t = re.sub(r"<[^>\n]{1,80}>", "", t)
    return t
count = pages = 0
with open(out, "w") as sink:
    for part in PARTS:
        for d, _, files in sorted(os.walk(os.path.join(base, part))):
            for f in sorted(files):
                if not f.endswith(".md"): continue
                text = open(os.path.join(d, f), encoding="utf-8", errors="replace").read()
                title = f[:-3]
                m = re.match(r"---\n(.*?)\n---\n", text, re.S)
                if m:
                    t = re.search(r"^title:\s*(.*)$", m.group(1), re.M)
                    if t: title = t.group(1).strip().strip("'\"")
                    text = text[m.end():]
                page = os.path.relpath(os.path.join(d, f), base)[:-3]
                pages += 1
                state = {"section": "", "n": 0}
                buf = []
                def flush():
                    global count
                    body = clean("\n".join(buf)).strip()
                    while body:
                        piece = body[:MAX]
                        if len(body) > MAX and "\n\n" in piece[MAX // 2:]:
                            piece = piece[:piece.rindex("\n\n")]
                        state["n"] += 1
                        sink.write(json.dumps({"id": "%s#%d" % (page, state["n"]), "title": title, "section": state["section"], "topic": part,
                                               "url": "https://duckdb.org/docs/2.0/" + page, "body": piece.strip()}) + "\n")
                        count += 1
                        body = body[len(piece):].strip()
                    buf.clear()
                in_code = False
                for line in text.split("\n"):
                    if line.startswith("```"): in_code = not in_code
                    h = None if in_code else re.match(r"#{2,5}\s+(.*)", line)
                    if h:
                        flush()
                        state["section"] = clean(h.group(1)).strip().strip("`")
                    else:
                        buf.append(line)
                flush()
print("build-docs-pack: %d passages of %d pages" % (count, pages))
PY
PACK_SOURCE="github.com/duckdb/duckdb-web docs/2.0 at $PINNED" \
PACK_LICENCE="DuckDB documentation, copyright Stichting DuckDB Foundation, MIT License" \
  "$ROOT/scripts/build-knowledge-pack.sh" "$OUT/passages" "$OUT/docs.duckdb"
ls -l "$OUT/docs.duckdb" | awk '{print "build-docs-pack: " $5 " bytes"}'
echo "$OUT/docs.duckdb"
