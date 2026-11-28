#!/usr/bin/env bats
# The profile full against a real Docker: Keystone, Glance, Placement,
# Neutron, Cinder on the RBD backend ceph1 of the Ceph of sandbox-storage,
# and Nova with one KVM hypervisor node on sandbox-compute, on the TLS bus,
# with the key hand-off to both remote clusters. It runs the committed
# profile, then the scratch profile full-off, the same without
# ceph-libvirt-secret, which lives outside the tree in the test's
# directory. It checks the log of make up, the ControlPlane, the cinder key
# on sandbox-compute and its libvirt secret, the onboarding of the worker,
# make verify with its 26 checks and what it leaves, a second make up, make
# footprint, the module taken off the profile and make down. It proves the
# half of point 2 that ADR-0036 left to #18: QEMU on the compute node
# reaches the monitor and the OSDs of sandbox-storage. It needs a host that
# passes the host check for all three roles, has more than 10 % of the
# filesystem under Docker free, resolves nip.io names to private addresses,
# has curl, openssl and the OpenStack CLI with osc-placement, and reaches
# ghcr.io, quay.io, docker.io, the Helm repositories, deb.debian.org and
# github.com; it refuses to start while a sandbox exists and ends with make
# down.
#
# The tests run in file order, and each one starts from the state the one
# before left. The test of make verify skips when the host check warns
# about the resolver. No test prints a key or the data of a Secret: keys
# are compared by the sha256 of userKey, and the raw keys stay in variables
# of the test, which only compares them with the output of make verify.

ROOT=$(cd "$BATS_TEST_DIRNAME/../.." && pwd)
KUBECONFIG_DIR=$ROOT/.sandbox/kubeconfig
NODE=sandbox-compute-worker
# The libvirt secret of client.cinder that upstream's ceph-secret defines.
SECRET_UUID=090e4a3c-6c20-4e74-82dc-1a70382babe8
# The checks of make verify on full.
CHECKS="keystone-token keystone-catalog glance-catalog glance-image placement-catalog placement-classes neutron-catalog neutron-network cinder-catalog cinder-volume nova-catalog nova-services rbd-backend rbd-volume compute-pool compute-chassis compute-metadata-agent compute-hypervisor compute-network compute-server compute-metadata compute-console volume-attach volume-marker volume-rotation volume-reboot"
# The sha256 of nothing: a hash of an empty or absent userKey.
EMPTY_HASH=e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

sb_make() {
	make --no-print-directory -C "$ROOT" "$@"
}

# sb_up [<profile>]: runs make up with the committed profile full, or with
# the profile of the test's directory.
sb_up() {
	if [ -n "${1:-}" ]; then
		SANDBOX_STAGE_TIMEOUT=3600 SANDBOX_PROFILE_DIR=$BATS_FILE_TMPDIR/profiles sb_make up PROFILE="$1"
	else
		SANDBOX_STAGE_TIMEOUT=3600 sb_make up PROFILE=full
	fi
}

# sandbox_exists: succeeds when any object of a sandbox exists on the host.
sandbox_exists() {
	docker network inspect cobaltcore-sandbox >/dev/null 2>&1 ||
		[ -n "$(docker ps -aq --filter label=cobaltcore-sandbox=true)" ] ||
		kind get clusters | grep -qxE 'sandbox-(management|storage|compute)' ||
		[ -e "$ROOT/.sandbox" ]
}

# eventually <seconds> <command>...: runs the command every 2 s until it
# succeeds, for at most the seconds given.
eventually() {
	local deadline=$((SECONDS + $1))
	shift
	until "$@"; do
		if [ "$SECONDS" -ge "$deadline" ]; then
			return 1
		fi
		sleep 2
	done
}

# kc <role> <argument>...: runs kubectl against the role's cluster.
kc() {
	kubectl --kubeconfig "$KUBECONFIG_DIR/$1.yaml" "${@:2}"
}

# skip_without_resolver: skips the test, with the line of the host check as
# the reason, when the host's resolver does not answer the nip.io name of the
# Gateway.
skip_without_resolver() {
	local line
	line=$("$ROOT/scripts/preflight.sh" management | grep '^warn resolver: ' || :)
	if [ -n "$line" ]; then
		skip "$line"
	fi
}

# tools <argument>...: runs the command in the Ceph toolbox, for at most
# 60 s, because a ceph command waits for a monitor that is gone.
tools() {
	timeout 60 kubectl --kubeconfig "$KUBECONFIG_DIR/storage.yaml" -n rook-ceph exec deploy/rook-ceph-tools -- "$@"
}

