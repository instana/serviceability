# Find where an Instana agent key is used (Kubernetes / OpenShift)

`find-agent-key.sh` answers one question: **is a given Instana agent key still used by an `InstanaAgent` or
`InstanaAgentRemote` in this cluster?** Use it before you rotate or revoke an agent key.

It is read-only and searches all namespaces.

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

Example output:

```text
=== CRs and their keysSecret (InstanaAgent, InstanaAgentRemote)
InstanaAgentRemote ak-test-a/remote-a: keysSecret ak-test-a/ext-keys -> data.key-1 (additionalBackends[0])

=== Helm releases in all namespaces (computed values: agent.key, agent.additionalBackends[].key; downloadKey ignored)
helm release ak-helm-ns/agent-rel: agent.key

=== Pods referencing the secret of a matching CR (volume / secretKeyRef / envFrom)
pod ak-test-a/instana-agent-r-remote-a-79fc954d6c-jvstc (Running, started 2026-12-10T16:30:18Z) -> ak-test-a/ext-keys

RESULT: key is IN USE (2 location(s))
```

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
  searched.
- With `--pods`, a pod that references the secret may still run with an older key if the key reaches it as an
  environment variable (`useSecretMounts: false`) and the pod has not been restarted since the secret changed.
