# Veeam Kasten — Restore a KubeVirt VM Under a New Name

A toolkit that uses Veeam Kasten (8.5.x+) to restore a KubeVirt / OpenShift
Virtualization VM under a **new name**, into the **same or a different
namespace**, with an optional post-restore step that also renames the disks.

Effectively it turns a Kasten restore point into a reusable **VM template**:
each run stamps out a fresh, independently-named VM.

> **Status:** community tooling, provided as-is. **Test in a non-production namespace/cluster first** — the optional disk-rename step stops the VM and deletes PVCs, and the same-namespace "replace" path permanently deletes the source VM and its disks.
>
> **Not affiliated with, endorsed by, or supported by Veeam.** It wraps documented public Veeam Kasten and KubeVirt/CDI APIs.

> **This produces a structurally new VM, not a new *guest*.** The restored guest
> OS is an exact copy (same hostname, `machine-id`, SSH host keys, in-guest
> identity). To make it *genuinely* new, reconfigure the guest with your
> configuration-management tooling (Ansible / Puppet / Chef) after boot. See
> **"Making it genuinely new."**

**Requirements at a glance:** `kubectl` (always) · `python3` + CDI + OpenShift Virtualization (for the optional disk-rename step) · Bash 3.2+ (macOS/Linux) · Veeam Kasten 8.5.x+.

## Files

| File | Purpose |
|------|---------|
| `k10-vm-restore-rename.sh` | Main entry point: menu-driven restore under a new name, same or different namespace, then optional disk rename. |
| `k10-vm-rename-disks.sh` | Post-restore disk clone-and-swap (invoked by the main script, or run standalone). |
| `vm-rename-transformset.template.yaml` | `TransformSet` stencil that renames the VM object. Rendered by the script; **never applied directly**. |

Keep all three in the **same directory**.

> ⚠️ **Do not `kubectl apply` the template.** It contains `__PLACEHOLDER__`
> tokens and will fail with `namespaces "__TS_NS__" not found`. The script
> renders it for you.

---

## Quick start

```bash
chmod +x k10-vm-restore-rename.sh k10-vm-rename-disks.sh
export K10_NAMESPACE=kasten-io      # only if your install namespace differs
./k10-vm-restore-rename.sh
```

You get a menu: **1) Restore a VM under a new name**, or **2) Exit**. Choosing
Restore walks you through the inputs and the namespace decision below.

---

## Namespace scenarios (what is and isn't allowed)

The tool renames the **VM object**; by default the disks keep their original
names. Whether a restore can proceed depends on the destination namespace and
whether the source VM still occupies it.

| Source VM in target NS | Target = source NS? | Result |
|---|---|---|
| n/a | **Different** namespace | **Allowed.** Source VM state is irrelevant — no collision. |
| **Absent** (VM object *and* disks gone) | Same namespace | **Allowed.** Confirm, then restore into the same namespace. |
| **Present** (VM object and/or its disks still there) | Same namespace | **Blocked as-is** — the renamed VM would collide on PVC/DataVolume names. You are offered **Abort** (back to menu) or **Replace**. |

**Why coexistence in the same namespace is impossible:** PVCs and DataVolumes
are namespaced and must be uniquely named. The restored VM's disks reuse the
source names, so they collide with the still-present originals. Avoiding the
collision would require renaming the disks during restore — which Veeam Kasten
only permits into a *new* namespace. So two same-named-disk VMs cannot live in
one namespace; a different namespace is the clean path.

### The "Replace" path (same namespace, source present)

This is the only **destructive** path. It permanently deletes the source VM and
its disks, then restores the new VM in their place. Guardrails:

- A prominent warning lists exactly what will be deleted (VM + specific PVCs/DataVolumes).
- **Typed confirmation** — you must type the source VM name; a bare `y` is not accepted.
- Ordered teardown: delete the VM (cascading owned DataVolumes), delete any leftover DataVolumes/PVCs, then **wait for all of it to finish terminating** (Ceph finalizers included) before restoring.
- Any deletion/timeout failure aborts *before* the restore — you never end up mid-collision.

Deleted data is only recoverable from the restore point you're restoring;
anything written since is lost. If you don't need in-place tidiness, restoring
into a **different** namespace is non-destructive.

---

## What the restore does

1. **Inputs** (validated, re-prompted): source namespace (must exist); source VM name (need *not* still exist — deleted sources are fine); destination namespace (same or different; created on request if absent); destination VM name (differs from source, RFC1123, not already present).
2. **Namespace decision** as above.
3. **MAC handling** — generate new (default) or preserve original.
4. **Restore-point selection** — filtered to this VM (`k10.kasten.io/appName` + `appType=virtualMachine`), three modes (latest / list / manual-validated) with retry, plus **back to menu**.
5. **Restore** — renders the VM-only `TransformSet`, creates the `RestoreAction` in the target namespace referencing it, polls, and verifies the VM exists under the new name. Ephemeral TransformSet is deleted on success, kept on failure.
6. **Optional disk rename** — see below.

---

## Why disks are NOT renamed during the restore

Renaming a VM's disks *via Kasten transforms* breaks the data restore for
**exported** restore points: the exported snapshot is addressed by the volume's
**original identity**, and renaming the PVC makes the repository lookup miss
(`k10kopia: error: snapshot not found`). So the template renames only the
VirtualMachine object; disks keep their names (harmless in a new namespace).

