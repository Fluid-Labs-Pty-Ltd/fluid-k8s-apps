#!/usr/bin/env bash
#
# Fixture tests for ci/check.sh and ci/cilium-artifacts.sh.
#
# These exist because most of what check.sh asserts is inert until some condition holds
# — an app grows a versions/ directory, a policy entry goes stale, a manifest stops
# parsing. Without them the script reports green on every build while never having
# checked anything, which is indistinguishable from working.
#
#   bash ci/tests/run.sh

set -uo pipefail

CI=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FIXTURES=$CI/tests/fixtures
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
rc=0

report() { # ok|fail description output
    if [[ $1 == ok ]]; then
        echo "ok    $2"
    else
        echo "FAIL  $2"
        sed 's/^/      /' <<< "$3"
        rc=1
    fi
}

# Asserting the exit code alone pins very little: a failure naming the wrong version
# directory, or a policy error raised for the wrong reason, keeps every test green. Each
# case therefore also states substrings the output has to carry.
check() { # want-exit description output status [expected-substring...]
    local want=$1 desc=$2 out=$3 status=$4; shift 4
    local pat
    if [[ $status -ne $want ]]; then
        report fail "$desc — expected exit $want, got $status" "$out"
        return
    fi
    for pat in "$@"; do
        if ! grep -qF -- "$pat" <<< "$out"; then
            report fail "$desc — output does not mention '$pat'" "$out"
            return
        fi
    done
    report ok "$desc" ""
}

# ------------------------------------------------- render fixtures (checked in)

# These stay on disk because they pin a byte contract: what ids() emits has to match
# what a .allowed-removals file declares, character for character.
render_case() { # want-exit fixture description [expected-substring...]
    local want=$1 fixture=$2 desc=$3; shift 3
    local out status
    out=$(bash "$CI/check.sh" render "$FIXTURES/$fixture" kustomize true 2>&1)
    status=$?
    check "$want" "$desc" "$out" "$status" "$@"
}

echo "-- render"

render_case 0 identical         "versions rendering the same set pass" \
    "ok    $FIXTURES/identical/versions/v1" \
    "ok    $FIXTURES/identical/versions/v2"

render_case 1 subset            "a version dropping a resource fails" \
    "ok    $FIXTURES/subset/versions/v1" \
    "FAIL  $FIXTURES/subset/versions/v2 renders a subset" \
    "v1|ConfigMap|-|beta"

render_case 1 subset-vs-legacy  "a version dropping a resource the legacy path has fails" \
    "FAIL  $FIXTURES/subset-vs-legacy/versions/v1 renders a subset" \
    "v1|ConfigMap|-|beta"

render_case 1 forward-addition  "a version whose sibling adds a resource fails, with no legacy path" \
    "FAIL  $FIXTURES/forward-addition/versions/v1 renders a subset" \
    "ok    $FIXTURES/forward-addition/versions/v2" \
    "v1|ConfigMap|-|beta"

render_case 0 declared-removal  "a removal declared in .allowed-removals passes" \
    "ok    $FIXTURES/declared-removal/versions/v1" \
    "ok    $FIXTURES/declared-removal/versions/v2"

render_case 1 stale-allowed     "an .allowed-removals entry matching nothing fails" \
    "FAIL  $FIXTURES/stale-allowed/versions/v2: .allowed-removals declares identities nothing renders" \
    "v1|ConfigMap|-|ghost"

render_case 1 empty-versions    "a versions/ directory holding no versions fails" \
    "FAIL  $FIXTURES/empty-versions/versions/ exists but contains no version directories"

render_case 1 empty-render      "a version rendering nothing fails" \
    "FAIL  $FIXTURES/empty-render/versions/v1 renders no resources"

# ArgoCD supplies spec.destination.namespace only as the default for namespaced
# resources which omit metadata.namespace. A version that makes that same namespace
# explicit is therefore the same resource, not a remove-and-add pair.
D=$TMP/kustomize-default-namespace
mkdir -p "$D/versions/v1" "$D/versions/v2"
cat > "$D/versions/v1/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
EOF
cat > "$D/versions/v1/configmap.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: config
EOF
cat > "$D/versions/v2/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - configmap.yaml
EOF
cat > "$D/versions/v2/configmap.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: config
  namespace: kube-system
