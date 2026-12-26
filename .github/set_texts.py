#!/usr/bin/env python3
"""set_texts.py - setzt in index.xml je Paket einen einheitlichen Namen, Kurztext und den Link zum Manual.

reapack-index nimmt als Beschreibung die desc-Zeile der Datei. Die ist bei JSFX zugleich der FX-Name in REAPER und
traegt dort Version und Zusaetze; mehrere Skripte finden ihr Plugin ueber diesen Namen. Deshalb bleiben die Dateien
unveraendert, und die Texte fuer ReaPack und TT-Reapermanager stehen in package_texts.json.

Form: "NAME – Kurztext" (Halbgeviertstrich mit Leerzeichen; TT-Reapermanager trennt daran Ueberschrift und Text).
Nur veroeffentlichte Pakete eintragen: das Repo ist oeffentlich.
"changelog": "kopf" liest das Aenderungsprotokoll je Version neu aus dem ersten @changelog-Block der Datei. Noetig, wenn weiter
unten in einem Kommentar noch einmal "@changelog" steht: reapack-index nimmt den letzten Treffer.

Aufruf (im Repo, nach reapack-index):  python .github/set_texts.py index.xml
Ein Paket ohne Eintrag behaelt seinen Text und gibt eine Warnung aus; ein Drop scheitert daran nicht.
Exit 1 nur bei kaputter Tabelle oder kaputtem Ergebnis (dann bleibt index.xml unveraendert).
"""
import html, json, os, re, subprocess, sys, urllib.parse
import xml.etree.ElementTree as ET

STRICH = " \u2013 "
HIER = os.path.dirname(os.path.abspath(__file__))
KAT_RE = re.compile(r'<category name="([^"]*)">.*?</category>', re.S)
PAKET_RE = re.compile(r'(<reapack\b[^>]*>)(.*?)(</reapack>)', re.S)
LINK_RE = re.compile(r'<link rel="website"[^>]*>[^<]*</link>|<link rel="website"[^>]*/>')
# Versionsnummer in der Ueberschrift des Info-Texts: veraltet dort, die Version steht ohnehin daneben.
KOPF_RE = re.compile(r'(\\outlinelevel0 \\b \\fs36 [^\\{}]*?) v\d+(?:\.\d+)+(\\par)')


VERSION_RE = re.compile(r'(<version name="[^"]*"[^>]*>\s*<changelog><!\[CDATA\[)(.*?)(\]\]></changelog>.*?</version>)', re.S)
QUELLE_RE = re.compile(r'<source[^>]*>\s*https://timtechlor\.de/rp/([0-9a-f]{7,40})/([^<\s]+)')


def kopf_changelog(commit, pfad):
    """Text des ersten @changelog-Blocks der ausgelieferten Datei, ohne Kommentarzeichen; None, wenn es keinen gibt."""
    r = subprocess.run(["git", "show", f"{commit}:{pfad}"], capture_output=True)
    if r.returncode != 0:
        return None
    zeilen = r.stdout.decode("utf-8", "replace").replace("\r\n", "\n").split("\n")
    start = next((i for i, z in enumerate(zeilen) if re.fullmatch(r"(?://|--) @changelog\s*", z)), None)
    if start is None:
        return None
    out = []
    for z in zeilen[start + 1:]:
        m = re.match(r"(?://|--)  (\s*\S.*)$", z)
        if not m:
            break
        out.append(m.group(1).rstrip())
    rand = min((len(z) - len(z.lstrip()) for z in out), default=0)
    text = "\n".join(z[rand:] for z in out).strip()
    return text if text and "]]>" not in text else None


def attr(text):
    return html.escape(text, quote=True)


