#!/usr/bin/env python3
"""Build the bookledger.in marketing site into public/landing/.

Cloudflare Pages (project bookledger-landing) serves public/landing/ as plain
static files with NO build step, so the generated HTML is committed. Edit the
page bodies in landing-src/site/pages/ and the shared shell below, then run:

    python3 landing-src/site/build.py

Styles live in public/landing/site/*.css (edited directly, no build):
  base.css   dark tokens + every component, phone rules at the end
  light.css  the white theme; the DEFAULT. site.js switches it off for dark
  light-sections.css  white-theme section overrides (after pages.css), switched with light.css
  pages.css  section styles for every page
  dark.css   the few fixes only the dark theme needs (off unless dark)
  resp.css   tablet / phone layout for the page sections
"""
import html, json
import os
import re

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.normpath(os.path.join(HERE, '..', '..', 'public', 'landing'))
SITE = 'https://bookledger.in'
APP = 'https://app.bookledger.in'
WA = 'https://wa.me/919778707474'
WA_TEXT = '+91 97787 07474'
MAIL = 'hello@bookledger.in'

# out file, partial, canonical path, nav key, title, description
PAGES = [
    ('404.html', '404', '/404', '',
     'Page not found | bookledger',
     'This page does not exist on bookledger.in.'),
    ('index.html', 'index', '/', 'home',
     'bookledger: GST billing, stock and accounts for Indian shops',
     'GST billing, stock, dues and accounts for kirana, wholesale and small retail shops. Android app free on every plan, desktop apps for Windows and Mac, 60-day trial with no card.'),
    ('features.html', 'features', '/features', 'features',
     'Features: GST billing, counter, stock, van sales and books | bookledger',
     'What bookledger does today: GST invoices, a keyboard-first counter, stock with batches and expiry, van sales, dues and reminders, payroll, 35 reports and exports for your CA.'),
    ('pricing.html', 'pricing', '/pricing', 'pricing',
     'Pricing: Free, Growth, Pro and Enterprise | bookledger',
     'bookledger plans priced per shop, per year: Free, Growth Rs 1,999, Pro Rs 2,999 and Enterprise Rs 7,999. Every new shop gets 60 days of Pro, no card needed.'),
    ('download.html', 'download', '/download', 'download',
     'Download bookledger for Android, Windows and Mac',
     'Download the bookledger Android app (free on every plan) and the desktop apps for Windows and macOS. The phone and desktop apps keep billing without internet.'),
    ('about.html', 'about', '/about', 'about',
     'About bookledger: software built for how Indian shops run',
     'Why bookledger exists: offline billing, GST that adds up and one set of books for the counter, the godown and the van.'),
    ('security.html', 'security', '/security', 'security',
     'Security: how bookledger keeps your books safe',
     'How bookledger keeps each shop\'s records separate, protects sign-in, backs up the database and handles payments.'),
    ('privacy.html', 'privacy', '/privacy', 'privacy',
     'Privacy Policy | bookledger',
     'How bookledger hosts, protects and retains your business data, and your right to deletion.'),
    ('terms.html', 'terms', '/terms', 'terms',
     'Terms of Service | bookledger',
     'bookledger terms of service: trial and subscription, refunds, data ownership, GST filing responsibility and acceptable use.'),
    ('contact.html', 'contact', '/contact', 'contact',
     'Contact bookledger',
     'Talk to the people who build bookledger: WhatsApp, email or the form. Mon to Sat, 9am to 7pm IST.'),
    ('careers.html', 'careers', '/careers', 'careers',
     'Careers | bookledger',
     'Working on bookledger: billing, stock and books for Indian shops.'),
    ('blog.html', 'guides', '/blog', 'guides',
     'Guides: GST and shop accounts, in plain words | bookledger',
     'Plain-language guides for shop owners: filing GSTR-1, and why input tax credit gets rejected.'),
    ('blog/how-to-file-gstr-1.html', 'guide-gstr1', '/blog/how-to-file-gstr-1', 'guides',
     'How to file GSTR-1: a step-by-step guide for shop owners | bookledger',
     'A plain-language walkthrough of filing GSTR-1 for a small shop: what goes in each table, the due dates, and the mistakes that cause trouble later.'),
    ('blog/why-your-itc-was-rejected.html', 'guide-itc', '/blog/why-your-itc-was-rejected', 'guides',
     'Why your input tax credit was rejected, and how to stop it | bookledger',
     'The common reasons input tax credit is refused for a small business, and how to keep purchases matched to GSTR-2B.'),
]

