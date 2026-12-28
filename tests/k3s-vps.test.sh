#!/usr/bin/env bash
# The server overlays (sub-project 15): `vps` is the whole stack with the public name and a Let's Encrypt certificate for the edge;
# `vps-stage1` is the same without the judge pods and KEDA, for the first steps of the cutover (the services run on K3s while compose
# still judges). The public host and the ACME email are two values in overlays/vps/host.env, copied into the gateway's CORS origin,
# the certificate and the issuer. `vps-small` is `vps` for 4 vCPU and 8 GB. Traefik keeps the client's address (the gateway bans by it). Prints descriptions.
set -euo pipefail
cd "$(dirname "$0")/.."
yq=mikefarah/yq:4.44.3
ctx=${OJ_DOCKER_CONTEXT:-default}
docker --context "$ctx" pull -q "$yq" > /dev/null
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
fail=0
bad() { echo "FAIL $1"; fail=1; }
for o in vps vps-stage1 vps-small; do
  if [[ -f k3s/overlays/$o/kustomization.yaml ]] && kubectl kustomize k3s/overlays/$o > "$tmp/$o.yaml" 2> "$tmp/err"; then
    docker --context "$ctx" run --rm -i "$yq" ea '[.]' -o=json < "$tmp/$o.yaml" > "$tmp/$o.json"
  else bad "overlay $o renders: $(head -2 "$tmp/err" 2> /dev/null)"; echo '[]' > "$tmp/$o.json"; fi
done
kubectl kustomize k3s/platform > "$tmp/platform.yaml" 2> "$tmp/err" || bad "platform renders: $(head -2 "$tmp/err")"
docker --context "$ctx" run --rm -i "$yq" ea '[.]' -o=json < "$tmp/platform.yaml" > "$tmp/platform.json"
kubectl kustomize k3s/platform-small > "$tmp/platform-small.yaml" 2> "$tmp/err" || bad "platform-small renders: $(head -2 "$tmp/err")"
docker --context "$ctx" run --rm -i "$yq" ea '[.]' -o=json < "$tmp/platform-small.yaml" > "$tmp/platform-small.json"

python3 - "$tmp" <<'PY' || fail=1
import json, re, sys
tmp = sys.argv[1]
vps, stage1, small, platform, platform_small = (json.load(open(f"{tmp}/{n}.json")) for n in ("vps", "vps-stage1", "vps-small", "platform", "platform-small"))
failed = False
def ok(m): print("ok   " + m)
def bad(m):
    global failed
    failed = True
    print("FAIL " + m)
def check(cond, m, detail=""): (ok(m) if cond else bad(m + (": " + detail if detail else "")))
def find(objs, kind, name): return next((o for o in objs if o.get("kind") == kind and o["metadata"]["name"] == name), None)
def ids(objs): return {(o["kind"], o["metadata"]["name"]) for o in objs}

host = dict(l.split("=", 1) for l in open("k3s/overlays/vps/host.env").read().split("\n") if "=" in l and not l.startswith("#")) if __import__("os").path.exists("k3s/overlays/vps/host.env") else {}
check(host.get("OJ_PUBLIC_HOST", "").endswith(".invalid") or "." in host.get("OJ_PUBLIC_HOST", ""), "overlays/vps/host.env names the public host", str(host))
check("@" in host.get("ACME_EMAIL", ""), "overlays/vps/host.env names the ACME email")

# stage 1 = vps minus the judge pods and KEDA, and nothing else
judge_side = {("Deployment", "judge"), ("Deployment", "run-judge"), ("ScaledObject", "judge"), ("ScaledObject", "run-judge")}
check(judge_side <= ids(vps), "vps has the judge pods and their scalers", str(judge_side - ids(vps)))
check(not (judge_side & ids(stage1)), "vps-stage1 has none of them", str(judge_side & ids(stage1)))
check(ids(vps) - ids(stage1) == judge_side & ids(vps), "vps-stage1 is vps and nothing else removed", str((ids(vps) - ids(stage1)) - judge_side))

