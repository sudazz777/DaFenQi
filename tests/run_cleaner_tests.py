from pathlib import Path
import os
import subprocess
import tempfile
import argparse
parser=argparse.ArgumentParser()
parser.add_argument('--library',required=True,help='Resolve bundled LuaJIT dylib')
args=parser.parse_args()
repo=Path(__file__).resolve().parents[1]
base=repo
fixture=Path(tempfile.mkdtemp(prefix='DaFenQi-cleaner-',dir=str(repo/'tests')))
a,b,c,d,e,f=('a'*32,'b'*32,'c'*32,'d'*32,'e'*32,'f'*32)
def frame(root,group,name='0000000001.dvcc',content=b'optimized-test-frame'):
    path=root/'OptimizedMedia'/group/c/name
    path.parent.mkdir(parents=True,exist_ok=True)
    path.write_bytes(content)
    return path
root=fixture/'cache'
(fixture/'trash').mkdir(parents=True)
frame(root,a)
frame(root,a,'0000000002.dvcc')
frame(root,b)
(root/'OptimizedMedia'/'.DS_Store').write_bytes(b'Finder root metadata')
(root/'OptimizedMedia'/a/'.DS_Store').write_bytes(b'Finder group metadata')
(root/'OptimizedMedia'/a/c/'.DS_Store').write_bytes(b'Finder variant metadata')
source=fixture/'source.mov';source.write_bytes(b'ORIGINAL-MEDIA-KEEP')
render=root/'project-id'/'render.dvcc';render.parent.mkdir(parents=True);render.write_bytes(b'RENDER-CACHE-KEEP')
proxy=fixture/'proxy.mov';proxy.write_bytes(b'PROXY-KEEP')
frame(root,d,'source.mov',b'DO-NOT-DELETE')
linked=root/'OptimizedMedia'/e
linked.symlink_to(fixture,target_is_directory=True)
hard=frame(root,f);hard.unlink();os.link(source,hard)
unknown=root/'OptimizedMedia'/'unrecognized';unknown.mkdir();(unknown/'file.txt').write_text('KEEP')
(fixture/'cache-link').symlink_to(root,target_is_directory=True)
(fixture/'linked-optimized').mkdir()
(fixture/'linked-optimized'/'OptimizedMedia').symlink_to(root/'OptimizedMedia',target_is_directory=True)
for name in ['replace-root','replace-group']:
    frame(fixture/name,a)
    frame(fixture/name,b)
new=fixture/'replace-root'/'new'/a/c;new.mkdir(parents=True);(new/'0000000001.dvcc').write_bytes(b'new')
(fixture/'empty').mkdir()
checks={source:source.read_bytes(),proxy:proxy.read_bytes(),render:render.read_bytes(),root/'OptimizedMedia'/d/c/'source.mov':b'DO-NOT-DELETE',unknown/'file.txt':b'KEEP'}
r=subprocess.run(['python3',str(repo/'tools/run_lua.py'),'tests/cleaner_core.lua',args.library],cwd=repo,env=dict(os.environ,DAFENQI_TEST_ROOT=str(fixture)),text=True,capture_output=True)
print(r.stdout,r.stderr)
assert r.returncode==0
for p,content in checks.items(): assert p.read_bytes()==content,p
assert (root/'OptimizedMedia'/b/c/'0000000001.dvcc').exists()
assert (fixture/'trash'/a/c/'0000000001.dvcc').read_bytes()==b'optimized-test-frame'
assert (fixture/'trash'/a/'.DS_Store').read_bytes()==b'Finder group metadata'
assert (root/'OptimizedMedia'/'.DS_Store').read_bytes()==b'Finder root metadata'
assert source.stat().st_nlink==2
print('PASS: original source, proxy, render cache, unselected optimized media and rejected entries are unchanged')

print('Fixture preserved for review:',fixture)
