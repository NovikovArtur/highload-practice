#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if ! command -v terraform >/dev/null && [[ -x .terraform/bin/terraform ]]; then
  export PATH="$PWD/.terraform/bin:$PATH"
fi
k8s=1.34.0
istio=$(awk -F'"' '/^  istio_repo / {print $2}' infra/platform/main.tf)
version=$(awk -F'"' '/^  istio_version / {print $2}' infra/platform/main.tf)
crds=https://raw.githubusercontent.com/datreeio/CRDs-catalog/main
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

helm version --short
terraform version
kubeconform -v
for dir in infra/terraform infra/platform; do
  terraform -chdir="$dir" init -backend=false -input=false
  terraform -chdir="$dir" validate
done

for env in dev prod; do
  for app in payment-service payment-worker; do
    chart="deploy/$app"
    values="$chart/values-$env.yaml"
    helm lint "$chart" -f "$values" --kube-version "$k8s"
    helm template "$app" "$chart" -n payments -f "$values" --kube-version "$k8s" |
      kubeconform -strict -summary -kubernetes-version "$k8s" \
        -schema-location default \
        -schema-location "$crds/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
  done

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

for env in dev prod; do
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
    helm template "$release" "$charts/$chart-$version.tgz" \
      --namespace "$ns" --kube-version "$k8s" --include-crds \
      ${args[@]+"${args[@]}"} > "$tmp/$chart.yaml"
    test -s "$tmp/$chart.yaml"
  done
  helm template monitoring kube-prometheus-stack \
    --repo https://prometheus-community.github.io/helm-charts \
    --version 75.15.1 --namespace monitoring --include-crds --kube-version "$k8s" \
    -f "infra/platform/monitoring-values-$env.yaml" > "$tmp/monitoring.yaml"
  python3 scripts/check.py "$env" "$tmp"
done