EOF
out=$(bash "$CI/check.sh" render "$D" kustomize false kube-system app 2>&1)
status=$?
check 0 "an omitted namespace equals the Application destination namespace" \
    "$out" "$status" \
    "ok    $D/versions/v1" \
    "ok    $D/versions/v2"

# The destination namespace is a default, not an override. An explicitly different
# namespace must remain a different resource identity.
sed 's/namespace: kube-system/namespace: other/' \
    "$D/versions/v2/configmap.yaml" > "$D/versions/v2/configmap-other.yaml"
mv "$D/versions/v2/configmap-other.yaml" "$D/versions/v2/configmap.yaml"
out=$(bash "$CI/check.sh" render "$D" kustomize false kube-system app 2>&1)
status=$?
check 1 "an explicit non-destination namespace remains distinct" \
    "$out" "$status" \
    "v1|ConfigMap|kube-system|config" \
    "v1|ConfigMap|other|config"

# Namespace resources are cluster-scoped. Sending them through Kustomize's namespace
# transformer renames them instead of defaulting metadata.namespace, so two distinct
# Namespaces would be renamed to the same destination namespace and collide.
D=$TMP/kustomize-multiple-namespaces
mkdir -p "$D/versions/v1"
cat > "$D/versions/v1/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - namespaces.yaml
EOF
cat > "$D/versions/v1/namespaces.yaml" <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: cdi
---
apiVersion: v1
kind: Namespace
metadata:
  name: kubevirt
EOF
out=$(bash "$CI/check.sh" render "$D" kustomize false kubevirt app 2>&1)
status=$?
check 0 "multiple Namespace resources are not renamed to the destination namespace" \
    "$out" "$status" \
    "ok    $D/versions/v1"

# ------------------------------------------------------ whole-repo cases (built)

# Built here rather than checked in: these pin behaviour, not a byte format, and the
# precondition is the whole point of each case — an assertion that only fires once an
# app has a versions/ directory is how the policy schema went unchecked. Writing the
# repo next to the assertion keeps that visible.

repo() { # name  -> prints root, creates ci/app-policy.yaml dir and .argo-apps/
    local root=$TMP/$1
    mkdir -p "$root/ci" "$root/.argo-apps"
    printf '%s' "$root"
}

app_manifest() { # root name path [namespace] [prune]
    mkdir -p "$1/.argo-apps"
    cat > "$1/.argo-apps/$2.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $2
spec:
  destination:
    namespace: ${4:-kube-system}
  source:
    path: $3
  syncPolicy:
    automated:
      prune: ${5:-true}
      selfHeal: true
EOF
    mkdir -p "$1/$3"
}

repo_case() { # want-exit root description [expected-substring...]
    local want=$1 root=$2 desc=$3; shift 3
    local out status
    out=$(FLUID_REPO_ROOT=$root bash "$CI/check.sh" 2>&1)
    status=$?
    check "$want" "$desc" "$out" "$status" "$@"
}

echo "-- policy and manifests"

# The last key in the policy used to be dropped from both loops that read it, so the
# last app was exempt from the stale-classification check and from the render check.
R=$(repo last-app)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  aaa:
    path: aaa
    risk: low
    prune: true
    rationale: fixture
  zzz-last:
    path: zzz-last
    risk: low
    prune: true
    rationale: fixture
EOF
app_manifest "$R" aaa aaa
mkdir -p "$R/zzz-last"
repo_case 1 "$R" "the last policy entry is not exempt from the stale check" \
    "FAIL  zzz-last: in ci/app-policy.yaml but has no .argo-apps manifest"

R=$(repo path-mismatch)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: renamed
    risk: low
    prune: true
    rationale: fixture
EOF
app_manifest "$R" app actual
mkdir -p "$R/renamed"
repo_case 1 "$R" "a policy path that differs from spec.source.path fails" \
    "FAIL  app: ci/app-policy.yaml path 'renamed' does not match spec.source.path 'actual'"

