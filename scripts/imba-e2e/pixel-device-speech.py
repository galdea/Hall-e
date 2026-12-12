#!/usr/bin/env python3
"""Score pinned synthetic clips on the staging Pixel. References stay on the host."""
import argparse
import base64
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import subprocess
import unicodedata

ROOT = Path(__file__).resolve().parents[2]
APP = 'app.halle.companion.staging.preview'
PERMISSION = 'android.permission.RECORD_AUDIO'
INSTRUMENTATION = APP + '.test/app.halle.companion.TranscriptSharingInstrumentation'
NORMALIZATION = 'Unicode NFKD, casefold, remove combining marks, tokenize Unicode letters/digits; punctuation ignored; no number or synonym expansion'

# Count exact reference tokens chosen before scoring. These do not measure semantic accuracy.
TERMS = {
    'S12': ['dani', 'reporte', 'permisos'],
    'S13': ['seis', 'siete', 'jueves'],
    'S14': ['quince', 'cincuenta', 'lucas'],
    'S15': ['fran', 'viernes', 'lunes'],
    'S16': ['pe'],
    'S17': ['webc', 'csv', 'deploy', 'worker', 'riela'],
    'S18': ['personal'],
    'S19A': ['mañana'],
    'S19B': ['cata', 'cami'],
}


def adb(*arguments, **options):
    return subprocess.run(['adb', *map(str, arguments)], check=True, timeout=180, **options)


def normalize(text):
    decomposed = unicodedata.normalize('NFKD', text.casefold())
    folded = ''.join(char for char in decomposed if not unicodedata.combining(char))
    return re.findall(r'[^\W_]+', folded)


def distance(reference, hypothesis):
    previous = list(range(len(hypothesis) + 1))
    for i, expected in enumerate(reference, 1):
        row = [i]
        for j, observed in enumerate(hypothesis, 1):
            row.append(min(row[-1] + 1, previous[j] + 1, previous[j - 1] + (expected != observed)))
        previous = row
    return previous[-1]


def score(fixture, transcript):
    reference = normalize(fixture['ground_truth']['verbatim_reference'])
    hypothesis = normalize(transcript)
    errors = distance(reference, hypothesis)
    reference_terms = Counter(reference)
    observed_terms = Counter(hypothesis)
    terms = {}
    for term in TERMS[fixture['id']]:
        word = normalize(term)[0]
        terms[term] = {'reference': reference_terms[word], 'hypothesis': observed_terms[word]}
    return {
        'id': fixture['id'], 'sha256': fixture['audio_sha256'],
        'reference_words': len(reference), 'hypothesis_words': len(hypothesis),
        'edit_distance': errors, 'wer': errors / len(reference), 'terms': terms, 'hypothesis': transcript,
    }


def recognize(fixture_id):
    result = adb('shell', 'am', 'instrument', '-w', '-r', '-e', 'workflow', 'speech-fixture',
                 '-e', 'fixture', fixture_id, INSTRUMENTATION, capture_output=True, text=True)
    match = re.search(rf'SPEECH_RESULT:{fixture_id}:([A-Za-z0-9+/=]+)', result.stdout)
    if not match or 'INSTRUMENTATION_CODE: -1' not in result.stdout:
        raise RuntimeError(f'{fixture_id}: {result.stdout[:2200]} {result.stderr}')
    return base64.b64decode(match.group(1), validate=True).decode('utf-8')


