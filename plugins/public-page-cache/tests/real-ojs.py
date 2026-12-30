"""Who can be given whose page, asked of a real OJS over HTTP.

Run by real-ojs.sh, which starts OJS with the sample issues in it. Every reply
goes through say(), so the rules that must always hold (a marked reply has no
cookie, no form token and no name in it) are checked on every request made,
not only where a check is written.
"""
import html
import http.client
import os
import re

import subprocess
import sys
import tempfile
import time
import urllib.parse

BASE = urllib.parse.urlsplit(sys.argv[1])
SITE = 'https://journal.test'
MARK = 'cloudflare-cdn-cache-control'
PASSWORD = os.environ['READER_PASSWORD']
failures = 0
checks = 0
picked = 0        # requests OJS picked for background work
broken = []       # marked replies that hold something personal
saved = {}        # what Cloudflare would be holding: address -> reply
seen_secrets = set()


def check(name, ok, detail=''):
    global failures, checks
    checks += 1
    failures += not ok
    print(f'  ok   {name}' if ok else f'  FAIL {name}  {str(detail)[:400]}')
    return ok


def sql(query):
    p = subprocess.run(['bash', '-c', 'sql'], input=query, text=True, capture_output=True)
    if p.returncode:
        sys.exit(f'SQL failed: {p.stderr}')
    return [line.split('\t') for line in p.stdout.splitlines()]


class Reply:
    def __init__(self, status, headers, body):
        self.status, self.body = status, body
        self.text = body.decode('utf-8', 'replace')
        self.cookies = [v for k, v in headers if k.lower() == 'set-cookie']
        self.h = {k.lower(): v for k, v in headers}
        self.marked = MARK in self.h
        # OJS is doing background work after this reply (flushOutputBuffer).
        self.background = self.h.get('content-encoding') == 'none'
        m = re.search(r'name="csrf-token" content="([^"]+)"', self.text)
        self.token = m[1] if m else None

    def about(self):
        return f'{self.status} marked={self.marked} cookies={len(self.cookies)} token={bool(self.token)} location={self.h.get("location")} type={self.h.get("content-type")} {len(self.body)} bytes {self.complaint()}'

    def complaint(self):
        found = re.findall(r'<(?:div|ul|span)[^>]*class="[^"]*error[^"]*"[^>]*>(.*?)</(?:div|ul|span)>', self.text, re.S)
        return ' '.join(re.sub(r'<[^>]+>|\s+', ' ', ' '.join(found)).split())


def say(path, headers=None, method='GET', form=None):
    """Ask. A signed-out request OJS picks for background work is rightly not
    marked, which is background()'s subject; everywhere else, ask again."""
    global picked
    for _ in range(20):
        r = ask(path, headers, method, form)
        if not r.background or form is not None or 'Cookie' in (headers or {}):
            break
        picked += 1
        time.sleep(0.5)
    return r


def ask(path, headers, method, form):
    headers = {'Host': 'journal.test', 'X-Forwarded-Proto': 'https', 'User-Agent': 'Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0', **(headers or {})}
    body = None
    if form is not None:
        method, body = 'POST', urllib.parse.urlencode(form)
        headers['Content-Type'] = 'application/x-www-form-urlencoded'
    c = http.client.HTTPConnection(BASE.hostname, BASE.port, timeout=120)
    c.request(method, path, body, headers)
    r = c.getresponse()
    try:
        reply = Reply(r.status, r.getheaders(), r.read())
    except http.client.IncompleteRead as e:
        reply = Reply(r.status, r.getheaders(), e.partial)
        broken.append(f'{method} {path} cut short: {reply.about()}')
    c.close()
    for cookie in reply.cookies:
        value = urllib.parse.unquote(cookie.split(';')[0].split('=', 1)[1])
        if len(value) > 15:
            seen_secrets.add(value)
    if reply.token:
        seen_secrets.add(reply.token)
    if reply.marked and (reply.background or 'content-length' in reply.h and method != 'HEAD' and reply.status == 200 and int(reply.h['content-length']) != len(reply.body)):
        broken.append(f'{method} {path} marked with a length or encoding OJS set: {reply.about()}')
    if reply.marked and (reply.cookies or 'csrf' in reply.text.lower() or 'Cookie' in headers
                         or reply.status not in (200, 302) or '%PDF' in reply.text[:20]):
        broken.append(f'{method} {path} {reply.about()}')
    return reply


