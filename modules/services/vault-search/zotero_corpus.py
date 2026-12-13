"""Read the synced Zotero export, never a live Zotero database."""

import json
from pathlib import Path
import subprocess

PREFIX = 'zotero:'


def catalog(root):
    return json.loads((root / 'catalog.json').read_text(encoding='utf-8'))


def sources(root):
    for key, record in catalog(root).items():
        context = '\n'.join(filter(None, [record.get('title'), ', '.join(record.get('creators', [])), record.get('abstractNote'), record.get('publicationTitle'), record.get('date'), record.get('DOI')]))
        yield PREFIX + key, context, None
        for attachment in record['attachments']:
            if attachment['contentType'] != 'application/pdf':
                continue
            path = (root / attachment['path']).resolve()
            if not path.is_relative_to(root / 'storage') or not path.is_file():
                continue
            yield PREFIX + key + '/' + attachment['path'], context, path


def pages(path):
    try:
        text = subprocess.run(['pdftotext', '-q', str(path), '-'], check=True, capture_output=True, timeout=60).stdout.decode('utf-8', errors='replace')
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return []
    return [(number, text) for number, text in enumerate(text.split('\f'), 1) if text.strip()]