# os <argument>...: runs the OpenStack CLI as the admin of make env.
os() {
	bash -c 'eval "$(make --no-print-directory -C "$1" env)" && openstack "${@:2}"' _ "$ROOT" "$@"
}

# host_loop <prefix>: prints the loop devices of the host whose backing file
# starts with the prefix, or contains it when the prefix starts with *.
host_loop() {
	local path file device
	for path in /sys/block/loop*/loop/backing_file; do
		[ -f "$path" ] || continue
		file=$(<"$path")
		# shellcheck disable=SC2053
		if [[ $file == $1* ]]; then
			device=${path%/loop/backing_file}
			echo "/dev/${device##*/} $file"
		fi
	done
}

# ready <role> <namespace> <resource> <name>: prints the status of the
# Ready condition of the object.
ready() {
	kc "$1" -n "$2" get "$3" "$4" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'
}

# key_hash <role> <namespace> <secret>: prints the sha256 of userKey of the
# Secret.
key_hash() {
	kc "$1" -n "$2" get secret "$3" -o jsonpath='{.data.userKey}' | base64 -d | sha256sum | cut -d ' ' -f 1
}

# rook_key: prints the raw key of client.cinder from the Secret Rook writes.
# Only a comparison reads it.
rook_key() {
	kc storage -n rook-ceph get secret rook-ceph-client-cinder -o jsonpath='{.data.userKey}' | base64 -d
}

# generation: prints keyGeneration of the CephClient rook-ceph/cinder.
generation() {
	kc storage -n rook-ceph get cephclient cinder -o jsonpath='{.spec.security.cephx.keyGeneration}'
}

# check_ids: prints the ids of the check lines in $output, separated by
# spaces.
check_ids() {
	grep -E '^(ok|FAIL) ' <<<"$output" | cut -d ' ' -f 2 | tr -d : | paste -sd ' '
}

# libvirt_pod: prints the name of the libvirt pod of the worker.
libvirt_pod() {
	kc compute -n openstack get pods -l app.kubernetes.io/name=libvirt --field-selector "spec.nodeName=$NODE" \
		-o jsonpath='{.items[0].metadata.name}'
}

# ceph_secret_log: prints the log of the container ceph-secret of the
# libvirt pod of the worker.
ceph_secret_log() {
	kc compute -n openstack logs "$(libvirt_pod)" -c ceph-secret 2>/dev/null
}

# libvirt_secret_set <digest>: succeeds when ceph-secret defined the libvirt
# secret and set it to a key whose sha256 starts with the first twelve hex
# characters of the digest.
libvirt_secret_set() {
	local log
	log=$(ceph_secret_log)
	[[ $log == *"defined libvirt secret $SECRET_UUID for client.cinder"* && $log == *"(sha256 ${1:0:12})"* ]]
}

# libvirt_secret_undefined: succeeds when ceph-secret undefined the libvirt
# secret because the Secret is gone.
libvirt_secret_undefined() {
	[[ $(ceph_secret_log) == *"undefined libvirt secret $SECRET_UUID because openstack/ceph-client-cinder is gone"* ]]
}

# onboarding: prints the reason of the condition Onboarding of the Hypervisor
# of the worker.
onboarding() {
	kc compute get hypervisors.kvm.cloud.sap "$NODE" -o jsonpath='{.status.conditions[?(@.type=="Onboarding")].reason}' 2>/dev/null
}

# onboarded: succeeds when onboarding prints Succeeded.
onboarded() {
	[ "$(onboarding)" = Succeeded ]
}

# no_leftovers: succeeds when no server and no volume carries a
# sandbox-verify name and the pool volumes holds no image.
no_leftovers() {
	local names images
	names=$(os server list -f value -c Name && os volume list -f value -c Name) || return 1
	images=$(tools rbd ls volumes) || return 1
	! grep -q sandbox-verify <<<"$names" && [ -z "$images" ]
}

# module_left: prints, by kind and name, what remains of the module
# ceph-libvirt-secret on sandbox-compute.
module_left() {
	kc compute -n openstack get secretstores.external-secrets.io/openbao-ceph-store \
		externalsecrets.external-secrets.io/ceph-client-cinder secrets/ceph-client-cinder \
		secrets/ceph-keys-read-client-tls serviceaccounts/ceph-keys-read --ignore-not-found -o name
	kc compute get clusterrolebindings/ceph-keys-read-auth-delegator --ignore-not-found -o name
}

