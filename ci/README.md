# CI policy checks

Run everything locally before pushing:

```sh
bash ci/tests/run.sh    # proves the checks can actually fail
bash ci/check.sh        # the checks themselves
bash ci/check.sh cni cni/cilium helm kube-system cilium   # the cni-exclusive lint alone
bash ci/cilium-artifacts.sh /tmp/artifacts                 # the Cilium bootstrap artifacts
```

Needs `kubectl`, `yq`, and `helm` for helm-rendered apps. Works from Git Bash on
Windows.

Helm charts are copied into the check's temporary work directory before
`helm dependency build` runs, so local checks do not leave `Chart.lock` or
`charts/` under the source chart.

`ci/tests/run.sh` covers five groups:

- the checked-in render fixtures, which pin the identity format byte for byte against a
  `.allowed-removals` file;
- whole-repo cases built at run time under `FLUID_REPO_ROOT`, which pin behaviour where
  the precondition is the point of the case;
- the helm path, via a stub `helm` in `ci/tests/bin`, so the arguments and the legacy
  entry file are testable without a network or a real chart;
- the cni-exclusive lint, through the same stub. A chart's `.stub-raw` is emitted
  verbatim, which lets each case render the setting in each form the chart has used;
- `cilium-artifacts.sh`, through the same stub: no Secret reaches an artifact, and a
  version directory that disagrees with its chart fails.

Exit `0` clean, `1` a policy violation, `2` broken tooling or a repo the checks could
not read — a directory that will not render, a manifest yq cannot parse, a missing
binary. The last two are separate on purpose: a check that never ran must not be
reportable as a check that found nothing. A `2` means part of the sweep was skipped,
so it outranks a `1` even when both happened.

## `app-policy.yaml`

Classifies every Application in `.argo-apps/`. One file so the answer is stated once:
CI asserts the manifests against it, and the fluid-cloud version registry seeds from
the same list, without either side needing the other's access.

`check.sh` asserts:

- **Every entry's schema, on every run.** Field values are checked against their
  allowed sets and unknown keys are rejected, because a misspelled key reads as absent
  — `compareLagacy: false` is `compareLegacy: true`. This runs unconditionally: gating
  it behind "the app has a `versions/` directory" would leave every app without one
  unchecked.
- **`prune` matches the classification**, in both directions. An Application with no
  entry fails, and an entry with no Application fails — a stale classification is how
  a file like this stops being believed.
- **`sync: manual` matches the manifest.** An entry marked `sync: manual` is for an
  Application with no `syncPolicy.automated` block, synced only by hand. It must not
  declare `prune`, since nothing prunes automatically, and the check fails if the
  manifest has an automated block. Without `sync: manual`, a missing automated block
  is a prune mismatch as before, so neither side can drift silently.
- **`spec.source.path` exists in the repo.** A dead path only ever surfaces as a
  ComparisonError inside a cluster, so nothing catches it here otherwise. The calico
  Application pointed at a directory moved in early 2023 and went unnoticed for two
  and a half years.
- **The policy `path` equals that `spec.source.path`.** The render check is keyed off
  the policy value, so a stale one fails nothing — it silently stops checking that
  app. Renaming a directory and updating only the Application manifest is enough to
  do it.
- **Application manifests use the `.yaml` extension.** A `.yml` file fails explicitly
  instead of being silently skipped by the policy and prune checks.
- **No versioned directory renders a subset.** Each `versions/<ver>/` must render at
  least the resources its siblings and the pre-versions path do, and must render at
  least one resource — `kubectl kustomize` exits 0 on a kustomization that resolves to
  nothing, so an empty version would otherwise report `ok`.
- **`cniExclusive: false` apps never render an exclusive CNI.** Every render of the app,
  both the pre-versions path and each `versions/<ver>/`, must carry
  `cni-exclusive=false`. A render with no setting fails too, because Cilium's chart
  defaults to exclusive. An exclusive Cilium removes Multus' config, and VMs lose
  their secondary interfaces with nothing failing until one is needed. The check
  reads the rendered output, not `values.yaml`, because the chart has moved the
  setting between versions: an agent argument in 1.12, the `cni-install.sh` postStart
  in 1.13, `cilium-config` from 1.14. Unlike the subset check, it runs whether or not
  the app has a `versions/` directory. It reuses the renders the subset check already
  made, so the chart is rendered once per run. Only `false` is accepted as a value, and
  every rendered value is read: Cilium parses it as a Go bool, so `1` or a bare
  `--cni-exclusive` beside a `false` still fails.

`renderer` is `kustomize` unless stated, and selects the file treated as the
pre-versions render: `kustomization.yaml` for kustomize, `Chart.yaml` for helm. Keyed
off `kustomization.yaml` alone, a helm app's legacy path was skipped and a version short
of it read as `ok`.

`compareLegacy` must be written as literally `true` or `false`. yq v4 follows YAML 1.2,
where `no`, `off` and `0` are plain strings, and one of those would quietly switch a
comparison back on for an app that had opted out.

The destination namespace is read from the Application's
`spec.destination.namespace`, which is what ArgoCD renders with. For Kustomize it is
applied through the namespace transformer to resources that omit
`metadata.namespace`, while an explicit namespace and `Namespace` objects are
preserved. The transformer leaves built-in cluster-scoped kinds unchanged, but it
cannot use ArgoCD's live API discovery to identify the scope of every custom resource.
A cluster-scoped custom resource unknown to Kustomize may therefore appear with the
destination namespace in its computed identity. Both sides of a comparison are
rendered the same way, so this limitation does not change the subset verdict, but that
identity is not the exact one ArgoCD tracks. For Helm the destination namespace is
passed with `-n`. It is deliberately not restated in the policy: it lands in the
rendered identities, and a second copy is a second thing to keep in step. For the same
reason the Helm render passes `--include-crds` and the Application name as the release
name.

