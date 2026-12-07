#!/usr/bin/env bash
# ⚠️ ESCRITA CONTROLADA
# Patch multicloud do bw-runner (bw-auto)
# - adiciona ações apply/destroy para azure e esxi
# - cria cloud_overflow.py
# - cria esqueletos Terraform (azure/esxi) sem sobrescrever existentes
#
# Padrão: --dry-run (não escreve)

set -Eeuo pipefail

RUNNER_PATH="/opt/blackwall/scripts/bw-runner"
SCRIPT_DIR="/opt/blackwall/scripts"
AZURE_DIR="/opt/blackwall/azure"
ESXI_DIR="/opt/blackwall/esxi"
MODE="dry-run"
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_BASE=""
BACKUP_DIR=""

WORKDIR="$(mktemp -d)"
TMPDIR_CLEANUP="$WORKDIR"

cleanup_tmpdir() { rm -rf "$TMPDIR_CLEANUP" >/dev/null 2>&1 || true; }
trap cleanup_tmpdir EXIT

die() { echo "[ERRO] $*" >&2; exit 1; }
info() { echo "[INFO] $*"; }
warn() { echo "[AVISO] $*"; }

usage() {
  cat <<'USAGE'
Uso:
  bash 10_patch_runner_multicloud.sh --dry-run                 # padrão (não escreve)
  bash 10_patch_runner_multicloud.sh --apply                   # aplica patch
  bash 10_patch_runner_multicloud.sh --rollback                # restaura backup mais recente

Opções adicionais:
  --runner-path <arquivo>   Caminho do bw-runner (padrão: /opt/blackwall/scripts/bw-runner)
  --script-dir <dir>        Diretório dos scripts Python (padrão: /opt/blackwall/scripts)
  --azure-dir <dir>         Diretório Terraform Azure (padrão: /opt/blackwall/azure)
  --esxi-dir <dir>          Diretório Terraform ESXi (padrão: /opt/blackwall/esxi)
  --backup-base <dir>       Base dos backups do bw-runner (padrão: diretório do runner)
USAGE
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dry-run) MODE="dry-run"; shift ;;
      --apply) MODE="apply"; shift ;;
      --rollback) MODE="rollback"; shift ;;
      --runner-path) RUNNER_PATH="${2:-}"; shift 2 ;;
      --script-dir) SCRIPT_DIR="${2:-}"; shift 2 ;;
      --azure-dir) AZURE_DIR="${2:-}"; shift 2 ;;
      --esxi-dir) ESXI_DIR="${2:-}"; shift 2 ;;
      --backup-base) BACKUP_BASE="${2:-}"; shift 2 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Argumento inválido: $1" ;;
    esac
  done
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Comando obrigatório ausente: $1"
}

cp_priv() {
  local src="$1" dst="$2"
  if cp -f "$src" "$dst" 2>/dev/null; then return 0; fi
  if command -v sudo >/dev/null 2>&1; then sudo cp -f "$src" "$dst"; return $?; fi
  return 1
}

mkdir_priv() {
  local dir="$1"
  if mkdir -p "$dir" 2>/dev/null; then return 0; fi
  if command -v sudo >/dev/null 2>&1; then sudo mkdir -p "$dir"; return $?; fi
  return 1
}

sha_priv() {
  local p="$1"
  if sha256sum "$p" 2>/dev/null; then return 0; fi
  if command -v sudo >/dev/null 2>&1; then sudo sha256sum "$p"; return $?; fi
  return 1
}

write_priv() {
  local src="$1" dst="$2"
  if cat "$src" > "$dst" 2>/dev/null; then return 0; fi
  if command -v sudo >/dev/null 2>&1; then
    sudo sh -c "cat > \"$dst\"" < "$src"
    return $?
  fi
  return 1
}

runner_has_multicloud() {
  grep -q 'BW_RUNNER_MULTICLOUD_V09_BEGIN' "$RUNNER_PATH"
}

select_anchor_pattern() {
  local patterns=(
    '^[[:space:]]*shutdown\|start\|restart\)[[:space:]]*$'
    '^[[:space:]]*capacity\)[[:space:]]*$'
    '^[[:space:]]*destroy\)[[:space:]]*$'
    '^[[:space:]]*apply-aws\)[[:space:]]*$'
  )
  local p c
  for p in "${patterns[@]}"; do
    c="$(grep -Ec "$p" "$RUNNER_PATH" || true)"
    if [[ "$c" == "1" ]]; then
      echo "$p"
      return 0
    fi
  done
  return 1
}

