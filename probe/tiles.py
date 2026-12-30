# tiles.py <corpus> <pins> <folder>: download the pinned elevation tiles that a corpus touches, as raw HGT
import sys,json,math,hashlib,gzip,os,urllib.request
from concurrent.futures import ThreadPoolExecutor
def decode(s):
    out=[];i=0;lat=lon=0
    while i<len(s):
        v=[]
        for _ in range(2):
            x=shift=0
            while True:
                b=ord(s[i])-63;i+=1;x|=(b&31)<<shift;shift+=5
                if b<32: break
            v.append(~(x>>1) if x&1 else x>>1)
        lat+=v[0];lon+=v[1];out.append((lat/1e6,lon/1e6))
    return out
want=set();points=0
for line in open(sys.argv[1]):
    body=json.loads(line.split('\t')[1])
    p=decode(body['encoded_polyline']) if 'encoded_polyline' in body else [(q['lat'],q['lon']) for q in body['shape']]
    points+=len(p)
    for a,b in p:
        a,b=math.floor(a),math.floor(b)
        want.add(f"{'N' if a>=0 else 'S'}{abs(a):02d}{'E' if b>=0 else 'W'}{abs(b):03d}")
pins={}
for line in open(sys.argv[2]):
    f=line.split()
    if len(f)>=2: 
        name=[x for x in f if 'hgt' in x][0].split('/')[-1]; pins[name.split('.')[0]]=[x for x in f if len(x)==64][0]
have=sorted(want&set(pins))
print(f'{points} points, {len(want)} tiles, {len(have)} of them pinned',flush=True)
def get(t):
    url=f'https://elevation-tiles-prod.s3.amazonaws.com/skadi/{t[:3]}/{t}.hgt.gz'
    for n in range(4):
        try: data=urllib.request.urlopen(url,timeout=60).read(); break
        except Exception:
            if n==3: raise
    assert hashlib.sha256(data).hexdigest()==pins[t],t
    os.makedirs(f'{sys.argv[3]}/{t[:3]}',exist_ok=True)
    open(f'{sys.argv[3]}/{t[:3]}/{t}.hgt','wb').write(gzip.decompress(data))
with ThreadPoolExecutor(8) as pool: list(pool.map(get,have))
