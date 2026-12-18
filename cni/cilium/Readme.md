# Cilium Helm installation

The build workflow renders this directory directly from `Chart.yaml` and `values.yaml`.
Do not check in a pre-rendered `cilium.yaml`, because it can drift from the chart used
by the build pipeline.

## Render locally

The dependency must be downloaded before rendering a fresh checkout:

```bash
helm dependency build
helm template . -f values.yaml -n kube-system
```

## Review a Cilium version update

For an upstream release, set `version`, `appVersion` and the Cilium dependency version
in `Chart.yaml` to the upstream version. For a configuration fix, follow the
[revision convention](#configuration-revisions).
To inspect changes in the upstream defaults:

```bash
export cilium_version=1.15.17
helm repo add cilium https://helm.cilium.io
helm show values cilium/cilium --version "$cilium_version" \
  | tee "default-values-$cilium_version.yaml"
```

`values-helm-direct.yaml` contains the equivalent values for rendering the upstream
chart directly when comparing it with this wrapper chart:

```bash
helm template cilium/cilium --version "$cilium_version" \
  --values values-helm-direct.yaml --include-crds --namespace kube-system
```

## Version directories

A cluster changes Cilium version by having its `cilium` Application's
`spec.source.path` patched from `cni/cilium` to `cni/cilium/versions/<version>`, the
same mechanism as every other cluster app. Each directory is its own wrapper chart
(`Chart.yaml` + `values.yaml`). The fluid-cloud component registry names it by
`artifactKey`, which is the directory name.

This directory (`cni/cilium`) stays as the legacy path. On each branch it is the
version every cluster not yet moved runs, and what new clusters bootstrap from until
genesis uses the per-version artifact. Do not change it while any cluster is still on
it. `.helmignore` keeps `versions/` out of its chart.

| Directory  | Content                                     | Why                                                             |
| ---------- | ------------------------------------------- | --------------------------------------------------------------- |
| `1.12.5`   | production's `cni/cilium`, byte for byte    | Production's legacy version and the revert target of its first step. Renders the same as that path. |
| `1.12.19`  | as 1.12.5, chart bumped                     | The 1.12 chart has no `MTU` value, so the MTU stays an agent argument. |
| `1.13.18`  | `MTU: 1500`                                 | From 1.13 the chart writes `mtu` into `cilium-config`.            |
| `1.14.19`  | `MTU: 1500`                                 |                                                                 |
| `1.15.17`  | dev's `cni/cilium`, byte for byte           | Dev's legacy version. Moving a dev cluster to it must change nothing. |

Every directory is promoted to `production` unchanged, so its content has to be right
on both branches. Dev registers only 1.15.17, and the older directories are unused
there.

A directory that has shipped is immutable: the registry reads a cluster's running
version back from its path, so changing the content under an existing name changes what
that version means for every cluster on it. Re-cut under a new directory name and
registry row instead.

### Configuration revisions

To fix values such as MTU without upgrading Cilium, copy the shipped directory to
`<upstream>-<N>`. Start at 1 and increment for each fix, without leading zeros.
For example, copy `1.14.19` to `1.14.19-1`, update the values in the copy and set both
wrapper fields (`version` and `appVersion`) to `1.14.19-1`. Keep the `cilium` dependency
at `1.14.19`. CI publishes both artifacts separately.

In fluid-cloud, use the full directory name as the version label and `artifactKey`.
Keep the upstream major, minor, patch and `ruleKey` (here `1.14`) so the same-minor
transition applies. Set the registry ordering field `prerelease` to `revision.0`
for the original and `revision.N` for each fix. A null original would sort above
its fixes. Verify the order before enabling a revision, for example
`1.14.19 < 1.14.19-1 < 1.14.19-2 < 1.14.19-10 < 1.14.20`.

### Transitions

One minor at a time, as the Cilium upgrade guide requires:

```
1.12 → 1.13 → 1.14 → 1.15     (plus a self-transition within each minor)
```

They are recorded in the fluid-cloud registry as `ComponentTransitions` keyed by rule
key (`1.12`, `1.13`, …), each `disruptionClass: cni-restart`, `disruptionVerified: false`
until a cluster has proved otherwise. A missing row is a forbidden skip, which is what
stops 1.12 → 1.14.

### What each step leaves behind

`prune` is off for Cilium, so a resource a version stops rendering stays on the
cluster. Each directory's `.allowed-removals` lists those resources with the review:

- **1.12 → 1.13** adds the `cilium-config-agent` Role and RoleBinding.
- **1.13 → 1.14** stops rendering `hubble-ca-secret`. From 1.14 hubble certs are
  signed by the common `cilium-ca`. The old Secret is left behind, unused.
- **1.14 → 1.15** switches hubble TLS from Helm-generated Secrets to the certgen
  CronJob (`tls.auto.method: cronJob`), so Secrets stop being part of the render.
  certgen runs with `--ca-reuse-secret`, so it adopts the existing `cilium-ca`.
- **Moving back below 1.15** leaves the certgen CronJob running against Secrets that
  Helm now renders. Delete the `hubble-generate-certs` objects by hand as part of the
  revert.

### `cni.exclusive`

Every directory must render `cni-exclusive=false`. The chart defaults to exclusive, and
an exclusive Cilium removes Multus' CNI config, so VMs lose their secondary (layer-2)
interfaces. `ci/check.sh` checks every render, including this legacy path
(`cniExclusive: false` in `ci/app-policy.yaml`).

### Bootstrap artifacts

Genesis applies raw Cilium before ArgoCD exists, so CI renders one artifact per
directory, published at `fluid-kube/<branch>/cilium/<directory>.yaml`. The legacy
`fluid-kube/<branch>/cilium.yaml` is still published from this directory. Both come
from `ci/cilium-artifacts.sh`.

The bucket is public, so the artifacts carry no Secrets. Before 1.15 every render
generates the cilium and hubble CA keys. A cluster gets its own when ArgoCD first syncs
`cilium`, and until then the agent runs and waits for the hubble cert files.