# A manifest nobody can parse is a repo the checks could not read, not a policy
# violation — it has to reach exit 2, or a green-looking 1 hides an unchecked file.
R=$(repo malformed-manifest)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    prune: true
    rationale: fixture
EOF
app_manifest "$R" app app
printf 'apiVersion: v1\nkind: Application\nmetadata:\n\tname: broken\n' > "$R/.argo-apps/broken.yaml"
repo_case 2 "$R" "a manifest yq cannot parse exits 2, not 1" \
    "error: broken.yaml: yq could not read it"

# The repository convention is .yaml. Silently ignoring .yml would let an Application
# bypass its policy, prune and source-path checks.
R=$(repo yml-manifest)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    prune: true
    rationale: fixture
EOF
app_manifest "$R" app app
cat > "$R/.argo-apps/unvalidated.yml" <<'EOF'
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: unvalidated
spec:
  source:
    path: unvalidated
  syncPolicy:
    automated:
      prune: false
EOF
repo_case 1 "$R" ".yml Application manifests are rejected rather than skipped" \
    "FAIL  unvalidated.yml: Application manifests must use the .yaml extension"

# No app in these has a versions/ directory — the state the real repo is in, and the
# state in which none of the schema was validated.
policy_repo() { # name < policy-body
    local root; root=$(repo "$1")
    cat > "$root/ci/app-policy.yaml"
    app_manifest "$root" app app
    printf '%s' "$root"
}

R=$(policy_repo bad-renderer <<'EOF'
version: 1
applications:
  app:
    path: app
    renderer: helmm
    risk: low
    prune: true
    rationale: fixture
EOF
)
repo_case 1 "$R" "an invalid renderer fails with no versions/ present" \
    "FAIL  app: ci/app-policy.yaml renderer 'helmm' is not one of"

R=$(policy_repo bad-compare-legacy <<'EOF'
version: 1
applications:
  app:
    path: app
    compareLegacy: no
    risk: low
    prune: true
    rationale: fixture
EOF
)
repo_case 1 "$R" "compareLegacy: no fails with no versions/ present" \
    "FAIL  app: ci/app-policy.yaml compareLegacy must be true or false, got 'no'"

R=$(policy_repo unknown-key <<'EOF'
version: 1
applications:
  app:
    path: app
    compareLagacy: false
    risk: low
    prune: true
    rationale: fixture
EOF
)
repo_case 1 "$R" "a misspelled policy key is rejected" \
    "FAIL  app: ci/app-policy.yaml has unknown key 'compareLagacy'"

R=$(policy_repo bad-risk <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: catastrophic
    prune: true
    rationale: fixture
EOF
)
repo_case 1 "$R" "an unknown risk class is rejected" \
    "FAIL  app: ci/app-policy.yaml risk 'catastrophic' is not one of"

R=$(policy_repo no-prune <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    rationale: fixture
EOF
)
repo_case 1 "$R" "a policy entry with no prune value is rejected" \
    "FAIL  app: ci/app-policy.yaml declares no prune value"

# sync: manual — an Application with no automated block, synced by hand. It has no
# prune setting, so the policy must not claim one, and the manifest must really be
# manual.
manual_manifest() { # root name path
    mkdir -p "$1/.argo-apps" "$1/$3"
    cat > "$1/.argo-apps/$2.yaml" <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: $2
spec:
  destination:
    namespace: manual-ns
  source:
    path: $3
  syncPolicy:
    syncOptions:
      - CreateNamespace=true
EOF
}

R=$(repo manual-sync)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    sync: manual
    rationale: fixture
EOF
manual_manifest "$R" app app
repo_case 0 "$R" "a sync: manual app with no automated block passes without a prune value" \
    "ok    app: sync=manual"

R=$(repo manual-sync-automated)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    sync: manual
    rationale: fixture
EOF
app_manifest "$R" app app
repo_case 1 "$R" "a sync: manual app whose manifest has an automated block fails" \
    "FAIL  app: has spec.syncPolicy.automated, ci/app-policy.yaml requires sync: manual"

R=$(repo manual-sync-prune)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    sync: manual
    prune: false
    rationale: fixture
