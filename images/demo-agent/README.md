# demo-agent image: the demo's Python packages, pre-installed

For an air-gapped cluster, build this image once where PyPI is reachable, push it to the site's
mirror registry, and point `IMAGE` at it in `demo.env`. The demo's probe pods then import-check
first and skip `pip install` entirely, so no pod needs PyPI.

## Build and push

```console
podman login <mirror-registry>
podman build -t <mirror-registry>/demo-agent:1 images/demo-agent
podman push <mirror-registry>/demo-agent:1
```

Then in `demo.env`:

```console
IMAGE=<mirror-registry>/demo-agent:1
```

The packages and their pinned versions are in `requirements.txt` next to this Containerfile;
bump them there when the demo's packages move on. The base image (`ubi9/python-312`) already
runs as non-root, and nothing here changes that.

The other air-gapped option is an internal PyPI mirror instead of an image: set
`PIP_INDEX_URL` (and `PIP_TRUSTED_HOST` if the mirror's TLS certificate is not trusted) in
`demo.env`. Pick whichever the site has; the image is the stronger guarantee, because the
imports are checked at run time either way.

## FIPS note (our assessment, not a Red Hat statement)

On a FIPS-enabled cluster this image is not FIPS-compliant: `spiffe` pulls in `grpcio`, which
bundles its own BoringSSL and does its TLS inside the wheel, outside the node's FIPS-validated
OpenSSL module. The image builds, and the demo runs on a FIPS cluster, but the TLS those
libraries perform is not covered by the FIPS validation.