def through_cloudflare(path):
    """A visitor with no cookie, as Cloudflare would treat them."""
    if path not in saved:
        r = say(path)
        if not r.marked:
            return r
        saved[path] = r
    return saved[path]


class Browser:
    """A visitor who keeps cookies. No cookie yet: they get saved pages."""
    def __init__(self):
        self.jar = {}

    def go(self, path, form=None, **kw):
        if path.startswith(SITE):
            path = path[len(SITE):]
        if not self.jar and form is None:
            r = through_cloudflare(path)
        else:
            headers = {'Cookie': '; '.join(f'{k}={v}' for k, v in self.jar.items())} if self.jar else {}
            r = say(path, headers, form=form, **kw)
        for cookie in r.cookies:
            pair, *attrs = cookie.split(';')
            k, v = pair.split('=', 1)
            gone = any(re.search(r'max-age=0$', a.strip(), re.I) for a in attrs) or v in ('', 'deleted')
            self.jar.pop(k, None) if gone else self.jar.__setitem__(k, v)
        return r

    def follow(self, r, hops=5):
        while r.status in (301, 302, 303) and hops:
            r, hops = self.go(r.h['location']), hops - 1
        return r

    def sign_in(self, username, start='/ea/login', remember=False):
        page = self.go(start)
        form = {'csrfToken': page.token or '', 'username': username, 'password': PASSWORD,
                'source': hidden(page, 'source')}
        if remember:
            form['remember'] = '1'
        return page, self.go('/ea/login/signIn', form)


def hidden(page, name):
    m = re.search(rf'<input[^>]*name="{name}"[^>]*value="([^"]*)"', page.text)
    return html.unescape(m[1]) if m else ''


def signed_in(r, username):
    return username in r.text and '/login/signOut' in r.text


# --- what there is to read ---------------------------------------------------
# (article, publication, its issue, PDF galley, open access?)
rows = sql("""SELECT p.submission_id, p.publication_id, p.issue_id, g.galley_id, p.access_status
  FROM publications p JOIN publication_galleys g ON g.publication_id = p.publication_id AND g.label = 'PDF'
  WHERE p.status = 3 ORDER BY p.submission_id""")
if not rows:  # the galley's label is a setting in some releases
    rows = sql("""SELECT p.submission_id, p.publication_id, p.issue_id, MIN(g.galley_id), p.access_status
      FROM publications p JOIN publication_galleys g ON g.publication_id = p.publication_id
      WHERE p.status = 3 GROUP BY 1, 2, 3, 5 ORDER BY 1""")
closed = next(r for r in rows if r[4] == '0')
opened = next(r for r in rows if r[4] == '1')
art, pub, issue, pdf = closed[:4]
o_art, _, _, o_pdf = opened[:4]
title = {a: sql(f"SELECT setting_value FROM publication_settings WHERE publication_id={p} AND setting_name='title'")[0][0]
         for a, p in ((art, pub), (o_art, opened[1]))}
print(f'Padlocked article {art} (issue {issue}, PDF {pdf}); open article {o_art} (PDF {o_pdf})')

ARTICLE, OPEN, ISSUE = f'/ea/article/view/{art}', f'/ea/article/view/{o_art}', f'/ea/issue/view/{issue}'
PDF, OPEN_PDF = f'{ARTICLE}/{pdf}', f'{OPEN}/{o_pdf}'
CITE = '/ea/citationstylelanguage/{}?submissionId=' + f'{art}&publicationId={pub}&issueId={issue}'
PAGES = {'home': '/ea/index', 'archive': '/ea/issue/archive', 'issue': ISSUE,
         'article': ARTICLE, 'open-access article': OPEN}
CITATIONS = {'citation (APA)': CITE.format('get/apa') + '&return=json',
             'citation (RIS)': CITE.format('download/ris'),
             'citation (BibTeX)': CITE.format('download/bibtex')}
SHARED = {**PAGES, **CITATIONS}



def curl(path):
    """One signed-out request by curl, which reports a page cut short: (exit code, Reply)."""
    with tempfile.TemporaryDirectory() as d:
        p = subprocess.run(['curl', '-sS', '--max-time', '60', '-H', 'Host: journal.test', '-H', 'X-Forwarded-Proto: https', '-D', f'{d}/h', '-o', f'{d}/b',
                            f'http://{BASE.netloc}{path}'], capture_output=True, text=True)
        head = open(f'{d}/h', encoding='latin-1').read().splitlines()
        body = open(f'{d}/b', 'rb').read() if os.path.exists(f'{d}/b') else b''
    return p.returncode, Reply(int(head[0].split()[1]) if head else 0, [tuple(x.strip() for x in h.split(':', 1)) for h in head[1:] if ':' in h], body)