EOF
manual_manifest "$R" app app
repo_case 1 "$R" "a sync: manual policy entry that also declares prune is rejected" \
    "FAIL  app: ci/app-policy.yaml declares prune for a sync: manual app"

R=$(policy_repo bad-sync <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    prune: true
    sync: manaul
    rationale: fixture
EOF
)
repo_case 1 "$R" "an unknown sync value is rejected" \
    "FAIL  app: ci/app-policy.yaml sync 'manaul' is not one of"

# Without sync: manual, a missing automated block is still a prune mismatch.
R=$(repo automated-missing)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    prune: true
    rationale: fixture
EOF
manual_manifest "$R" app app
repo_case 1 "$R" "an app not declared sync: manual must have an automated block" \
    "FAIL  app: prune is unset, ci/app-policy.yaml requires true"

# One unrenderable app used to end the sweep, leaving every app after it unchecked with
# nothing said about it.
R=$(repo sweep)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  aaa-broken:
    path: aaa-broken
    risk: low
    prune: true
    rationale: fixture
  zzz-after:
    path: zzz-after
    risk: low
    prune: true
    rationale: fixture
EOF
app_manifest "$R" aaa-broken aaa-broken
app_manifest "$R" zzz-after zzz-after
mkdir -p "$R/aaa-broken/versions/v1" "$R/zzz-after/versions/v1"
printf 'this: is: not: a: kustomization\n' > "$R/aaa-broken/versions/v1/kustomization.yaml"
printf 'apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources: []\n' \
    > "$R/zzz-after/versions/v1/kustomization.yaml"
repo_case 2 "$R" "an unrenderable app does not stop the apps after it being checked" \
    "error: $R/aaa-broken/versions/v1 does not render" \
    "FAIL  $R/zzz-after/versions/v1 renders no resources"

# ------------------------------------------------------------------ helm cases

# The stub avoids needing network or a real chart; what is under test is the arguments
# check.sh builds and which entry file it treats as the legacy path.
echo "-- helm"

# Copied and chmodded here rather than run from ci/tests/bin directly: this repo is
# developed with core.filemode=false, so git records the stub as 0644 and PATH lookup on
# Linux would skip it and find the real helm — passing locally, failing in CI.
STUB_BIN=$TMP/bin
mkdir -p "$STUB_BIN"
cp "$CI/tests/bin/helm" "$STUB_BIN/helm"
chmod +x "$STUB_BIN/helm"

helm_chart() { # dir resources... ; marks the dir as a chart the stub can render
    local dir=$1; shift
    mkdir -p "$dir"
    printf 'apiVersion: v2\nname: c\nversion: 1.0.0\n' > "$dir/Chart.yaml"
    printf '%s\n' "$*" > "$dir/.stub"
}

helm_case() { # want-exit dir description ns release [expected-substring...]
    local want=$1 dir=$2 desc=$3 ns=$4 release=$5; shift 5
    local out status
    out=$(PATH="$STUB_BIN:$PATH" HELM_LOG=$TMP/helm.log \
          bash "$CI/check.sh" render "$dir" helm true "$ns" "$release" 2>&1)
    status=$?
    check "$want" "$desc" "$out" "$status" "$@"
}

# Chart.yaml is the legacy entry file for a helm app. Keyed off kustomization.yaml, a
# helm app's pre-versions render was skipped and a subset against it read as ok.
D=$TMP/helm-legacy
helm_chart "$D" alpha beta
helm_chart "$D/versions/v1" alpha
: > "$TMP/helm.log"
helm_case 1 "$D" "a helm version short of its Chart.yaml legacy render fails" kube-system cilium \
    "FAIL  $D/versions/v1 renders a subset" \
    "v1|ConfigMap|kube-system|beta"

check 0 "helm dependency build runs before template" "$(cat "$TMP/helm.log")" 0 \
    "dependency build"
check 0 "helm render passes --include-crds, -n and the release name" "$(cat "$TMP/helm.log")" 0 \
    "template cilium" "--include-crds" "-n kube-system"