make_backup() {
  info "Criando backup obrigatório em: $BACKUP_DIR"
  mkdir_priv "$BACKUP_DIR" || die "Falha ao criar diretório de backup"
  cp_priv "$RUNNER_PATH" "$BACKUP_DIR/bw-runner" || die "Falha ao copiar runner para backup"

  {
    sha_priv "$BACKUP_DIR/bw-runner" || die "Falha ao gerar checksum do backup"
    sha_priv "$RUNNER_PATH" || die "Falha ao gerar checksum do runner atual"
  } > "$WORKDIR/SHA256SUMS" || die "Falha ao montar SHA256SUMS"

  cp_priv "$WORKDIR/SHA256SUMS" "$BACKUP_DIR/SHA256SUMS" || die "Falha ao salvar SHA256SUMS"
  info "Backup concluído com checksum."
}

rollback_latest() {
  local latest
  latest="$(ls -1dt "${BACKUP_BASE}"/bw-runner.bak-multicloud-* 2>/dev/null | head -n1 || true)"
  [[ -n "$latest" ]] || die "Nenhum backup multicloud encontrado em $BACKUP_BASE"
  [[ -f "$latest/bw-runner" ]] || die "Backup inválido: $latest/bw-runner ausente"

  info "Restaurando backup: $latest"
  cp_priv "$latest/bw-runner" "$RUNNER_PATH" || die "Falha ao restaurar runner"
  bash -n "$RUNNER_PATH" || die "Rollback restaurou runner com sintaxe inválida"
  info "Rollback concluído com sucesso."
}

