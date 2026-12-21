#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v terraform >/dev/null && [[ -x .terraform/bin/terraform ]]; then
  export PATH="$PWD/.terraform/bin:$PATH"
fi
if ! command -v promtool >/dev/null && [[ -x .tools/promtool ]]; then
  export PATH="$PWD/.tools:$PATH"
fi
k8s=1.34.0
istio=$(awk -F'"' '/^  istio_repo / {print $2}' infra/platform/main.tf)
version=$(awk -F'"' '/^  istio_version / {print $2}' infra/platform/main.tf)
argo=https://raw.githubusercontent.com/argoproj/argo-cd/v3.2.3/manifests/crds
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

helm version --short
terraform version
kubeconform -v
promtool --version
python3 -c 'import sys, yaml; print(sys.version, "PyYAML", yaml.__version__)'
mkdir "$tmp/cache"
curl -fsSL --retry 2 -o "$tmp/apiextensions.json" \
  "https://raw.githubusercontent.com/kubernetes/kubernetes/v$k8s/api/openapi-spec/v3/apis__apiextensions.k8s.io__v1_openapi.json"
for kind in application appproject; do
  curl -fsSL --retry 2 "$argo/$kind-crd.yaml" -o "$tmp/$kind.yaml"
done
for dir in infra/terraform infra/platform; do
  terraform -chdir="$dir" init -backend=false -input=false
  terraform -chdir="$dir" validate
done

charts="$tmp/charts"
mkdir "$charts"
for chart in base istiod gateway; do
  if ! helm pull "$chart" --repo "$istio" --version "$version" --destination "$charts" 2>"$tmp/pull.log"; then
    echo "Репозиторий Istio недоступен. Загружаю релиз $version с GitHub."
    archive="istio-$version-linux-amd64.tar.gz"
    url="https://github.com/istio/istio/releases/download/$version/$archive"
    curl -fsSL --retry 2 "$url" -o "$tmp/$archive"
    curl -fsSL --retry 2 "$url.sha256" -o "$tmp/checksum"
    digest=$(grep -Eo '[a-fA-F0-9]{64}' "$tmp/checksum")
    echo "$digest  $tmp/$archive" | shasum -a 256 -c -
    tar -xzf "$tmp/$archive" -C "$tmp" "istio-$version/manifests/charts"
    src="$tmp/istio-$version/manifests/charts"
    for path in base istio-control/istio-discovery gateway; do
      helm package "$src/$path" --destination "$charts"
    done
    break
  fi
done

helm pull kube-prometheus-stack --repo https://prometheus-community.github.io/helm-charts \
  --version 75.15.1 --destination "$charts"

for env in dev prod; do
  for app in payment-service payment-worker; do
    chart="deploy/$app"
    values="$chart/values-$env.yaml"
    helm lint "$chart" -f "$values" --kube-version "$k8s"
    helm template "$app" "$chart" -n payments -f "$values" --kube-version "$k8s" > "$tmp/$app.yaml"
  done
  for chart in base istiod gateway; do
    args=()
    ns=istio-system
    case "$chart" in
      base) release=istio-base ;;
      istiod) release=istiod ;;
      gateway) release=istio-ingressgateway; ns=istio-ingress ;;
    esac
    if [[ "$chart" != base ]]; then
      args=(-f "infra/platform/$chart-$env.yaml")
    fi
    helm lint "$charts/$chart-$version.tgz" --namespace "$ns" --kube-version "$k8s" \
      ${args[@]+"${args[@]}"}
    helm template "$release" "$charts/$chart-$version.tgz" \
      --namespace "$ns" --kube-version "$k8s" --include-crds \
      ${args[@]+"${args[@]}"} > "$tmp/$chart.yaml"
    test -s "$tmp/$chart.yaml"
  done
  helm lint "$charts/kube-prometheus-stack-75.15.1.tgz" --namespace monitoring \
    --kube-version "$k8s" -f "infra/platform/monitoring-values-$env.yaml"
  helm template monitoring "$charts/kube-prometheus-stack-75.15.1.tgz" \
    --namespace monitoring --include-crds --kube-version "$k8s" \
    -f "infra/platform/monitoring-values-$env.yaml" > "$tmp/monitoring.yaml"
  python3 scripts/check.py "$env" "$tmp"
  python3 scripts/check_operations.py "$tmp"
  kubeconform -strict -summary -cache "$tmp/cache" -kubernetes-version "$k8s" \
    -schema-location "$tmp/schemas/{{.Group}}-{{.ResourceKind}}-{{.ResourceAPIVersion}}.json" \
    -schema-location default \
    "$tmp"/{payment-service,payment-worker,base,istiod,gateway,monitoring}.yaml \
    "deploy/argocd/$env.yaml" deploy/telemetry monitoring
  # The upstream API server rules reuse a name for disjoint HTTP status classes.
  rules=("$tmp"/rules/*.yaml)
  for file in "$tmp"/platform-rules/*.yaml; do
    case "$file" in
      */monitoring-kube-prometheus-kube-apiserver-availability.rules.yaml)
        promtool check rules --lint=none "$file" ;;
      *) rules+=("$file") ;;
    esac
  done
  promtool check rules --lint-fatal "${rules[@]}"
done
cp scripts/tests/s3.test.yaml "$tmp/rules/"
promtool test rules "$tmp/rules/s3.test.yaml"