def as_long_as_it_says(r):
    return 'content-length' not in r.h or int(r.h['content-length']) == len(r.body)


def ojs_php(code):
    p = subprocess.run(['docker', 'exec', '-u', 'www-data', os.environ['OJS'], 'php', '-r', f"require '/var/www/html/tools/bootstrap.php'; {code}"], capture_output=True, text=True)
    if p.returncode:
        sys.exit(f'PHP in OJS failed: {p.stdout[-500:]} {p.stderr[-500:]}')


def background():
    print('OJS picks the request for background work after the reply')
    due = "Illuminate\\Support\\Facades\\Cache::forget('schedule::taskRunner::lastRunAt');"
    job = f'dispatch(new PKP\\jobs\\metadata\\MetadataChangedJob({art}));'
    for what, arm in {'scheduled tasks due': due, 'a job queued': job}.items():
        for name, path in {'article': ARTICLE, 'home': '/ea/index', 'citation (RIS)': CITATIONS['citation (RIS)'], 'padlocked link': PDF}.items():
            for _ in range(20):  # let earlier work finish, so that this request is the one picked
                if sql('SELECT COUNT(*) FROM jobs') == [['0']]:
                    break
                curl('/ea/login')
                time.sleep(1)
            ojs_php(arm)
            code, r = curl(path)
            check(f'{what}, {name}: whole ({r.h.get("content-length")} bytes declared, {len(r.body)} sent, curl exit {code})',
                  code == 0 and as_long_as_it_says(r), 'cut short')
            check(f'{what}, {name}: OJS did pick this request, and it is not marked', r.background and not r.marked, r.about())
            if name in ('article', 'home'):
                check(f'{what}, {name}: as OJS made it, cookie and token in place', r.cookies and r.token and r.text.rstrip().endswith('</html>'), r.about())
    again = say(ARTICLE)
    check('afterwards the article is marked again, and whole', again.marked and again.text.rstrip().endswith('</html>'), again.about())


def for_minutes(seconds):
    print(f'Page after page for {seconds} seconds, by curl')
    end, n, left_alone, wrong = time.time() + seconds, 0, 0, []
    paths = [*SHARED.values(), PDF]
    while time.time() < end:
        path = paths[n % len(paths)]
        n += 1
        code, r = curl(path)
        left_alone += r.background
        good = code == 0 and as_long_as_it_says(r) and r.status in (200, 302) and r.marked != r.background and not (r.marked and (r.cookies or r.token))
        if path in PAGES.values():
            good = good and r.text.rstrip().endswith('</html>')
        if not good:
            wrong.append(f'curl {code} {path} {r.about()}')
        time.sleep(0.4)
    check(f'{n} requests, every one whole with curl exit 0, marked unless OJS picked it', not wrong and n > 100, wrong[:3])
    check(f'OJS picked some of them ({left_alone}), so this did cover it', left_alone >= 2)


if sys.argv[2:] == ['background']:
    background()
    print(f'{failures} of {checks} FAILED')
    sys.exit(1 if failures else 0)

print('Signed out, no cookie: marked, and nothing of anybody\'s in it')
for name, path in SHARED.items():
    a, b = say(path), say(path)
    check(f'{name}: marked, no Set-Cookie, no form token', a.status == 200 and a.marked and not a.cookies and 'csrf' not in a.text.lower(), a.about())
    check(f'{name}: browsers still told no-store', 'no-store' in a.h.get('cache-control', ''), a.h.get('cache-control'))
    check(f'{name}: two visitors get the same bytes', a.body == b.body and len(a.body) > 50, (len(a.body), len(b.body)))
r = say(ARTICLE)
check('article: it is the article, whole', html.escape(title[art], False) in r.text and r.text.rstrip().endswith('</html>'))
check('issue: it lists the article', html.escape(title[art], False) in say(ISSUE).text)
check('open-access article: it is the article', html.escape(title[o_art], False) in say(OPEN).text)
r = say(ARTICLE, method='HEAD')
check('HEAD: marked, no cookie', r.status == 200 and r.marked and not r.cookies, r.about())

