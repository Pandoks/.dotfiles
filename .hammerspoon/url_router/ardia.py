import json
import subprocess
from pathlib import Path

ardia = Path.home() / ".local/bin/ardia"


def call(method, **params):
    return json.loads(subprocess.check_output(
        [ardia, "call", method, "--params", json.dumps(params), "--json"]
    ))


traffic = call("airTraffic.rules")
profiles = {}
for name in ("Personal", "Work"):
    matches = [profile["id"] for profile in traffic["profiles"] if profile["name"] == name]
    if len(matches) != 1:
        raise SystemExit(f"Expected one Ardia profile named {name}")
    profiles[name] = matches[0]

rules = traffic["rules"]
for index, (name, kind, value) in enumerate([
    ("Personal", "pattern", "https://github.com/Pandoks/*"),
    ("Personal", "pattern", "https://github.com/pandoks/*"),
    ("Personal", "site", "pandoks.awsapps.com"),
    ("Work", "site", "sieve.ai"),
    ("Work", "site", "sievedata.com"),
    ("Work", "site", "sieve.ghost.io"),
    ("Work", "site", "sieve.atlasgo.cloud"),
    ("Work", "site", "sieve-data.notion.site"),
    ("Work", "site", "sievehq.slack.com"),
    ("Work", "contains", "?hd=sievedata.com"),
    ("Work", "contains", "&hd=sievedata.com"),
    ("Work", "contains", "@sievedata.com"),
    ("Work", "pattern", "https://github.com/sieve-data/*"),
    ("Work", "pattern", "https://github.com/orgs/sieve-data/*"),
    ("Work", "pattern", "https://linear.app/sieve/*"),
    ("Work", "pattern", "https://vercel.com/sieve/*"),
    ("Work", "pattern", "https://console.cloud.google.com/*?project=sieve-*"),
    ("Work", "pattern", "https://console.cloud.google.com/*&project=sieve-*"),
    ("Work", "site", "ramp.com"),
    ("Work", "site", "app.rippling.com"),
    ("Work", "site", "app.ashbyhq.com"),
    ("Work", "site", "you.ashbyhq.com"),
    ("Work", "site", "console.runpod.io"),
]):
    field = {"site": "host", "contains": "text", "pattern": "pattern"}[kind]
    when = {"kind": kind, field: value}
    rule = next((item for item in rules if not item["from"] and item["when"] == when), None)
    if rule is None:
        rule = call("airTraffic.addRule", when=when, profile=profiles[name])
        rules.append(rule)
    elif (
        not rule["enabled"] or rule["profileId"] != profiles[name]
        or rule["open"] != "tab" or rule.get("groupKey")
    ):
        raise SystemExit(f"Conflicting Ardia rule for {value}")
    if rules[index] != rule:
        call("airTraffic.moveRule", id=rule["id"], index=index)
        rules.remove(rule)
        rules.insert(index, rule)