write_cloud_overflow_py() {
  cat > "$WORKDIR/cloud_overflow.py" <<'PY'
#!/usr/bin/env python3
"""CLI multicloud (Azure/ESXi) para operações Terraform do BlackWall.

Uso previsto pelo bw-runner:
  python3 /opt/blackwall/scripts/cloud_overflow.py apply --provider azure --env-id ... --nodes 3 --region ...
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

EXIT_OK = 0
EXIT_VALIDATION = 2
EXIT_TERRAFORM = 3
EXIT_STATE = 4

DEFAULT_BASE = os.environ.get("BW_CLOUD_BASE", "/opt/blackwall")
DEFAULT_ENV_ROOT = os.environ.get("BW_ENV_ROOT", "/opt/blackwall/environments")
DEFAULT_SCRIPT_MODE = os.environ.get("BW_CLOUD_SCRIPT_MODE", "strict")


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat()


def run_cmd(cmd: list[str], *, cwd: str | None = None, timeout: int = 600) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


def json_line(payload: dict[str, Any], code: int = EXIT_OK) -> int:
    print(json.dumps(payload, ensure_ascii=False, separators=(",", ":")))
    return int(code)


def fail(action: str, provider: str, env_id: str, region: str, message: str, code: int) -> int:
    return json_line(
        {
            "ok": False,
            "action": action,
            "provider": provider,
            "env_id": env_id,
            "region": region,
            "message": message,
        },
        code=code,
    )


def provider_root(provider: str) -> Path:
    if provider == "azure":
        return Path(DEFAULT_BASE) / "azure"
    if provider == "esxi":
        return Path(DEFAULT_BASE) / "esxi"
    raise ValueError("provider inválido")


def tf_work_dir(env_id: str) -> Path:
    return Path(DEFAULT_ENV_ROOT) / env_id


def ensure_paths(provider: str, env_id: str) -> tuple[Path, Path]:
    root = provider_root(provider)
    if not root.is_dir():
        raise RuntimeError(f"Diretório Terraform do provider não encontrado: {root}")

    env_dir = tf_work_dir(env_id)
    env_dir.mkdir(parents=True, exist_ok=True)
    return root, env_dir


def validate_inputs(provider: str, region: str, env_id: str, nodes: int) -> None:
    if not re.match(r"^[a-z0-9-]{3,64}$", env_id):
        raise ValueError("env_id inválido (use letras minúsculas, números e hífen)")

    if nodes <= 0 or nodes > 9:
        raise ValueError("nodes inválido (faixa suportada: 1..9)")

    if provider == "azure":
        if not re.match(r"^[a-z]{2,20}$", region or "brazilsouth"):
            raise ValueError("região Azure inválida")
    elif provider == "esxi":
        if not re.match(r"^[A-Za-z0-9._-]{1,40}$", region or "lab-esxi-01"):
            raise ValueError("rótulo de região ESXi inválido")


def validate_session(provider: str) -> tuple[bool, str]:
    mode = DEFAULT_SCRIPT_MODE.strip().lower()

    if provider == "azure":
        cmd = ["az", "account", "show"]
    else:
        cmd = ["bash", "-lc", "test -n \"$VSPHERE_SERVER\" -a -n \"$VSPHERE_USER\" && echo ok"]

    if mode == "relaxed":
        # Modo opcional para facilitar dry-run sem CLIs no host alvo.
        return True, "validação de sessão em modo relaxado"

    try:
        proc = run_cmd(cmd, timeout=20)
    except FileNotFoundError:
        return False, f"CLI de validação não encontrada para provider={provider}"
    except subprocess.TimeoutExpired:
        return False, f"timeout ao validar sessão do provider={provider}"

    if proc.returncode != 0:
        stderr = (proc.stderr or proc.stdout or "").strip()
        return False, f"sessão inválida para provider={provider}: {stderr[:200]}"

    return True, "ok"


def write_auto_tfvars(env_dir: Path, provider: str, env_id: str, nodes: int, region: str) -> Path:
    tfvars = env_dir / "terraform.auto.tfvars.json"
    payload: dict[str, Any] = {
        "env_id": env_id,
        "nodes": int(nodes),
        "region": region,
        "admin_ssh_public_key": os.environ.get("BW_ADMIN_SSH_PUBLIC_KEY", "ssh-rsa SUBSTITUIR_CHAVE_PUBLICA"),
    }

    if provider == "esxi":
        payload.update(
            {
                "vsphere_user": os.environ.get("VSPHERE_USER", "administrator@vsphere.local"),
                "vsphere_password": os.environ.get("VSPHERE_PASSWORD", "SUBSTITUIR_SENHA"),
                "vsphere_server": os.environ.get("VSPHERE_SERVER", "esxi.local"),
                "template_name": os.environ.get("VSPHERE_TEMPLATE", "ubuntu-22-template"),
                "network_name": os.environ.get("VSPHERE_NETWORK", "VM Network"),
                "datastore": os.environ.get("VSPHERE_DATASTORE", "datastore1"),
            }
        )

    tfvars.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return tfvars


def run_terraform(root: Path, env_dir: Path, command: str) -> tuple[bool, str, str]:
    tf = [
        "terraform",
        f"-chdir={str(env_dir)}",
        command,
    ]

    if command == "init":
        tf += ["-input=false", f"-from-module={str(root)}", "-backend=false"]
    elif command == "validate":
        tf += []
    elif command == "apply":
        tf += ["-input=false", "-auto-approve"]
    elif command == "destroy":
        tf += ["-input=false", "-auto-approve"]

    try:
        proc = run_cmd(tf, timeout=2400)
    except FileNotFoundError:
        return False, "terraform não encontrado", ""
    except subprocess.TimeoutExpired:
        return False, "timeout no terraform", ""

    out = (proc.stdout or "").strip()
    err = (proc.stderr or "").strip()
    if proc.returncode != 0:
        return False, err or out or f"falha em terraform {command}", out
    return True, out, err


def terraform_outputs(env_dir: Path) -> dict[str, Any]:
    proc = run_cmd(["terraform", f"-chdir={str(env_dir)}", "output", "-json"], timeout=120)
    if proc.returncode != 0:
        return {}
    try:
        obj = json.loads(proc.stdout or "{}")
    except json.JSONDecodeError:
        return {}

    data: dict[str, Any] = {}
    for key, val in obj.items():
        if isinstance(val, dict) and "value" in val:
            data[key] = val["value"]
    return data


def state_path(env_dir: Path, provider: str) -> Path:
    return env_dir / f"cloud_{provider}_state.json"


def save_state(env_dir: Path, provider: str, env_id: str, region: str, outputs: dict[str, Any]) -> Path:
    now = utc_now_iso()
    payload = {
        "provider": provider,
        "env_id": env_id,
        "region": region,
        "updated_at": now,
        "outputs": outputs,
    }
    path = state_path(env_dir, provider)
    path.write_text(json.dumps(payload, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return path


def cmd_apply(args: argparse.Namespace) -> int:
    provider = args.provider
    action = f"apply-{provider}"

    try:
        validate_inputs(provider, args.region, args.env_id, args.nodes)
        ok_session, msg_session = validate_session(provider)
        if not ok_session:
            return fail(action, provider, args.env_id, args.region, msg_session, EXIT_VALIDATION)

        root, env_dir = ensure_paths(provider, args.env_id)
        write_auto_tfvars(env_dir, provider, args.env_id, args.nodes, args.region)

        ok, msg, _ = run_terraform(root, env_dir, "init")
        if not ok:
            return fail(action, provider, args.env_id, args.region, f"terraform init falhou: {msg}", EXIT_TERRAFORM)

        ok, msg, _ = run_terraform(root, env_dir, "validate")
        if not ok:
            return fail(action, provider, args.env_id, args.region, f"terraform validate falhou: {msg}", EXIT_TERRAFORM)

        ok, msg_apply, _ = run_terraform(root, env_dir, "apply")
        if not ok:
            return fail(action, provider, args.env_id, args.region, f"terraform apply falhou: {msg_apply}", EXIT_TERRAFORM)

        outputs = terraform_outputs(env_dir)
        save_state(env_dir, provider, args.env_id, args.region, outputs)

        return json_line(
            {
                "ok": True,
                "action": action,
                "provider": provider,
                "env_id": args.env_id,
                "region": args.region,
                "message": "apply concluído",
                "outputs": outputs,
            }
        )
    except ValueError as exc:
        return fail(action, provider, args.env_id, args.region, str(exc), EXIT_VALIDATION)
    except RuntimeError as exc:
        return fail(action, provider, args.env_id, args.region, str(exc), EXIT_STATE)


def cmd_destroy(args: argparse.Namespace) -> int:
    provider = args.provider
    action = f"destroy-{provider}"

    try:
        validate_inputs(provider, args.region, args.env_id, args.nodes)
        ok_session, msg_session = validate_session(provider)
        if not ok_session:
            return fail(action, provider, args.env_id, args.region, msg_session, EXIT_VALIDATION)

        root, env_dir = ensure_paths(provider, args.env_id)
        write_auto_tfvars(env_dir, provider, args.env_id, args.nodes, args.region)

        ok, msg, _ = run_terraform(root, env_dir, "init")
        if not ok:
            return fail(action, provider, args.env_id, args.region, f"terraform init falhou: {msg}", EXIT_TERRAFORM)

        ok, msg_destroy, _ = run_terraform(root, env_dir, "destroy")
        if not ok:
            return fail(action, provider, args.env_id, args.region, f"terraform destroy falhou: {msg_destroy}", EXIT_TERRAFORM)

        st = state_path(env_dir, provider)
        if st.exists():
            st.unlink()

        return json_line(
            {
                "ok": True,
                "action": action,
                "provider": provider,
                "env_id": args.env_id,
                "region": args.region,
                "message": "destroy concluído",
            }
        )
    except ValueError as exc:
        return fail(action, provider, args.env_id, args.region, str(exc), EXIT_VALIDATION)
    except RuntimeError as exc:
        return fail(action, provider, args.env_id, args.region, str(exc), EXIT_STATE)


def cmd_status(args: argparse.Namespace) -> int:
    provider = args.provider
    action = f"status-{provider}"
    env_dir = tf_work_dir(args.env_id)
    st = state_path(env_dir, provider)
    if not st.exists():
        return json_line(
            {
                "ok": True,
                "action": action,
                "provider": provider,
                "env_id": args.env_id,
                "region": args.region,
                "message": "estado não encontrado",
            }
        )

    data = json.loads(st.read_text(encoding="utf-8"))
    return json_line(
        {
            "ok": True,
            "action": action,
            "provider": provider,
            "env_id": args.env_id,
            "region": data.get("region") or args.region,
            "message": "ok",
            "state": data,
        }
    )


def cmd_outputs(args: argparse.Namespace) -> int:
    provider = args.provider
    action = f"outputs-{provider}"
    env_dir = tf_work_dir(args.env_id)
    st = state_path(env_dir, provider)
    if not st.exists():
        return fail(action, provider, args.env_id, args.region, "estado não encontrado", EXIT_STATE)

    data = json.loads(st.read_text(encoding="utf-8"))
    return json_line(
        {
            "ok": True,
            "action": action,
            "provider": provider,
            "env_id": args.env_id,
            "region": data.get("region") or args.region,
            "message": "ok",
            "outputs": data.get("outputs", {}),
        }
    )


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="cloud_overflow.py", description="CLI Terraform para Azure/ESXi no BlackWall")
    sub = p.add_subparsers(dest="command", required=True)

    for cmd in ("apply", "destroy", "status", "outputs"):
        sp = sub.add_parser(cmd)
        sp.add_argument("--provider", required=True, choices=["azure", "esxi"], help="Provider alvo")
        sp.add_argument("--env-id", required=True, help="ID do ambiente")
        sp.add_argument("--nodes", type=int, default=3, help="Quantidade de nós (padrão: 3)")
        sp.add_argument("--region", default="bw-k3s", help="Região/rótulo do provider")
        if cmd == "apply":
            sp.set_defaults(func=cmd_apply)
        elif cmd == "destroy":
            sp.set_defaults(func=cmd_destroy)
        elif cmd == "status":
            sp.set_defaults(func=cmd_status)
        else:
            sp.set_defaults(func=cmd_outputs)

    return p


def main() -> int:
    args = build_parser().parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())
PY
}

write_terraform_azure() {
  local base="$1"
  mkdir -p "$base"

  cat > "$base/main.tf" <<'TF'
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 3.0"
    }
  }
}

provider "azurerm" {
  features {}
}

locals {
  prefix = "bw-${var.env_id}"
}

resource "azurerm_resource_group" "rg" {
  name     = "${local.prefix}-rg"
  location = var.region
}

resource "azurerm_virtual_network" "vnet" {
  name                = "${local.prefix}-vnet"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  address_space       = ["10.230.0.0/16"]
}

resource "azurerm_subnet" "subnet" {
  name                 = "${local.prefix}-subnet"
  resource_group_name  = azurerm_resource_group.rg.name
  virtual_network_name = azurerm_virtual_network.vnet.name
  address_prefixes     = ["10.230.10.0/24"]
}

resource "azurerm_network_security_group" "nsg" {
  name                = "${local.prefix}-nsg"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  security_rule {
    name                       = "allow-ssh"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "22"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }

  security_rule {
    name                       = "allow-mongo"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "27017"
    source_address_prefix      = "*"
    destination_address_prefix = "*"
  }
}

resource "azurerm_public_ip" "pip" {
  count               = var.nodes
  name                = "${local.prefix}-pip-${count.index + 1}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
}

resource "azurerm_network_interface" "nic" {
  count               = var.nodes
  name                = "${local.prefix}-nic-${count.index + 1}"
  location            = azurerm_resource_group.rg.location
  resource_group_name = azurerm_resource_group.rg.name

  ip_configuration {
    name                          = "internal"
    subnet_id                     = azurerm_subnet.subnet.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.pip[count.index].id
  }
}

resource "azurerm_network_interface_security_group_association" "nic_nsg" {
  count                     = var.nodes
  network_interface_id      = azurerm_network_interface.nic[count.index].id
  network_security_group_id = azurerm_network_security_group.nsg.id
}

resource "azurerm_linux_virtual_machine" "node" {
  count                           = var.nodes
  name                            = "${local.prefix}-node-${count.index + 1}"
  location                        = azurerm_resource_group.rg.location
  resource_group_name             = azurerm_resource_group.rg.name
  size                            = "Standard_B2s"
  admin_username                  = "ubuntu"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.nic[count.index].id]

  admin_ssh_key {
    username   = "ubuntu"
    public_key = var.admin_ssh_public_key
  }

  os_disk {
    caching              = "ReadWrite"
    storage_account_type = "Standard_LRS"
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "0001-com-ubuntu-server-jammy"
    sku       = "22_04-lts"
    version   = "latest"
  }

  custom_data = base64encode("#cloud-config\npackage_update: true\n")
}
TF

  cat > "$base/variables.tf" <<'TF'
variable "env_id" {
  description = "ID do ambiente"
  type        = string
}

variable "nodes" {
  description = "Quantidade de nós"
  type        = number
  default     = 3
}

variable "region" {
  description = "Região Azure (ex.: brazilsouth, eastus)"
  type        = string
}

variable "admin_ssh_public_key" {
  description = "Chave pública SSH para login nas VMs"
  type        = string
}
TF

  cat > "$base/outputs.tf" <<'TF'
output "node_ips" {
  value = [for p in azurerm_public_ip.pip : p.ip_address]
}

output "private_ips" {
  value = [for n in azurerm_network_interface.nic : n.ip_configuration[0].private_ip_address]
}

output "instance_ids" {
  value = [for vm in azurerm_linux_virtual_machine.node : vm.id]
}

output "provider" {
  value = "azure"
}

output "region" {
  value = var.region
}

output "ssh_user" {
  value = "ubuntu"
}
TF

  cat > "$base/terraform.tfvars.example" <<'TF'
env_id               = "bw-ambiente-exemplo"
nodes                = 3
region               = "brazilsouth"
admin_ssh_public_key = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQD..."
TF

  cat > "$base/README.md" <<'MD'
# Terraform Azure (esqueleto BlackWall)

Este diretório contém um **esqueleto** para provisionar 3 nós Linux na Azure.

## Antes de usar
1. Copie `terraform.tfvars.example` para `terraform.tfvars`.
2. Preencha os valores reais, principalmente `admin_ssh_public_key`.
3. Faça login na Azure CLI (`az login`) no host bw-auto.

## Execução manual
```bash
terraform init
terraform validate
terraform apply -auto-approve
```

> Este material foi preparado para integração futura. Ajuste tamanho de VM, rede e políticas conforme o ambiente real.
MD
}

write_terraform_esxi() {
  local base="$1"
  mkdir -p "$base"

  cat > "$base/main.tf" <<'TF'
terraform {
  required_version = ">= 1.5.0"
  required_providers {
    vsphere = {
      source  = "hashicorp/vsphere"
      version = ">= 2.0"
    }
  }
}

provider "vsphere" {
  user                 = var.vsphere_user
  password             = var.vsphere_password
  vsphere_server       = var.vsphere_server
  allow_unverified_ssl = true
}

locals {
  vm_prefix = "bw-${var.env_id}"
}

data "vsphere_datacenter" "dc" {
  name = var.region
}

data "vsphere_datastore" "datastore" {
  name          = var.datastore
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_network" "network" {
  name          = var.network_name
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_virtual_machine" "template" {
  name          = var.template_name
  datacenter_id = data.vsphere_datacenter.dc.id
}

resource "vsphere_virtual_machine" "node" {
  count            = var.nodes
  name             = "${local.vm_prefix}-node-${count.index + 1}"
  resource_pool_id = data.vsphere_virtual_machine.template.resource_pool_id
  datastore_id     = data.vsphere_datastore.datastore.id

  num_cpus = 2
  memory   = 4096
  guest_id = data.vsphere_virtual_machine.template.guest_id

  network_interface {
    network_id   = data.vsphere_network.network.id
    adapter_type = data.vsphere_virtual_machine.template.network_interface_types[0]
  }

  disk {
    label            = "disk0"
    size             = 40
    thin_provisioned = true
  }

  clone {
    template_uuid = data.vsphere_virtual_machine.template.id

    customize {
      linux_options {
        host_name = "${local.vm_prefix}-${count.index + 1}"
        domain    = "local"
      }

      network_interface {}
    }
  }
}
TF

  cat > "$base/variables.tf" <<'TF'
variable "env_id" {
  type        = string
  description = "ID do ambiente"
}

variable "nodes" {
  type        = number
  description = "Quantidade de nós"
  default     = 3
}

variable "region" {
  type        = string
  description = "Rótulo do datacenter/cluster no vSphere"
}

variable "vsphere_user" {
  type        = string
  description = "Usuário do vSphere"
}

variable "vsphere_password" {
  type        = string
  description = "Senha do vSphere"
  sensitive   = true
}

variable "vsphere_server" {
  type        = string
  description = "Servidor vCenter/ESXi"
}

variable "template_name" {
  type        = string
  description = "Template base Linux"
}

variable "network_name" {
  type        = string
  description = "Nome da rede no vSphere"
}

variable "datastore" {
  type        = string
  description = "Datastore para as VMs"
}
TF

  cat > "$base/outputs.tf" <<'TF'
output "node_ips" {
  value = [for vm in vsphere_virtual_machine.node : try(vm.default_ip_address, "")]
}

output "private_ips" {
  value = [for vm in vsphere_virtual_machine.node : try(vm.guest_ip_addresses, [])]
}

output "instance_ids" {
  value = [for vm in vsphere_virtual_machine.node : vm.uuid]
}

output "provider" {
  value = "esxi"
}

output "region" {
  value = var.region
}

output "ssh_user" {
  value = "ubuntu"
}
TF

  cat > "$base/terraform.tfvars.example" <<'TF'
env_id           = "bw-ambiente-exemplo"
nodes            = 3
region           = "Datacenter"
vsphere_user     = "administrator@vsphere.local"
vsphere_password = "SUBSTITUIR_SENHA"
vsphere_server   = "vcenter.local"
template_name    = "ubuntu-22-template"
network_name     = "VM Network"
datastore        = "datastore1"
TF

  cat > "$base/README.md" <<'MD'
# Terraform ESXi/vSphere (esqueleto BlackWall)

Este diretório contém um **esqueleto** para provisionamento de 3 VMs clonadas de template no vSphere/ESXi.

## Antes de usar
1. Copie `terraform.tfvars.example` para `terraform.tfvars`.
2. Preencha credenciais e nomes reais (`vsphere_*`, `template_name`, `network_name`, `datastore`).
3. Garanta acesso ao endpoint vSphere a partir do host bw-auto.

## Execução manual
```bash
terraform init
terraform validate
terraform apply -auto-approve
```

> Este material é base para integração futura e pode precisar de ajustes no clone/customize conforme o template Linux usado.
MD
}

build_multicloud_block() {
  cat > "$WORKDIR/injected.block" <<'BLOCK'
  # >>> BW_RUNNER_MULTICLOUD_V09_BEGIN
  apply-azure|destroy-azure|apply-esxi|destroy-esxi)
    _bw_action="${ACTION:-${1:-apply-azure}}"
    _bw_env_id="${ENV_ID:-${2:-}}"
    _bw_nodes="${3:-3}"
    _bw_region="${4:-bw-k3s}"

    _bw_provider="azure"
    if [[ "${_bw_action}" == *"esxi" ]]; then
      _bw_provider="esxi"
    fi

    _bw_cmd_action="apply"
    if [[ "${_bw_action}" == destroy-* ]]; then
      _bw_cmd_action="destroy"
    fi

    _bw_emit_json() {
      local ok="$1" msg="$2" payload="$3"
      python3 - "$ok" "${_bw_action}" "${_bw_env_id}" "${_bw_provider}" "${_bw_region}" "$msg" "$payload" <<'PY'
import json
import sys

ok = sys.argv[1].lower() == "true"
action = sys.argv[2]
env_id = sys.argv[3]
provider = sys.argv[4]
region = sys.argv[5]
msg = sys.argv[6]
payload_raw = sys.argv[7]

extra = None
if payload_raw:
    try:
        extra = json.loads(payload_raw)
    except Exception:
        extra = payload_raw

out = {
    "ok": ok,
    "action": action,
    "env_id": env_id,
    "provider": provider,
    "region": region,
    "message": msg,
}
if extra is not None:
    out["result"] = extra

print(json.dumps(out, ensure_ascii=False, separators=(",", ":")))
PY
    }

    [[ -n "${_bw_env_id}" ]] || { _bw_emit_json false "env_id ausente" ""; exit 0; }
    [[ "${_bw_nodes}" =~ ^[0-9]+$ ]] || { _bw_emit_json false "nodes inválido" ""; exit 0; }

    _bw_py="/opt/blackwall/scripts/cloud_overflow.py"
    if [[ ! -f "${_bw_py}" ]]; then
      _bw_emit_json false "cloud_overflow.py não encontrado em ${_bw_py}" ""
      exit 0
    fi

    _bw_run_cmd=(python3 "${_bw_py}" "${_bw_cmd_action}" --provider "${_bw_provider}" --env-id "${_bw_env_id}" --nodes "${_bw_nodes}" --region "${_bw_region}")
    _bw_output="$(timeout 2400 "${_bw_run_cmd[@]}" 2>&1 || true)"
    _bw_last="$(printf '%s\n' "${_bw_output}" | tail -n1)"

    if python3 - <<'PY' "${_bw_last}" >/dev/null 2>&1
import json,sys
json.loads(sys.argv[1])
PY
    then
      _bw_ok="$(python3 - <<'PY' "${_bw_last}"
import json,sys
obj=json.loads(sys.argv[1])
print("true" if bool(obj.get("ok", False)) else "false")
PY
)"
      if [[ "${_bw_ok}" == "true" ]]; then
        _bw_emit_json true "ok" "${_bw_last}"
      else
        _bw_msg="$(python3 - <<'PY' "${_bw_last}"
import json,sys
obj=json.loads(sys.argv[1])
print(obj.get("message") or obj.get("error") or "falha no cloud_overflow")
PY
)"
        _bw_emit_json false "${_bw_msg}" "${_bw_last}"
      fi
      exit 0
    fi

    _bw_msg="${_bw_last}"
    [[ -n "${_bw_msg}" ]] || _bw_msg="falha ao executar cloud_overflow.py"
    _bw_emit_json false "${_bw_msg}" ""
    exit 0
    ;;
  # <<< BW_RUNNER_MULTICLOUD_V09_END
BLOCK
}

generate_patched_runner() {
  local anchor_pattern="$1"
  build_multicloud_block

  awk -v anchor="$anchor_pattern" -v block_file="$WORKDIR/injected.block" '
    BEGIN {
      while ((getline line < block_file) > 0) {
        block = block line "\n"
      }
      close(block_file)
    }
    {
      if ($0 ~ anchor && inserted==0) {
        printf "%s", block
        inserted=1
      }
      print
    }
    END {
      if (inserted==0) exit 3
    }
  ' "$RUNNER_PATH" > "$WORKDIR/bw-runner.new" || return 1

  return 0
}

build_assets_tmp() {
  mkdir -p "$WORKDIR/azure" "$WORKDIR/esxi"
  write_cloud_overflow_py
  write_terraform_azure "$WORKDIR/azure"
  write_terraform_esxi "$WORKDIR/esxi"
}

show_plan() {
  echo
  info "Plano de alterações:"
  echo "- Patch runner: $RUNNER_PATH"
  echo "- Criar/atualizar: $SCRIPT_DIR/cloud_overflow.py"

  if [[ -d "$AZURE_DIR" ]]; then
    echo "- Azure Terraform já existe: $AZURE_DIR (NÃO sobrescreve)"
  else
    echo "- Criar Azure Terraform: $AZURE_DIR"
  fi

  if [[ -d "$ESXI_DIR" ]]; then
    echo "- ESXi Terraform já existe: $ESXI_DIR (NÃO sobrescreve)"
  else
    echo "- Criar ESXi Terraform: $ESXI_DIR"
  fi
}

run_terraform_validation_if_available() {
  if ! command -v terraform >/dev/null 2>&1; then
    warn "terraform não encontrado; validação terraform fmt/validate não executada"
    return 0
  fi

  local d
  for d in "$1" "$2"; do
    [[ -d "$d" ]] || continue
    info "terraform fmt -check em $d"
    terraform -chdir="$d" fmt -check || warn "terraform fmt -check reportou ajustes em $d"

    info "terraform init -backend=false em $d"
    terraform -chdir="$d" init -backend=false -input=false >/dev/null

    info "terraform validate em $d"
    terraform -chdir="$d" validate
  done
}

main() {
  need_cmd awk
  need_cmd grep
  need_cmd diff
  need_cmd bash
  need_cmd sha256sum
  need_cmd python3
  need_cmd timeout

  parse_args "$@"
  if [[ -z "$BACKUP_BASE" ]]; then
    BACKUP_BASE="$(dirname "$RUNNER_PATH")"
  fi
  BACKUP_DIR="${BACKUP_BASE}/bw-runner.bak-multicloud-${TS}"

  [[ -f "$RUNNER_PATH" ]] || die "Runner não encontrado: $RUNNER_PATH"

  if [[ "$MODE" == "rollback" ]]; then
    rollback_latest
    exit 0
  fi

  show_plan
  build_assets_tmp

  local runner_already_patched=0
  if runner_has_multicloud; then
    runner_already_patched=1
    info "Runner já contém bloco multicloud (idempotente)."
    cp -f "$RUNNER_PATH" "$WORKDIR/bw-runner.new"
  else
    local anchor
    anchor="$(select_anchor_pattern || true)"
    [[ -n "$anchor" ]] || die "Não foi possível encontrar âncora única no dispatch do bw-runner"
    info "Âncora de inserção selecionada: $anchor"

    generate_patched_runner "$anchor" || die "Falha ao gerar runner patchado"
  fi

  bash -n "$WORKDIR/bw-runner.new" || die "Patch gerado com sintaxe inválida no runner"
  python3 -m py_compile "$WORKDIR/cloud_overflow.py" || die "cloud_overflow.py gerado com sintaxe inválida"

  echo
  info "Diff proposto (bw-runner):"
  diff -u "$RUNNER_PATH" "$WORKDIR/bw-runner.new" || true

  if [[ "$MODE" == "dry-run" ]]; then
    info "Dry-run: arquivos Terraform/cloud_overflow.py foram apenas simulados em $WORKDIR"
    exit 0
  fi

  if (( runner_already_patched == 0 )); then
    make_backup

    cp_priv "$WORKDIR/bw-runner.new" "$RUNNER_PATH" || die "Falha ao gravar runner patchado"
    bash -n "$RUNNER_PATH" || {
      cp_priv "$BACKUP_DIR/bw-runner" "$RUNNER_PATH" || true
      die "Sintaxe inválida após gravação do runner; rollback automático executado"
    }
  else
    info "Runner já estava patchado; backup e gravação do runner foram ignorados."
  fi

  mkdir_priv "$SCRIPT_DIR" || die "Falha ao criar $SCRIPT_DIR"
  write_priv "$WORKDIR/cloud_overflow.py" "$SCRIPT_DIR/cloud_overflow.py" || die "Falha ao gravar cloud_overflow.py"
  if command -v sudo >/dev/null 2>&1; then
    sudo chmod 755 "$SCRIPT_DIR/cloud_overflow.py" || true
  else
    chmod 755 "$SCRIPT_DIR/cloud_overflow.py" || true
  fi

  if [[ ! -d "$AZURE_DIR" ]]; then
    mkdir_priv "$AZURE_DIR" || die "Falha ao criar diretório Azure"
    write_priv "$WORKDIR/azure/main.tf" "$AZURE_DIR/main.tf" || die "Falha ao gravar Azure main.tf"
    write_priv "$WORKDIR/azure/variables.tf" "$AZURE_DIR/variables.tf" || die "Falha ao gravar Azure variables.tf"
    write_priv "$WORKDIR/azure/outputs.tf" "$AZURE_DIR/outputs.tf" || die "Falha ao gravar Azure outputs.tf"
    write_priv "$WORKDIR/azure/terraform.tfvars.example" "$AZURE_DIR/terraform.tfvars.example" || die "Falha ao gravar Azure tfvars example"
    write_priv "$WORKDIR/azure/README.md" "$AZURE_DIR/README.md" || die "Falha ao gravar Azure README"
    info "Esqueleto Terraform Azure criado em $AZURE_DIR"
  else
    info "Esqueleto Azure já existente; não sobrescrevido"
  fi

  if [[ ! -d "$ESXI_DIR" ]]; then
    mkdir_priv "$ESXI_DIR" || die "Falha ao criar diretório ESXi"
    write_priv "$WORKDIR/esxi/main.tf" "$ESXI_DIR/main.tf" || die "Falha ao gravar ESXi main.tf"
    write_priv "$WORKDIR/esxi/variables.tf" "$ESXI_DIR/variables.tf" || die "Falha ao gravar ESXi variables.tf"
    write_priv "$WORKDIR/esxi/outputs.tf" "$ESXI_DIR/outputs.tf" || die "Falha ao gravar ESXi outputs.tf"
    write_priv "$WORKDIR/esxi/terraform.tfvars.example" "$ESXI_DIR/terraform.tfvars.example" || die "Falha ao gravar ESXi tfvars example"
    write_priv "$WORKDIR/esxi/README.md" "$ESXI_DIR/README.md" || die "Falha ao gravar ESXi README"
    info "Esqueleto Terraform ESXi criado em $ESXI_DIR"
  else
    info "Esqueleto ESXi já existente; não sobrescrevido"
  fi

  run_terraform_validation_if_available "$AZURE_DIR" "$ESXI_DIR"

  info "Patch multicloud aplicado com sucesso."
  info "Backup: $BACKUP_DIR"
  info "Para reverter: bash $0 --rollback"
}

main "$@"
