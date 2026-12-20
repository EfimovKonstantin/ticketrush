"""Read Docker json-file streams on the host. No Docker socket in Fluent Bit."""
import json, os, re, subprocess, time
from pathlib import Path

root = Path('/var/lib/tickets-stream')
out = root / 'events.json'
offsets = {}
sensitive = re.compile(r'(?i)password|authorization|set-cookie|__host-sid|bearer |token=|postgresql://|amqp://')
mail = re.compile(r'[\w.+-]+@[\w.-]+')

def emit(service, msg):
    msg = msg.strip()
    if not msg or sensitive.search(msg) or "flush chunk" in msg:
        return
    if 'ModSecurity:' in msg:
        msg = 'WAF ModSecurity ' + ' '.join(re.findall(r'\[(?:id|msg) "[^"]+"\]',msg)[:2])
    if out.exists() and out.stat().st_size > 32*1024*1024:
        out.replace(root/'events.prev')
    with out.open('a') as f:
        print(json.dumps(dict(service=service, log=mail.sub('[email]',msg[:1000]), ts=int(time.time()))), file=f)

def run(*args):
    return subprocess.check_output(args, text=True, timeout=10).strip()

last = int(time.time())
while True:
    ids = run('docker','ps','-aq','--filter','label=com.docker.compose.project=tickets').split()
    services = {}
    if ids:
        rows = run('docker','inspect','--format','{{.Name}} {{.LogPath}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}',*ids)
        for line in rows.splitlines():
            name, path, *state = line.split()
            name = name.lstrip('/')
            services[name] = state
            if name == 'splunk':
                continue
            try:
                with open(path,'rb') as f:
                    st = os.fstat(f.fileno())
                    old, pos = offsets.get(name, (None,0))
                    if old is None:
                        emit(name, 'collector attached: '+' '.join(state))
                        pos = max(0,st.st_size-8192)
                    elif old != st.st_ino or pos > st.st_size:
                        pos = 0
                    f.seek(pos)
                    for raw in f:
                        try:
                            msg = json.loads(raw)['log']
                        except (ValueError, KeyError):
                            continue
                        if name != "fluent-bit" or "[error]" in msg or "[ warn]" in msg:
                            emit(name,msg)
                    offsets[name] = st.st_ino, f.tell()
            except FileNotFoundError:
                continue
    for name in ('api-1','api-2','api-3'):
        if services.get(name) not in (['running','healthy'], ['running','starting']):
            emit('health',name+' DOWN')
    now = int(time.time())
    journal = subprocess.run(['journalctl','--since=@'+str(last),'--until=@'+str(now),'-o','cat','--no-pager','-g','MICROSEG-DROP|sshd|UFW BLOCK|Failed publickey|Accepted publickey|Out of memory|oom-kill','--quiet'], stdout=subprocess.PIPE, text=True, timeout=10)
    for line in journal.stdout.splitlines():
        emit('linux',line)
    last = now
    time.sleep(5)
