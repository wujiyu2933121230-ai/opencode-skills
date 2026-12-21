#!/usr/bin/env python3
"""Print compressed size, exposed ports and baked ENV of a public ghcr.io image
without pulling it.

Usage:
    python3 image-facts.py ghcr.io/owner/name:tag

Why: deciding whether an image variant contains what you need (a local runtime, a
second service, a UI) should not cost a multi-hundred-MB pull, and
`docker manifest inspect` prints a multi-arch blob that is unreadable in
practice. This walks the registry API directly — anonymous pull token, image
index, platform manifest, config blob — and prints only the facts that change a
deployment decision.

Scope: public ghcr.io images (anonymous token). For other registries or private
images, `docker login` first and adapt the token request below.
"""

from __future__ import annotations

import json
import platform
import sys
import urllib.request

_TIMEOUT = 30
_ACCEPT = (
    "application/vnd.oci.image.index.v1+json,"
    "application/vnd.docker.distribution.manifest.list.v2+json,"
    "application/vnd.oci.image.manifest.v1+json,"
    "application/vnd.docker.distribution.manifest.v2+json"
)
_ARCH = {"x86_64": "amd64", "amd64": "amd64", "aarch64": "arm64", "arm64": "arm64"}


def _get(url: str, token: str | None = None, accept: str | None = None) -> bytes:
    req = urllib.request.Request(url)
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    if accept:
        req.add_header("Accept", accept)
    return urllib.request.urlopen(req, timeout=_TIMEOUT).read()


def image_facts(ref: str) -> dict:
    registry, _, rest = ref.partition("/")
    if not registry or not rest:
        raise ValueError("expected a full ref like ghcr.io/owner/name:tag")
    name, _, tag = rest.rpartition(":")
    if not name:  # no explicit tag
        name, tag = rest, "latest"

    token = json.loads(
        _get(f"https://{registry}/token?scope=repository:{name}:pull&service={registry}")
    )["token"]
    base = f"https://{registry}/v2/{name}"

    man = json.loads(_get(f"{base}/manifests/{tag}", token, _ACCEPT))
    if "manifests" in man:  # multi-arch index -> pick this host's platform
        want = _ARCH.get(platform.machine(), platform.machine())
        match = [m for m in man["manifests"] if m.get("platform", {}).get("architecture") == want]
        if not match:
            have = sorted({m.get("platform", {}).get("architecture", "?") for m in man["manifests"]})
            raise ValueError(f"no {want} manifest in {ref}; available: {', '.join(have)}")
        man = json.loads(_get(f"{base}/manifests/{match[0]['digest']}", token, _ACCEPT))

    cfg = json.loads(_get(f"{base}/blobs/{man['config']['digest']}", token))
    spec = cfg.get("config", {}) or {}
    layers = man.get("layers", [])
    total = sum(layer.get("size", 0) for layer in layers)

    return {
        "ref": f"{registry}/{name}:{tag}",
        "layers": len(layers),
        "compressed_mb": round(total / 1048576, 1),
        "exposed_ports": sorted(spec.get("ExposedPorts") or {}),
        "env": list(spec.get("Env") or []),
        "cmd": spec.get("Cmd") or spec.get("Entrypoint") or [],
    }


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    try:
        facts = image_facts(argv[1])
    except Exception as exc:  # network/auth/parse — report, never guess
        print(f"failed: {exc}", file=sys.stderr)
        return 1

    print(f"image:      {facts['ref']}")
    print(f"platform:   {platform.system().lower()}/{_ARCH.get(platform.machine(), platform.machine())}")
    print(f"compressed: {facts['compressed_mb']} MB ({facts['layers']} layers)")
    print(f"exposed:    {', '.join(facts['exposed_ports']) or '(none declared)'}")
    print(f"cmd:        {' '.join(facts['cmd']) or '(none declared)'}")
    print("env:")
    for key in facts["env"]:
        print(f"  {key}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