NAV = [('features', '/features', 'Features'), ('pricing', '/pricing', 'Pricing'),
       ('download', '/download', 'Download'), ('guides', '/blog', 'Guides'), ('about', '/about', 'About')]

ICON_SUN = '<svg class="i-sun" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4"/></svg>'
ICON_MOON = '<svg class="i-moon" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M20 14.5A8 8 0 019.5 4 8 8 0 1020 14.5z"/></svg>'


def head(title, desc, path):
    url = SITE + path
    t, d = html.escape(title), html.escape(desc)
    robots = '<meta name="robots" content="noindex">' if path == '/404' else f'<link rel="canonical" href="{url}">'
    return f'''<!doctype html>
<html lang="en-IN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{t}</title>
<meta name="description" content="{d}">
{robots}
<meta name="theme-color" content="#FFFFFF">
<meta property="og:type" content="website">
<meta property="og:site_name" content="bookledger">
<meta property="og:locale" content="en_IN">
<meta property="og:url" content="{url}">
<meta property="og:title" content="{t}">
<meta property="og:description" content="{d}">
<meta property="og:image" content="{SITE}/site/og.jpg">
<meta property="og:image:width" content="1200">
<meta property="og:image:height" content="630">
<meta name="twitter:card" content="summary_large_image">
<meta name="twitter:title" content="{t}">
<meta name="twitter:description" content="{d}">
<meta name="twitter:image" content="{SITE}/site/og.jpg">
<link rel="icon" href="/favicon-32.png" sizes="32x32">
<link rel="icon" href="/favicon-256.png" sizes="256x256">
<link rel="apple-touch-icon" href="/favicon-256.png">
<link rel="preload" href="/site/fonts/geist-latin-1.woff2" as="font" type="font/woff2" crossorigin>
<link rel="stylesheet" href="/site/fonts.css?v=@V@">
<link rel="stylesheet" href="/site/base.css?v=@V@">
<link rel="stylesheet" href="/site/light.css?v=@V@" id="theme-light">
<link rel="stylesheet" href="/site/pages.css?v=@V@">
<link rel="stylesheet" href="/site/light-sections.css?v=@V@" id="theme-light2">
<link rel="stylesheet" href="/site/dark.css?v=@V@" id="theme-dark" media="not all">
<link rel="stylesheet" href="/site/resp.css?v=@V@">
<script>document.documentElement.classList.add('js');try{{if(localStorage.getItem('bl-theme')==='dark'){{document.getElementById('theme-light').media='not all';document.getElementById('theme-light2').media='not all';document.getElementById('theme-dark').media='all';document.documentElement.classList.add('dark')}}}}catch(e){{}}</script>
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
'''


def nav(active):
    on = ' class="on" aria-current="page"'
    links = ''.join('<a href="%s"%s>%s</a>' % (h, on if k == active else '', n) for k, h, n in NAV)
    panel = ''.join(f'<a href="{h}">{n}</a>' for k, h, n in NAV)
    return f'''<nav class="nav" aria-label="Main"><div class="wrap">
  <a href="/" class="brand" aria-label="bookledger home"><img class="lg-l" src="/site/img/logo.png" alt="bookledger" width="139" height="28"><img class="lg-d" src="/site/img/logo-white.png" alt="bookledger" width="139" height="28"></a>
  <div class="links">{links}</div>
  <div class="right">
    <button class="theme-btn" type="button" aria-label="Switch to dark theme" data-theme-toggle>{ICON_MOON}{ICON_SUN}</button>
    <a class="signin" href="{APP}/login">Sign in</a><a class="btn btn-amber" href="{APP}/register">Start free trial</a>
    <button class="burger" type="button" aria-label="Menu" aria-expanded="false" aria-controls="navPanel"><svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><path d="M3 7h18M3 12h18M3 17h18"/></svg></button>
  </div>
</div>
<div class="nav-panel" id="navPanel" hidden><div class="wrap">{panel}<button class="panel-theme" type="button" data-theme-toggle>{ICON_MOON}{ICON_SUN}<span>Dark theme</span></button><a href="{APP}/login">Sign in</a></div></div>
</nav>
<main id="main" class="page">
'''


