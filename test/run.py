#!/usr/bin/env python3
"""Kör BANDOHQ:s testsviter utan att något behöver installeras globalt.

    python3 test/run.py            # allt: databasen, edge-funktionerna, förhandsläget och molnet
    python3 test/run.py test       # bara test/test.html (förhandsläget)
    python3 test/run.py cloud      # bara test/cloud.html (startar emulatorn själv)
    python3 test/run.py db         # bara node-sviterna i db/test
    python3 test/run.py fd [mapp]   # Bando Foundation: UI-testet mot emulatorn (+ skärmdumpar i mappen)
    python3 test/run.py perf       # bildrutorna under rörelserna (test/perf.html) — relativa siffror
    python3 test/run.py shot 'as=AZ&tab=team' bild.png [390] [1000] [3]   # skärmdump via test/shot.html (bredd, höjd, skala)
    # App Store 6,9": shot '…' bild.png 440 956 3 → 1320×2868

Webbläsartesterna körs i en egen headless Chrome (egen profil, hård tidsgräns). Sidan
skickar sitt resultat till /__result när den är klar, så ingen virtuell tid behövs —
den fryser klockan och appen räknar med riktiga timers.
"""
import http.server, os, shutil, signal, socket, subprocess, sys, tempfile, threading, time, urllib.parse, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CHROME = os.environ.get('CHROME', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
RESULT = {}


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=ROOT, **k)

    def do_POST(self):
        if self.path != '/__result':
            self.send_error(404); return
        n = int(self.headers.get('Content-Length') or 0)
        RESULT['text'] = self.rfile.read(n).decode('utf-8', 'replace')
        self.send_response(204); self.end_headers()

    def end_headers(self):
        self.send_header('Cache-Control', 'no-store')
        super().end_headers()

    def log_message(self, *a):
        pass


def free_port():
    s = socket.socket(); s.bind(('127.0.0.1', 0)); p = s.getsockname()[1]; s.close(); return p


