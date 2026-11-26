#!/usr/bin/env python3
"""Compare the iOS app catalogs with Swift's extracted strings and the built bundle."""
import argparse
import json
from pathlib import Path
import plistlib
import re

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = ('zh-Hans', 'en', 'ja')
FORMAT = re.compile(r'%(?:([1-9]\d*)\$)?(lld|llu|ld|lu|d|u|@|f)')


def unique_keys(pairs):
    result = {}
    for key, value in pairs:
        assert key not in result, f'Duplicate JSON key: {key}'
        result[key] = value
    return result


def read_json(path):
    return json.loads(path.read_text(), object_pairs_hook=unique_keys)


def placeholders(text):
    return sorted((int(match[1] or index), match[2])
                  for index, match in enumerate(FORMAT.finditer(text), 1))


def catalog(table):
    doc = read_json(ROOT / f'Resources/{table}.xcstrings')
    assert doc['sourceLanguage'] == 'zh-Hans'
    entries = {}
    for key, record in doc['strings'].items():
        values = {}
        for language in LANGUAGES:
            unit = record['localizations'][language]['stringUnit']
            assert unit['state'] == 'translated' and unit['value'], (language, key)
            if language == 'en':
                assert not re.search(r'[\u4e00-\u9fff]', unit['value']), ('Chinese text in English', key)
            values[language] = unit['value']
        if table == 'Localizable':
            for language, value in values.items():
                assert placeholders(key) == placeholders(value), (language, key, value)
        entries[key] = values
    return entries


def mod_help():
    metadata = read_json(ROOT / 'Resources/ModHelp/AquaMaiMetadata.json')['sections']
    translations = read_json(ROOT / 'Resources/ModHelp/AquaMaiTranslations.json')
    count = 0
    for name, section in metadata.items():
        rows = [(name, section, translations['sections'].get(name, {}))]
        for key, entry in section['entries'].items():
            path = f'{name}.{key}'
            rows.append((path, entry, {'title': translations['fields'].get(key, {}),
                                      'help': translations['entryHelp'].get(path, {})}))
        for path, source, overrides in rows:
            count += 1
            for kind in ('title', 'help'):
                # Upstream does not document every field. Require translations whenever
                # any source or override supplies documentation, without inventing help.
                if kind == 'help' and not any((*source[kind].values(), *overrides.get(kind, {}).values())):
                    continue
                for language in LANGUAGES:
                    value = overrides.get(kind, {}).get(language) or source[kind].get(language)
                    assert value, ('Missing mod translation', path, kind, language)
                    if language == 'en':
                        assert not re.search(r'[\u4e00-\u9fff]', value), ('Chinese text in English mod help', path)
    return count


def verify_bundle(bundle, translated, system_prompts, required=None):
    for language in LANGUAGES:
        for table, entries in (('Localizable', translated), ('InfoPlist', system_prompts)):
            path = bundle / f'{language}.lproj' / f'{table}.strings'
            actual = plistlib.loads(path.read_bytes())
            keys = required if required is not None and table == 'Localizable' else entries.keys()
            for key in keys:
                assert actual.get(key) == entries[key][language], (path, key)
    for source in (ROOT / 'Resources/ModHelp').glob('*.json'):
        bundled = bundle / 'ModHelp' / source.name
        assert read_json(source) == read_json(bundled), ('Outdated bundled mod help', bundled)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('derived_data', type=Path, nargs='?')
    parser.add_argument('--bundle', type=Path)
    args = parser.parse_args()
    translated = catalog('Localizable')
    # Shared MA2/metadata helpers resolve dynamic keys. Swift's extraction
    # cannot discover their literal error arguments, so check them explicitly.
    music_sources = list((ROOT / 'Sources/Core').glob('Music*.swift')) + [
        ROOT / 'Sources/Core/MA2Chart.swift', ROOT / 'Sources/EditorPreview/MA2EditorAdapter.swift',
        ROOT / 'Sources/App/MusicDetailView.swift', ROOT / 'Sources/App/MusicLibraryView.swift']
    pattern = re.compile(r'(?:\.message\(|MusicText\.(?:text|format)\()"((?:[^"\\]|\\.)*)"')
    for source in music_sources:
        for match in pattern.finditer(source.read_text()):
            literal = match[1]
            assert r'\(' not in literal, ('Localize as a format string', source, literal)
            key = json.loads('"' + literal + '"')
            assert key in translated, ('Missing chart/config translation', source, key)
    system_prompts = catalog('InfoPlist')
    mods = mod_help()
    plist = plistlib.loads((ROOT / 'Sources/App/Info.plist').read_bytes())
    for key in ('NFCReaderUsageDescription', 'NSLocalNetworkUsageDescription', 'NSCameraUsageDescription'):
        assert system_prompts[key]['zh-Hans'] == plist[key], key
    if not args.derived_data:
        assert not args.bundle, '--bundle requires the build’s derived data path.'
        print(f'{len(translated)} catalog strings, {mods} mod sections/fields, and {len(system_prompts)} permission prompts checked for {", ".join(LANGUAGES)}.')
        return
    emitted = set()
    for p in args.derived_data.rglob('*.stringsdata'):
        doc = json.loads(p.read_text())
        if not any(marker in doc.get('source', '') for marker in ('/Sources/App/', '/Sources/Core/', '/Sources/EditorPreview/')):
            continue
        emitted.update(entry['key'] for entry in doc.get('tables', {}).get('Localizable', []))
    assert emitted, 'No extracted Swift strings; run xcodebuild with SWIFT_EMIT_LOC_STRINGS=YES first.'
    missing = emitted - translated.keys()
    assert not missing, 'Missing translations:\n' + '\n'.join(sorted(missing))
    if args.bundle:
        verify_bundle(args.bundle, translated, system_prompts, required=emitted)
    print(f'{len(emitted)} Swift strings, {mods} mod sections/fields, and {len(system_prompts)} permission prompts checked for {", ".join(LANGUAGES)}.')


if __name__ == '__main__':
    main()
