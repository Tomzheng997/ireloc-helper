import json, os, time, urllib.request, zipfile, shutil

TOK = os.environ['GH_TOKEN']
REPO = 'Tomzheng997/ireloc-helper'
import sys
RUN = int(sys.argv[1]) if len(sys.argv) > 1 else 52585942256
OUT = os.path.dirname(os.path.abspath(__file__))


def api(path, accept='application/vnd.github+json', raw=False):
    req = urllib.request.Request('https://api.github.com' + path,
                                 headers={'Authorization': 'Bearer ' + TOK,
                                          'Accept': accept,
                                          'User-Agent': 'ireloc-build'})
    with urllib.request.urlopen(req, timeout=60) as r:
        data = r.read()
    return data if raw else json.loads(data)


def main():
    status = None
    for i in range(240):  # up to 60 min
        try:
            d = api(f'/repos/{REPO}/actions/runs/{RUN}')
            status = (d['status'], d.get('conclusion'))
            print(time.strftime('%H:%M:%S'), status, flush=True)
            if d['status'] == 'completed':
                break
        except Exception as e:
            print('poll error', e, flush=True)
        time.sleep(15)
    if not status or status[0] != 'completed':
        print('TIMEOUT waiting for run', flush=True)
        return
    arts = api(f'/repos/{REPO}/actions/runs/{RUN}/artifacts')['artifacts']
    for a in arts:
        print('artifact', a['name'], a['size_in_bytes'], flush=True)
    ipa_art = next((a for a in arts if 'ipa' in a['name']), None)
    if status[1] != 'success' or not ipa_art:
        print('BUILD NOT SUCCESS', status, flush=True)
        # try to fetch build log artifact
        for a in arts:
            if a['name'] == 'build-log':
                z = api(f"/repos/{REPO}/actions/artifacts/{a['id']}/zip", raw=True)
                open(os.path.join(OUT, 'build-log.zip'), 'wb').write(z)
                print('saved build-log.zip', len(z), flush=True)
        return
    z = api(f"/repos/{REPO}/actions/artifacts/{ipa_art['id']}/zip", raw=True)
    zp = os.path.join(OUT, 'artifact-ipa.zip')
    open(zp, 'wb').write(z)
    print('downloaded artifact zip', len(z), flush=True)
    with zipfile.ZipFile(zp) as zf:
        print(zf.namelist(), flush=True)
        zf.extractall(os.path.join(OUT, 'artifact'))
    print('DONE', flush=True)


main()