FOOT = f'''</main>
<footer><div class="wrap">
  <div class="fg">
    <div><img src="/site/img/logo-white.png" alt="bookledger" width="139" height="28" style="height:28px;width:auto"><p style="margin-top:16px;max-width:280px">GST billing, stock and books for Indian shops, built to keep working when the line drops.</p></div>
    <div><h2 class="fh">Product</h2><a href="/features">Features</a><a href="/pricing">Pricing</a><a href="/download">Download</a><a href="/security">Security</a></div>
    <div><h2 class="fh">Guides</h2><a href="/blog">All guides</a><a href="/blog/how-to-file-gstr-1">How to file GSTR-1</a><a href="/blog/why-your-itc-was-rejected">Why ITC gets rejected</a></div>
    <div><h2 class="fh">Company</h2><a href="/about">About</a><a href="/contact">Contact</a><a href="/careers">Careers</a></div>
    <div><h2 class="fh">Talk to us</h2><a href="{WA}">WhatsApp {WA_TEXT}</a><a href="mailto:{MAIL}">{MAIL}</a><span class="fhours">Mon–Sat · 9am–7pm IST</span></div>
  </div>
  <div class="fb"><span>© 2026 bookledger. Built for Indian business.</span><span><a href="/privacy">Privacy</a> · <a href="/terms">Terms</a> · <a href="/terms#refunds">Refunds</a></span></div>
</div></footer>
<script src="/site/site.js?v=@V@" defer></script>
'''


def faq(body):
    """FAQPage entries taken word for word from the page's visible <details>."""
    def txt(s):
        return html.unescape(re.sub(r'\s+', ' ', re.sub(r'<[^>]+>', '', s))).strip()
    return [{'@type': 'Question', 'name': txt(q), 'acceptedAnswer': {'@type': 'Answer', 'text': txt(a)}}
            for q, a in re.findall(r'(?s)<details[^>]*>\s*<summary>(.*?)</summary>\s*<p>(.*?)</p>\s*</details>', body)]


ORG = {'@type': 'Organization', '@id': SITE + '/#org', 'name': 'bookledger', 'url': SITE + '/',
       'logo': SITE + '/bookledger-logo.png', 'email': MAIL,
       'description': 'GST billing, stock and accounts for Indian shops.',
       'areaServed': {'@type': 'Country', 'name': 'India'}}