# module_gone: succeeds when module_left prints nothing.
module_gone() {
	[ -z "$(module_left 2>&1)" ]
}

setup_file() {
	if sandbox_exists; then
		echo "a sandbox exists on this host; run make down first" >&2
		return 1
	fi
	touch "$BATS_FILE_TMPDIR/owned"
	mkdir -p -- "$BATS_FILE_TMPDIR/profiles"
	yq '.modules.compute -= ["ceph-libvirt-secret"]' "$ROOT/profiles/full.yaml" >"$BATS_FILE_TMPDIR/profiles/full-off.yaml"
}

teardown_file() {
	if [ -f "$BATS_FILE_TMPDIR/owned" ]; then
		sb_make down
	fi
}

@test "make up PROFILE=full writes the client certificate of sandbox-compute before it waits, brings 29 stages Ready on three clusters, and make status shows compute-ceph-libvirt-secret Ready" {
	local compute waiting
	run sb_up
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[-4]} =~ ^up:\ 29\ stages\ Ready\ on\ 3\ clusters\ at\ latest@sha256:[0-9a-f]{64}$ ]]
	compute=$(grep -nxF 'up: writing the Secret flux-system/openbao-client-compute' <<<"$output" | cut -d : -f 1)
	waiting=$(grep -nE '^up: waiting for 32 roots and stages to be Ready at ' <<<"$output" | cut -d : -f 1)
	[ -n "$compute" ] && [ -n "$waiting" ]
	[ "$compute" -lt "$waiting" ]
	run sb_make status
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output =~ (^|$'\n')compute\ +Kustomization/compute-ceph-libvirt-secret\ +True\  ]]
}

@test "the ControlPlane runs keystone, glance, placement, neutron, cinder and nova on the brownfield bus, with the backend ceph1 and remoteCompute" {
	local json
	json=$(kc management -n openstack get controlplanes.c5c3.io controlplane -o json)
	[ "$(jq -c '.spec.services | keys' <<<"$json")" = '["cinder","glance","keystone","neutron","nova","placement"]' ]
	[ "$(jq -c '.spec.infrastructure.messaging | [.secretRef.name, .tls.caBundleSecretRef.name, has("clusterRef")]' <<<"$json")" = \
		'["rabbitmq-transport-url","shared-rabbitmq-tls",false]' ]
	[ "$(jq -c '[.spec.services.cinder.backends[] | [.name, .type, .rbd.monitors, .rbd.secretUUID]]' <<<"$json")" = \
		"[[\"ceph1\",\"RBD\",[\"sandbox-storage-control-plane:3300\"],\"$SECRET_UUID\"]]" ]
	[ "$(jq -r '.spec.services.nova.remoteCompute.transportURLSecretRef.name' <<<"$json")" = controlplane-nova-remote-transport ]
}

@test "on sandbox-compute the SecretStore and the ExternalSecret are Ready, ceph-client-cinder holds userKey alone with the key of sandbox-storage, and neither the cinder-backup ExternalSecret nor the Certificate exists" {
	local hash
	[ "$(ready compute openstack secretstores.external-secrets.io openbao-ceph-store)" = True ]
	[ "$(ready compute openstack externalsecrets.external-secrets.io ceph-client-cinder)" = True ]
	[ "$(kc compute -n openstack get secret ceph-client-cinder -o json | jq -c '.data | keys')" = '["userKey"]' ]
	hash=$(key_hash compute openstack ceph-client-cinder)
	[ "$hash" != "$EMPTY_HASH" ]
	[ "$hash" = "$(key_hash storage rook-ceph rook-ceph-client-cinder)" ]
	[ -z "$(kc compute -n openstack get externalsecrets.external-secrets.io ceph-client-cinder-backup --ignore-not-found -o name)" ]
	[ -z "$(kc compute -n openstack get certificates.cert-manager.io ceph-keys-read-client-tls --ignore-not-found -o name)" ]
}

@test "within 300 s ceph-secret in the libvirt pod of the worker defines the libvirt secret of client.cinder and sets it to that key" {
	local hash
	hash=$(key_hash storage rook-ceph rook-ceph-client-cinder)
	eventually 300 libvirt_secret_set "$hash" || {
		ceph_secret_log | tail -n 20
		false
	}
}

