#!/usr/bin/env python3
"""Run pinned synthetic audio on the staging preview; no ground truth enters the app."""
import argparse, base64, collections, hashlib, json, pathlib, re, subprocess, unicodedata

ROOT = pathlib.Path(__file__).resolve().parents[2]
APP = 'app.halle.companion.staging.preview'
IDS = ('S12','S13','S14','S15','S16','S17','S18','S19A','S19B')
# Selected exact reference tokens, fixed before scoring; count mentions, not semantic correctness.
TERMS = {'S12':['dani','reporte','permisos'], 'S13':['seis','siete','jueves'],
         'S14':['quince','cincuenta','lucas'], 'S15':['fran','viernes','lunes'],
         'S16':['pe'], 'S17':['webc','csv','deploy','worker','riela'],
         'S18':['personal'], 'S19A':['mañana'], 'S19B':['cata','cami']}

def adb(*args, **kw):
    return subprocess.run(['adb', *map(str,args)], check=True, timeout=180, **kw)

def normalize(text):
    decomposed=unicodedata.normalize('NFKD', text.casefold())
    return re.findall(r'[^\W_]+', ''.join(c for c in decomposed if not unicodedata.combining(c)), flags=re.UNICODE)

def distance(ref, hyp):
    previous=list(range(len(hyp)+1))
    for i, a in enumerate(ref, 1):
        row=[i]
        for j, b in enumerate(hyp, 1): row.append(min(row[-1]+1, previous[j]+1, previous[j-1]+(a!=b)))
        previous=row
    return previous[-1]

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--audio-root', type=pathlib.Path, required=True)
    parser.add_argument('--test-apk', type=pathlib.Path, required=True)
    parser.add_argument('--output', type=pathlib.Path, required=True)
    args=parser.parse_args()
    fixtures={f['id']:f for f in json.loads((ROOT/'scripts/imba-e2e/manifests/chilean-fixtures.json').read_text())['fixtures']}
    assert set(fixtures)==set(IDS)
    files={id:args.audio_root/fixtures[id]['audio_path'] for id in IDS}
    for id, path in files.items():
        assert hashlib.sha256(path.read_bytes()).hexdigest()==fixtures[id]['audio_sha256'], id
    # Do not overwrite another run's fixtures or clear any app data.
    for id in IDS:
        check=subprocess.run(['adb','shell','run-as',APP,'test','-e',f'cache/qa-speech-{id}.m4a'],capture_output=True)
        if check.returncode==0: raise RuntimeError(f'Existing fixture path for {id}; refusing overwrite')
        tmp=subprocess.run(['adb','shell','test','-e',f'/data/local/tmp/halle-pixel-benchmark-{id}.m4a'],capture_output=True)
        if tmp.returncode==0: raise RuntimeError(f'Existing transfer path for {id}; refusing overwrite')
    initial=adb('shell','dumpsys','package',APP,capture_output=True,text=True).stdout
    match=re.search(r'android\.permission\.RECORD_AUDIO: granted=(true|false)',initial)
    if not match: raise RuntimeError('Cannot establish original microphone permission')
    initially_granted=match.group(1)=='true'
    created=[]
    results=[]
    try:
        adb('install','-r',args.test_apk,capture_output=True,text=True)
        for id, path in files.items():
            created.append(id)
            transfer=f'/data/local/tmp/halle-pixel-benchmark-{id}.m4a'
            adb('push',path,transfer,capture_output=True,text=True)
            adb('shell','run-as',APP,'cp',transfer,f'cache/qa-speech-{id}.m4a')
            adb('shell','rm','-f',transfer)
            actual=adb('shell','run-as',APP,'sha256sum',f'cache/qa-speech-{id}.m4a',capture_output=True,text=True).stdout.split()[0]
            assert actual==fixtures[id]['audio_sha256'], id
        if not initially_granted: adb('shell','pm','grant',APP,'android.permission.RECORD_AUDIO')
        for id in IDS:
            res=adb('shell','am','instrument','-w','-r','-e','workflow','speech-fixture','-e','fixture',id,
                    APP+'.test/app.halle.companion.TranscriptSharingInstrumentation',capture_output=True,text=True)
            match=re.search(r'SPEECH_RESULT:'+id+r':([A-Za-z0-9+/=]+)',res.stdout)
            if not match or 'INSTRUMENTATION_CODE: -1' not in res.stdout: raise RuntimeError(f'{id}: {res.stdout[-2500:]} {res.stderr}')
            text=base64.b64decode(match.group(1)).decode('utf-8')
            reference=normalize(fixtures[id]['ground_truth']['verbatim_reference']); hypothesis=normalize(text)
            errors=distance(reference,hypothesis)
            a,b=collections.Counter(reference),collections.Counter(hypothesis)
            terms={term:{'reference':a[normalize(term)[0]],'hypothesis':b[normalize(term)[0]]} for term in TERMS[id]}
            results.append({'id':id,'sha256':fixtures[id]['audio_sha256'],'reference_words':len(reference),
                            'hypothesis_words':len(hypothesis),'edit_distance':errors,'wer':errors/len(reference),
                            'terms':terms,'hypothesis':text})
            print(id,errors,len(reference),flush=True)
    finally:
        if not initially_granted: adb('shell','pm','revoke',APP,'android.permission.RECORD_AUDIO')
        for id in created:
            adb('shell','run-as',APP,'rm','-f',f'cache/qa-speech-{id}.m4a')
            adb('shell','rm','-f',f'/data/local/tmp/halle-pixel-benchmark-{id}.m4a')
    args.output.write_text(json.dumps({'normalization':'Unicode NFKD, casefold, remove combining marks, tokenize Unicode letters/digits; punctuation ignored; no number or synonym expansion',
        'model':'ML Kit Basic es-ES via production es-CL mapping', 'results':results,
        'micro_wer':sum(r['edit_distance'] for r in results)/sum(r['reference_words'] for r in results)},ensure_ascii=False,indent=2)+'\n')

if __name__=='__main__': main()