def ld(path, body):
    """Structured data. Every fact here must match what the page shows."""
    g = None
    if path == '/':
        g = [ORG,
             {'@type': 'WebSite', '@id': SITE + '/#site', 'url': SITE + '/', 'name': 'bookledger',
              'publisher': {'@id': SITE + '/#org'}, 'inLanguage': 'en-IN'},
             {'@type': 'SoftwareApplication', 'name': 'bookledger', 'url': SITE + '/',
              'operatingSystem': 'Android, Windows, macOS, Web', 'applicationCategory': 'BusinessApplication',
              'description': 'GST billing, stock, dues and accounts for kirana, wholesale and small retail shops. The Android app is free on every plan.',
              'publisher': {'@id': SITE + '/#org'},
              'offers': {'@type': 'Offer', 'name': 'Free', 'price': '0', 'priceCurrency': 'INR'},
              'featureList': ['GST bills with CGST, SGST or IGST and HSN codes',
                              'Billing without internet in the phone and desktop apps',
                              'Stock with batches and expiry dates',
                              'Customer dues and payment reminders',
                              'GSTR-1 file for your CA and GSTR-2B matching',
                              'Van routes, payroll and manufacturing on Pro']},
             {'@type': 'FAQPage', 'mainEntity': faq(body)}]
    elif path == '/pricing':
        offers = [{'@type': 'Offer', 'name': n, 'price': p, 'priceCurrency': 'INR', 'url': SITE + '/pricing'}
                  for n, p in (('Free', '0'), ('Growth', '1999'), ('Pro', '2999'), ('Enterprise', '7999'))]
        g = [{'@type': 'Product', 'name': 'bookledger', 'description': 'GST billing, stock and accounts for Indian shops, priced per shop per year.',
              'brand': {'@type': 'Brand', 'name': 'bookledger'}, 'offers': offers},
             {'@type': 'FAQPage', 'mainEntity': faq(body)}]
    elif path == '/blog':
        posts = [('How to file GSTR-1: due dates, tables and the mistakes that cost you', '/blog/how-to-file-gstr-1'),
                 ('Why your input tax credit was rejected, and what actually fixes it', '/blog/why-your-itc-was-rejected')]
        g = [{'@type': 'Blog', '@id': SITE + '/blog#blog', 'name': 'bookledger guides', 'url': SITE + '/blog', 'inLanguage': 'en-IN',
              'publisher': {'@type': 'Organization', 'name': 'bookledger', 'url': SITE + '/'},
              'blogPost': [{'@type': 'BlogPosting', 'headline': h, 'url': SITE + u, 'datePublished': '2026-09-27',
                            'author': {'@type': 'Organization', 'name': 'bookledger'}} for h, u in posts]},
             {'@type': 'BreadcrumbList', 'itemListElement': [
                 {'@type': 'ListItem', 'position': 1, 'name': 'Home', 'item': SITE + '/'},
                 {'@type': 'ListItem', 'position': 2, 'name': 'Guides', 'item': SITE + '/blog'}]}]
    if not g:
        return ''
    g = [x for x in g if x.get('@type') != 'FAQPage' or x['mainEntity']]
    return '\n<script type="application/ld+json">' + json.dumps({'@context': 'https://schema.org', '@graph': g}, ensure_ascii=False) + '</script>'


def sync_article_faq(extra, body):
    """Article FAQ structured data is rewritten from the visible "Common questions" h3/p pairs."""
    m = re.search(r'(?s)<h2>Common questions</h2>(.*?)(?=<h2>|</div>\s*</article>|$)', body)
    if not m:
        return extra
    def txt(s):
        return html.unescape(re.sub(r'\s+', ' ', re.sub(r'<[^>]+>', '', s))).strip()
    qa = [{'@type': 'Question', 'name': txt(q), 'acceptedAnswer': {'@type': 'Answer', 'text': txt(a)}}
          for q, a in re.findall(r'(?s)<h3>(.*?)</h3>\s*<p>(.*?)</p>', m.group(1))]
    def fix(sm):
        d = json.loads(sm.group(1))
        nodes = d.get('@graph', [d])
        for n in nodes:
            if n.get('@type') == 'FAQPage' and qa:
                n['mainEntity'] = qa
        return '<script type="application/ld+json">' + json.dumps(d, ensure_ascii=False) + '</script>'
    return re.sub(r'(?s)<script type="application/ld\+json">(.*?)</script>', fix, extra)


def build():
    import hashlib
    sdir = os.path.join(OUT, 'site')
    h = hashlib.sha256()
    for f in sorted(os.listdir(sdir)):
        if f.endswith(('.css', '.js')):
            h.update(open(os.path.join(sdir, f), 'rb').read())
    v = h.hexdigest()[:10]
    for out, part, path, key, title, desc in PAGES:
        body = open(os.path.join(HERE, 'pages', part + '.html'), encoding='utf-8').read()
        body = re.sub(r'^<!--.*?-->\n', '', body, count=1, flags=re.S)
        extra = ''
        m = re.search(r'(?s)<!-- page-script -->(.*)$', body)
        if m:
            body, extra = body[:m.start()], m.group(1)
        extra = sync_article_faq(extra.strip(), body) + ld(path, body)
        doc = head(title, desc, path) + nav(key) + body.strip() + '\n' + FOOT + extra + '\n</body>\n</html>\n'
        doc = doc.replace('@V@', v)
        dest = os.path.join(OUT, out)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        open(dest, 'w', encoding='utf-8').write(doc)
        print('wrote', os.path.relpath(dest))
    print('assets ?v=' + v)


if __name__ == '__main__':
    build()