if [[ -e $D/Chart.lock || -d $D/charts ]]; then
    report fail "helm dependency build leaves the source chart untouched" \
        "generated dependency files were left under $D"
else
    report ok "helm dependency build leaves the source chart untouched" ""
fi

# CRDs are part of what ArgoCD applies, so a version that stops shipping one is a subset.
D=$TMP/helm-crds
helm_chart "$D/versions/v1" alpha
helm_chart "$D/versions/v2" alpha
printf 'widgets.example.com\n' > "$D/versions/v1/.stub-crds"
helm_case 1 "$D" "a version dropping a CRD fails, so --include-crds is in effect" kube-system app \
    "FAIL  $D/versions/v2 renders a subset" \
    "v1|ConfigMap|kube-system|widgets.example.com"

# ------------------------------------------------------------ cni-exclusive lint

echo "-- cni-exclusive"

# The three places the Cilium chart has rendered the setting: cilium-config (1.14+),
# the agent argument (1.12), and the cni-install.sh postStart command (1.13).
cni_raw() { # dir form value
    case $2 in
        configmap) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: cilium-config\ndata:\n  cni-exclusive: "%s"\n' "$3" ;;
        arg)       printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: agent-args\ndata:\n  args: "--cni-exclusive=%s"\n' "$3" ;;
        poststart) printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: agent-hook\ndata:\n  command: "/cni-install.sh --enable-debug=false --cni-exclusive=%s --log-file=/var/run/cilium/cilium-cni.log"\n' "$3" ;;
        bare)      printf -- '---\napiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: agent-args\ndata:\n  args: "--cni-exclusive --enable-ipv4=true"\n' ;;
    esac >> "$1/.stub-raw"
}

cni_case() { # want-exit dir description [expected-substring...]
    local want=$1 dir=$2 desc=$3; shift 3
    local out status
    out=$(PATH="$STUB_BIN:$PATH" bash "$CI/check.sh" cni "$dir" helm kube-system cilium 2>&1)
    status=$?
    check "$want" "$desc" "$out" "$status" "$@"
}

D=$TMP/cni-forms
helm_chart "$D"
helm_chart "$D/versions/v1"
helm_chart "$D/versions/v2"
cni_raw "$D" configmap false
cni_raw "$D/versions/v1" arg false
cni_raw "$D/versions/v2" poststart false
cni_case 0 "$D" "cni-exclusive=false passes in every form the chart has rendered it" \
    "ok    $D: cni-exclusive=false" \
    "ok    $D/versions/v1: cni-exclusive=false" \
    "ok    $D/versions/v2: cni-exclusive=false"

# Leaving the value out is the failure the lint exists for: the chart default is true.
D=$TMP/cni-missing
helm_chart "$D" alpha
helm_chart "$D/versions/v1" alpha
cni_raw "$D" configmap false
cni_case 1 "$D" "a version rendering no cni-exclusive setting fails" \
    "ok    $D: cni-exclusive=false" \
    "FAIL  $D/versions/v1 renders no cni-exclusive setting"

D=$TMP/cni-true
helm_chart "$D"
cni_raw "$D" arg true
cni_case 1 "$D" "the legacy path rendering cni-exclusive=true fails" \
    "FAIL  $D renders cni-exclusive=true"

D=$TMP/cni-mixed
helm_chart "$D"
cni_raw "$D" configmap false
cni_raw "$D" arg true
cni_case 1 "$D" "a render carrying both values fails" \
    "FAIL  $D renders cni-exclusive=false,true"

# Cilium reads the setting as a Go bool, so 1 is exclusive. A lint matching only words
# saw just the false here and passed.
D=$TMP/cni-numeric
helm_chart "$D"
cni_raw "$D" configmap false
cni_raw "$D" arg 1
cni_case 1 "$D" "false alongside a numeric 1 fails" \
    "FAIL  $D renders cni-exclusive=1,false"

D=$TMP/cni-numeric-only
helm_chart "$D"
cni_raw "$D" configmap 0
cni_case 1 "$D" "a numeric 0 is reported as itself, not as a missing setting" \
    "FAIL  $D renders cni-exclusive=0"