print('The padlocked link')
r = say(PDF)
where = urllib.parse.urlsplit(r.h.get('location', ''))
check('signed out: sent to sign in, marked, no cookie, no body', r.status == 302 and r.marked and not r.cookies and r.body == b'', r.about())
check('it brings them back to the same file', f'{where.scheme}://{where.netloc}{where.path}' == f'{SITE}/ea/login' and urllib.parse.parse_qs(where.query).get('source') == [PDF], r.h.get('location'))

print('Files are never marked')
r = say(OPEN_PDF)
check('open-access full-text link', r.status == 200 and not r.marked, r.about())
r = say(OPEN_PDF.replace('/view/', '/download/'))
check('open-access PDF: the file, unmarked', r.status == 200 and r.body[:4] == b'%PDF' and not r.marked, r.about())

print('Never marked: sign-in, registration and the rest')
for path in ['/ea/login', '/ea/login?source=' + urllib.parse.quote(PDF, ''), '/ea/user/register', '/ea/user/register?source=' + urllib.parse.quote(ARTICLE, ''),
             '/ea/login/lostPassword', '/ea/search', '/ea/search?query=being', '/ea/about', '/ea/about/contact', '/ea', '/', '/index.php/ea', '/index.php/ea/index',
             '/index.php/ea/login', '/index.php/ea/user/register', f'/index.php{ARTICLE}', f'{ARTICLE}?x=1', f'{ARTICLE}/version/{pub}', '/ea/article/view/999999', '/ea/oai?verb=Identify']:
    r = say(path)
    check(path, not r.marked and r.status < 500, r.about())
for path in ['/ea/login', '/ea/user/register']:
    r = say(path)
    check(f'{path}: still gives its form a token and a cookie', r.status == 200 and r.token and r.cookies and hidden(r, 'csrfToken') == r.token, r.about())

print('Anything that could say who is asking: left exactly as OJS made it')
for name, headers in {'an old session cookie': {'Cookie': 'OJSSID=0123456789abcdef'}, 'any other cookie': {'Cookie': 'x=1'}, 'an API key': {'Authorization': 'Bearer not-a-real-key'}}.items():
    for path in [ARTICLE, ISSUE, '/ea/index']:
        r = say(path, headers)
        check(f'{path} with {name}', r.status == 200 and not r.marked and r.cookies and r.token, r.about())
    r = say(PDF, headers)
    check(f'the padlocked link with {name}', r.status in (200, 302) and r.body[:4] != b'%PDF' and not r.marked and r.cookies, r.about())

print('Part of a page')
for name in ['Range', 'Request-Range']:
    for path in [ARTICLE, CITATIONS['citation (RIS)'], PDF]:
        r = say(path, {name: 'bytes=0-99'})
        check(f'{path[:40]} with {name}: not marked (OJS answered {r.status}, {len(r.body)} bytes)', not r.marked, r.about())

print('A forged address')
r = say(ARTICLE, {'Host': 'evil.example'})
check('unknown host: not marked', not r.marked, r.about())
r = say(ARTICLE, {'X-Forwarded-Host': 'evil.example'})
check('forwarded host: nothing marked names it', not (r.marked and 'evil.example' in r.text), r.about())
r = say(ARTICLE, {'Host': 'localhost'})
check("the box's own name for it: nothing marked names it", not (r.marked and '//localhost' in r.text), r.about())

print('A subscriber who first saw saved pages')
ann = Browser()
r = ann.go(ARTICLE)
check('starts on a saved page, with no cookie', r is saved.get(ARTICLE) and not ann.jar)
r = ann.go(PDF)
check('presses the padlocked link: the saved redirect', r is saved.get(PDF) and not ann.jar)
form, r = ann.sign_in('qausersub', r.h['location'])
check('the sign-in page has a working form', form.status == 200 and form.token and hidden(form, 'source') == PDF, form.about())
check('signs in, and is sent back to the file', r.status == 302 and r.h['location'].endswith(PDF), r.about())
r = ann.follow(r)
check('gets the full text, unmarked', r.status == 200 and not r.marked, r.about())
r = ann.go(PDF.replace('/view/', '/download/'))
check('gets the PDF itself, unmarked', r.status == 200 and r.body[:4] == b'%PDF' and not r.marked, r.about())
for name, path in PAGES.items():
    r = ann.go(path)
    check(f'{name}: her own page, unmarked, with her token', r.status == 200 and signed_in(r, 'qausersub') and not r.marked and r.token, r.about())
