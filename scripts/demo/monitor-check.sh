#!/usr/bin/env bash
# Summary only. No raw indexed logs, credentials or user identifiers.
set -euo pipefail
cd "$(dirname "$0")/../.."
curl -fsS http://127.0.0.1:9090/api/v1/targets | jq -r '.data.activeTargets[] | [.labels.job,.labels.instance,.health] | @tsv'
curl -GfsS http://127.0.0.1:9090/api/v1/query --data-urlencode 'query={__name__=~"pg_up|nginx_up|redis_up|up"}==0' | jq -e 'if (.data.result|length)==0 then "All exporters online" else error("unavailable targets") end'
python3 scripts/demo/check-dashboards.py || echo "Review empty or failed dashboard queries above"
docker exec -u splunk splunk /opt/splunk/bin/splunk cmd python3 -c '
import ssl, json, os, urllib.request, urllib.parse, base64
def api(path, args=None):
    req=urllib.request.Request("https://127.0.0.1:8089/services"+path, data=urllib.parse.urlencode(args).encode() if args else None)
    auth=base64.b64encode(("admin:"+os.environ["SPLUNK_PASSWORD"]).encode()).decode()
    req.add_header("Authorization", "Basic "+auth)
    return urllib.request.urlopen(req, context=ssl._create_unverified_context(),timeout=30)
for entry in json.load(api("NS/-/ticketrush/alerts/fired_alerts?output_mode=json"))["entry"]:
    if entry["name"].startswith("TicketRush"):
        name=entry["name"]
        history=json.load(api("NS/-/ticketrush/alerts/fired_alerts/"+urllib.parse.quote(name)+"?output_mode=json&count=2"))
        print(name, [e["published"] for e in history["entry"]])
for query in ["index=main sourcetype=ticketrush earliest=-24h | spath path=service output=svc | stats count by svc", "index=_internal sourcetype=scheduler earliest=-10m savedsearch_name=TicketRush* | eval t=strftime(_time,\"%T\") | table t savedsearch_name result_count status | head 8"]:
    for line in api("/search/jobs/export",{"search":"search "+query,"output_mode":"json"}):
        print(json.loads(line).get("result",{}))
'
