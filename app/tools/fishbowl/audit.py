"""Check the exact upstream runtime tree and retired Dart dispatch paths.

Run without args on a checkout. To review an update, point --candidate at
a local official git clone and --commit at a full SHA. Add --output for an
isolated, never-executed candidate tree and lockfile. No downloads or writes
to the current vendor directory. Run both versions' offline suites separately.
"""
import argparse
import hashlib
import json
from pathlib import Path
import os
import re
import subprocess

ROOT = Path(__file__).resolve().parents[2]
VENDOR = ROOT / 'vendor' / 'fishbowl-dsh'
LOCK = ROOT / 'vendor' / 'fishbowl-dsh.lock.json'
NATIVE = ROOT / 'android/fishbowl-runtime/build.gradle.kts'
UPSTREAM = 'https://github.com/Ornn8/dsh-fishbowl-town'
PREFIX = ('lib/', 'locale/')
FILES = {'package.json', 'LICENSE', 'cordis.patch.yml'}


def require(condition, msg):
    if not condition:
        raise SystemExit(msg)


def inspect(files, commit):
    package = json.loads(files['package.json'])
    require(package['name'] == 'dsh-fishbowl-town' and package['license']=='MIT', 'review package and license')
    require(package['main'] == './lib/index.js' and 'lib/index.js' in files, 'entry changed')
    code = {name: data.decode() for name, data in files.items() if name.endswith(('.js','.mjs','.cjs'))}
    imports = sorted({m for text in code.values() for m in
                      re.findall(r"""(?m)(?:^\s*(?:export|import)\s+[^'"\n]*?\bfrom\s+|\b(?:import|require)\s*\(\s*|^\s*import\s*)['"]([A-Za-z0-9@.:_/-]+)['"]""",text)
                      if not m.startswith('.')})
    risks = {}
    for name, text in code.items():
        caps = sorted(set(re.findall(r'\b(fetchImpl|fetch|eval|execFile|spawn|require|Function|WebSocket|XMLHttpRequest|createRequire)\s*\(',text)))
        if caps:
            risks[name] = caps
    client = code.get('lib/town-client.js','')
    endpoints = sorted(set(' '.join(x) for x in re.findall(r"""request\(['"](\w+)['"],\s*['"]([^'"]+)['"]""",client)))
    native = NATIVE.read_text()
    manifest = dict(upstream=UPSTREAM, commit=commit, version=package['version'],
      license=package['license'], node={k:re.search(r'\b'+k+r'\.set\("([^"]+)"\)',native)[1]
                                     for k in ['version','zipHash','soHash']},
      hostProtocol=1, policy=1, state=1,
      differences=['app binding replaces setup tool','device wake and rest settings',
        'typed recipient sources','agency direct phone','optional current-meeting cancellation','local policy and budgets',
        'isolated sessions, first channel, alt text','desktop Blender disabled'],
      imports=imports, capabilities=risks, endpoints=endpoints,
      sha256={name:hashlib.sha256(data).hexdigest() for name,data in sorted(files.items())})
    return manifest


def candidate(repo, commit):
    require(commit and re.fullmatch('[a-f0-9]{40}',commit),'use a full commit SHA')
    def git(*args):
        return subprocess.check_output(['git','-C',str(repo),*args],env={**os.environ,'GIT_NO_LAZY_FETCH':'1'})
    paths=git('ls-tree','-rz',commit,'--','lib','locale',*sorted(FILES))
    files={}
    for item in paths.split(b'\0'):
        if not item:
            continue
        header,path=item.decode().split('\t',1)
        mode,kind,blob=header.split()
        require(kind=='blob' and mode in {'100644','100755'} and
                not Path(path).is_absolute() and '..' not in Path(path).parts and
                (path.startswith(PREFIX) or path in FILES),'unexpected path: '+path)
        files[path]=git('cat-file','blob',blob)
    return files