@test "the Hypervisor of the worker reports Onboarding Succeeded within 20 minutes" {
	if ! eventually 1200 onboarded; then
		echo "Onboarding: $(onboarding)"
		kc compute get hypervisors.kvm.cloud.sap "$NODE" -o json |
			jq -r '.status.conditions[]? | "\(.type) \(.status) \(.reason): \(.message)"'
		return 1
	fi
}

@test "make verify passes the 26 checks, raises keyGeneration of cinder by one, leaves Ceph's new key in openstack on both clusters and prints neither key" {
	local before old new hash
	skip_without_resolver
	before=$(generation)
	[[ $before =~ ^[0-9]+$ ]]
	old=$(rook_key)
	[ -n "$old" ]
	run sb_make verify
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "verify: 26 of 26 checks passed" ]
	[ "$(check_ids)" = "$CHECKS" ]
	[ "$(generation)" = $((before + 1)) ]
	new=$(rook_key)
	[ -n "$new" ] && [ "$new" != "$old" ]
	hash=$(key_hash storage rook-ceph rook-ceph-client-cinder)
	[ "$(key_hash management openstack ceph-client-cinder)" = "$hash" ]
	[ "$(key_hash compute openstack ceph-client-cinder)" = "$hash" ]
	[[ $output != *"$old"* ]]
	[[ $output != *"$new"* ]]
}

@test "within 120 s after make verify no server or volume carries a sandbox-verify name, and the pool volumes holds no image" {
	eventually 120 no_leftovers || {
		os server list -f value -c Name -c Status
		os volume list -f value -c Name -c Status
		tools rbd ls volumes
		false
	}
}

@test "a second make up PROFILE=full keeps the ExternalSecret ceph-client-cinder on sandbox-compute and the Secret flux-system/openbao-client-compute" {
	local uid version
	uid=$(kc compute -n openstack get externalsecrets.external-secrets.io ceph-client-cinder -o jsonpath='{.metadata.uid}')
	version=$(kc management -n flux-system get secret openbao-client-compute -o jsonpath='{.metadata.resourceVersion}')
	[ -n "$uid" ] && [ -n "$version" ]
	run sb_up
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[-4]} =~ ^up:\ 29\ stages\ Ready\ on\ 3\ clusters\ at\ latest@sha256:[0-9a-f]{64}$ ]]
	[ "$(kc compute -n openstack get externalsecrets.external-secrets.io ceph-client-cinder -o jsonpath='{.metadata.uid}')" = "$uid" ]
	[ "$(kc management -n flux-system get secret openbao-client-compute -o jsonpath='{.metadata.resourceVersion}')" = "$version" ]
}

@test "make footprint reports the management, the storage and the compute cluster" {
	run sb_make footprint
	echo "$output"
	[ "$status" -eq 0 ]
	[[ $output == *$'\n'"sandbox-management "* ]]
	[[ $output == *$'\n'"sandbox-storage "* ]]
	[[ $output == *$'\n'"sandbox-compute "* ]]
}

@test "make up PROFILE=full-off brings 28 stages Ready and removes the module from sandbox-compute within 300 s, and ceph-secret undefines the libvirt secret" {
	local start
	run sb_up full-off
	echo "$output"
	[ "$status" -eq 0 ]
	[[ ${lines[-4]} =~ ^up:\ 28\ stages\ Ready\ on\ 3\ clusters\ at\ latest@sha256:[0-9a-f]{64}$ ]]
	start=$SECONDS
	if ! eventually 300 module_gone; then
		module_left
		return 1
	fi
	echo "gone after $((SECONDS - start)) s"
	eventually 300 libvirt_secret_undefined || {
		ceph_secret_log | tail -n 20
		false
	}
}

@test "make down leaves no network, container, cluster, state directory or OSD loop device" {
	run sb_make down
	echo "$output"
	[ "$status" -eq 0 ]
	[ "${lines[-1]}" = "down: nothing left" ]
	run docker network inspect cobaltcore-sandbox
	[ "$status" -ne 0 ]
	[ -z "$(docker ps -aq --filter label=cobaltcore-sandbox=true)" ]
	[ -z "$(kind get clusters 2>/dev/null | grep -xE 'sandbox-(management|storage|compute)')" ]
	[ ! -e "$ROOT/.sandbox" ]
	[ -z "$(host_loop /var/lib/sandbox/osd-)" ]
	[ -z "$(host_loop '*/volumeDevices/sandbox-osd-')" ]
	rm "$BATS_FILE_TMPDIR/owned"
}