D=$TMP/cni-empty
helm_chart "$D"
cni_raw "$D" arg ""
cni_case 1 "$D" "an empty value fails" \
    "FAIL  $D renders cni-exclusive=(empty)"

# A bool flag given with no value is true.
D=$TMP/cni-bare
helm_chart "$D"
cni_raw "$D" configmap false
cni_raw "$D" bare
cni_case 1 "$D" "a bare --cni-exclusive flag alongside false fails" \
    "FAIL  $D renders cni-exclusive=(bare flag),false"

# Wired from the policy, with no versions/ present: the state an app is in before its
# first version directory, when the subset check has nothing to compare.
R=$(repo cni-policy)
cat > "$R/ci/app-policy.yaml" <<'EOF'
version: 1
applications:
  cni-app:
    path: cni-app
    renderer: helm
    risk: outage
    prune: false
    cniExclusive: false
    rationale: fixture
EOF
app_manifest "$R" cni-app cni-app kube-system false
helm_chart "$R/cni-app"
out=$(PATH="$STUB_BIN:$PATH" FLUID_REPO_ROOT=$R bash "$CI/check.sh" 2>&1)
status=$?
check 1 "cniExclusive: false lints the app with no versions/ directory" "$out" "$status" \
    "FAIL  $R/cni-app renders no cni-exclusive setting"

# The lint reads the renders the subset check already made rather than running helm
# twice: legacy plus one version is two templates, not four.
mkdir -p "$R/cni-app/versions"
helm_chart "$R/cni-app/versions/v1"
cni_raw "$R/cni-app" configmap false
cni_raw "$R/cni-app/versions/v1" configmap false
: > "$TMP/helm.log"
out=$(PATH="$STUB_BIN:$PATH" HELM_LOG=$TMP/helm.log FLUID_REPO_ROOT=$R bash "$CI/check.sh" 2>&1)
status=$?
check 0 "the lint passes once every render is cni-exclusive=false" "$out" "$status" \
    "ok    $R/cni-app/versions/v1" \
    "ok    $R/cni-app: cni-exclusive=false" \
    "ok    $R/cni-app/versions/v1: cni-exclusive=false"
templates=$(grep -c '^template ' "$TMP/helm.log")
if [[ $templates -eq 2 ]]; then
    report ok "the lint reuses the subset check's renders" ""
else
    report fail "the lint reuses the subset check's renders" "helm template ran $templates times, want 2"
fi

R=$(policy_repo cni-true-policy <<'EOF'
version: 1
applications:
  app:
    path: app
    risk: low
    prune: true
    cniExclusive: true
    rationale: fixture
EOF
)
repo_case 1 "$R" "cniExclusive: true is rejected rather than read as a lint switch" \
    "FAIL  app: ci/app-policy.yaml cniExclusive may only be false, got 'true'"

# ------------------------------------------------------- cilium bootstrap artifacts

echo "-- cilium artifacts"

cilium_chart() { # dir version appVersion dependency-version
    mkdir -p "$1"
    printf 'apiVersion: v2\nname: cilium\nversion: %s\nappVersion: "%s"\ndependencies:\n  - name: cilium\n    version: %s\n    repository: https://helm.cilium.io/\n' \
        "$2" "$3" "$4" > "$1/Chart.yaml"
    : > "$1/values.yaml"
    echo cilium-config > "$1/.stub"
}

# What the 1.12–1.14 charts render with tls.auto.method: helm.
secret_raw() { # dir
    printf -- '---\napiVersion: v1\nkind: Secret\nmetadata:\n  name: cilium-ca\n  namespace: kube-system\ndata:\n  ca.crt: Y2VydA==\n  ca.key: a2V5\n' >> "$1/.stub-raw"
}

artifacts_case() { # want-exit root description [expected-substring...]
    local want=$1 root=$2 desc=$3; shift 3
    local out status
    out=$(PATH="$STUB_BIN:$PATH" FLUID_REPO_ROOT=$root bash "$CI/cilium-artifacts.sh" "$root/out" 2>&1)
    status=$?
    check "$want" "$desc" "$out" "$status" "$@"
}

