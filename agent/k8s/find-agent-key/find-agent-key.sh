#!/usr/bin/env bash
#
# (c) Copyright IBM Corp. 2026
#

# Is a given Instana *agent key* still used by an InstanaAgent / InstanaAgentRemote (or a Helm release)?
# For every place where the key is found, the output says WHERE to change it and how.
#
# Sources of truth that are checked (download keys are never looked at):
#   1. InstanaAgent        spec.agent.key, spec.agent.additionalBackends[].key
#   2. InstanaAgentRemote  spec.agent.key, spec.agent.additionalBackends[].key
#   3. External keys secret named by spec.agent.keysSecret: data "key" and "key-<n>"
#      (<n> = index in additionalBackends + 1). "downloadKey" is ignored.
#   4. Helm values (agent.key, agent.additionalBackends[].key), via `helm get values -a`
# Optional (--pods): which pods reference the secret a matching CR feeds from (no exec, works for crashing pods).
#
# Usage: AGENT_KEY=<key> find-agent-key.sh [--pods]     (key is read from env to keep it out of history / ps)
# Kubernetes client: $KUBECTL if set, otherwise kubectl, otherwise oc (uses the current kubeconfig context).
# Exit codes: 0 = in use, 1 = not found, 2 = setup error (no client / jq), 3 = inconclusive (a lookup failed).
set -uo pipefail
[ -n "${AGENT_KEY:-}" ] || { echo "ERROR: set AGENT_KEY (usage: AGENT_KEY=<key> $0 [--pods])" >&2; exit 2; }
export AGENT_KEY
if [ -z "${KUBECTL:-}" ]; then
  if command -v kubectl >/dev/null; then KUBECTL=kubectl
  elif command -v oc >/dev/null; then KUBECTL=oc
  else echo "ERROR: neither kubectl nor oc found in PATH (or set KUBECTL)" >&2; exit 2
  fi
fi
command -v jq >/dev/null || { echo "ERROR: jq not found in PATH" >&2; exit 2; }

SHOW_PODS=false
case "${1:-}" in
  "") ;;
  --pods) SHOW_PODS=true ;;
  *) echo "Usage: AGENT_KEY=<key> $0 [--pods]" >&2; exit 2 ;;
esac

# Abort early if there is no usable cluster configuration or the API server is unreachable / rejects us.
if ! preflight=$("$KUBECTL" get --raw /version 2>&1); then
  echo "ERROR: cannot reach the cluster with '$KUBECTL' (missing kubeconfig/context, unreachable API, or not logged in):" >&2
  echo "$preflight" >&2
  exit 2
fi

dec='def dec: if . == null then empty else (@base64d | rtrimstr("\n")) end;'
hits=0
found=false
incomplete=false
notes=""   # appended to the RESULT line, e.g. parts that were not scanned
matched_secrets=$(mktemp)
trap 'rm -f "$matched_secrets" "$matched_secrets.json"' EXIT

# finding <title> <where> <change command> [<alternative command>]
# The placeholder <NEW_KEY> is never replaced by the searched key.
finding() {
  hits=$((hits + 1))
  found=true
  echo "FOUND  $1"
  echo "  where:  $2"
  echo "  change: $3"
  [ -z "${4:-}" ] || echo "  or:     $4"
}

