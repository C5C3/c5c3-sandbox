# ADR-0044: Read the cinder key on the compute cluster with upstream's keys-pull on kubernetes/hypervisor

- Status: Proposed
- Date: 2026-11-28
- Source: [#18](https://github.com/C5C3/sandbox/issues/18)

## Context

The container `ceph-secret` of upstream's libvirt DaemonSet (`vendor/cobaltcore/deploy/overlays/metal-stack/hypervisor/libvirt-daemonset.yaml`) mounts the Secret `openstack/ceph-client-cinder` as an optional volume, and its `ceph-secret.sh` (`libvirt-configmap.yaml`) defines the libvirt secret `090e4a3c-6c20-4e74-82dc-1a70382babe8` for `client.cinder` from it. That UUID is the `secretUUID` of the backend `ceph1`, which Cinder hands Nova with every attachment. Nothing created the Secret on `sandbox-compute`, so QEMU there had no key to open an RBD volume.

The key hand-off through OpenBao ([ADR-0007](0007-ceph-client-keys-through-openbao.md)) already serves the compute cluster. The module `openbao-remote-auth` writes the role `read-ceph-client-cinder` on `kubernetes/hypervisor` for the ServiceAccount `openstack/ceph-keys-read`, with a policy that reads `ceph/client-cinder` alone, and `make up` copies the client certificate of the compute cluster to `flux-system/openbao-client-compute` ([ADR-0039](0039-carry-the-openbao-client-certificates-to-the-remote-clusters-through-the-command-layer.md)). [ADR-0041](0041-prove-the-compute-half-of-point-3-with-a-scratch-externalsecret.md) proved these names with scratch objects and left the module that uses them to this issue.

Upstream reads the keys on its management cluster with `vendor/cobaltcore/deploy/overlays/metal-stack/ceph/cluster/keys-pull.yaml`: a ServiceAccount `ceph-keys-read`, a Certificate `ceph-keys-read-client-tls` from the ClusterIssuer `openbao-ca-issuer`, the SecretStore `openbao-ceph-store` on `kubernetes/management` as the role `read-ceph-keys`, and the ExternalSecrets `ceph-client-cinder` and `ceph-client-cinder-backup`. The compute cluster has no `openbao-ca-issuer`.

## Decision

The module `ceph-libvirt-secret` on `sandbox-compute` applies upstream's `keys-pull.yaml`, as the module `key-push` applies upstream's `keys-push.yaml` on `sandbox-storage`, with four changes:

- The Secret `openstack/ceph-keys-read-client-tls` of type `kubernetes.io/tls`, substituted from `flux-system/openbao-client-compute`, takes the place of upstream's Certificate, which a `$patch: delete` removes. The SecretStore reads the client pair and `ca.crt` from it under upstream's name.
- A `$patch: delete` removes the ExternalSecret `ceph-client-cinder-backup`: the policy grants `ceph/client-cinder` alone, so it would never turn Ready, and libvirt reads no other key.
- A JSON patch of the SecretStore replaces `server` with `https://openbao.${ADDRESSES_OPENBAO//./-}.nip.io:8200`, `mountPath` with `kubernetes/hypervisor` and `role` with `read-ceph-client-cinder`.
- The ClusterRoleBinding `ceph-keys-read-auth-delegator` gives `openstack/ceph-keys-read` `system:auth-delegator`, because OpenBao reviews its token with that token itself ([ADR-0038](0038-review-the-tokens-of-a-remote-cluster-with-the-callers-own-token.md)).

The ServiceAccount and the ExternalSecret `ceph-client-cinder` stay as upstream has them: `userKey` alone, `creationPolicy: Owner`, `refreshInterval: 1m`. The stage `compute-ceph-libvirt-secret` applies the module through `kubeconfig-compute` after `compute-access`, which creates the namespace `openstack`, `compute-controllers`, which installs External Secrets, and `management-openbao-remote-auth`. It substitutes `cluster-vars` and `openbao-client-compute`, waits for the Ready condition of the SecretStore and the ExternalSecret, and has a timeout of 30 minutes for the first push of the key. Like `management-ceph-keys`, it names no stage of the storage cluster, so an external Ceph that pushes to the same path fills it as well.

## Alternatives not taken

Manifests of the sandbox's own for the four objects. They would work the same, but they would lose the check that upstream's names still match: a rename in upstream's file now fails the patch check of `make validate` and the unit test that compares the module with upstream's file.

A copy of the hub's Secret `openstack/ceph-client-cinder` onto the compute cluster by the command layer. It needs no SecretStore on the compute cluster, but it is not what a site runs, where the compute cluster reads its key from OpenBao itself ([ADR-0007](0007-ceph-client-keys-through-openbao.md)), and a rotation would reach libvirt only at the next `make up`.

## Consequences

The scratch objects of [ADR-0041](0041-prove-the-compute-half-of-point-3-with-a-scratch-externalsecret.md) give way to the module: `tests/host/storage-keys.bats` runs it on the compute cluster and keeps one scratch ExternalSecret for the `cinder-backup` key, which the policy refuses.

A rotation of the `cinder` key reaches the libvirt secret through the refresh of one minute of the PushSecret and of the ExternalSecret, the kubelet's update of the mounted Secret and the ten-second loop of `ceph-secret`. Taking the module off removes the Secret with its ExternalSecret, and `ceph-secret` undefines the libvirt secret; a domain that opens an RBD volume after that has no key to present.

The module needs the profile to list `openbao-remote-auth` on the management cluster, which `profile_load` checks through the `dependsOn` of the stage, and `make up` to have copied the client certificate, without which the build of the stage fails and retries.