def architecture():
    lib=ROOT/'lib'
    directory=lib/'core/fishbowl'
    for name in ['chat','autonomy','social_actions','direct_social','jingyu','owner_request',
                 'media_intent','immediate','queries','turn_policy','relay','contacts','residents']:
        require(not (directory/f'island_{name}.dart').exists(),'retired file: '+name)
    bad=re.compile(r'\b(IslandChat|IslandTurnPolicy|IslandOwnerRequest|_authorizedSocial|'
                   r'IslandSocialActions|_reserveEmbedded|_pullStartup|islandVisitContacts)\b|'
                   r'\b(pollOnce|syncEventsOnce|retryIslandWish|allowsTiming|islandSocial|'
                   r'queryIsland|requestIslandMedia|requestAgency|actImmediately|stageTurn)\(')
    roots=[directory,lib/'core/agent',lib/'core/ai',lib/'features/fishbowl',ROOT/'tools',ROOT/'test']
    # Replay helpers can drive fixture events but must not emulate the removed receiver.
    retired_receiver=re.compile(r'\b(?:pollOnce|receiver\s*\.\s*drain)\s*\(')
    for f in (p for base in roots for p in base.rglob('*.dart')):
        source=f.read_text()
        if directory not in f.parents and not re.search('island|fishbowl',source,re.I):
            continue
        hit=retired_receiver.search(source)
        if ROOT/'test' not in f.parents and not hit:
            hit=bad.search(source)
        require(not hit,f'{f.name}: retired dispatch reference {hit and hit[0]}')
    checks={
      'lib/core/agent/island_private_agent.dart':['service.dshTools(', 'service.dshInvoke('],
      'lib/core/fishbowl/island_background.dart':['dshBackground('],
      'lib/core/fishbowl/island_dsh_wire.dart':['dshReserve(', 'dshSettle(', '_persistDshEvents('],
      'island_host/host.mjs':['plugin.apply(', 'dsh.tools.values()', 'def.execute('],
      'island_host/transport.mjs':['globalThis.fetch', 'installBridge(request,scope)'],
      'island_host/runner.mjs':['runner.start()', 'runner.eventsOnce()'],
    }
    for file,marks in checks.items():
        text=(ROOT/file).read_text()
        for mark in marks:
            require(mark in text,f'{file}: missing {mark}')
    client=(directory/'island_client.dart').read_text()
    require(not re.search(r"""['"](?:agency|turns/?|events|isle/act|phone/send)['"]""",client),'legacy endpoint')
    require(not any('fake-dsh-host' in f.read_text() for f in (ROOT/'island_host').glob('*.mjs')),
            'test host in production')


def changes(old, new):
    for key in new:
        if old.get(key)==new[key]:
            continue
        if key=='sha256':
            a,b=old.get(key,{}),new[key]
            print('files:',', '.join(x for x in sorted(set(a)|set(b)) if a.get(x)!=b.get(x)))
        elif key in {'endpoints','imports'}:
            a,b=set(old.get(key,[])),set(new[key])
            print(key, 'added',sorted(b-a),'removed',sorted(a-b))
        else:
            print(key, new[key])


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--candidate',type=Path)
    cli.add_argument('--commit')
    cli.add_argument('--output',type=Path)
    args=cli.parse_args()
    if args.candidate:
        files=candidate(args.candidate,args.commit)
        proposal=inspect(files,args.commit)
        changes(json.loads(LOCK.read_text()) if LOCK.exists() else {},proposal)
        if args.output:
            dest=args.output.resolve()
            require(not dest.exists() and not dest.is_relative_to(ROOT), 'choose a new directory outside app/')
            dest.mkdir(parents=True)
            for name,data in files.items():
                f=dest/'fishbowl-dsh'/name
                f.parent.mkdir(exist_ok=True,parents=True)
                f.write_bytes(data)
            (dest/LOCK.name).write_text(json.dumps(proposal,indent=2,ensure_ascii=False)+'\n')
        return
    require(not args.output and not args.commit,'--candidate required')
    lock=json.loads(LOCK.read_text())
    files={}
    for f in VENDOR.rglob('*'):
        require(not f.is_symlink(),'symlink in vendor')
        if f.is_file():
            files[f.relative_to(VENDOR).as_posix()]=f.read_bytes()
    result=inspect(files,lock['commit'])
    changes(lock,result)
    require(result==lock,'upstream tree or runtime lock mismatch')
    architecture()
    print(f"DSH {lock['version']} {lock['commit']}: {len(files)} files match, retirement checks passed")


if __name__=='__main__':
    main()
