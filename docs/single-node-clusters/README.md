# Single-node clusters

Some apps run two replicas that must be on different nodes. On a single-node cluster the
second replica stays Pending, so the app never becomes healthy.

| App            | What to do                                                             |
| -------------- | ---------------------------------------------------------------------- |
| metrics-server | New clusters: nothing. Existing clusters: one manual step, as below.     |
| cilium         | Set the operator to one replica on that cluster, as below.             |

## metrics-server

Git only prefers different nodes, so both replicas can share one. A cluster that ran the
older version, which required different nodes, gets stuck when it picks up this change:
Kubernetes applies the old pod's rule to the new pods too, so they stay Pending.

If that happens, run this once. `kubectl top` and autoscaling metrics are unavailable
while it runs:

```bash
kubectl -n kube-system scale deployment metrics-server --replicas=0
kubectl -n kube-system wait --for=delete pod -l k8s-app=metrics-server --timeout=60s
kubectl -n kube-system scale deployment metrics-server --replicas=2
kubectl -n kube-system rollout status deployment metrics-server
```

With Self Heal on, Argo CD may scale it back to 2 first, which is fine. Do not rely on
deleting the old pod instead: its ReplicaSet can recreate it before the new pods are
scheduled.

## Cilium operator

Both operator replicas use the same host port, so they can never share a node. Set the
replica count per cluster, on the live `cilium` Application. Do not set it in
`cni/cilium`: every cluster on the branch would lose its standby operator.

Only the operator Deployment changes (its replica count and rolling-update limit). The
agents, which carry the network traffic, are not changed. This has not been tested on a
cluster yet, so check the first one closely.

### Set one replica

1. See whether the Application already has Helm parameters. No output means it has none.
   The patch in the next step replaces the whole list, so add any existing entries to it:

   ```bash
   kubectl -n argocd get application cilium \
     -o jsonpath='{.spec.source.helm.parameters}'
   ```

2. Add the override:

   ```bash
   kubectl -n argocd patch application cilium --type merge \
     -p '{"spec":{"source":{"helm":{"parameters":[{"name":"cilium.operator.replicas","value":"1"}]}}}}'
   ```

With AutoSync on, Argo CD applies it by itself. Otherwise, sync the `cilium` app.

### Check it

The Deployment should show `1/1`, and the app should be Synced and Healthy:

```bash
kubectl -n kube-system get deployment cilium-operator
kubectl -n argocd get application cilium
```

### Go back to two replicas

Do this once the cluster has a second node that is Ready. This removes every Helm parameter
on the Application, so if step 1 shows any others, patch the list to keep those instead:

```bash
kubectl -n argocd patch application cilium --type merge \
  -p '{"spec":{"source":{"helm":{"parameters":null}}}}'
```

The Deployment should then show `2/2`, with the pods on different nodes:

```bash
kubectl -n kube-system get pods -l io.cilium/app=operator -o wide
```
