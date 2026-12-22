import json,subprocess,sys
p=subprocess.Popen(['jig','serve','--stdio','--model',sys.argv[1]],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
def s(i,m,a): p.stdin.write(json.dumps({'id':i,'method':m,'params':a})+'\n'); p.stdin.flush()
s(1,'attach',{'version':1,'name':'ask'}); sid=None; started=False; rc=1
for l in p.stdout:
    m=json.loads(l)
    if m.get('id')==1: sid=m['result']['snapshot']['session']['id']; s(2,'subscribe',{'agent':sid}); s(3,'prompt_send',{'agent':sid,'text':sys.argv[2]})
    if m.get('method')=='reply_started' and started: print()
    if m.get('method')=='text_delta': sys.stdout.write(m['params'])
    if m.get('method')=='agent_updated':
        st=m['params']['state']
        if st['started_ms'] is not None: started=True
        elif started: rc=0 if st['ended']['reason']=='completed' else 1; break
p.stdin.close(); p.wait(); sys.exit(rc)
