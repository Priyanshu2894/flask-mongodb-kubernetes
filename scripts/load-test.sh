#!/bin/sh
# Run from the Mac with Docker Desktop, kubectl, Python 3 and the Minikube profile.
set -eu
exec python3 -IBu - <<'PY'
import datetime, json, signal, subprocess, time
from time import monotonic

def stamp(*args):
    print(datetime.datetime.now(datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'), *args)

def run(*args, data=None):
    return subprocess.check_output(args, text=True, input=data, timeout=8).strip()

def kube(*args, data=None):
    return run('kubectl', '--context=minikube', '-n', 'default', '--request-timeout=5s',
               *args, data=data)

def get(*args):
    return json.loads(kube('get', *args, '-o', 'json'))

def require(ok, why):
    if not ok:
        raise RuntimeError(why)

# Only GET / on the local Service. Each worker opens a fresh connection per GET.
# The short lease stops requests even if the host loses contact with the cluster.
client = """
import datetime, http.client, os, threading, time
from time import monotonic
stop = threading.Event()
lock = threading.Lock()
ok = failed = streak = 0
workers = []
rate = 0
def report(label):
    with lock:
        print(datetime.datetime.now(datetime.timezone.utc).strftime('%H:%M:%SZ'),
              label, 'workers',len(workers),'cap_rps',rate*len(workers),
              'HTTP200',ok,'failed',failed,flush=True)

def worker():
    global ok, failed, streak
    while not stop.is_set():
        tick = monotonic()
        conn = http.client.HTTPConnection('flask-service',5000,timeout=2)
        try:
            conn.request('GET','/')
            response = conn.getresponse()
            good = response.status == 200 and response.read().startswith(b'Welcome to the Flask app!')
        except Exception:
            good = False
        finally:
            conn.close()
        with lock:
            ok += int(good)
            failed += int(not good)
            streak = 0 if good else streak+1
            if streak >= 3 or failed >= 5:
                stop.set()
        stop.wait(max(0,1/rate-(monotonic()-tick)))

start = monotonic()
while not os.path.exists('/tmp/lease'):
    if monotonic()-start > 40: raise SystemExit(1)
    time.sleep(.2)
for rate, seconds in [(40,35),(50,35),(60,40),(70,45),(80,65)]:
    if stop.is_set(): break
    thread = threading.Thread(target=worker)
    workers.append(thread)
    thread.start()
    report('stage')
    end = monotonic()+seconds
    while not stop.wait(.25):
        if os.path.exists('/tmp/stop') or time.time()-os.stat('/tmp/lease').st_mtime > 15:
            stop.set()
            break
        if monotonic() >= end: break
        if monotonic() - start >= 5:
            report('sample')
            start = monotonic()
stop.set()
for t in workers: t.join()
report('final')
"""
pod = {
    'apiVersion':'v1','kind':'Pod','metadata':{'generateName':'flask-load-'},
    'spec':{'restartPolicy':'Never','activeDeadlineSeconds':300,
            'terminationGracePeriodSeconds':1,'automountServiceAccountToken':False,
            'enableServiceLinks':False,
            'containers':[{'name':'client','image':'flask-mongodb-app:1.0',
                'imagePullPolicy':'Never','command':['python','-IBu','-c',client],
                'resources':{'requests':{'cpu':'50m','memory':'32Mi'},
                             'limits':{'cpu':'250m','memory':'64Mi'}}}]}}
require(run('kubectl','config','current-context')=='minikube','wrong context')
limits = run('docker','inspect','-f','{{.HostConfig.NanoCpus}} {{.HostConfig.Memory}}','minikube')
require(limits=='3000000000 2952790016','reassess Docker capacity')
require(get('svc/flask-service')['spec']['selector']=={'app':'flask'},'unexpected Service')
require(not any(p['metadata']['name'].startswith('flask-load-') for p in get('pods')['items']),
        'existing generator')
previous = None
def sample():
    global previous
    node = get('node/minikube')
    conditions = {c['type']:c['status'] for c in node['status']['conditions']}
    require(conditions['Ready']=='True' and all(conditions[k]=='False' for k in
            ['MemoryPressure','PIDPressure','DiskPressure']), 'node unhealthy')
    stats = run('docker','exec','minikube','sh','-c',
        'cd /sys/fs/cgroup && cat memory.current memory.events cpu.stat memory.stat; grep MemAvailable /proc/meminfo').splitlines()
    fields = {s.split()[0]:int(s.split()[1]) for s in stats[1:]}
    now = monotonic()
    used = (int(stats[0])-fields['inactive_file'])//1048576
    cpu = 0 if previous is None else round((fields['usage_usec']-previous[1])/(now-previous[0])/1000)
    previous = now,fields['usage_usec']
    require(not fields['oom'] and not fields['oom_kill'] and used < 2250 and cpu < 2550
            and fields['MemAvailable:'] > 524288, f'capacity guard {cpu}m {used}Mi')
    pods = get('pods','-l','app in (flask,mongodb)')['items']
    ready = {'flask':0,'mongodb':0}
    for p in pods:
        if p['metadata'].get('deletionTimestamp'): continue
        for c in p['status'].get('containerStatuses',[]):
            require(not c['restartCount'] and 'terminated' not in c['state'], 'container instability')
            ready[p['metadata']['labels']['app']] += int(c['ready'])
    require(ready['flask']>=2 and ready['mongodb']==1,'lost workload readiness')
    h = get('hpa/flask-hpa')
    spec, status = h['spec'], h['status']
    require((spec['minReplicas'],spec['maxReplicas'],spec['scaleTargetRef']['name'],
             spec['metrics'][0]['resource']['target']['averageUtilization'])==(2,5,'flask-app',70),
            'unexpected HPA')
    pct = status['currentMetrics'][0]['resource']['current']['averageUtilization']
    current,desired=status['currentReplicas'],status['desiredReplicas']
    top = kube('top','nodes','--no-headers').split()
    flask = [line.split()[1] for line in kube('top','pods','-l','app=flask','--no-headers').splitlines()]
    stamp('HPA%',pct,'current/desired/ready',current,desired,ready['flask'],
          'Flask',flask,'node',top[1],top[3],'Docker',cpu or '-',used)
    return current,desired,ready['flask']

def interrupt(*_):
    raise KeyboardInterrupt
signal.signal(signal.SIGTERM, interrupt)
signal.signal(signal.SIGHUP, interrupt)
require(sample()==(2,2,2),'expected idle baseline')
name = None
scaled = False
try:
    name = kube('create','-f','-','-o','name',data=json.dumps(pod))
    stamp(name)
    deadline = monotonic()+30
    while not get(name)['status'].get('containerStatuses',[{}])[0].get('ready'):
        require(monotonic()<deadline,'generator startup timeout')
        time.sleep(1)
    start = monotonic()
    stamp('traffic start')
    kube('exec',name,'--','touch','/tmp/lease')
    while monotonic()-start < 225:
        time.sleep(4)
        current,desired,ready = sample()
        line = kube('logs',name,'--tail=1')
        print(line)
        if 'final' in line: break
        require('failed 0' in line,'HTTP error')
        if ready>2:
            scaled = True
            stamp('scale-out observed after',round(monotonic()-start,1),'s')
            break
        kube('exec',name,'--','touch','/tmp/lease')
finally:
    if name:
        try:
            if get(name)['status']['phase']=='Running':
                kube('exec',name,'--','touch','/tmp/stop')
            stopped = monotonic()
            stamp('traffic stop')
            for _ in range(6):
                line = kube('logs',name,'--tail=1')
                if 'final' in line: break
                time.sleep(.5)
            print(line)
        finally:
            print(kube('delete',name,'--wait=false','--ignore-not-found'))
        require('final' in line and line.endswith('failed 0'),'review client exit')
# Continue past the metrics collection lag even if scaling was not yet observed.
while monotonic()-stopped < 480:
    state=sample()
    elapsed=monotonic()-stopped
    scaled |= state[2]>2
    if state==(2,2,2) and (scaled or elapsed>=90):
        stamp('two replicas after',round(elapsed,1),'s; scale-out observed:',scaled)
        break
    time.sleep(min(15,max(0,480-elapsed)))
else:
    stamp('eight-minute recovery window elapsed')
PY
