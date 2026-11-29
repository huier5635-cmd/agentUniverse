#!/bin/bash
set -euo pipefail
root=$1
cd "$root"
export KUBECONFIG="$root/kubeconfig"
cluster=oe-master-chart-legacy
trap 'kind delete cluster --name "$cluster"' EXIT
test "$(uname -m)" = aarch64
echo 'Native host architecture: aarch64'
cat > kind-arm64.yaml <<'YAML'
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
  - role: control-plane
  - role: worker
YAML
kind create cluster --name "$cluster" --wait 175s --config kind-arm64.yaml \
  --image kindest/node:v1.23.6@sha256:1af0f1bee4c3c0fe9b07de5e5d3fafeb2eec7b4e1b268ae89fcab96ec67e8355
control="$cluster-control-plane"
kubectl get nodes -o custom-columns='NAME:.metadata.name,ARCH:.status.nodeInfo.architecture'
test "$(kubectl get nodes -o json | jq -rc '[.items[].status.nodeInfo.architecture]')" = '["arm64","arm64"]'
test "$(kubectl get nodes -l node-role.kubernetes.io/master -o name)" = "node/$control"
node_ip="$(kubectl get node "$control" -o jsonpath='{.status.addresses[?(@.type=="InternalIP")].address}')"
test -n "$node_ip"
server_version="$(kubectl version -o json | jq -r .serverVersion.gitVersion)"
test "$server_version" = v1.23.6
echo "Kubernetes API server: $server_version"
helm version --short
helm-guide version --short
kubectl api-resources --api-group=policy -o name | grep -Fx podsecuritypolicies.policy
kubectl create namespace dpa
[[ "$(kubectl get crd -o name)" != *traefik.containo.us* ]]

python3 "$GITHUB_WORKSPACE/validation/assemble_chart.py" source assembled
helm package assembled --destination packages
chart=packages/databackup-1.0.0.tgz
test -s "$chart"
fixture_pwd="$(printf '%s' chart-fixture-only | base64 -w0)"
flags=(--namespace dpa --set global.replicas=1 --set global.deploy_type=d10 \
  --set-string "global.gaussdbpwd=$fixture_pwd")
helm template master-server "$chart" --kube-version "$server_version" "${flags[@]}" > preview.yaml
"$root/venv/bin/python" "$GITHUB_WORKSPACE/validation/extract_gateway.py" preview.yaml gateway.yaml

if kubectl apply -n dpa --dry-run=server --validate=true -f gateway.yaml > before.log 2>&1; then
  echo 'Unexpected gateway acceptance before Traefik CRDs are installed.'
  exit 1
fi
grep -m 1 -F 'no matches for kind "IngressRoute" in version "traefik.containo.us/v1alpha1"' before.log
kubectl apply -k traefik-helm-chart-27.0.2/traefik/crds
kubectl wait --for=condition=Established --timeout=60s \
  crd/ingressroutes.traefik.containo.us crd/middlewares.traefik.containo.us \
  crd/serverstransports.traefik.containo.us crd/tlsoptions.traefik.containo.us crd/tlsstores.traefik.containo.us
kubectl apply -n dpa --dry-run=server --validate=true -f gateway.yaml -o name | tee after.log
test "$(wc -l < after.log)" -eq 42
echo 'Kubernetes 1.23.6 accepted all 42 gateway objects.'

# Helm 3.11 supports Kubernetes 1.23. Its template validation uses the cluster API
# discovery and OpenAPI schemas. The guide's Helm 3.13 supports server preflight.
if ! helm template master-server "$chart" "${flags[@]}" --validate > through-helm.yaml 2>helm311.log; then
  grep -m 8 -Ei 'error|warning' helm311.log || true
  exit 1
fi
"$root/venv/bin/python" "$GITHUB_WORKSPACE/validation/extract_gateway.py" through-helm.yaml verified-gateway.yaml
cmp gateway.yaml verified-gateway.yaml
echo 'The complete original chart passed Helm 3.11.3 validation using the live API.'
if ! helm-guide install master-server "$chart" "${flags[@]}" --dry-run=server > full-install.log 2>&1; then
  grep -m 8 -E '^Error:|^WARNING:' full-install.log || true
  exit 1
fi
grep -Fx 'NAME: master-server' full-install.log
grep -Fx 'NAMESPACE: dpa' full-install.log
test "$(helm -n dpa list --short | wc -l)" -eq 0
echo 'The unmodified chart passed Helm 3.13.3 server preflight with PodSecurityPolicy still present.'

# Extract the three examples from the current PR itself, replacing only its
# placeholder node address with the actual control-plane address.
PYTHONPATH="$GITHUB_WORKSPACE/validation" python3 - "$node_ip" <<'PY'
import sys
from pathlib import Path
from prepare import extract
extract(Path("proposal.md").read_text(encoding="utf-8"), sys.argv[1], Path("manifests"))
PY

traefik_arm='traefik@sha256:4bc25533b4285a21d9b604585f9f885c6266ce8cde580d71c73d5898225c7ff4'
docker pull "$traefik_arm"
test "$(docker image inspect --format '{{.Architecture}}' "$traefik_arm")" = arm64
docker tag "$traefik_arm" traefik:v2.11.2
kind load docker-image traefik:v2.11.2 --name "$cluster"
grep -F 'image: traefik:v2.11.2' manifests/controller.yaml

kubectl apply -f manifests/config.yaml -f manifests/rbac.yaml -f manifests/controller.yaml
ds=daemonset/traefik-ingress-controller
kubectl -n kube-system rollout status "$ds" --timeout=150s
test "$(kubectl -n kube-system get "$ds" -o jsonpath='{.status.desiredNumberScheduled},{.status.numberReady}')" = '1,1'
test "$(kubectl -n kube-system get pods -l app=traefik -o jsonpath='{.items[*].spec.nodeName}')" = "$control"
echo 'The current guide placed one ready ARM64 Traefik pod on the original master label.'

kubectl apply -f - <<'YAML'
apiVersion: v1
kind: Pod
metadata:
  name: routing-check
  namespace: dpa
  labels:
    app: routing-check
spec:
  containers:
    - name: http
      image: busybox:1.37.0
      command: ["/bin/sh", "-c"]
      args:
        - mkdir -p /srv/www && printf 'ebackup-arm64-route-ok\n' >/srv/www/check && exec httpd -f -p 8080 -h /srv/www
      ports:
        - containerPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: routing-check
  namespace: dpa
spec:
  selector:
    app: routing-check
  ports:
    - port: 8080
      targetPort: 8080
---
apiVersion: traefik.containo.us/v1alpha1
kind: IngressRoute
metadata:
  name: routing-check
  namespace: dpa
spec:
  entryPoints: [internal]
  routes:
    - kind: Rule
      match: Path("/check")
      services:
        - name: routing-check
          port: 8080
YAML
kubectl -n dpa wait --for=condition=Ready --timeout=120s pod/routing-check
for attempt in $(seq 1 30); do
  reply="$(kubectl -n dpa exec routing-check -- wget -T 3 -qO- http://traefik.kube-system.svc.cluster.local/check 2>/dev/null || true)"
  if test "$reply" = 'ebackup-arm64-route-ok'; then
    echo 'Native ARM64 Traefik delivered the legacy IngressRoute response.'
    exit 0
  fi
  sleep 2
done
kubectl -n kube-system logs -l app=traefik --tail=40
exit 1
