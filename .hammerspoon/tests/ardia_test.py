import json
import subprocess
from pathlib import Path

ardia = Path.home() / ".local/bin/ardia"

for url, expected in {
    "https://ramp.com": "Work",
    "https://app.ramp.com": "Work",
    "https://app.ramp.com.": "Work",
    "https://login.app.ramp.com": "Work",
    "https://APP.RAMP.COM": "Work",
    "https://notramp.com": None,
    "https://ramp.com.example.test": None,
    "https://example.test/ramp.com?redirect=https://app.ramp.com": None,
    "https://github.com/sieve-data/tofu/pull/483": "Work",
    "https://github.com/sieve-data/": "Work",
    "https://github.com/orgs/sieve-data/projects/1": "Work",
    "https://github.com/Pandoks/pandoks.com/pull/330": "Personal",
    "https://github.com/pandoks/.dotfiles": "Personal",
    "https://github.com/Pandoks/sieve-data/": "Personal",
    "https://github.com/Pandoks/.dotfiles/commits?author=person@sievedata.com": "Personal",
    "https://github.com/Pandoks-fork/.dotfiles": None,
    "https://github.com/sieve-database/tofu": None,
    "https://github.com/orgs/Pandoks/projects/1": None,
    "https://example.test/?next=https://github.com/sieve-data/tofu": None,
    "https://example.test/?next=https://github.com/Pandoks/.dotfiles": None,
    "https://pandoks.awsapps.com/start/#/device?user_code=GPVR-STBQ": "Personal",
    "https://sieve.awsapps.com/start/#/device?user_code=GPVR-STBQ": None,
    "https://sieve.ai/blog": "Work",
    "https://sievedata.com/": "Work",
    "https://sieve.ghost.io/ghost/": "Work",
    "https://sieve.atlasgo.cloud/": "Work",
    "https://sieve-data.notion.site/Page": "Work",
    "https://sievehq.slack.com/archives/C1/p1": "Work",
    "https://pandoks.slack.com/archives/C1/p1": None,
    "https://meet.google.com/abc-defg-hij?authuser=person%40sievedata.com": "Work",
    "https://meet.google.com/abc-defg-hij?authuser=person@sievedata.com": "Work",
    "https://accounts.google.com/o/oauth2/auth?client_id=1&hd=sievedata.com": "Work",
    "https://accounts.google.com/o/oauth2/auth?hd=notsievedata.com": None,
    "https://www.google.com/search?q=sievedata.com": None,
    "https://example.test/sievedata.com": None,
    "https://meet.google.com/abc-defg-hij": None,
    "https://linear.app/sieve/issue/SIE-1/title": "Work",
    "https://linear.app/pandoks/issue/PAN-1/title": None,
    "https://vercel.com/sieve/web": "Work",
    "https://vercel.com/pandoks/sieve/": None,
    "https://console.cloud.google.com/logs/query;tab=x?project=sieve-example": "Work",
    "https://console.cloud.google.com/logs/query?pli=1&project=sieve-example": "Work",
    "https://console.cloud.google.com/logs/query?project=personal-example": None,
    "https://app.rippling.com/dashboard": "Work",
    "https://ats.rippling.com/example/jobs": None,
    "https://app.ashbyhq.com/interview-briefings/1": "Work",
    "https://you.ashbyhq.com/meeting/1/": "Work",
    "https://jobs.ashbyhq.com/example": None,
    "https://console.runpod.io/pods": "Work",
    "https://www.runpod.io/": None,
}.items():
    route = json.loads(subprocess.check_output(
        [ardia, "call", "airTraffic.test", "-p", f"url={url}", "--json"]
    ))
    actual = None if route["usedLast"] else route["profileName"]
    assert route["ok"] and not route["dropped"] and actual == expected, (url, expected, route)
    print("PASS", url)
