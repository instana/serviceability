# Replace the Instana agent key

<!-- (c) Copyright IBM Corp. 2026 -->

These scripts replace the **agent key** of an installed Instana agent with a new one.

- The **download key** is not changed.
- The agent is **not restarted**. It reads the changed file while it is running. If the agent is stopped, it uses the new key at the next start.
- Only the `key=` line of one backend file (`com.instana.agent.main.sender.Backend*.cfg`) is changed.
- The original file is saved first, and nothing is written until all checks have passed.

| Platform | Script |
|---|---|
| Linux and AIX 7.1 to 7.3 | `replace-agent-key.sh` |
| Windows Server 2012 R2 and later, Windows 8.1 and later | `Replace-AgentKey.ps1` (Windows PowerShell 4.0 or later) |

Supported installs: DEB, RPM, AIX RPM, Windows MSI, and tar.gz or zip installs.

## Before you start

1. Run the script **locally on the agent host**:
   - Linux and AIX: as `root`, or as the user that owns the agent files.
   - Windows: in an elevated PowerShell (Run as administrator).
2. Put the new key in a file that only you can read. Use the key as the only content of the first line.

   ```sh
   # Linux / AIX
   umask 077; printf '%s\n' 'NEW_KEY' > ./new.key
   ```

   Passing the key with `--key` or `-Key` also works, but other users can see it in the process list and in the shell history.

## Usage

Always try `--dry-run` first. It runs every check and shows what would change, without writing anything.

**Linux and AIX**

```sh
./replace-agent-key.sh --key-file ./new.key --dry-run
./replace-agent-key.sh --key-file ./new.key
```

**Windows**

```powershell
.\Replace-AgentKey.ps1 -KeyFile .\new.key -DryRun
.\Replace-AgentKey.ps1 -KeyFile .\new.key
```

If scripts are blocked by the execution policy, start it with
`powershell -ExecutionPolicy Bypass -File .\Replace-AgentKey.ps1 -KeyFile .\new.key`.

When it finishes, check the agent log, or the agent's status in the Instana UI, to confirm that it connects with the new key. Then **delete the backup**: it contains the old key.

## Options

| Linux / AIX | Windows | Meaning |
|---|---|---|
| `--key-file FILE` | `-KeyFile FILE` | Read the new key from the first line of `FILE`. Recommended. The file must not be readable by others. |
| `--key VALUE` | `-Key VALUE` | Pass the key directly. Not recommended. |
| env `INSTANA_NEW_AGENT_KEY` | env `INSTANA_NEW_AGENT_KEY` | Pass the key in an environment variable. |
| `--backend-file NAME` | `-BackendFile NAME` | The file to change, for example `com.instana.agent.main.sender.Backend.cfg`. Required if the agent has more than one backend file. |
| `--agent-home PATH` | `-AgentHome PATH` | The agent directory (contains `etc/` and `bin/`). Default on Linux and AIX: `/opt/instana/agent`. Default on Windows: read from the MSI install. Required for tar.gz and zip installs. |
| `--dry-run` | `-DryRun` | Check and report only. Nothing is written. |
| `--backup-dir PATH` | `-BackupDir PATH` | Where to save the original file. Default: a folder named `agent-key-backup` next to the agent directory. |
| `--no-backup` | `-NoBackup` | Do not save the original file. |
| `--log-file PATH` | `-LogFile PATH` | Also write the output to a file. The log never contains a key. |
| `--verbose` | `-Verbose` | Show every check. |
| `--help`, `--version` | `-Help`, `-Version` | Show help or the version. |

Use exactly one key source (`--key-file`, `--key`, or the environment variable).

## Agents with more than one backend

If the agent has several `Backend*.cfg` files, the script stops and lists them. Run it once for each file, with the key for that backend:

```sh
./replace-agent-key.sh --key-file ./key-a --backend-file com.instana.agent.main.sender.Backend.cfg
./replace-agent-key.sh --key-file ./key-b --backend-file com.instana.agent.main.sender.Backend-2.cfg
```

## Key set through an environment variable

If the key line is `key=${env:INSTANA_KEY}` (or another `${...}` value), the script changes nothing and exits with code 3. Change the value of that environment variable in the agent's environment instead, then restart the agent. If you need assistance, reach out to Instana support.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Key replaced, already up to date, or dry run succeeded |
| 2 | Invalid usage or key |
| 3 | The key line uses an environment variable |
| 4 | Agent directory or backend file not found, or several backend files and none chosen |
| 5 | Unexpected file content (no key line, more than one, or a line continuation) |
| 6 | File system or permission error. The original file is left in place. |

There is no automatic rollback. To go back, copy the saved file from the backup directory over the changed file.
