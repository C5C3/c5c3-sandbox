# ADR-0045: Check volumes on the hypervisor with a marker the guest writes and a hard reboot after a rotation of the cinder key

- Status: Proposed
- Date: 2026-11-28
- Source: [#18](https://github.com/C5C3/sandbox/issues/18)

## Context

Milestone 5 of PLAN.md is done when Part 2 Step 7 of upstream's Quick Start (metal-stack) passes on the profile `full`, the attach of a volume with a marker written and read back, and when the `cinder` key rotates and the server reads the volume again after a hard reboot. Upstream runs Step 7 by hand, and its Step 11 moves a server onto a rotated key by live migration to a second node. `full` has one hypervisor node, so no server can migrate.

`make verify` already boots `sandbox-verify-compute-server` from the image `cirros-kvm` on the first node of the pool ([ADR-0033](0033-check-the-compute-pool-in-make-verify-with-a-server-on-the-first-node.md)) and rotates the `cinder-backup` key with `rbd-rotation` ([ADR-0043](0043-check-cinder-on-rbd-in-make-verify-with-scratch-volumes-and-a-rotation-of-the-cinder-backup-key.md)). A rotation raises `keyGeneration` of a `CephClient`, and Flux leaves the raised value ([ADR-0040](0040-rotate-a-ceph-client-key-by-its-key-generation-with-flux-creating-the-clients-once.md)). The module `ceph-libvirt-secret` brings the `cinder` key to libvirt on the compute node ([ADR-0044](0044-read-the-cinder-key-on-the-compute-cluster-with-upstreams-keys-pull-on-kubernetes-hypervisor.md)).

The guest needs code of its own to write and read the volume, and the checks reach it only through its user-data and its console log. The image `cirros-kvm` is cirros 0.6.3 (`vendor/cobaltcore/deploy/bases/hypervisor-fixtures/image.yaml`), which runs a `#!` user-data once per instance. Read from the initramfs of `cirros-0.6.3-x86_64-disk.img`: `/etc/init.d/cirros-userdata` calls `cirros-per instance userdata`; `/lib/cirros/shlib_cirros` keeps the semaphore under `STATE_D=/var/lib/cirros/sem`; `/init` copies the initramfs to the disk of the instance on the first boot, so the root and the semaphore survive a hard reboot; and `/etc/init.d/rc.sysinit` runs every executable `/etc/rc3.d/S*` with `start`, expanding the list before it starts the first. `hack/lab-chaos.sh` of upstream assumes that the user-data runs again after a hard reboot ([C5C3/cobaltcore@c19daa38](https://github.com/C5C3/cobaltcore/blob/c19daa38e1473239bdce793e4b508a863b367fc7/hack/lab-chaos.sh)); the image's own scripts say otherwise.

## Decision

`scripts/lib/volume.sh` adds four checks to `make verify`, after `compute-console`, when the `ControlPlane` declares the backend `ceph1` of type `RBD` and the compute checks run:

- `volume-attach` creates the 1 GiB volume `sandbox-verify-compute-volume` on the default type, which schedules to `ceph1`, attaches it to the server, and reads the domain with `virsh dumpxml` in the container `libvirtd` of the libvirt pod of the server's node: it opens `volumes/volume-<id>` over `rbd`, through a monitor on port 3300, with the libvirt secret of `secretUUID` of `ceph1`.
- `volume-marker` waits up to 300 s for the console log to show that the guest wrote `sandbox-verify-marker` to `vdb` and read it back, and finds the image starting with it in the Rook toolbox on `sandbox-storage`.
- `volume-rotation` raises `keyGeneration` of the `CephClient` `rook-ceph/cinder` by one and waits for Ceph's new key in `openstack/ceph-client-cinder` on `sandbox-management` and on `sandbox-compute`, for a rollout of `controlplane-cinder-volume-ceph1` and, when it exists, of `controlplane-cinder-backup`, and for the container `ceph-secret` of every libvirt pod to log the digest of the new key. It compares sha256 digests only, as `rbd-rotation` does.
- `volume-reboot` reboots the server hard, in place of the live migration of Step 11, and waits up to 900 s for the guest of a new boot to read `sandbox-verify-marker` from `vdb` through the libvirt secret that now holds the new key.

The server boots with a user-data that writes the marker once `vdb` appears and installs the boot script `/etc/rc3.d/S96-sandbox-verify-volume`, which reads `vdb` at every later boot. Both print a line with the boot id of the kernel to the serial console, so the checks tell the boot that wrote from the boot that read. The guest writes the line after the login prompt, which ends without a newline, so the checks find it anywhere in a line of the console log; and a read can end in the middle of the line, as upstream's `tests/e2e-nova-libvirt/guest-dataplane/guest-lib.sh` notes, so bytes that start the marker are read again until the wait is over. A failed `volume-attach` skips `volume-marker` and `volume-reboot` and still runs `volume-rotation`; a failed `volume-marker` or `volume-rotation` skips `volume-reboot`. Every run rotates the key.

## Alternatives not taken

The kernel's line for the attached disk in the console log, with the marker written and read in the Rook toolbox. It needs no code in the guest, but the toolbox reads the image with the admin key of Ceph, so neither QEMU nor the libvirt secret would read a byte, and nothing would show that the guest reads the volume again with the new key.

A login on the console of the guest, as `cirros` with its password, to run the commands of Step 7. `openstack console log show` only reads, and the noVNC console, the one console the sandbox publishes, takes keystrokes over RFB, which `make verify` would have to send and read back from a framebuffer.

A second server that attaches the volume after the rotation. It also opens the image with the new key, but it adds a second boot of up to 600 s and a second guest on the one node, and it reads through a domain created after the rotation rather than the one that ran before it.

## Consequences

`make verify` reports 26 checks on `full` and 29 with `cinder-backup` on: 12 of the six services, 2 RBD checks, 8 of the pool and 4 volume checks. `storage`, `controlplane` and the profile of `tests/host/compute-pool.bats` keep their counts, because none of them has both `ceph1` and a pool. The volume checks always report four lines; a skip path of the compute checks reports them as skipped, naming the check that failed. Their waits are bounded at 3240 s, or 4140 s with `controlplane-cinder-backup`.

Each `make verify` on `full` raises `keyGeneration` of `cinder` by one, and nothing sets it back. A run that fails after the patch leaves the raised generation, and the next run rotates once more. The volume service, and with `cephbk` the backup service, restarts on every run. The hard reboot hits `sandbox-verify-compute-server` alone; other servers keep running.

`nova-compute` calls Cinder's public endpoint behind the Gateway to attach and detach a volume, so the pool `lab` points `cafile` of `[cinder]` at the CA of the mirrored contract, as it does for its other client sections ([ADR-0031](0031-carry-the-sandbox-ca-to-a-compute-cluster-through-the-command-layer.md)). Without it the attach ends in `CERTIFICATE_VERIFY_FAILED`, and the volume stays `reserved`, because the delete of its attachment fails the same way; the first host run of `tests/host/full.bats` showed both.

The guest reads its user-data from the metadata service, so a failed `compute-metadata` usually also leaves `volume-marker` without a line. A server that needs code after a reboot installs a boot script from its user-data, as this one does. `hack/lab-chaos.sh` belongs to upstream, which the sandbox does not run, so no issue is filed for its assumption.
