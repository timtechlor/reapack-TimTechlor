#!/usr/bin/env python3
"""add_hashes.py - traegt in index.xml je <source> die SHA-256 der ausgelieferten Datei ein (ReaPack-Multihash "1220<hex>").

reapack-index schreibt keine Prueffsummen; ReaPack und TT-Reapermanager koennen Dateien dann nicht pruefen
("N file(s) have no published checksum"). Die URL hat die Form https://timtechlor.de/rp/<commit>/<pfad>; ausgeliefert
wird der Git-Blob <commit>:<pfad>, daher wird genau dieser Blob gehasht (nicht der Arbeitsbaum).

Aufruf (im Repo, nach reapack-index):  python .github/add_hashes.py index.xml
Exit 1, wenn ein Blob fehlt (dann bleibt index.xml unveraendert).
"""
import hashlib, html, re, subprocess, sys, urllib.parse

PREFIX = "https://timtechlor.de/rp/"
SRC_RE = re.compile(r'(<source\b[^>]*?)(\s*/?>)([^<]*)(</source>)?', re.S)


def blob(commit, path, cache):
    key = (commit, path)
    if key not in cache:
        r = subprocess.run(["git", "show", f"{commit}:{path}"], capture_output=True)
        if r.returncode != 0:
            raise KeyError(f"{commit}:{path}: {r.stderr.decode(errors='replace').strip()}")
        cache[key] = "1220" + hashlib.sha256(r.stdout).hexdigest()
    return cache[key]


def main(fn):
    xml = open(fn, encoding="utf-8").read()
    cache, fehler, gezaehlt = {}, [], [0, 0]

    def ersetze(m):
        kopf, schluss, url = m.group(1), m.group(2), m.group(3).strip()
        if not url.startswith(PREFIX):
            return m.group(0)
        gezaehlt[0] += 1
        rest = urllib.parse.unquote(html.unescape(url)[len(PREFIX):])
        commit, _, path = rest.partition("/")
        try:
            h = blob(commit, path, cache)
        except KeyError as e:
            fehler.append(str(e)); return m.group(0)
        kopf = re.sub(r'\s+hash="[^"]*"', "", kopf)
        gezaehlt[1] += 1
        return f'{kopf} hash="{h}"{schluss}{m.group(3)}{m.group(4) or ""}'

    neu = SRC_RE.sub(ersetze, xml)
    if fehler:
        print(f"FEHLER: {len(fehler)} Blobs fehlen, index.xml unveraendert", *fehler[:10], sep="\n  ")
        return 1
    open(fn, "w", encoding="utf-8", newline="").write(neu)
    print(f"{gezaehlt[1]}/{gezaehlt[0]} Quellen mit SHA-256 versehen")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "index.xml"))