def run(fixtures, files, test_apk):
    state = adb('shell', 'dumpsys', 'package', APP, capture_output=True, text=True).stdout
    match = re.search(r'android\.permission\.RECORD_AUDIO: granted=(true|false)', state)
    if not match:
        raise RuntimeError('Cannot establish original staging app audio permission')
    initially_granted = match.group(1) == 'true'
    location = subprocess.run(['adb', 'shell', 'pm', 'path', APP + '.test'], capture_output=True, text=True, timeout=15)
    base_apk = next((line.removeprefix('package:') for line in location.stdout.splitlines()
                     if line.startswith('package:') and line.endswith('/base.apk')), None)
    installed_digest = None
    if base_apk and re.fullmatch(r'/data/app/[\w./+=~-]+/base\.apk', base_apk):
        digest = subprocess.run(['adb', 'shell', 'sha256sum', base_apk], capture_output=True, text=True, timeout=20)
        if digest.returncode == 0:
            installed_digest = digest.stdout.split()[0]
    if installed_digest != hashlib.sha256(test_apk.read_bytes()).hexdigest():
        adb('install', '-r', test_apk)
    paths = {key: f'cache/qa-speech-{key}.m4a' for key in files}
    adb('shell', 'run-as', APP, 'mkdir', '-p', 'cache')
    # Serialize runs that temporarily grant the device permission and use the same fixture names.
    lock = 'files/qa-speech-benchmark.lock'
    adb('shell', 'run-as', APP, 'mkdir', '-p', 'files')
    adb('shell', 'run-as', APP, 'mkdir', lock)
    owned = []
    granted = False
    transfer = None
    try:
        created = adb('shell', 'mktemp', '-d', '/data/local/tmp/imba-speech-XXXXXXXX', capture_output=True, text=True)
        transfer = created.stdout.strip()
        if not re.fullmatch(r'/data/local/tmp/imba-speech-[A-Za-z0-9]+', transfer):
            raise RuntimeError('Unexpected temporary directory on the device')
        # Staging's app process needs traversal permission to copy the synthetic clip.
        adb('shell', 'chmod', '711', transfer)
        if not initially_granted:
            adb('shell', 'pm', 'grant', APP, PERMISSION)
            granted = True
        results = []
        failures = {}
        for key, path in files.items():
            destination = paths[key]
            adb('shell', 'run-as', APP, 'mkdir', '-p', 'cache')
            adb('shell', 'run-as', APP, 'test', '!', '-e', destination)
            owned.append(destination)
            adb('push', path, transfer + '/clip.m4a', capture_output=True)
            adb('shell', 'chmod', '644', transfer + '/clip.m4a')
            adb('shell', 'run-as', APP, 'cp', transfer + '/clip.m4a', destination)
            digest = adb('shell', 'run-as', APP, 'sha256sum', destination, capture_output=True, text=True)
            if digest.stdout.split()[0] != fixtures[key]['audio_sha256']:
                raise ValueError(f'{key}: device audio checksum differs from the manifest')
            try:
                result = score(fixtures[key], recognize(key))
            except RuntimeError as error:
                failures[key] = str(error)
                print(f'{key}: recognition failed', flush=True)
                continue
            finally:
                adb('shell', 'run-as', APP, 'rm', '-f', destination)
            print(key, result['edit_distance'], result['reference_words'], flush=True)
            results.append(result)
        return results, failures
    finally:
        try:
            if granted:
                adb('shell', 'pm', 'revoke', APP, PERMISSION)
        finally:
            if owned:
                adb('shell', 'run-as', APP, 'rm', '-f', *owned)
            if transfer and re.fullmatch(r'/data/local/tmp/imba-speech-[A-Za-z0-9]+', transfer):
                adb('shell', 'rm', '-f', transfer + '/clip.m4a')
                adb('shell', 'rmdir', transfer)
            adb('shell', 'run-as', APP, 'rmdir', lock)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--audio-root', type=Path, required=True)
    parser.add_argument('--test-apk', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    manifest = ROOT / 'scripts/imba-e2e/manifests/chilean-fixtures.json'
    fixtures = {f['id']: f for f in json.loads(manifest.read_text())['fixtures']}
    if fixtures.keys() != TERMS.keys():
        raise ValueError('Review new or missing fixtures before scoring')
    files = {key: args.audio_root / fixtures[key]['audio_path'] for key in TERMS}
    for key, path in files.items():
        if hashlib.sha256(path.read_bytes()).hexdigest() != fixtures[key]['audio_sha256']:
            raise ValueError(f'{key}: host audio checksum differs from the manifest')
    results, failures = run(fixtures, files, args.test_apk)
    errors = sum(row['edit_distance'] for row in results)
    words = sum(row['reference_words'] for row in results)
    report = {'normalization': NORMALIZATION, 'model': 'ML Kit Basic es-ES via production es-CL mapping',
              'results': results, 'failures': failures, 'micro_wer': errors / words if not failures and words else None}
    args.output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    if failures:
        raise SystemExit(f'{len(failures)} clip(s) failed. See {args.output} for details.')


if __name__ == '__main__':
    main()