R=$TMP/artifacts-ok
cilium_chart "$R/cni/cilium" 1.0.0 1.12.5 1.12.5
cilium_chart "$R/cni/cilium/versions/1.12.5" 1.12.5 1.12.5 1.12.5
cilium_chart "$R/cni/cilium/versions/1.13.18" 1.13.18 1.13.18 1.13.18
secret_raw "$R/cni/cilium"
secret_raw "$R/cni/cilium/versions/1.12.5"
artifacts_case 0 "$R" "every directory is published, at cilium.yaml and cilium/<dir>.yaml" \
    "ok    cilium/1.12.5.yaml" \
    "ok    cilium/1.13.18.yaml" \
    "ok    cilium.yaml"
leaked=$(grep -l 'kind: Secret' "$R/out/cilium.yaml" "$R/out/cilium/"*.yaml 2>/dev/null)
kept=$(grep -L 'name: cilium-config' "$R/out/cilium.yaml" "$R/out/cilium/"*.yaml 2>/dev/null)
if [[ -z $leaked && -z $kept ]]; then
    report ok "no published artifact carries a Secret, and the rest of the render is kept" ""
else
    report fail "no published artifact carries a Secret, and the rest of the render is kept" \
        "with a Secret: ${leaked:-none}; missing cilium-config: ${kept:-none}"
fi
if [[ ! -e $R/cni/cilium/charts && ! -e $R/cni/cilium/versions/1.12.5/Chart.lock ]]; then
    report ok "the render leaves no dependency build in the source tree" ""
else
    report fail "the render leaves no dependency build in the source tree" "$(ls -R "$R/cni/cilium")"
fi

R=$TMP/artifacts-version
cilium_chart "$R/cni/cilium" 1.0.0 1.15.17 1.15.17
cilium_chart "$R/cni/cilium/versions/1.14.19" 1.14.18 1.14.19 1.14.19
artifacts_case 1 "$R" "a chart version that disagrees with its directory fails" \
    "error: $R/cni/cilium/versions/1.14.19/Chart.yaml: .version is '1.14.18', but the directory says 1.14.19"

R=$TMP/artifacts-dependency
cilium_chart "$R/cni/cilium" 1.0.0 1.15.17 1.15.17
cilium_chart "$R/cni/cilium/versions/1.14.19" 1.14.19 1.14.19 1.14.18
artifacts_case 1 "$R" "a cilium dependency that disagrees with its directory fails" \
    "error: $R/cni/cilium/versions/1.14.19/Chart.yaml: cilium dependency is '1.14.18', expected 1.14.19 for 1.14.19"

R=$TMP/artifacts-revision
cilium_chart "$R/cni/cilium" 1.14.19 1.14.19 1.14.19
V=$R/cni/cilium/versions/1.14.19-1
cilium_chart "$R/cni/cilium/versions/1.14.19" 1.14.19 1.14.19 1.14.19
cilium_chart "$V" 1.14.19-1 1.14.19-1 1.14.19
artifacts_case 0 "$R" "a config revision keeps its upstream dependency and gets a separate artifact" \
    "ok    cilium/1.14.19.yaml" "ok    cilium/1.14.19-1.yaml"

cilium_chart "$V" 1.14.19-1 1.14.19-1 1.14.19-1
artifacts_case 1 "$R" "the revision suffix cannot leak into the upstream dependency" \
    "is '1.14.19-1', expected 1.14.19 for 1.14.19-1"
cilium_chart "$V" 1.14.19-1 1.14.19 1.14.19
artifacts_case 1 "$R" "appVersion must include the revision" \
    ".appVersion is '1.14.19', but the directory says 1.14.19-1"

for suffix in 0 01 rc1 1-2; do
    R=$TMP/artifacts-invalid-$suffix
    key=1.14.19-$suffix
    cilium_chart "$R/cni/cilium" 1.14.19 1.14.19 1.14.19
    cilium_chart "$R/cni/cilium/versions/$key" "$key" "$key" 1.14.19
    artifacts_case 1 "$R" "invalid revision $key fails" "invalid Cilium directory '$key'"
done

exit $rc
