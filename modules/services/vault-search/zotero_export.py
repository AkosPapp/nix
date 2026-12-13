"""Publish a Zotero metadata/attachment snapshot without syncing the live SQLite database."""

import json
import os
from pathlib import Path
import shutil
import sqlite3
import sys
import tempfile


def export(library, target):
    storage = (library / 'storage').resolve()
    target.mkdir(mode=0o700, parents=True, exist_ok=True)
    files = target / 'storage'
    files.mkdir(exist_ok=True)
    records = {}
    with sqlite3.connect((library / 'zotero.sqlite').resolve().as_uri() + '?mode=ro', uri=True) as db:
        db.execute('BEGIN')
        for library_id, key, field, value in db.execute('''
            SELECT i.libraryID, i.key, f.fieldName, v.value FROM items i
            JOIN itemData d USING(itemID) JOIN fields f USING(fieldID)
            JOIN itemDataValues v USING(valueID)
            WHERE f.fieldName IN ('title', 'abstractNote', 'DOI', 'date', 'publicationTitle', 'url')
              AND i.itemID NOT IN (SELECT itemID FROM deletedItems UNION SELECT itemID FROM itemAttachments)
        '''):
            record = records.setdefault(f'{library_id}/{key}', {'libraryID': library_id, 'key': key, 'attachments': []})
            record[field] = value
        for library_id, key, first, last in db.execute('''
            SELECT i.libraryID, i.key, c.firstName, c.lastName FROM items i
            JOIN itemCreators ic USING(itemID) JOIN creators c USING(creatorID)
            ORDER BY ic.orderIndex
        '''):
            if record := records.get(f'{library_id}/{key}'):
                record.setdefault('creators', []).append(f'{first} {last}'.strip())
        expected = set()
        for library_id, key, parent, path, mime in db.execute('''
            SELECT i.libraryID, i.key, p.key, a.path, a.contentType FROM itemAttachments a
            JOIN items i ON i.itemID = a.itemID JOIN items p ON p.itemID = a.parentItemID
            WHERE a.path LIKE 'storage:%' AND i.itemID NOT IN (SELECT itemID FROM deletedItems)
        '''):
            record = records.get(f'{library_id}/{parent}')
            name = path.removeprefix('storage:')
            if not record or not name or Path(name).name != name or name in ('.', '..'):
                continue
            source = (storage / key / name).resolve()
            if source.parent != storage / key or not source.is_file():
                continue
            dest = files / key / name
            expected.add(dest)
            dest.parent.mkdir(exist_ok=True)
            st = source.stat()
            if not dest.exists() or (dest.stat().st_size, dest.stat().st_mtime_ns) != (st.st_size, st.st_mtime_ns):
                with tempfile.NamedTemporaryFile(dir=dest.parent, prefix='.snapshot-', delete=False) as tmp:
                    staging = Path(tmp.name)
                try:
                    shutil.copy2(source, staging)
                    staging.replace(dest)
                finally:
                    staging.unlink(missing_ok=True)
            record['attachments'].append({'path': dest.relative_to(target).as_posix(), 'contentType': mime})
    for key_dir in files.iterdir():
        if key_dir.is_dir() and not key_dir.is_symlink():
            for path in key_dir.iterdir():
                if path not in expected and path.is_file():
                    path.unlink()
            if not any(key_dir.iterdir()):
                key_dir.rmdir()
    payload = json.dumps(records, ensure_ascii=False, sort_keys=True)
    catalog = target / 'catalog.json'
    if not catalog.exists() or catalog.read_text(encoding='utf-8') != payload:
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=target, prefix='.snapshot-', delete=False) as tmp:
            tmp.write(payload)
        os.replace(tmp.name, catalog)


if __name__ == '__main__':
    export(*(Path(arg) for arg in sys.argv[1:]))
