#!/usr/bin/env python3
"""Importa los proyectos de la app Swift (SwiftData, default.store) a library.json de Sumaki (Zig).

Uso: python3 tools/import_swiftdata.py [ruta/default.store] [ruta/library.json]
No modifica la base original: trabaja sobre una copia temporal.
"""
import json, os, plistlib, shutil, sqlite3, sys, tempfile, uuid

APPLE_EPOCH = 978307200.0
home = os.path.expanduser("~")
src = sys.argv[1] if len(sys.argv) > 1 else f"{home}/Library/Application Support/default.store"
dst = sys.argv[2] if len(sys.argv) > 2 else f"{home}/Library/Application Support/Sumaki/library.json"

tmp = tempfile.mkdtemp()
for ext in ("", "-shm", "-wal"):
    if os.path.exists(src + ext):
        shutil.copy(src + ext, os.path.join(tmp, "db.store" + ext))
db = sqlite3.connect(os.path.join(tmp, "db.store"))
db.row_factory = sqlite3.Row


def unarchive(blob):
    """NSKeyedArchiver → valores de Python (arrays, strings, números)."""
    if blob is None:
        return []
    p = plistlib.loads(blob)
    objs = p["$objects"]

    def resolve(v):
        if isinstance(v, plistlib.UID):
            v = objs[v.data]
        if isinstance(v, dict) and "NS.objects" in v:
            return [resolve(x) for x in v["NS.objects"]]
        if isinstance(v, dict) and "NS.string" in v:
            return v["NS.string"]
        if v == "$null":
            return None
        return v

    return resolve(p["$top"]["root"])


def date(v):
    return (float(v) + APPLE_EPOCH) if v is not None else 0.0


def s(v):
    return v if v is not None else ""


projects = []
for p in db.execute("select * from ZPROJECT order by ZUPDATEDAT desc"):
    stories = []
    for st in db.execute("select * from ZSTORY where ZPROJECT=?", (p["Z_PK"],)):
        takes = []
        for t in db.execute("select * from ZSEGMENTTAKE where ZSTORY=?", (st["Z_PK"],)):
            takes.append({
                "takeID": str(uuid.UUID(bytes=bytes(t["ZTAKEID"]))).upper(),
                "segmentId": s(t["ZSEGMENTID"]),
                "text": s(t["ZTEXT"]),
                "createdAt": date(t["ZCREATEDAT"]),
                "duration": t["ZDURATION"] or 0.0,
                "peaks": [float(x) for x in unarchive(t["ZPEAKS"])],
                "modelId": s(t["ZMODELID"]),
                "voiceId": s(t["ZVOICEID"]),
                "isActive": bool(t["ZISACTIVE"]),
                "wordTexts": unarchive(t["ZWORDTEXTS"]),
                "wordStarts": [float(x) for x in unarchive(t["ZWORDSTARTS"])],
                "wordEnds": [float(x) for x in unarchive(t["ZWORDENDS"])],
                "ext": "mp3",
            })
        doc = json.loads(bytes(st["ZDOCUMENTDATA"]).decode()) if st["ZDOCUMENTDATA"] else None
        layer = json.loads(bytes(st["ZSOUNDLAYERDATA"]).decode()) if st["ZSOUNDLAYERDATA"] else []
        stories.append({
            "id": str(uuid.uuid4()).upper(),
            "theme": s(st["ZTHEME"]), "beginning": s(st["ZBEGINNING"]), "problem": s(st["ZPROBLEM"]),
            "resolution": s(st["ZRESOLUTION"]), "genre": s(st["ZGENRE"]),
            "createdAt": date(st["ZCREATEDAT"]), "script": s(st["ZSCRIPT"]), "document": doc,
            "wasTruncated": bool(st["ZWASTRUNCATED"]), "providerName": s(st["ZPROVIDERNAME"]),
            "model": s(st["ZMODEL"]), "videoFileName": s(st["ZVIDEOFILENAME"]),
            "videoRenderedAt": date(st["ZVIDEORENDEREDAT"]) if st["ZVIDEORENDEREDAT"] else None,
            "metadataTitles": unarchive(st["ZMETADATATITLES"]), "metadataTitle": s(st["ZMETADATATITLE"]),
            "metadataDescription": s(st["ZMETADATADESCRIPTION"]), "soundLayer": layer,
            "soundBible": s(st["ZSOUNDBIBLE"]), "language": s(st["ZLANGUAGE"]),
            "layerQueue": [int(x) for x in unarchive(st["ZLAYERQUEUE"])],
            "translationParts": unarchive(st["ZTRANSLATIONPARTS"]),
            "translationDone": bool(st["ZTRANSLATIONDONE"]) if st["ZTRANSLATIONDONE"] is not None else True,
            "takes": takes,
        })
    projects.append({
        "id": str(uuid.uuid4()).upper(), "name": s(p["ZNAME"]), "summary": s(p["ZSUMMARY"]),
        "createdAt": date(p["ZCREATEDAT"]), "updatedAt": date(p["ZUPDATEDAT"]),
        "videoImageName": s(p["ZVIDEOIMAGENAME"]), "stories": stories,
    })

if os.path.exists(dst):
    shutil.copy(dst, dst + ".bak")
with open(dst, "w") as f:
    json.dump({"version": 1, "projects": projects}, f, ensure_ascii=False)
shutil.rmtree(tmp)
print(f"Importados {len(projects)} proyectos, {sum(len(p['stories']) for p in projects)} guiones, "
      f"{sum(len(t['takes']) for p in projects for t in p['stories'])} tomas → {dst}")