hsts = int(re.search(r'Strict-Transport-Security "max-age=(\d+)"', open("edge/Caddyfile").read()).group(1))
# the public name, in the gateway, the certificate and the issuer
for label, objs in (("vps", vps), ("vps-stage1", stage1)):
    gw = find(objs, "Deployment", "api-gateway")
    env = {e["name"]: e.get("value") for e in gw["spec"]["template"]["spec"]["containers"][0]["env"]} if gw else {}
    check(env.get("OJ_PUBLIC_HOST") == host.get("OJ_PUBLIC_HOST") and env.get("OJ_PUBLIC_HOST") != "localhost", f"{label}: the gateway's OJ_PUBLIC_HOST is the public host, not localhost", str(env.get("OJ_PUBLIC_HOST")))
    cert = find(objs, "Certificate", "edge-tls")
    check(cert and cert["spec"]["secretName"] == "edge-tls" and cert["spec"]["dnsNames"] == [host.get("OJ_PUBLIC_HOST")]
          and cert["spec"]["issuerRef"] == {"name": "letsencrypt", "kind": "ClusterIssuer", "group": "cert-manager.io"} and "ipAddresses" not in cert["spec"],
          f"{label}: edge-tls is a Let's Encrypt certificate for the public host", json.dumps(cert and cert["spec"])[:200])
    iss = find(objs, "ClusterIssuer", "letsencrypt")
    acme = (iss or {}).get("spec", {}).get("acme", {})
    check(acme.get("server") == "https://acme-v02.api.letsencrypt.org/directory" and acme.get("email") == host.get("ACME_EMAIL")
          and acme.get("privateKeySecretRef", {}).get("name") and acme.get("solvers", [{}])[0].get("http01", {}).get("ingress", {}).get("ingressClassName") == "traefik",
          f"{label}: the issuer letsencrypt (production ACME, HTTP-01 through Traefik) uses the ACME email", json.dumps(acme)[:200])

    # default-deny covers cert-manager's temporary solver pod too: Traefik must reach it, or no certificate is ever issued
    pol = (find(objs, "NetworkPolicy", "allow-to-acme-solver") or {}).get("spec", {})
    check(pol.get("podSelector") == {"matchLabels": {"acme.cert-manager.io/http01-solver": "true"}} and pol.get("policyTypes") == ["Ingress"]
          and pol.get("ingress") == [{"from": find(objs, "NetworkPolicy", "allow-to-api-gateway")["spec"]["ingress"][0]["from"], "ports": [{"port": 8089}]}],
          f"{label}: Traefik, and nothing else, reaches the ACME solver pod on 8089", json.dumps(pol)[:200])
    headers = find(objs, "Middleware", "security-headers")["spec"]["headers"]
    check(headers.get("stsSeconds") == hsts and "contentSecurityPolicy" in headers, f"{label}: HSTS for {hsts} seconds, as Caddy sets it, beside the other security headers", str(headers.get("stsSeconds")))

# 8 vCPU: the stack and the add-ons ask for about 2, each judge or run pod for 1.1, so five pods fit and a sixth would stay Pending
ceilings = {n: find(vps, "ScaledObject", n)["spec"]["maxReplicaCount"] for n in ("judge", "run-judge")}
check(ceilings == {"judge": 3, "run-judge": 2}, "vps: at most three judge pods and two run pods", str(ceilings))

# vps-small: vps without the scalers, for 4 vCPU and 8 GB
scalers = {("ScaledObject", "judge"), ("ScaledObject", "run-judge"), ("TriggerAuthentication", "keda-kafka")}
check(ids(vps) - ids(small) == scalers and ids(small) <= ids(vps), "vps-small is vps without KEDA's objects, and nothing else added or removed", str(ids(vps) ^ ids(small)))
check(ids(platform) - ids(platform_small) == {("HelmChart", "keda"), ("Service", "kafka"), ("Namespace", "keda")} and ids(platform_small) <= ids(platform),
      "platform-small is the platform without KEDA", str(ids(platform) ^ ids(platform_small)))
workloads = {o["metadata"]["name"]: o for o in small if o["kind"] in ("Deployment", "StatefulSet")}
off = {n for n, o in workloads.items() if o["spec"].get("replicas") == 0}
check(off == {"grafana", "jaeger", "identity-db-exporter", "problem-db-exporter", "submission-db-exporter", "redis-exporter", "kafka-exporter"},
      "vps-small: Grafana, Jaeger and the exporters are off; Prometheus and Alertmanager stay", str(off))
check(all(workloads[n]["spec"].get("replicas", 1) == 1 for n in ("judge", "run-judge")), "vps-small: one judge pod and one run pod")
def running(o):
    s = o["spec"]["template"]["spec"]
    return s["containers"] + [c for c in s.get("initContainers", []) if c.get("restartPolicy") == "Always"]
