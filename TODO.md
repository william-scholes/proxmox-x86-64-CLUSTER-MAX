# Roadmap & Feature To-Do List

This document outlines upcoming feature enhancements, safety checks, and analysis tools planned for `x86-64-CLUSTER-MAX.sh`.

---

## 📋 Feature To-Do List

### 1. 🛡️ Safety & Reliability
- [ ] **Proxmox Cluster Quorum Pre-Check**
  - **Goal:** Verify that the Proxmox cluster has active quorum before attempting write operations to `/etc/pve`.
  - **Implementation:**
    - Query `pvecm status` or `pvesh get /cluster/status`.
    - If in standalone mode (single unclustered node), proceed normally.
    - If in a multi-node cluster without quorum, abort with a clear explanation that `/etc/pve` (`pmxcfs`) is read-only.
- [ ] **Pre-Flight QEMU Validation (`-v, --validate`)**
  - **Goal:** Sanity-check the generated CPU model directly against QEMU on **all participating nodes** before modifying configuration.
  - **Implementation:**
    - Execute `qemu-system-x86_64 -cpu "${BASE_MODEL},${CONFIG_FLAGS},check" -enable-kvm -display none -accel kvm` on each participating node (locally or via SSH).
    - If QEMU reports missing host feature warnings or errors on any participating node, abort before modifying `/etc/pve/virtual-guest/cpu-models.conf`.

---

### 2. ⚙️ Configuration & Base Architecture
- [ ] **Modernize Default Base Model to `x86-64-v2-AES`**
  - **Goal:** Upgrade the default base reported model from legacy `qemu64` (x86-64-v1) to `x86-64-v2-AES`.
  - **Benefit:** Better compatibility with modern OS baselines (e.g., Windows 11, RHEL 9).
- [ ] **Configurable Base Model (`-b, --base <model>` / `--reported-model <model>`)**
  - **Goal:** Allow users to specify a custom base reported model (e.g., `x86-64-v2-AES`, `kvm64`, `EPYC`, `Haswell`).

---

### 3. 🔍 Hardware Analysis & Visibility
- [ ] **Hardware Bottleneck & Diff Analysis (`--diff`)**
  - **Goal:** Identify and display the exact CPU instruction sets that were dropped during cluster intersection and report which node(s) caused the bottleneck.
  - **Example Output:**
    ```text
    === Hardware Bottleneck & Dropped Flags Analysis ===
    - avx512f      : Present on [proxmox1, proxmox2], Missing on [proxmox3]
    - amx-tile     : Present on [proxmox1], Missing on [proxmox2, proxmox3]
    - sha-ni       : Supported across 100% of queried nodes (Included)
    ```

---

### 4. 🤖 Automation & Integration
- [ ] **Machine-Readable Output (`--json`)**
  - **Goal:** Provide structured JSON output for integration into Ansible, Terraform, and CI/CD pipelines.
  - **Fields Included:**
    - `target_model`
    - `reported_model`
    - `participating_nodes`
    - `shared_raw_flags_count`
    - `added_flags_count`
    - `added_flags`
    - `blocked_flags`
    - `dropped_flags` (with missing nodes list)
    - `config_content`

---

## 📌 Retained Existing Architectural Choices
- **Backup Strategy:** Retain simple single backup (`cpu-models.conf.bak`).
- **VM Audit Tool (`--audit-vms`):** Deferred for future consideration.
