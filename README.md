# Ansible Role: AWS Secrets Manager Vaults

Ansible role and companion script for running playbooks with secrets loaded from AWS Secrets Manager.

The **aws_secrets_manager_vaults** role validates that the `aws_vaults` extra-var has the structure your playbook expects, and optionally promotes selected keys into top-level Ansible variables. The wrapper script fetches secrets from AWS, writes them to a mode-600 temp file, and passes them to `ansible-playbook` via `-e @file` (never on argv or in the environment).

## Requirements

- Ansible >= 2.14
- `ansible-playbook`, `aws` CLI, and `jq` on `PATH`
- AWS credentials with permission to read the relevant Secrets Manager secrets

## Vault structure

Each entry in AWS Secrets Manager is one **vault**: a single secret whose `SecretString` is a **JSON object** of string keys to values.

| Concept | AWS Secrets Manager | In Ansible (`aws_vaults`) |
|---------|---------------------|---------------------------|
| Vault | One secret (`secret-id` = vault name) | Top-level key under `aws_vaults` |
| Key | Property name in the secret's JSON | Nested key inside that vault's object |
| Value | Property value in the JSON | The secret value (string, number, etc.) |

Example: secret `app-production-mysql` in AWS with this `SecretString`:

```json
{
  "db_user": "my_db_user",
  "db_password": "my_db_password"
}
```

After the wrapper runs, Ansible receives:

```yaml
aws_vaults:
  app-production-mysql:
    db_user: "appuser"
    db_password: "…"
```

Declare only the keys you need in `required_vaults`:

```yaml
required_vaults:
  app-production-mysql: [db_user, db_password]
```

Values must be non-empty strings (or other types with `length > 0`). Plain-text secrets (non-JSON `SecretString`) are not supported.

## Installation

Add the role to your project `requirements.yml`:

```yaml
roles:
  - name: aws_secrets_manager_vaults
    src: <your-galaxy-source-or-git-url>
```

Then install:

```bash
ansible-galaxy install -r requirements.yml
```

Symlink the wrapper script into your project if you use it:

```bash
ln -s roles/aws_secrets_manager_vaults/scripts/ansible-playbook.sh ./scripts/ansible-playbook.sh
```

## Quick start

### 1. Declare what you need in the playbook

```yaml
- hosts: localhost
  roles:
    - role: aws_secrets_manager_vaults
      vars:
        required_vaults:
          vault_one: [key_one]
          vault_two: [key_one, key_two]
        expand_vaults:
          - vault_one   # promotes key_one
          - vault_two   # overwrites key_one; also adds key_two
```

- **`required_vaults`** (required): map of AWS secret name → list of required JSON keys inside that secret.
- **`expand_vaults`** (optional): ordered list of vault names whose validated keys are merged into Ansible's var space. Later vaults win on key collision (last-write-wins).

### 2. Run via the wrapper script

```bash
./scripts/ansible-playbook.sh playbook.yml [extra-ansible-flags...]
```

The script:

1. Parses vault names from `required_vaults` blocks in the playbook YAML
2. Fetches each secret from AWS Secrets Manager (`secret-id` = vault name)
3. Builds `{"aws_vaults": { "<vault>": { ... }, ... }}`
4. Runs `ansible-playbook` with `-e @<tempfile>` (file is `chmod 600`, removed on exit)

Playbook paths may be relative to your current working directory; the script resolves them to an absolute path without changing your cwd.

### 3. Use secrets in later tasks

**From `aws_vaults` directly:**

```yaml
- debug:
    msg: "{{ aws_vaults['vault_one']['key_one'] }}"
  no_log: true
```

**From promoted vars** (when `expand_vaults` is set):

```yaml
- debug:
    msg: "{{ key_one }}"
  no_log: true
```

Mark any task that touches secret values with `no_log: true`.

## Role variables

| Variable | Required | Description |
|----------|----------|-------------|
| `required_vaults` | Yes | Dict: vault name → list of required key names inside that vault's JSON |
| `expand_vaults` | No | Ordered list of vault names to promote into top-level Ansible vars |

`aws_vaults` is **not** set by the role. It must be supplied by the wrapper script (or your own mechanism) before the role runs.

## Validation checks

1. `required_vaults` is defined, is a mapping, and is non-empty
2. `aws_vaults` is defined and is a mapping
3. Every vault in `required_vaults` exists in `aws_vaults`
4. Every listed key exists in the corresponding vault (uses `in`, never direct access — avoids Jinja `AttributeError` on missing keys)
5. Every listed key is non-empty (`length > 0`; tasks use `no_log: true`)
6. If `expand_vaults` is set, every entry must also appear in `required_vaults`

Structural assertion failures produce clear, log-safe messages (no secret values). Value-touching steps use `no_log: true`.

## AWS authentication

The wrapper script checks `aws sts get-caller-identity`. If that fails, it runs `aws sso login` (with your profile, if set).

Configure credentials via the standard AWS CLI mechanisms (`aws configure`, `aws configure sso`, environment variables, etc.).

### AWS profile

Set the profile with the `AWS_PROFILE` environment variable:

```bash
export AWS_PROFILE=my-profile
./scripts/ansible-playbook.sh playbook.yml
```

## Security notes

- Secrets are written to a temporary file with mode `600` and deleted on exit
- `set +x` prevents shell xtrace from leaking values
- Use `no_log: true` on playbook tasks that consume secrets
- Prefer `aws_vaults['vault']['key']` or promoted vars only where needed; avoid printing secrets in `debug` without `no_log`

## Limitations

- The wrapper parses `required_vaults` **only from the playbook file** passed on the command line. Vault declarations in `group_vars`, `vars_files`, included playbooks, or role `defaults/` are not discovered automatically.
- Each AWS secret must return JSON parseable by `jq --argjson`.
- If no `required_vaults` block is found, the script runs `ansible-playbook` without `aws_vaults` and emits a warning; playbooks using `aws_secrets_manager_vaults` will fail unless `aws_vaults` is provided another way.


## License

MIT — see [LICENSE](LICENSE).