---

## Optional disk rename (`k10-vm-rename-disks.sh`)

Runs **after** the restore against the already-restored in-cluster PVCs, so it
works the same whether the restore point was a **local snapshot or an
exported** one. For each PVC-backed disk, **one at a time**:

1. CDI-clone `old-pvc` → `new-pvc` (matching storageClass/accessModes/volumeMode/size; smart/snapshot clone if the driver supports it, else host-assisted copy).
2. Repoint the VM's volume at the clone and drop that disk's `dataVolumeTemplate`.
3. Delete the old DataVolume/PVC.

Then the VM is started. One-at-a-time processing caps the **temporary storage
spike at ~one disk**. It is **cosmetic** — the VM works either way — and the
main script presents it transparently, defaulting to *No*.

A **dry-run is a preview**: it prints every action, changes nothing, then asks
whether to execute the same plan for real.

Non-PVC volumes (cloud-init, configMap, secret, serviceAccount) are left
untouched.

### Standalone
```bash
./k10-vm-rename-disks.sh   # prompts: namespace, VM, old prefix, new prefix
```

### Environment knobs
| Variable | Default | Purpose |
|----------|---------|---------|
| `DRY_RUN` | `false` | Preview mutations, then offer to run for real. **Rehearse first.** |
| `CLEAR_FW_UUID` | `false` | Clear `spec…firmware.uuid` for a fresh hardware identity. |
| `START_AFTER` | `true` | Start the VM when finished. |
| `CLONE_TIMEOUT` / `STATE_TIMEOUT` | `1800` / `300` | Waits (seconds) for clone / stop-start. |
| `RD_NS` / `RD_VM` / `RD_OLD_PREFIX` / `RD_NEW_PREFIX` | — | Non-interactive inputs (set by the main script). |
| `ASSUME_YES` | `false` | Skip the helper's final confirmation. |

---

## Making it genuinely new (guest OS)

The tooling changes the VM **on the outside** — object name, namespace, disk
names, MAC, optional firmware UUID. **Inside**, the guest is a byte-for-byte
copy that still believes it is the original. Reconfigure it after first boot,
typically with Ansible / Puppet / Chef:

- hostname (`/etc/hostname`, `/etc/hosts`)
- `machine-id` (`/etc/machine-id`) — regenerate for unique identity/logging
- SSH host keys — regenerate to avoid clashes
- network identity (static IP/DNS if used)
- app-level identity (licences, cluster membership, agents keyed to hostname)

This is intentionally left to configuration management rather than baked into
the scripts.

---

## Cloud-init note

Cloud-init volumes are **not** PVC-backed, so both scripts leave them untouched.
A restored guest keeps its original cloud-init state and identity; making it
"new" is the guest-reconfiguration task above. Rewriting cloud-init at restore
time is intentionally out of scope.

---

## Limitations and constraints

- **Coexisting same-name-disk VMs in one namespace is impossible** (PVC/DataVolume collision); use a different namespace, or the destructive Replace path.
- **Same-namespace restore requires the source VM's storage to be gone** (object *and* disks). "Stopped" is not "deleted" — a stopped VM's PVCs still collide.
- **Exported restore points can't have disks renamed via transforms** — hence the VM-only template plus the separate clone-and-swap (which is source-agnostic).
- **Kasten 8.5.x+ assumed** (native VM restore).
- **`transformSetRef` is nested inside a `transforms` entry**, and the RestoreAction is created in the **target** namespace (`metadata.namespace == spec.targetNamespace`). Both were prior failure modes; the script handles them.
- **`--validate=false`** is used creating the RestoreAction (client schema wrongly marks `transforms[].json` required). Use `--validate=ignore` if your kubectl rejects it.
- **Collision detection uses the source-VM-name prefix** when the VM object is already gone; a VM with oddly-named disks could evade it. The guard refuses on any match and reports specifics.
- **Restore-point filtering depends on Kasten labels** (`LBL_APPNAME` / `LBL_APPTYPE` override if a build differs).
- **Clone storage matching is best-effort** — verify `Block` + `ReadWriteMany` if you rely on live migration.
- **No automatic rollback.** Failed restores leave artifacts + the ephemeral TransformSet for inspection.
- Not tested against a live cluster by the author — **dry-run the disk step**, and confirm status field names (`RestoreAction .status.state` = `Complete`/`Failed`) on your build.

---

## Environment reference (main script)

| Variable | Default | Purpose |
|----------|---------|---------|
| `K10_NAMESPACE` | `kasten-io` | Kasten install namespace |
| `PRESERVE_MAC` | *(ask)* | `true`/`false` to skip the MAC prompt |
| `TEMPLATE_FILE` / `DISK_HELPER` | `<script dir>/...` | Paths to the template and disk helper |
| `POLL_INTERVAL` / `TIMEOUT` | `10` / `3600` | Restore poll interval / wait budget |
| `DELETE_TIMEOUT` | `600` | Wait budget for the Replace teardown |
| `VM_KIND` / `DV_KIND` | `virtualmachines.kubevirt.io` / `datavolumes.cdi.kubevirt.io` | Resources for checks/cleanup |
| `LBL_APPNAME` / `LBL_APPTYPE` / `LBL_APPTYPE_VALUE` | `k10.kasten.io/appName` / `k10.kasten.io/appType` / `virtualMachine` | Restore-point VM labels |
