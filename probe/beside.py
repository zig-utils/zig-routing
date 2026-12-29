import http.client, json
def ask(port, path, body):
    c = http.client.HTTPConnection('127.0.0.1', port, timeout=60); c.request('POST', path, body, {'Content-Type': 'application/json'})
    r = c.getresponse(); return r.status, r.read()
n = same = 0; codes = []
for line in open('oracle/corpora/refused.txt'):
    if line.startswith('#'): title = line.strip(); continue
    path, body = line.rstrip('\n').split('\t'); n += 1
    ours, theirs = ask(8003, path, body), ask(8002, path, body)
    try: codes.append(json.loads(theirs[1]).get('error_code', 0))
    except Exception: codes.append(-1)
    if ours == theirs: same += 1; continue
    print('DIFF', title, path, body[:150]); print('   ours  ', ours[0], ours[1][:260]); print('   theirs', theirs[0], theirs[1][:260])
print('SAME', same, 'of', n)
for i in range(0, len(codes), 40): print('CODES', *codes[i:i+40])
