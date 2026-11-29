#!/bin/bash
set -euo pipefail
root=$1
cd "$root"
export KUBECONFIG="$root/kubeconfig"
cluster=oe-master-chart-legacy
trap 'kind delete cluster --name "$cluster"' EXIT
kind create cluster --name "$cluster" --wait 175s \
  --image kindest/node:v1.23.6@sha256:1af0f1bee4c3c0fe9b07de5e5d3fafeb2eec7b4e1b268ae89fcab96ec67e8355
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