# notes_for <object json>: warn if a direct edit of the object would be reverted by its owner.
notes_for() {
  echo "$1" | jq -r '
    (.metadata.annotations // {}) as $a | (.metadata.labels // {}) as $l
    | [ (if $a["meta.helm.sh/release-name"] != null
         then "managed by Helm release \($a["meta.helm.sh/release-namespace"] // "?")/\($a["meta.helm.sh/release-name"]): change the value there (helm upgrade), a direct edit is overwritten by the next upgrade"
         else empty end),
        (if ($a["argocd.argoproj.io/tracking-id"] != null or $l["argocd.argoproj.io/instance"] != null)
         then "managed by Argo CD: change it in the Git source, a direct edit is reverted" else empty end),
        (if $l["kustomize.toolkit.fluxcd.io/name"] != null
         then "managed by Flux: change it in the Git source, a direct edit is reverted" else empty end),
        ((.metadata.ownerReferences // [])[]
         | "owned by \(.kind)/\(.name): change the key at that source (e.g. the ExternalSecret and its backing store)") ][]
    | "  note:   " + .'
}

echo "=== CRs and their keysSecret (InstanaAgent, InstanaAgentRemote)"
for crd in agents.instana.io agentsremote.instana.io; do
  if ! crs=$("$KUBECTL" get "$crd" -A -o json 2>&1); then
    case "$crs" in
      *"doesn't have a resource type"*) echo "(CRD $crd not installed, skipped)" ;;
      *) echo "WARN: cannot list $crd, result is incomplete: $crs" >&2; incomplete=true ;;
    esac
    continue
  fi
  while IFS= read -r cr; do
    IFS=$'\t' read -r kind ns name ks < <(echo "$cr" | jq -r '[.kind, .metadata.namespace, .metadata.name, (.spec.agent.keysSecret // "")] | @tsv')
    found=false

    # 1./2. inline keys in the CR
    while IFS=$'\t' read -r where ptr; do
      [ -n "$where" ] || continue
      finding "$kind $ns/$name" \
        "$where" \
        "$KUBECTL edit $crd $name -n $ns        # set $where" \
        "$KUBECTL patch $crd $name -n $ns --type=json -p '[{\"op\":\"replace\",\"path\":\"$ptr\",\"value\":\"<NEW_KEY>\"}]'"
      notes_for "$cr"
    done < <(echo "$cr" | jq -r '
      [ (if .spec.agent.key == $ENV.AGENT_KEY then ["spec.agent.key", "/spec/agent/key"] else empty end),
        ((.spec.agent.additionalBackends // []) | to_entries[] | select(.value.key == $ENV.AGENT_KEY)
           | ["spec.agent.additionalBackends[\(.key)].key", "/spec/agent/additionalBackends/\(.key)/key"]) ][] | @tsv')

    # 3. external keys secret
    if [ -n "$ks" ]; then
      if sec=$("$KUBECTL" get secret "$ks" -n "$ns" -o json 2>/dev/null); then
        while IFS=$'\t' read -r dkey usedby; do
          [ -n "$dkey" ] || continue
          finding "Secret $ns/$ks (keysSecret of $kind $ns/$name)" \
            "data key \"$dkey\" (used for $usedby)" \
            "$KUBECTL edit secret $ks -n $ns        # set data.$dkey (base64) or stringData.$dkey" \
            "$KUBECTL patch secret $ks -n $ns --type=merge -p '{\"stringData\":{\"$dkey\":\"<NEW_KEY>\"}}'"
          notes_for "$sec"
        done < <({ echo "$cr"; echo "$sec"; } | jq -s -r "$dec"'
          .[0] as $cr | (.[1].data // {}) as $d
          | [ ($d.key | dec | select(. == $ENV.AGENT_KEY) | ["key", "spec.agent.key"]),
              (($cr.spec.agent.additionalBackends // []) | keys[] as $i
                 | ($d["key-\($i + 1)"] | dec | select(. == $ENV.AGENT_KEY)
                    | ["key-\($i + 1)", "spec.agent.additionalBackends[\($i)].key"])) ][] | @tsv')
      else
        echo "WARN $kind $ns/$name: keysSecret $ns/$ks not found or not readable" >&2
        incomplete=true
      fi
    fi

    # pods read the secret named by keysSecret, otherwise the one the operator generates (= CR name)
    $found && echo "$ns/${ks:-$name}" >> "$matched_secrets"
  done < <(echo "$crs" | jq -c '.items[]')
done

echo
echo "=== Helm releases in all namespaces (computed values: agent.key, agent.additionalBackends[].key; downloadKey ignored)"
if command -v helm >/dev/null; then
  # Explicit status flags instead of --all (removed in Helm 4) so failed/pending/uninstalling releases are included;
  # large --max because the default is 256 and 0 does not mean "unlimited" in Helm 4.
  if ! releases=$(helm list -A --deployed --failed --pending --uninstalling --superseded --uninstalled \
    --max 100000 -o json 2>&1); then
    echo "WARN: 'helm list' failed, Helm releases not scanned: $releases" >&2
    incomplete=true
  else
    while IFS=$'\t' read -r ns rel chart; do
      [ -n "$rel" ] || continue
      if ! values=$(helm get values "$rel" -n "$ns" -a -o json 2>&1); then
        echo "WARN: 'helm get values $rel -n $ns' failed, release not scanned: $values" >&2
        incomplete=true
        continue
      fi
      while IFS= read -r setpath; do
        [ -n "$setpath" ] || continue
        finding "Helm release $ns/$rel (chart $chart)" \
          "Helm value $setpath" \
          "helm upgrade $rel <chart> -n $ns --reuse-values --set '$setpath=<NEW_KEY>'"
        echo "  note:   if the release is installed from a values file or from Git, change the value there instead"
      done < <(echo "$values" | jq -r '
        [ paths(scalars) as $p
          | select(getpath($p) == $ENV.AGENT_KEY)
          | ($p | map(tostring) | join(".")) as $path
          | select($path | test("^agent\\.key$|^agent\\.additionalBackends\\.[0-9]+\\.key$"))
          | $path | gsub("\\.(?<n>[0-9]+)(?=\\.|$)"; "[\(.n)]") ][]')
    done < <(echo "$releases" | jq -r '.[] | [.namespace, .name, .chart] | @tsv')
  fi
else
  echo "WARN: helm CLI not found, Helm releases cannot be scanned (CRs and keysSecrets were still checked)" >&2
  notes=" (Helm values NOT scanned: helm CLI missing)"
fi

if $SHOW_PODS; then
  echo
  echo "=== Pods referencing the secret of a matching CR (volume / secretKeyRef / envFrom)"
  if [ -s "$matched_secrets" ]; then
    sort -u "$matched_secrets" | jq -R . | jq -s . > "$matched_secrets.json"
    if ! pods=$("$KUBECTL" get pods -A -o json 2>&1); then
      echo "WARN: cannot list pods: $pods" >&2
      incomplete=true
      pods='{"items":[]}'
    fi
    echo "$pods" | jq -r --slurpfile m "$matched_secrets.json" '
      .items[] | . as $p
      | ([ $p.spec.volumes[]?.secret.secretName,
           (($p.spec.containers[], $p.spec.initContainers[]?) | (.env[]?.valueFrom.secretKeyRef.name?, .envFrom[]?.secretRef.name?)) ]
         | map(select(. != null)) | unique | map("\($p.metadata.namespace)/" + .)
         | map(select(. as $x | $m[0] | index($x)))) as $hit
      | select($hit | length > 0)
      | "pod \($p.metadata.namespace)/\($p.metadata.name) (\($p.status.phase), started \($p.status.startTime)) -> \($hit | join(", "))"'
  else
    echo "(no matching CR)"
  fi
fi

echo
# exit codes: 0 = in use, 1 = not found, 2 = setup error, 3 = not found but some lookups failed (inconclusive)
if [ "$hits" -gt 0 ]; then
  echo "RESULT: key is IN USE ($hits location(s) to change, see the FOUND blocks above; replace <NEW_KEY> with the new key)"
  exit 0
elif $incomplete; then
  echo "RESULT: INCONCLUSIVE, key not found but some lookups failed (see WARN lines on stderr)$notes"
  exit 3
fi
echo "RESULT: key NOT found in any CR, keysSecret or Helm release$notes"
exit 1
