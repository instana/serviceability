# Find where an Instana agent key is used (Kubernetes / OpenShift)

`find-agent-key.sh` answers one question: **is a given Instana agent key still used by an `InstanaAgent` or
`InstanaAgentRemote` in this cluster?** Use it before you rotate or revoke an agent key.

For every place where the key is found, it tells you **where to change it and how**: the object, the field or secret
data key, and a ready-to-use `kubectl edit` / `kubectl patch` / `helm upgrade` command. It also warns when a direct
edit would be reverted because the object is managed by Helm, Argo CD, Flux or an `ExternalSecret`.

The script is read-only and searches all namespaces. It never changes anything and never prints the key.

## What it checks

| # | Location | Fields |
|---|----------|--------|
| 1 | `InstanaAgent` custom resources | `spec.agent.key`, `spec.agent.additionalBackends[].key` |
| 2 | `InstanaAgentRemote` custom resources | `spec.agent.key`, `spec.agent.additionalBackends[].key` |
| 3 | External keys secret (`spec.agent.keysSecret`) | `key` and `key-<n>` in the secret in the CR's namespace. `<n>` is the index in `additionalBackends` plus 1. |
| 4 | Helm releases in all namespaces | `agent.key`, `agent.additionalBackends[].key` in the computed values (`helm get values -a`) |

Optionally (`--pods`) it lists the pods that reference the secret a matching CR reads its key from.

### What it deliberately does not match

- **Download keys.** `downloadKey` in a CR, in a keys secret or in Helm values is never compared, even if its value
  is identical to the agent key you search for.
- **Unrelated secrets.** A secret is only considered if a CR references it through `keysSecret`. A secret with the same
  name in another namespace is not used by the operator and is not reported.
- **Unrelated Helm releases.** Only `agent.key` and `agent.additionalBackends[N].key` are matched, not any field
  named `key`.

### Why it does not use `kubectl exec`

Everything is read from the Kubernetes API (CRs, secrets, pod specs, Helm release values). Exec would fail for
crash-looping, pending or shell-less pods, which are exactly the pods you may be asking about.

## Requirements

**Tools:**

- `kubectl` or `oc` (`kubectl` is preferred, override with `KUBECTL=oc`)
- `jq`
- `helm` (optional, without it Helm releases are not scanned and a warning is printed)

**Permissions:**

- List `InstanaAgent` and `InstanaAgentRemote` resources in all namespaces
- Get secrets that are referenced by `keysSecret`
- List pods in all namespaces (only with `--pods`)
- Whatever `helm list -A` and `helm get values` need (typically read access to Helm release secrets)

## Usage

> Make sure that `kubectl` or `oc` is configured to access your cluster.

The key is read from the environment, so it does not show up in the process list:

```bash
AGENT_KEY=<agent key> ./find-agent-key.sh          # CRs, keysSecret and Helm
AGENT_KEY=<agent key> ./find-agent-key.sh --pods   # additionally list pods that consume the secret
```

### Example output

Every `FOUND` block is one place to change. `<NEW_KEY>` is a placeholder, replace it with your new key.

```text
=== CRs and their keysSecret (InstanaAgent, InstanaAgentRemote)
FOUND  InstanaAgentRemote ak-t/remote-t
  where:  spec.agent.additionalBackends[0].key
  change: kubectl edit agentsremote.instana.io remote-t -n ak-t        # set spec.agent.additionalBackends[0].key
  or:     kubectl patch agentsremote.instana.io remote-t -n ak-t --type=json -p '[{"op":"replace","path":"/spec/agent/additionalBackends/0/key","value":"<NEW_KEY>"}]'
  note:   managed by Flux: change it in the Git source, a direct edit is reverted
FOUND  Secret ak-t/ext-keys (keysSecret of InstanaAgentRemote ak-t/remote-t)
  where:  data key "key-1" (used for spec.agent.additionalBackends[0].key)
  change: kubectl edit secret ext-keys -n ak-t        # set data.key-1 (base64) or stringData.key-1
  or:     kubectl patch secret ext-keys -n ak-t --type=merge -p '{"stringData":{"key-1":"<NEW_KEY>"}}'

=== Helm releases in all namespaces (computed values: agent.key, agent.additionalBackends[].key; downloadKey ignored)
FOUND  Helm release ak-helm-ns/agent-rel (chart instana-agent-2.2.24)
  where:  Helm value agent.key
  change: helm upgrade agent-rel <chart> -n ak-helm-ns --reuse-values --set 'agent.key=<NEW_KEY>'
  note:   if the release is installed from a values file or from Git, change the value there instead

RESULT: key is IN USE (3 location(s) to change, see the FOUND blocks above; replace <NEW_KEY> with the new key)
```

### Notes printed with a finding

| Note | Meaning |
|------|---------|
| `managed by Helm release <ns>/<name>` | The object carries Helm ownership annotations. Change the value in the release (`helm upgrade`), a direct edit is overwritten by the next upgrade. |
| `managed by Argo CD` / `managed by Flux` | Change it in the Git source, a direct edit is reverted. |
| `owned by <Kind>/<name>` | The object has an owner, for example an `ExternalSecret`. Change the key at that source. |

If a finding has no note, the object is not recognizably managed by a tool and a direct change is safe, but your own
GitOps setup may still own it.

If the same key is found in several places (for example in a CR and in the Helm release that created it), change every
one of them, otherwise the old key comes back on the next reconcile or upgrade.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | The key is in use (at least one location found) |
| 1 | The key was not found |
| 2 | Setup error: no `kubectl`/`oc`, no `jq`, no `AGENT_KEY`, bad argument, or the cluster is not reachable |
| 3 | Inconclusive: the key was not found, but a lookup failed (for example a `keysSecret` that cannot be read). See the `WARN` lines on stderr. |

If `helm` is missing, the script continues and the `RESULT` line says that Helm values were not scanned.

## Limitations

- A "not found" result applies to the cluster your current kubeconfig context points to. Run it once per cluster.
- Keys kept outside Kubernetes (GitOps repositories, Vault, External Secrets, the Instana backend itself) are not
  searched. The notes above only hint at them when the object carries a recognizable marker.
- The `helm upgrade` command needs the chart reference you installed from, which Helm does not store. The script prints
  the installed chart name and version, but you have to fill in the chart yourself.
- With `--pods`, a pod that references the secret may still run with an older key if the key reaches it as an
  environment variable (`useSecretMounts: false`) and the pod has not been restarted since the secret changed.
