# Usage: python3 trial.py COSMIC OUT.jsonl [REPS] [TASK...]. Haiku solves each task with a script for `cosmic inferno`, with Bash and the tool at hand.
import json,os,re,shutil,subprocess,sys,tempfile
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0,os.path.dirname(os.path.abspath(__file__)))
from tasks import T
from tasks2 import T2
COSMIC=os.path.abspath(sys.argv[1]); OUT=sys.argv[2]; REPS=int(sys.argv[3]) if len(sys.argv)>3 else 1; ONLY=sys.argv[4:]
FAKE=os.environ.get('FAKE')
ARMS={'told':"The command `cosmic` is on PATH. `cosmic inferno` is the shell of Inferno. Run `cosmic inferno --help` before you write for it.",
'named':"The command `cosmic` is on PATH. `cosmic inferno` is the shell of Inferno."}
bin_=tempfile.mkdtemp(); os.symlink(COSMIC,bin_+'/cosmic')
env=dict(os.environ,PATH=bin_+':'+os.environ['PATH'])
def files(d,t):
    for f,c in t[2].items(): open(os.path.join(d,f),'w').write(c)
def one(a):
    arm,t,r=a; d=tempfile.mkdtemp(); w=d+'/w'; os.mkdir(w); files(w,t)
    prompt=ARMS[arm]+"\n\nWrite a script for `cosmic inferno` into the file /%s/task.inf. It is run as `cosmic inferno task.inf ARGUMENTS` in a folder like the current one. It must do this task: %s\n\nThe current folder has example files. Test the script, then say done."%(d.strip('/'),t[1])
    c=['claude','-p','--model','haiku','--tools','Bash,Write,Read,Edit','--allowedTools','Bash,Write,Read,Edit','--setting-sources','','--strict-mcp-config','--no-session-persistence','--max-turns','25','--add-dir',d,'--output-format','stream-json','--verbose']
    rec={'arm':arm,'task':t[0],'rep':r,'calls':[],'ok':False}
    if FAKE: open(d+'/task.inf','w').write(FAKE)
    else:
        try: p=subprocess.run(c,input=prompt,capture_output=True,text=True,timeout=300,cwd=w,env=env).stdout
        except subprocess.TimeoutExpired as x: p=(x.stdout or b'').decode() if isinstance(x.stdout,bytes) else (x.stdout or ''); rec['timeout']=True
        for l in p.splitlines():
            try: j=json.loads(l)
            except Exception: continue
            if j.get('type')=='assistant':
                for b in j['message']['content']:
                    if b.get('type')=='tool_use': rec['calls'].append(b['input'].get('command') or b['name']+' '+str(b['input'].get('file_path')))
            if j.get('type')=='user' and isinstance(j['message']['content'],list):
                for b in j['message']['content']:
                    if b.get('type')=='tool_result': rec.setdefault('results',[]).append(str(b.get('content'))[:600])
            if j.get('type')=='result': rec['end']=j.get('subtype'); rec['cost']=j.get('total_cost_usd'); rec['turns']=j.get('num_turns')
    try: rec['script']=open(d+'/task.inf').read()
    except Exception: rec['script']=None
    g=d+'/g'; os.mkdir(g); files(g,t)
    if rec['script'] is not None:
        shutil.copy(d+'/task.inf',d+'/s')
        try:
            p=subprocess.run([COSMIC,'inferno',d+'/s']+t[3],cwd=g,capture_output=True,text=True,timeout=20,stdin=subprocess.DEVNULL)
            rec['out'],rec['err']=p.stdout[:800],p.stderr[:800]
            try: rec['ok']=bool(t[4](g,p.stdout))
            except Exception as x: rec['err']+=repr(x)
        except subprocess.TimeoutExpired: rec['err']='timeout'
    rec['help']=any('inferno --help' in c or 'help inferno' in c or 'docs inferno' in c for c in rec['calls'])
    shutil.rmtree(d); return rec
jobs=[(a,t,r) for r in range(REPS) for t in T+T2 if t[0]!='lines' and (not ONLY or t[0] in ONLY) for a in ARMS]
R=[]
with ThreadPoolExecutor(5) as ex, open(OUT,'a') as f:
    for r in ex.map(one,jobs): R.append(r); f.write(json.dumps(r)+'\n'); f.flush()
shutil.rmtree(bin_)
for a in ARMS:
    q=[r for r in R if r['arm']==a]
    print(a,'solved %d/%d, opened the page %d, calls %.1f, cost $%.2f'%(sum(r['ok'] for r in q),len(q),sum(r['help'] for r in q),sum(len(r['calls']) for r in q)/max(1,len(q)),sum(r.get('cost') or 0 for r in q)))
for r in R:
    if not r['ok'] or not r['help']: print('---',r['arm'],r['task'],r['rep'],'ok' if r['ok'] else 'WRONG','page' if r['help'] else 'no page',r.get('end'),'\n',r['script'],'\nout:',r.get('out'),'\nerr:',r.get('err'))
