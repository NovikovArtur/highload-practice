"""Generate kubeconform schemas from the installed CRDs and extract rule specs."""
import json
import sys
from pathlib import Path

import yaml

from check import ManifestLoader


def strict_schema(node):
    # Kubernetes maps (additionalProperties) and free-form fields stay open.
    if isinstance(node, dict):
        if node.get("properties") and not node.get("x-kubernetes-preserve-unknown-fields"):
            node.setdefault("additionalProperties", False)
        if node.get("x-kubernetes-int-or-string") is True:
            node["type"] = ["integer", "string"]
        for value in node.values():
            strict_schema(value)
    elif isinstance(node, list):
        for value in node:
            strict_schema(value)


def kubernetes_schemas(folder):
    # kubeconform's default catalog lacks CustomResourceDefinition itself.
    components = json.loads((folder / "apiextensions.json").read_text())["components"]
    strict_schema(components)
    ref = "#/components/schemas/io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1."
    schema = {"components": components, "$ref": ref + "CustomResourceDefinition"}
    (folder / "schemas/apiextensions.k8s.io-customresourcedefinition-v1.json").write_text(json.dumps(schema))
    return components


def schemas(crd, folder, components):
    spec = crd["spec"]
    kind = spec["names"]["kind"].lower()
    for version in spec["versions"]:
        if not version["served"]:
            continue
        schema = version["schema"]["openAPIV3Schema"]
        # TypeMeta and ObjectMeta are implicit in Istio CRDs.
        props = schema["properties"]
        props["apiVersion"] = {"const": f'{spec["group"]}/{version["name"]}'}
        props["kind"] = {"const": spec["names"]["kind"]}
        props["metadata"] = {"$ref": "#/components/schemas/io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta"}
        strict_schema(schema)
        schema["components"] = components
        name = f'{spec["group"]}-{kind}-{version["name"]}.json'
        (folder / name).write_text(json.dumps(schema))


def prepare(folder):
    for name in ("schemas", "rules", "platform-rules"):
        (folder / name).mkdir(exist_ok=True)
    components = kubernetes_schemas(folder)
    inputs = [folder / f"{name}.yaml" for name in ("application", "appproject", "base", "monitoring")]
    for path in [*inputs, *Path("monitoring/rules").rglob("*.yaml")]:
        with path.open() as stream:
            for doc in yaml.load_all(stream, Loader=ManifestLoader):
                if not doc:
                    continue
                if doc["kind"] == "CustomResourceDefinition":
                    schemas(doc, folder / "schemas", components)
                elif doc["kind"] == "PrometheusRule":
                    name = doc["metadata"]["name"]
                    target = "platform-rules" if path in inputs else "rules"
                    # JSON is a YAML subset and preserves quoted PromQL strings.
                    (folder / target / f"{name}.yaml").write_text(json.dumps(doc["spec"]))


if __name__ == "__main__":
    prepare(Path(sys.argv[1]))
