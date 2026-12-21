import json
import re
import sys
from pathlib import Path

import yaml


class ManifestLoader(getattr(yaml, "CSafeLoader", yaml.SafeLoader)):
    """В схемах Prometheus знак равенства встречается как строка без кавычек."""


ManifestLoader.add_constructor("tag:yaml.org,2002:value", ManifestLoader.construct_scalar)


def check_vars(env):
    for root in (Path("infra/terraform"), Path("infra/platform")):
        source = (root / "main.tf").read_text()
        types = dict(re.findall(r'variable "(\w+)" { type = (\S+) }', source))
        values = {}
        for line in (root / "envs" / f"{env}.tfvars").read_text().splitlines():
            key, value = line.split("=", 1)
            values[key.strip()] = json.loads(value)
        assert values.keys() == types.keys(), root
        for key, value in values.items():
            assert type(value) is {"string": str, "number": int, "list(string)": list}[types[key]], key
            if isinstance(value, list):
                assert all(isinstance(item, str) for item in value)
        assert values["env"] == env
        if root.name == "terraform":
            cloud = values
            assert len(cloud["zones"]) == (3 if env == "prod" else 1)
            assert cloud["nodes_per_zone"] == 1
            assert cloud["db_disk_gb"] == (2048 if env == "prod" else 10)
        else:
            location = cloud["region"] if env == "prod" else cloud["zones"][0]
            assert values["context"] == f'gke_{cloud["project"]}_{location}_payments-{env}'
            assert values["monitoring_values"] == f"monitoring-values-{env}.yaml"


def check_charts(env, folder):
    manifests = {}

    def resources(chart, kind):
        if chart not in manifests:
            with (folder / f"{chart}.yaml").open() as stream:
                manifests[chart] = list(yaml.load_all(stream, Loader=ManifestLoader))
        return [doc for doc in manifests[chart] if doc and doc.get("kind") == kind]

    assert resources("base", "CustomResourceDefinition")
    for chart in ("istiod", "gateway"):
        deployment, = resources(chart, "Deployment")
        assert deployment["spec"].get("replicas", 1) == (3 if env == "prod" else 1)
        if env == "prod":
            assert deployment["spec"]["template"]["spec"]["topologySpreadConstraints"]
    assert any(s["spec"]["type"] == "LoadBalancer" for s in resources("gateway", "Service"))
    names = {obj["spec"]["names"]["kind"] for obj in resources("monitoring", "CustomResourceDefinition")}
    assert {"Prometheus", "ServiceMonitor", "PodMonitor", "PrometheusRule"} <= names
    assert any("operator" in d["metadata"]["name"] for d in resources("monitoring", "Deployment"))
    prom, = resources("monitoring", "Prometheus")
    spec = prom["spec"]
    assert spec["retention"] == ("32d" if env == "prod" else "7d")
    for kind in ("podMonitor", "rule"):
        assert spec[kind + "Selector"]["matchLabels"] == {"release": "monitoring"}
        assert spec[kind + "NamespaceSelector"] == {}
    assert spec["alerting"]["alertmanagers"][0]["name"] == "alertmanager"
    gateway, = resources("gateway", "Deployment")
    pod = gateway["spec"]["template"]
    assert pod["metadata"]["labels"]["istio"] == "ingressgateway"
    assert any(p["name"] == "http-envoy-prom" and p["containerPort"] == 15090
               for p in pod["spec"]["containers"][0]["ports"])
    claim = prom["spec"]["storage"]["volumeClaimTemplate"]["spec"]
    assert claim["resources"]["requests"]["storage"] == ("100Gi" if env == "prod" else "10Gi")
    print(env, "OK")


if __name__ == "__main__":
    check_vars(sys.argv[1])
    check_charts(sys.argv[1], Path(sys.argv[2]))
