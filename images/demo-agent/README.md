# demo-agent image: the demo's Python packages, pre-installed

For an air-gapped cluster, build this image once where PyPI is reachable, push it to the site's
mirror registry, and point `IMAGE` at it in `demo.env`. The demo's probe pods then import-check
first and skip `pip install` entirely, so no pod needs PyPI.

The image is also REQUIRED for sandbox mode (`DEMO_SANDBOX=true` in `demo.env`, or
`demo-trace.sh --sandbox`): the sandbox egress fence blocks pip/PyPI, so the packages must already
be in the image. Both demo scripts stop with a clear message while `IMAGE` is unset or still the
plain `ubi9/python-312` base.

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

## Build in the cluster

When no workstation can build the image, OpenShift can: a binary docker build in the agents'
namespace. The build pod needs PyPI (it runs outside the sandbox fence; on a fully disconnected
cluster use the `podman build` above on a connected host instead) — what matters is that the
finished image lands in the cluster's registry:

```console
oc new-build --strategy=docker --binary --name=demo-agent -n $AGENT_NAMESPACE
oc patch bc demo-agent -n $AGENT_NAMESPACE --type merge -p \
  '{"spec":{"strategy":{"dockerStrategy":{"dockerfilePath":"Containerfile"}}}}'
oc start-build demo-agent -n $AGENT_NAMESPACE --from-dir=images/demo-agent --follow
```

`--from-dir` ships this directory as the build context, and the patch points the build at the
`Containerfile` inside it (a binary docker build looks for a `Dockerfile` by default). When the
build finishes, set in `demo.env`:

```console
IMAGE=image-registry.openshift-image-registry.svc:5000/$AGENT_NAMESPACE/demo-agent:latest
```

(the cluster-internal registry; push the image on to the site's mirror registry too when other
clusters need it).

Why the `--chown=1001:0` on the COPY is needed: the base image (`ubi9/python-312`) runs as UID
1001, and a build's RUN steps run as that user, while a file copied without `--chown` is owned by
`root:root` — the live in-cluster build failed at the `pip` step until the COPY carried
`--chown=1001:0`, which gives the file to the build user.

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
