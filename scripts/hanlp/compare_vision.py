#!/usr/bin/env python3
"""Compare matched synthetic screenshots and verify the rendered inputs are identical."""
from __future__ import annotations

import argparse
import json
from hashlib import sha256
from pathlib import Path

from vision import WORK, summarize


def screen_pairs(left: Path, right: Path, variant: str) -> list[dict]:
    def read(folder: Path) -> list[dict]:
        return json.loads((folder / variant / 'result.json').read_text())

    def entity_key(row: dict):
        return [(e['kind'], e['start'], e['end'], e['glyphs'], e['ink']) for e in row['entities']]

    changes = []
    lhs, rhs = read(left), read(right)
    if len(lhs) != len(rhs):
        raise ValueError('Different screen counts')
    for index, (old, new) in enumerate(zip(lhs, rhs), 1):
        image = f'{index:03}.png'
        if (old['id'] != new['id'] or old['file'] != image or new['file'] != image
                or entity_key(old) != entity_key(new) or old['publicGlyphs'] != new['publicGlyphs']):
            raise ValueError(f'Unmatched annotations on {image}')
        source = (left / 'source' / image).read_bytes()
        if source != (right / 'source' / image).read_bytes():
            raise ValueError(f'Source PNG changed on {image}')

        def details(row: dict) -> dict:
            return {
                'residual': sum(e['masked'] != e['glyphs'] for e in row['entities']),
                'missed_glyphs': sum(e['glyphs'] - e['masked'] for e in row['entities']),
                'public_masked': row['publicMasked'],
                'readable': sum(e['readableAfter'] for e in row['entities']),
            }

        before, after = details(old), details(new)
        changes.append({
            'file': image, 'id': old['id'], 'sha256': sha256(source).hexdigest(),
            'ocr_equal': [o['text'] for o in old['visionLines']] == [n['text'] for n in new['visionLines']],
            'old': before, 'new': after,
            'recovered_entities': sum(a['masked'] != a['glyphs'] and b['masked'] == b['glyphs']
                                      for a, b in zip(old['entities'], new['entities'])),
            'regressed_entities': sum(a['masked'] == a['glyphs'] and b['masked'] != b['glyphs']
                                      for a, b in zip(old['entities'], new['entities'])),
        })
    return changes


def compare(root: Path, name: str, corpus: Path, variant: str):
    folders = [root / version / name / 'vision' for version in ('old', 'new')]
    reports = []
    for folder in folders:
        saved = json.loads((folder / variant / 'summary.json').read_text())
        if saved != summarize(variant, corpus, folder):
            raise ValueError(f'Stale model, corpus or score in {folder}')
        reports.append(saved)
    screens = screen_pairs(*folders, variant)
    result = {'old': reports[0], 'new': reports[1], 'screens': screens}
    result['recovered_screens'] = [r['file'] for r in screens if r['old']['residual'] and not r['new']['residual']]
    result['regressed_screens'] = [r['file'] for r in screens if not r['old']['residual'] and r['new']['residual']]
    for key in ('recovered_entities', 'regressed_entities', 'ocr_equal'):
        result[key] = sum(r[key] for r in screens)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=WORK / 'v106')
    parser.add_argument('--original', type=Path, default=WORK / 'corpus.jsonl')
    parser.add_argument('--holdout', type=Path)
    parser.add_argument('--final', nargs='?', const='', help='Include a second independent corpus')
    parser.add_argument('--acceptance', nargs='?', const='', help='Include the independent acceptance corpus')
    parser.add_argument('--variant', choices=['int8', 'fp32'], default='int8')
    args = parser.parse_args()
    corpora = {'original': args.original, 'holdout': args.holdout or args.root / 'holdout.jsonl'}
    if args.final is not None:
        corpora['final'] = Path(args.final) if args.final else args.root / 'final.jsonl'
    if args.acceptance is not None:
        corpora['acceptance'] = Path(args.acceptance) if args.acceptance else args.root / 'acceptance.jsonl'
    data = {key: compare(args.root, key, path, args.variant) for key, path in corpora.items()}
    for name, result in data.items():
        print(name, {k: v for k, v in result.items() if k not in ('screens', 'old', 'new')})
    (args.root / 'vision-comparison.json').write_text(json.dumps(data, indent=2) + '\n')


if __name__ == '__main__':
    main()
