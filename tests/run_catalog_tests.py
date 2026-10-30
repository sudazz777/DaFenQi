from pathlib import Path
import sqlite3,struct,tempfile,argparse,subprocess,os
parser=argparse.ArgumentParser();parser.add_argument('--library',required=True);args=parser.parse_args()
repo=Path(__file__).resolve().parents[1]
root=Path(tempfile.mkdtemp(prefix="含空格's-work-",dir=str(repo/'tests')))
a,b,c='a'*32,'b'*32,'c'*32
library=root/'项目库'
def qstring(s):
 b=s.encode('utf-16be');return struct.pack('>I',len(b))+b
def field(k,t,data):return qstring(k)+struct.pack('>I',t)+b'\0'+data
def timeval(tc,frames):
 return struct.pack('>II',1,3)+field('Timecode',10,qstring(tc))+field('NumFrames',2,struct.pack('>I',frames))+field('FrameRate',12,struct.pack('>I',16)+struct.pack('<dd',25.,0.))
for name,pid,tc,frames in [('当前旧标题','active-id','01:00:00:00',2),('可能共享项目','shared-id','01:00:00:00',2),('其他项目','other-id','02:00:00:00',1)]:
 path=library/'Resolve Projects/Users/test/Projects'/name/'Project.db';path.parent.mkdir(parents=True)
 db=sqlite3.connect(path)
 db.executescript('CREATE TABLE SM_Project(SM_Project_id TEXT,ProjectName TEXT);CREATE TABLE BtVideoInfo(BtVideoInfo_id TEXT,Time BLOB);CREATE TABLE Sm2MpMedia(Name TEXT,Video TEXT);CREATE TABLE SM_Config(FieldsBlob BLOB);')
 db.execute('INSERT INTO SM_Project VALUES(?,?)',(pid,name));db.execute('INSERT INTO BtVideoInfo VALUES(?,?)',('v',timeval(tc,frames)));db.execute('INSERT INTO Sm2MpMedia VALUES(?,?)',('已保存素材.mov','v'));db.commit();db.close()
(root/'dblist.conf').write_text('测试库:'+str(library)+':*:::DISK\n')
def header(tc):
 return struct.pack('<II',1,4)+b'DVCC'+struct.pack('<II',107,4)+struct.pack('<f',25.)+struct.pack('<II',110,11)+tc.encode()+b'\0'*64
for group,numbers,tc in [(a,[0,1],'01:00:00:00'),(b,[0],'02:00:00:00'),(c,[5,6],'03:00:00:00')]:
 path=root/'cache/OptimizedMedia'/group/('f'*32);path.mkdir(parents=True)
 for n in numbers:(path/(f'{n:010d}.dvcc')).write_bytes(header(tc))
r=subprocess.run(['python3',str(repo/'tools/run_lua.py'),'tests/catalog_match.lua',args.library],cwd=repo,env=dict(os.environ,DAFENQI_TEST_ROOT=str(root)),capture_output=True,text=True)
print(r.stdout,r.stderr);assert r.returncode==0
print('Read-only fixture databases:',root)
