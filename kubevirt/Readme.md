# KubeVirt

## Version directories

A cluster changes KubeVirt version by having its `kubevirt` Application's
`spec.source.path` patched from `kubevirt` to `kubevirt/versions/<label>`, the same
mechanism as every other cluster app. The fluid-cloud component registry names the
directory by `artifactKey`, which is the directory name.

The label is compound, `kv<KubeVirt version>-cdi<CDI version>`, because both operators
ship from this one Application and their version numbers do not track each other: the
same KubeVirt can run with a different CDI on each branch. The version users select is
KubeVirt's.

| Directory            | Content                         | Why                                                                   |
| -------------------- | ------------------------------- | --------------------------------------------------------------------- |
| `kv1.4.0-cdi1.62.0`  | dev's `kubevirt/`, byte for byte | Dev's legacy version. Moving a dev cluster to it must change nothing. |

This directory (`kubevirt`) stays as the legacy path: it is what every cluster not yet
moved runs, and what new clusters start on. Do not change its manifests while any cluster
is still on it, or it stops matching its version directory.

A directory that has shipped is immutable: the registry reads a cluster's running version
back from its path, and self-heal applies an edit to every cluster on that path. Add a new
directory and registry row instead.

Each directory holds its own copy of the local manifests, since Kustomize refuses files
from outside the directory it builds. `ci/check.sh` compares which resources each
directory renders, not their content, so check a new directory against the one it was
copied from:

```bash
diff <(kubectl kustomize kubevirt) <(kubectl kustomize kubevirt/versions/kv1.4.0-cdi1.62.0)
```

`prune` is off for KubeVirt, so a resource a version stops rendering stays on the cluster.
Declare it in that directory's `.allowed-removals` after the orphan review in
[ci/README.md](../ci/README.md#orphan-review).

## Software emulation (`useEmulation`)

KubeVirt needs `/dev/kvm` on the nodes. Where the nodes are themselves VMs without
nested virtualization, as on the AWS test clusters, VMs only start with software
emulation turned on. Emulation is slow, so leave it off everywhere else.

It is set per cluster, on the live `KubeVirt` resource. Do not set it in
any `kubevirt-cr.yaml`, here or in a version directory: every cluster on that path would
get it. The `kubevirt` Application
(`.argo-apps/kubevirt.yaml`) ignores this one field, so that sync and self-heal leave
the patched value alone.

### Turn it on for a new cluster

After the `kubevirt` Application has synced:

```bash
kubectl -n kubevirt patch kubevirt kubevirt --type merge \
  -p '{"spec":{"configuration":{"developerConfiguration":{"useEmulation":true}}}}'
```

### Check it

Argo CD does not report a difference in this field, so read it from the cluster. No
output means it is unset, which is off:

```bash
kubectl -n kubevirt get kubevirt kubevirt \
  -o jsonpath='{.spec.configuration.developerConfiguration.useEmulation}'
```

### Turn it off

```bash
kubectl -n kubevirt patch kubevirt kubevirt --type merge \
  -p '{"spec":{"configuration":{"developerConfiguration":{"useEmulation":null}}}}'
```

### Clusters that already exist

Cloud-init installs the Application when a cluster is created and does not update it
afterwards. A cluster created before the ignore rule was added needs it added by hand,
**before** `useEmulation` is patched.

Clusters created from `dev` while Git still set `useEmulation: true` need the rule before
the commit that removes it reaches them. Otherwise the next sync is expected to remove the
field, and new VMs may not start. This has not been tested on a cluster, so do one cluster
first and check it before relying on it for the rest.

1. See what the Application has now. The patch in the next step replaces both lists, so
   add any extra entries to it:

   ```bash
   kubectl -n argocd get application kubevirt \
     -o jsonpath='{.spec.syncPolicy.syncOptions}{"\n"}{.spec.ignoreDifferences}{"\n"}'
   ```

2. Add the rule:

   ```bash
   kubectl -n argocd patch application kubevirt --type merge \
     -p '{"spec":{"ignoreDifferences":[{"group":"kubevirt.io","kind":"KubeVirt","name":"kubevirt","namespace":"kubevirt","jsonPointers":["/spec/configuration/developerConfiguration/useEmulation"]}],"syncPolicy":{"syncOptions":["CreateNamespace=true","RespectIgnoreDifferences=true"]}}}'
   ```

3. After the next sync, [check the value](#check-it). If it has gone, turn it on again
   with the patch above.

A cluster that does not need emulation needs no action: the field is expected to go at its
next sync.