def amount(q): return float(q[:-1]) / 1000 if q.endswith("m") else float(q[:-2]) * {"Mi": 1, "Gi": 1024}[q[-2:]] if q[-1] == "i" else float(q)
asked = {r: sum(amount(c["resources"]["requests"][r]) for n, o in workloads.items() if n not in off for c in running(o)) for r in ("cpu", "memory")}
check(asked["cpu"] <= 3 and asked["memory"] <= 5120, "vps-small: the pods ask for at most 3 CPU and 5 GiB, so they schedule on 4 vCPU and 8 GB beside K3s", str(asked))
def env_of(o, i=0): return {e["name"]: e.get("value") for e in o["spec"]["template"]["spec"]["containers"][i]["env"]}
for n in ("identity-service", "problem-service", "submission-service", "api-gateway"):
    base = env_of(find(vps, "Deployment", n))["JAVA_TOOL_OPTIONS"]
    check(env_of(workloads[n])["JAVA_TOOL_OPTIONS"] == base.replace("-javaagent:/otel/opentelemetry-javaagent.jar ", "") != base, f"vps-small: {n} runs with vps's JVM options, minus the tracing agent")
check(not any(e["name"] == "OTEL_EXPORTER_OTLP_ENDPOINT" for n in ("judge", "run-judge") for c in running(workloads[n]) for e in c.get("env", [])), "vps-small: the workers do not trace to the absent Jaeger")

# Traefik keeps the client's address: the gateway bans and counts by it, and K3s's service load balancer would otherwise hide it
cfg = find(platform, "HelmChartConfig", "traefik")
values = (cfg or {}).get("spec", {}).get("valuesContent", "")
check(cfg and cfg["metadata"].get("namespace") == "kube-system" and "externalTrafficPolicy: Local" in values,
      "the platform sets Traefik's Service to externalTrafficPolicy: Local (the gateway sees the real client address)", values[:120])
sys.exit(1 if failed else 0)
PY
# image tags: the server pins our images by commit (compose's OJ_TAG), through the overlay's `images:`; pin-images.sh sets them all
n=$(grep -c 'name: docker.io/thanhtuanle/' k3s/overlays/vps/kustomization.yaml || true)
[[ $n == 7 ]] && echo "ok   overlays/vps names the seven images it can pin (images:)" || { echo "FAIL overlays/vps has $n images: entries (want 7)"; fail=1; }
tagged=$(python3 - "$tmp/vps.json" <<'PY'
import json, sys
tags = {c["image"].rsplit(":", 1)[1] for o in json.load(open(sys.argv[1])) if o.get("kind") == "Deployment"
        for c in o["spec"]["template"]["spec"].get("initContainers", []) + o["spec"]["template"]["spec"]["containers"] if c["image"].startswith("docker.io/thanhtuanle/")}
print(",".join(sorted(tags)))
PY
)
grep -q 'newTag: main' k3s/overlays/vps/kustomization.yaml && [[ $tagged == main ]] && echo "ok   the rendered server manifests run our images at the overlay's tag" || { echo "FAIL rendered tags: $tagged"; fail=1; }
pin=k3s/scripts/pin-images.sh
if [[ -x $pin ]]; then
  cp k3s/overlays/vps/kustomization.yaml "$tmp/kustomization.yaml"
  if OJ_VPS_KUSTOMIZATION="$tmp/kustomization.yaml" bash "$pin" 0123abc > /dev/null 2>&1; then
    [[ $(grep -c 'newTag: 0123abc' "$tmp/kustomization.yaml") == 7 ]] && echo "ok   pin-images.sh sets all seven images to the commit" || { echo "FAIL pin-images.sh did not set all seven tags"; fail=1; }
  else echo "FAIL pin-images.sh 0123abc"; fail=1; fi
  OJ_VPS_KUSTOMIZATION="$tmp/kustomization.yaml" bash "$pin" main > /dev/null 2>&1 && [[ $(grep -c 'newTag: main' "$tmp/kustomization.yaml") == 7 ]] && echo "ok   pin-images.sh main sets them back to the floating tag" || { echo "FAIL pin-images.sh main"; fail=1; }
  refused=0
  for bad_tag in "" "v 1" 'x;rm -rf /' "../etc" "0123"; do
    OJ_VPS_KUSTOMIZATION="$tmp/kustomization.yaml" bash "$pin" "$bad_tag" > /dev/null 2>&1 || refused=$((refused + 1))
  done
  [[ $refused == 5 ]] && echo "ok   pin-images.sh refuses an empty, malformed or too short tag (a typo must not reach the server)" || { echo "FAIL pin-images.sh refused $refused of 5 bad tags"; fail=1; }
else echo "FAIL $pin exists and is executable"; fail=1; fi

exit $fail