def lade(pfad):
    tabelle = json.load(open(pfad, encoding="utf-8"))
    fehler = []
    for key, e in tabelle.items():
        n, t, w = e.get("name", ""), e.get("text", ""), e.get("website", "")
        if not n or n != n.strip() or STRICH in n:
            fehler.append(f"{key}: Name fehlt oder enthaelt den Trennstrich")
        if not t or t != t.strip() or len(t) > 70 or t.endswith(".") or STRICH in t:
            fehler.append(f"{key}: Kurztext fehlt, ist laenger als 70 Zeichen, endet auf Punkt oder enthaelt den Trennstrich")
        if not w.startswith("https://timtechlor.de/"):
            fehler.append(f"{key}: Link zeigt nicht auf timtechlor.de")
    return tabelle, fehler


def setze(xml, tabelle):
    benutzt, ohne = set(), []

    def kategorie(k):
        kat = html.unescape(k.group(1))

        def paket(m):
            kopf, inhalt, ende = m.groups()
            name = html.unescape(re.search(r'\bname="([^"]*)"', kopf).group(1))
            key = f"{kat}/{name}"
            e = tabelle.get(key)
            if not e:
                ohne.append(key)
                return m.group(0)
            benutzt.add(key)
            desc = f'desc="{attr(e["name"] + STRICH + e["text"])}"'
            kopf = re.sub(r'\bdesc="[^"]*"', lambda _: desc, kopf) if ' desc="' in kopf else kopf[:-1] + f" {desc}>"
            inhalt = KOPF_RE.sub(r"\1\2", inhalt, count=1)
            link = f'<link rel="website" href="{attr(e["website"])}">Manual</link>'
            if e.get("changelog") == "kopf":
                def version(v):
                    q = next((x for x in QUELLE_RE.findall(v.group(3)) if urllib.parse.unquote(html.unescape(x[1])) == key), None)
                    neu = kopf_changelog(q[0], key) if q else None
                    return v.group(1) + neu + v.group(3) if neu else v.group(0)
                inhalt = VERSION_RE.sub(version, inhalt)
            alt = LINK_RE.search(inhalt)
            if alt and "paypal.me" in alt.group(0):
                spende = alt.group(0).replace('rel="website"', 'rel="donation"')
                inhalt = inhalt[:alt.start()] + link + "\n        " + spende + inhalt[alt.end():]
            elif alt:
                inhalt = inhalt[:alt.start()] + link + inhalt[alt.end():]
            elif "</description>" in inhalt:
                inhalt = inhalt.replace("</description>", f"</description>\n        {link}", 1)
            else:
                inhalt = f"\n      <metadata>\n        {link}\n      </metadata>" + inhalt
            return kopf + inhalt + ende

        return PAKET_RE.sub(paket, k.group(0))

    neu = KAT_RE.sub(kategorie, xml)
    return neu, ohne, sorted(set(tabelle) - benutzt)


def versionen(xml):
    """Alles, was installiert wird: Pakete, Versionen, Dateien. Muss vor und nach dem Lauf gleich sein."""
    out = []
    for kat in ET.fromstring(xml.encode("utf-8")).findall("category"):
        for p in kat.findall("reapack"):
            for v in p.findall("version"):
                dateien = [ET.tostring(q).strip() for q in v.findall("source")]
                out.append((kat.get("name"), p.get("name"), p.get("type"), sorted(v.attrib.items()), dateien))
    return out


def main(fn):
    tabelle, fehler = lade(os.path.join(HIER, "package_texts.json"))
    xml = open(fn, encoding="utf-8", newline="").read()
    neu, ohne, uebrig = setze(xml, tabelle)
    if versionen(neu) != versionen(xml):
        fehler.append("Versionen oder Dateien haetten sich geaendert")
    if fehler:
        print("FEHLER: index.xml unveraendert", *fehler, sep="\n  ")
        return 1
    for key in ohne:
        print(f"::warning::Kein Text in .github/package_texts.json fuer {key}")
    for key in uebrig:
        print(f"::warning::Eintrag ohne Paket in .github/package_texts.json: {key}")
    open(fn, "w", encoding="utf-8", newline="").write(neu)
    print(f"{len(tabelle) - len(uebrig)} Pakete mit einheitlichem Text, {len(ohne)} ohne")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1] if len(sys.argv) > 1 else "index.xml"))