def serve():
    port = free_port()
    srv = http.server.ThreadingHTTPServer(('127.0.0.1', port), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, port


def chrome(args, timeout):
    prof = tempfile.mkdtemp(prefix='bandohq-chrome-')
    cmd = [CHROME, '--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check',
           '--disable-extensions', '--user-data-dir=' + prof] + args
    p = subprocess.Popen(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    return p, prof


def stop(p, prof):
    try: os.killpg(p.pid, signal.SIGKILL)
    except Exception: pass
    p.wait()
    shutil.rmtree(prof, ignore_errors=True)


def page(name, timeout=900):
    srv, port = serve()
    RESULT.clear()
    p, prof = chrome(['--window-size=1440,1000', f'http://127.0.0.1:{port}/test/{name}'], timeout)
    t0 = time.time()
    try:
        while 'text' not in RESULT and time.time() - t0 < timeout and p.poll() is None:
            time.sleep(0.5)
    finally:
        stop(p, prof); srv.shutdown()
    text = RESULT.get('text')
    if text is None:
        print(f'✗ {name}: inget resultat inom {timeout} s'); return False
    fails = [l for l in text.splitlines() if l.startswith('FAIL') or 'KRASCH' in l]
    summary = [l for l in text.splitlines() if ' PASS · ' in l]
    for l in fails: print('  ' + l)
    if not summary:   # kraschade — visa var
        print('  … sista raderna före kraschen:'); [print('    ' + l) for l in text.splitlines()[-12:]]
    print(f'{"✓" if not fails and summary else "✗"} {name}: {summary[-1] if summary else "ingen summering"}')
    return not fails and bool(summary)


# db.test.mjs är skriven mot kalendern runt 2026-11-26 — den körs med testklockan (samma klockslag, det datumet).
CLOCK = {'db.test.mjs': '2026-11-26'}
def node(script):
    cmd, env = ['node', script], dict(os.environ)
    if script in CLOCK:
        cmd = ['node', '--import', './testklocka.mjs', script]; env['TEST_DATE'] = CLOCK[script]
    r = subprocess.run(cmd, cwd=os.path.join(ROOT, 'db', 'test'), capture_output=True, text=True, env=env)
    out = r.stdout + r.stderr
    for l in out.splitlines():
        if l.startswith('FAIL') or 'Error' in l: print('  ' + l)
    summary = [l for l in out.splitlines() if ' PASS · ' in l]
    good = r.returncode == 0 and summary and ' 0 FAIL' in summary[-1]
    print(f'{"✓" if good else "✗"} db/test/{script}: {summary[-1] if summary else "kraschade"}')
    return bool(good)


def emulator():
    """Startar en färsk emulator på :8738 — molntestet räknar med en tom databas."""
    try: urllib.request.urlopen('http://127.0.0.1:8738/__outbox', timeout=1); print('✗ något kör redan på :8738 — stoppa det först'); return None
    except Exception: pass
    p = subprocess.Popen(['node', 'emulator.mjs'], cwd=os.path.join(ROOT, 'db', 'test'),
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    for _ in range(120):
        time.sleep(0.5)
        try: urllib.request.urlopen('http://127.0.0.1:8738/__outbox', timeout=1); return p
        except Exception: pass
    os.killpg(p.pid, signal.SIGKILL); print('✗ emulatorn startade inte'); return None


def cloud():
    em = emulator()
    if not em: return False
    try: return page('cloud.html')
    finally:
        os.killpg(em.pid, signal.SIGKILL); em.wait()


def fd(shots_dir=None):
    """Bando Foundation: UI-testet mot en färsk emulator, och sedan (valfritt) skärmdumparna av
    Mitt HQ, en avdelning, en överlämning och adminöversikten i 390 och 1440 px."""
    em = emulator()
    if not em: return False
    try:
        good = page('foundation.html')
        if good and shots_dir:
            os.makedirs(shots_dir, exist_ok=True)
            views = [('mitt-hq', 'samuel@b.se', 'hq', ''), ('avdelning-B', 'samuel@b.se', 'dept-B', ''),
                     ('overlamning', 'joseph@b.se', 'handovers', "go('handover-'+F.handovers.find(h=>/Tensta/.test(h.subject)).id)"),
                     ('admin', 'az@b.se', 'admin', ''), ('admin-lankar', 'az@b.se', 'admin', "aTab='people';LINKS=null;paint()"),
                     ('ungdomar', 'samuel@b.se', 'youth', ''), ('ungdom', 'samuel@b.se', 'youth', "go('youth-'+F.applicants.find(a=>/Lisa/.test(a.name)).id)"),
                     ('aktivitet', 'amir@b.se', 'activities', "go('activity-'+F.activities[0].id)"),
                     ('samtycke', 'samuel@b.se', 'hq', ''),
                     ('redaktion', 'amir@b.se', 'productions', "go('production-'+F.productions[0].id)"),
                     ('finansiering', 'az@b.se', 'funding', ''),
                     ('undersokning', 'az@b.se', 'surveys', "go('survey-'+F.surveys.find(s=>s.kind==='societal').id)"),
                     ('admin-ai', 'az@b.se', 'admin', "aTab='ai';AI={};paint()")]
            for name, who, h, js in views:
                for w, hh in (('390', '844'), ('1440', '900')):
                    q = urllib.parse.urlencode({'as': who, 'hash': h, 'js': js, **({'consent': '1'} if name == 'samtycke' else {})})
                    shot(q, os.path.join(shots_dir, f'fd-{name}-{w}.png'), w, hh, '1', page_='fdshot.html')
        return good
    finally:
        os.killpg(em.pid, signal.SIGKILL); em.wait()


def shot(params, out, width='390', height='1000', scale='1', page_='shot.html'):
    srv, port = serve()
    target = os.path.abspath(out)
    before = os.path.getmtime(target) if os.path.exists(target) else 0
    url = f'http://127.0.0.1:{port}/test/{page_}?{params}&w={width}&h={height}'
    p, prof = chrome(['--hide-scrollbars', '--force-prefers-reduced-motion', f'--window-size={max(int(width), 500)},{height}',
                      f'--force-device-scale-factor={scale}',
                      '--virtual-time-budget=6000', '--screenshot=' + target, url], 60)
    t0 = time.time()
    try:
        while time.time() - t0 < 60:
            if os.path.exists(target) and os.path.getmtime(target) > before: time.sleep(0.5); break
            time.sleep(0.3)
    finally:
        stop(p, prof); srv.shutdown()
    if not (os.path.exists(target) and os.path.getmtime(target) > before): print('✗ ingen bild'); return
    w, h = int(width) * int(scale), int(height) * int(scale)
    # fönstret är minst 500 px brett (headless) och ramen centrerad — skär ut telefonens yta ur mitten
    subprocess.run(['sips', '-c', str(h), str(w), target], capture_output=True)
    print(target)


if __name__ == '__main__':
    what = sys.argv[1] if len(sys.argv) > 1 else 'all'
    if what == 'shot':
        shot(sys.argv[2], sys.argv[3], *sys.argv[4:7]); sys.exit(0)
    ok = True
    if what in ('all', 'db'):
        ok &= node('db.test.mjs'); ok &= node('notify.test.mjs'); ok &= node('foundation.test.mjs'); ok &= node('foundation2.test.mjs'); ok &= node('foundation3.test.mjs'); ok &= node('foundation4.test.mjs')
    if what in ('all', 'test'): ok &= page('test.html')
    if what in ('all', 'cloud'): ok &= cloud()
    if what in ('all', 'fd'): ok &= fd(sys.argv[2] if what == 'fd' and len(sys.argv) > 2 else None)
    if what == 'perf': ok &= page('perf.html', timeout=120)
    print('✓ ALLT GRÖNT' if ok else '✗ NÅGOT ÄR RÖTT')
    sys.exit(0 if ok else 1)