An entry marked `review: pending` records a classification nobody has decided yet. The
value there is what CI enforces today, not a settled position.

## Legacy version directories

Each app below has a version directory holding exactly what its legacy path runs on `dev`,
so the fluid-cloud registry can name that version. Moving a dev cluster to it must change
nothing.

| Legacy path              | Version directory                        |
| ------------------------ | ---------------------------------------- |
| `argocd`                 | `argocd/versions/2.14.12`                |
| `cluster-network-addons` | `cluster-network-addons/versions/0.85.0` |
| `cni/cilium`             | `cni/cilium/versions/1.15.17`            |
| `contour`                | `contour/versions/1.23.2`                |
| `fluid-telemetry`        | `fluid-telemetry/versions/0.165.0`       |
| `kubevirt`               | `kubevirt/versions/kv1.4.0-cdi1.62.0`    |
| `longhorn`               | `longhorn/versions/1.4.0`                |
| `metallb`                | `metallb/versions/0.13.7`                |
| `metrics-server`         | `metrics-server/versions/0.7.0`          |

`fluid-telemetry` is named by its OpenTelemetry Collector version: the image tags in
`values.yaml` and `appVersion` in `Chart.yaml`, not the chart's own `version`.

- **A directory that has shipped is immutable.** Self-heal applies an edit to every cluster
  on that path. Add a new directory and registry row instead.
- **Do not change a legacy path while any cluster is still on it**, or it stops matching
  its version directory.

`check.sh` compares which resources each directory renders, not their content. To compare
the content of a Kustomize app, expect no output from:

```bash
diff <(kubectl kustomize metallb) <(kubectl kustomize metallb/versions/0.13.7)
```

## Why a version may not render a subset

ArgoCD deletes what a source path stops rendering. A cluster moving from one version
directory to another that omits a resource has that resource deleted — for `kubevirt`
that is the operator and the CRs, and therefore every VM.

Since any cluster may move between any two versions, the safe rule is that all
versions of an app render the same resource set, and every deliberate exception is
written down.

## Declaring what a version does not render

`check.sh` names the version directory that is short of something and prints each
identity in exactly the form to paste into that version's `.allowed-removals`:

```
apiVersion|kind|namespace|name
```

Copy the identity printed by the check exactly. `-` means the namespace is unset and is
normally used for built-in cluster-scoped resources. A cluster-scoped custom resource
that Kustomize cannot identify may instead show the destination namespace, as described
above.

This fires in **two** directions, and the second one catches people out:

- **A new version removes a resource.** The new version fails. Declare it there.
- **A new version adds a resource.** The *older* versions fail, because each of them
  now renders less than its sibling does. Declare it in each older version.

The second is not a false positive. Version directories are not a timeline — a cluster
can move from the new version back to an older one, and when it does, the resource that
older version never rendered is exactly what gets pruned. Declaring it says that path
has been thought about.

Either way the entry describes the same thing: a resource that stays behind on a
cluster which lands on this version having previously run a sibling that had it. So the
orphan review below applies to both.

An entry that matches nothing anything renders fails too. It exempts no resource, so it
is not a hole — but the file is the record of a completed review, and an entry left
behind after the version it was written for is gone is the case where that record has
stopped being true. Same reasoning as the stale-classification check above.

## Orphan review

Turning `prune` off trades a loud deletion for a silent accumulation, so a resource a
new version stops rendering now **stays on every cluster already running it**, forever.
Before shipping a version change to any app with `prune: false`, work through what the
old version rendered and the new one does not:

1. **Validating and mutating webhooks first.** These fail closed. A webhook object that
   outlives its backing service blocks *every* API operation on its resource type,
   cluster-wide — a far worse outcome than the deletion prune was avoiding. If a
   webhook is being removed, it must be deleted by hand as part of the rollout, not
   left behind.
2. **CRDs.** Orphaned CRDs keep their stored objects alive and can block a later
   reinstall that defines the same names differently.
3. **Everything else** — Deployments, Services, RBAC. Usually harmless, but a
   controller still running from an old version can fight the new one.

Record the outcome in `.allowed-removals` next to the version that drops them, so the
review is visible in the same diff as the change it justifies.

## Cilium bootstrap artifacts

Genesis applies raw Cilium before ArgoCD exists, so `build.yaml` publishes rendered
manifests through `ci/cilium-artifacts.sh`: `cilium.yaml` from `cni/cilium`, and
`cilium/<dir>.yaml` from each `cni/cilium/versions/<dir>/`. The validate job runs the
same script, so a problem fails the pull request rather than the publish.

- **No Secret is published.** The bucket is public, and before 1.15 each render
  generates the cilium and hubble CA keys (`tls.auto.method: helm`). Leaving them out
  costs nothing: ArgoCD renders each cluster its own when it first syncs, and the agent
  starts without them, waiting for the hubble cert files.
- **A version directory must match its chart.** The directory name is the version the
  registry reads back, so `version` and `appVersion` must match it exactly. The
  `cilium` dependency must match the upstream version without the optional
  [configuration revision](../cni/cilium/Readme.md#configuration-revisions) suffix.