r = say(ARTICLE)
check('the next signed-out visitor gets the same page as before her visit', r.body == saved[ARTICLE].body and r.marked)

print('Signed in by "remember me" alone')
bob = Browser()
_, r = bob.sign_in('qausernosub', remember=True)
check('signs in', r.status == 302 and len(bob.jar) == 2, (r.about(), list(bob.jar)))
bob.jar.pop('OJSSID', None)
r = bob.go(ARTICLE)
check('his own page, unmarked, with no session cookie sent', signed_in(r, 'qausernosub') and not r.marked, r.about())
bob.jar.pop('OJSSID', None)
r = bob.go(PDF)
check('no subscription: refused the file, unmarked', r.status in (200, 302) and not r.marked and r.body[:4] != b'%PDF', r.about())
r = bob.follow(bob.go('/ea/login/signOut'))
r = bob.go(ARTICLE)
check('signed out again: OJS answers him, signed-out page, unmarked', not signed_in(r, 'qausernosub') and not r.marked and bob.jar, r.about())

print('A new reader who first saw saved pages')
cat = Browser()
cat.go('/ea/index'), cat.go(ARTICLE)
check('starts with no cookie', not cat.jar)
page = cat.go('/ea/user/register')
form = {'csrfToken': page.token or '', 'givenName': 'Catnewreader', 'familyName': 'Test', 'affiliation': 'None', 'country': 'GB', 'email': 'cat@test.invalid',
        'username': 'catreader', 'password': PASSWORD, 'password2': PASSWORD, 'privacyConsent': '1', 'source': ''}
r = cat.go('/ea/user/register', form)
check('registers', sql("SELECT COUNT(*) FROM users WHERE username='catreader'") == [['1']], r.about())
r = cat.go(ARTICLE)
check('is signed in, on her own page, unmarked', signed_in(r, 'catreader') and not r.marked, r.about())

print('Readers let in by their institution\'s address')
sql(f"""INSERT INTO institutions (context_id) SELECT journal_id FROM journals LIMIT 1;
INSERT INTO subscriptions (journal_id, user_id, type_id, date_start, date_end, status) SELECT j.journal_id, 1, t.type_id, '2025-01-01', '2099-12-31', 1 FROM journals j, subscription_types t LIMIT 1;
INSERT INTO institutional_subscriptions (subscription_id, institution_id, mailing_address, domain) SELECT MAX(s.subscription_id), MAX(i.institution_id), '', '' FROM subscriptions s, institutions i;""")
for name, path in {**SHARED, 'padlocked link': PDF}.items():
    r = say(path)
    check(f'one exists: {name} is not marked', not r.marked and r.status in (200, 302), r.about())
sql("""DELETE FROM institutional_subscriptions; DELETE FROM subscriptions WHERE user_id = 1; DELETE FROM institutions;""")
check('gone again: marked as before', say(ARTICLE).marked)

background()
for_minutes(210)

print('Over everything asked above')
check(f'no reply was cut short, and no marked one had a cookie, a token, a file or a request cookie ({picked} asked again)', not broken, broken)
for name, path in {**SHARED, 'padlocked link': PDF}.items():
    through_cloudflare(path)
check(f'{len(saved)} saved replies hold none of the {len(seen_secrets)} session ids and tokens seen, and no reader\'s name',
      len(saved) >= len(SHARED) + 1 and len(seen_secrets) > 20
      and not [p for p, r in saved.items() for s in [*seen_secrets, 'qausersub', 'qausernosub', 'catreader', 'Catnewreader'] if s in r.text or s in str(r.h)])

print('With the plugin off (so the checks above can fail)')
sql("UPDATE plugin_settings SET setting_value='0' WHERE plugin_name='publicpagecacheplugin' AND setting_name='enabled'")
subprocess.run(['docker', 'exec', '-u', 'www-data', os.environ['OJS'], 'php', '-r',
                "require '/var/www/html/tools/bootstrap.php'; Illuminate\\Support\\Facades\\Cache::flush();"], capture_output=True)
r = say(ARTICLE)
check('OJS alone: a cookie and a token on every page, unmarked', r.status == 200 and not r.marked and r.cookies and r.token, r.about())
r = say(PDF)
check('OJS alone: a cookie on the redirect, unmarked', r.status == 302 and not r.marked and r.cookies, r.about())

print(f'\n{failures} of {checks} FAILED' if failures else f'\nAll {checks} passed')
sys.exit(1 if failures else 0)
