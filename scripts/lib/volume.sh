# shellcheck shell=bash
# The volume checks of make verify. Source scripts/lib/hub.sh first; the
# functions use report, poll, os_error, volume_create, polled, errfile, tmp
# and controlplane of scripts/verify.sh, which sources this
# file, compute_skip of scripts/lib/compute.sh, and rbd_storage,
# rbd_kubectl, rbd_tools, rbd_out and rbd_error of scripts/lib/rbd.sh,
# which it sources before.
#
# check_compute runs them after compute-console when the ControlPlane
# declares an entry of spec.services.cinder.backends named ceph1 of type
# RBD, in this order:
#
#   volume-attach    the 1 GiB volume sandbox-verify-compute-volume is
#                    available within 120 s and in-use on
#                    sandbox-verify-compute-server within 120 s, and the
#                    domain of the server on its node opens
#                    volumes/volume-<id> through a monitor on port 3300 with
#                    the libvirt secret of secretUUID of ceph1
#   volume-marker    within 300 s the console log shows that the guest wrote
#                    sandbox-verify-marker to vdb and read it back, and the
#                    image on sandbox-storage starts with it
#   volume-rotation  after keyGeneration of the CephClient rook-ceph/cinder
#                    rose by one, the Secret openstack/ceph-client-cinder
#                    holds Ceph's new key on sandbox-management within 300 s
#                    and on sandbox-compute within 300 s, the Deployments
#                    openstack/controlplane-cinder-volume-ceph1 and, when it
#                    exists, openstack/controlplane-cinder-backup roll within
#                    600 s each, and the container ceph-secret of every
#                    libvirt pod logs the digest of the new key within 300 s
#   volume-reboot    after a hard reboot the server is ACTIVE and the guest
#                    of a new boot reads sandbox-verify-marker from vdb,
#                    within 900 s
#
# A failed volume-attach reports volume-marker and volume-reboot as
# "skipped, volume-attach failed" and still runs volume-rotation; a failed
# volume-marker or volume-rotation skips volume-reboot, naming itself. So
# they always report four lines. The guest half is the user-data of
# volume_user_data, which compute_server passes to the server: cirros 0.6.3
# runs it once per instance, so it installs a boot script that reads vdb at
# every later boot. The checks read sandbox-compute with the kubeconfig file
# of the role and run virsh in the container libvirtd of the libvirt pod of
# the node there, and they read sandbox-storage and patch the CephClient
# cinder there as the rbd- checks do. No key reaches an argument, a file or
# a line: the Secrets go from kubectl through jq into sha256sum by pipes,
# Ceph's key into sha256sum inside the toolbox, and only the digests are
# kept. Every run raises keyGeneration of cinder by one, and nothing sets it
# back (ADR-0040); a run that fails after the patch leaves the raised
# generation. The waits are bounded at 3240 s, or 4140 s with
# controlplane-cinder-backup.

# The kubeconfig file of sandbox-compute, which volume_compute sets.
volume_kubeconfig=
# What the last call of volume_kubectl, volume_secret_digest or
# volume_ceph_digest kept, and the last line of the error of the last one
# that failed.
volume_out=
volume_error=
# The boot id of the guest that wrote the marker, which volume-marker keeps.
volume_boot=

# volume_user_data: writes the user-data of sandbox-verify-compute-server
# to $tmp/user-data. It holds no secret. dmesg -n 1 keeps the kernel's lines
# for vdb out of the lines of the marker; the 900 s cover the boot,
# compute-metadata, compute-console and the attach.
volume_user_data() {
	cat >"$tmp/user-data" <<'USERDATA'
#!/bin/sh
# The guest half of the volume checks of make verify (scripts/lib/volume.sh).
# cirros 0.6.3 runs this once per instance, so it installs the boot script
# that reads the volume at every later boot.
dmesg -n 1
cat >/etc/rc3.d/S96-sandbox-verify-volume <<'EOF'
#!/bin/sh
[ "$1" = start ] || exit 0
dmesg -n 1
(
	i=0
	while [ ! -b /dev/vdb ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
	echo "sandbox-verify-volume $(cat /proc/sys/kernel/random/boot_id) read $(head -c 21 /dev/vdb 2>/dev/null | tr -cd a-z-)"
) >/dev/ttyS0 2>&1 &
EOF
chmod 755 /etc/rc3.d/S96-sandbox-verify-volume
(
	i=0
	while [ ! -b /dev/vdb ] && [ "$i" -lt 900 ]; do sleep 1; i=$((i + 1)); done
	printf sandbox-verify-marker | dd of=/dev/vdb 2>/dev/null
	sync
	echo 3 >/proc/sys/vm/drop_caches
	echo "sandbox-verify-volume $(cat /proc/sys/kernel/random/boot_id) wrote $(head -c 21 /dev/vdb 2>/dev/null | tr -cd a-z-)"
) >/dev/ttyS0 2>&1 &
USERDATA
}

# volume_compute: sets volume_kubeconfig to the kubeconfig file of
# sandbox-compute. When sandbox_cluster or restore_kubeconfig fails, it sets
# volume_error to the first line of their message without "error: " and
# returns 1.
volume_compute() {
	local out
	# sandbox_cluster and restore_kubeconfig end the script when they cannot
	# tell, so they run in a subshell, and their message is the check's.
	if ! (sandbox_cluster compute) 2>"$errfile"; then
		out=$(_first_line "$(<"$errfile")")
		out=${out#error: }
		volume_error=${out:-$(cluster_name compute) does not exist}
		return 1
	fi
	if ! (restore_kubeconfig compute) >&2 2>"$errfile"; then
		out=$(_first_line "$(<"$errfile")")
		volume_error=${out#error: }
		return 1
	fi
	volume_kubeconfig=$(kubeconfig_path compute)
}

# volume_kubectl <argument>...: runs kubectl with the arguments against
# sandbox-compute and keeps its output in volume_out. When kubectl fails, it
# sets volume_error to the last line of its error and returns 1.
volume_kubectl() {
	if ! volume_out=$(kubectl --kubeconfig "$volume_kubeconfig" "$@" 2>"$tmp/kubectl.err"); then
		volume_error=$(_last_line "$(<"$tmp/kubectl.err")")
		return 1
	fi
}

# volume_secret_digest <kubeconfig>: keeps the sha256 of userKey of the
# Secret openstack/ceph-client-cinder of the kubeconfig's cluster in
# volume_out. When kubectl fails, it sets volume_error to the last line of
# its error and returns 1.
volume_secret_digest() {
	local out
	if ! out=$(kubectl --kubeconfig "$1" -n openstack get secret ceph-client-cinder -o json 2>"$tmp/kubectl.err" |
		jq -j '.data.userKey // empty | @base64d' | sha256sum); then
		volume_error=$(_last_line "$(<"$tmp/kubectl.err")")
		return 1
	fi
	volume_out=${out%% *}
}

# volume_ceph_digest: keeps the sha256 of the key Ceph holds for
# client.cinder in volume_out, and sets volume_error to rbd_error when the
# toolbox fails. The key stays in a variable of the shell in the toolbox,
# and printf is a builtin.
volume_ceph_digest() {
	if ! rbd_tools sh -c 'key=$(ceph auth get-key client.cinder) && printf %s "$key" | sha256sum' cinder-key-digest; then
		volume_error=$rbd_error
		return 1
	fi
	volume_out=${rbd_out%% *}
}

# volume_attach: creates the 1 GiB volume sandbox-verify-compute-volume,
# attaches it to sandbox-verify-compute-server and reports the check
# volume-attach. It sets volume of its caller to the id of the volume once
# it exists, and returns 1 when the check failed.
volume_attach() {
	local out uuid domain node pod rc=0
	uuid=$(jq -r '[(.spec.services.cinder.backends // [])[] | select(.name? == "ceph1")][0].rbd.secretUUID // empty' <<<"$controlplane")
	if [ -z "$uuid" ]; then
		report FAIL volume-attach "the backend ceph1 of the ControlPlane names no secretUUID"
		return 1
	fi
	if ! out=$(volume_create sandbox-verify-compute-volume); then
		report FAIL volume-attach "$out"
		return 1
	fi
	volume=$out
	poll available 60 openstack volume show "$volume" -f value -c status || rc=$?
	case $rc in
	0) ;;
	1)
		report FAIL volume-attach "the volume sandbox-verify-compute-volume is '$polled' after 120 s, expected available"
		return 1
		;;
	*)
		report FAIL volume-attach "$polled"
		return 1
		;;
	esac
	if ! out=$(openstack server add volume sandbox-verify-compute-server "$volume" 2>"$errfile"); then
		report FAIL volume-attach "$(os_error "$out")"
		return 1
	fi
	poll in-use 60 openstack volume show "$volume" -f value -c status || rc=$?
	case $rc in
	0) ;;
	1)
		report FAIL volume-attach "the volume sandbox-verify-compute-volume is '$polled' after 120 s, expected in-use"
		return 1
		;;
	*)
		report FAIL volume-attach "$polled"
		return 1
		;;
	esac

	# The domain of the server, and the node whose libvirt runs it.
	if ! out=$(openstack server show sandbox-verify-compute-server -f json -c OS-EXT-SRV-ATTR:instance_name \
		-c OS-EXT-SRV-ATTR:host 2>"$errfile"); then
		report FAIL volume-attach "$(os_error "$out")"
		return 1
	fi
	domain=$(jq -r '.["OS-EXT-SRV-ATTR:instance_name"] // ""' <<<"$out")
	node=$(jq -r '.["OS-EXT-SRV-ATTR:host"] // ""' <<<"$out")
	if ! volume_compute; then
		report FAIL volume-attach "$volume_error"
		return 1
	fi
	if ! volume_kubectl -n openstack get pods -l app.kubernetes.io/name=libvirt --field-selector "spec.nodeName=$node" -o json; then
		report FAIL volume-attach "$volume_error"
		return 1
	fi
	pod=$(jq -r '.items[0].metadata.name // empty' <<<"$volume_out")
	if [ -z "$pod" ]; then
		report FAIL volume-attach "no libvirt pod runs on $node"
		return 1
	fi
	if ! volume_kubectl -n openstack exec "$pod" -c libvirtd -- virsh -c qemu:///system dumpxml "$domain"; then
		report FAIL volume-attach "virsh dumpxml $domain: $volume_error"
		return 1
	fi
	if ! grep -qF -- "protocol='rbd' name='volumes/volume-$volume'" <<<"$volume_out"; then
		report FAIL volume-attach "the domain $domain has no rbd disk on volumes/volume-$volume"
		return 1
	fi
	if ! grep -qE -- "<host name='[^']+' port='3300'/>" <<<"$volume_out"; then
		report FAIL volume-attach "the domain $domain names no monitor on port 3300"
		return 1
	fi
	if ! grep -qF -- "<secret type='ceph' uuid='$uuid'/>" <<<"$volume_out"; then
		report FAIL volume-attach "the domain $domain names no libvirt secret $uuid"
		return 1
	fi
	report ok volume-attach "the volume sandbox-verify-compute-volume is in-use on sandbox-verify-compute-server, whose domain $domain on $node opens volumes/volume-$volume through a monitor on port 3300 with the libvirt secret $uuid"
}

# volume_complete <bytes>: succeeds when the bytes of a line of the guest are
# the marker or cannot be its start. The guest writes its lines after the
# login prompt of the serial console, so a line starts in the middle of a
# line of the console log, and the serial console writes it in pieces, so a
# read can end in the middle of it: bytes that start the marker are read
# again.
volume_complete() {
	[ "$1" = sandbox-verify-marker ] || [[ sandbox-verify-marker != "$1"* ]]
}

# volume_marker: the check volume-marker. It reads the console log of the
# server, and again after each of up to 150 pauses of 2 s, until the guest
# reports that it wrote the marker to vdb, keeps the boot id of that line in
# volume_boot, and reads the first bytes of the image in the toolbox of
# sandbox-storage. It returns 1 when the check failed.
volume_marker() {
	local out line bytes i
	for ((i = 0; ; i++)); do
		if ! out=$(openstack console log show sandbox-verify-compute-server 2>"$errfile"); then
			report FAIL volume-marker "$(os_error "$out")"
			return 1
		fi
		out=${out//$'\r'/}
		line=$(grep -m 1 -oE 'sandbox-verify-volume [0-9a-f-]{36} wrote [a-z-]*' <<<"$out" || :)
		bytes=${line#* wrote }
		if [ -n "$line" ] && volume_complete "$bytes"; then
			break
		fi
		if [ "$i" -ge 150 ]; then
			if [ -n "$line" ]; then
				break
			fi
			report FAIL volume-marker "the console log of sandbox-verify-compute-server shows no marker line after 300 s; the guest reads its user-data from the metadata service"
			return 1
		fi
		sleep 2
	done
	volume_boot=${line#sandbox-verify-volume }
	volume_boot=${volume_boot%% *}
	if [ "$bytes" != sandbox-verify-marker ]; then
		report FAIL volume-marker "the guest read back '$bytes' from vdb, expected sandbox-verify-marker"
		return 1
	fi
	if ! rbd_storage; then
		report FAIL volume-marker "$rbd_error"
		return 1
	fi
	if ! rbd_tools sh -c 'rbd export --no-progress "$1" - 2>/dev/null | head -c 21 | tr -cd a-z-' marker-read "volumes/volume-$volume"; then
		report FAIL volume-marker "rbd export volumes/volume-$volume: $rbd_error"
		return 1
	fi
	if [ "$rbd_out" != sandbox-verify-marker ]; then
		report FAIL volume-marker "the image volumes/volume-$volume starts with '$rbd_out', expected sandbox-verify-marker"
		return 1
	fi
	report ok volume-marker "the guest of boot $volume_boot wrote sandbox-verify-marker to vdb and read it back, and the image volumes/volume-$volume on sandbox-storage starts with it"
}

# volume_rolled <deployment> <generation>: waits up to 600 s for the
# Deployment in openstack on the hub to have another generation than the
# one given, then up to 300 s for its rollout. When it does not, it sets
# volume_error to the line of the failure and returns 1.
volume_rolled() {
	local out i
	for ((i = 0; ; i++)); do
		if ! out=$(_hub_json -n openstack get deployment "$1"); then
			volume_error=$out
			return 1
		fi
		if [ "$(jq -r '.metadata.generation // empty' <<<"$out")" != "$2" ]; then
			break
		fi
		if [ "$i" -ge 300 ]; then
			volume_error="the Deployment openstack/$1 did not roll within 600 s"
			return 1
		fi
		sleep 2
	done
	if ! hub_kubectl -n openstack rollout status "deployment/$1" --timeout=300s >/dev/null 2>"$tmp/kubectl.err"; then
		volume_error=$(_last_line "$(<"$tmp/kubectl.err")")
		return 1
	fi
}

# volume_rotation: the check volume-rotation, Part 2 Step 11 of upstream's
# Quick Start (metal-stack) for one node. It raises keyGeneration of the
# CephClient rook-ceph/cinder on sandbox-storage by one with a merge patch
# and waits up to 300 s for the Secret openstack/ceph-client-cinder on the
# hub to hold the key Ceph then holds, up to 300 s for the one on
# sandbox-compute to follow, for the rollouts of volume_rolled, and up to
# 300 s for the container ceph-secret of every libvirt pod on
# sandbox-compute to log the digest of the new key. It reads both clusters
# itself, because it also runs after a failed volume-attach. It returns 1
# when the check failed.
volume_rotation() {
	local out generation volume_generation backup_generation= first digest short pods pod pending i
	local hub rolled=controlplane-cinder-volume-ceph1
	if ! rbd_storage; then
		report FAIL volume-rotation "$rbd_error"
		return 1
	fi
	if ! volume_compute; then
		report FAIL volume-rotation "$volume_error"
		return 1
	fi
	hub=$(kubeconfig_path management)
	if ! rbd_kubectl -n rook-ceph get cephclient cinder -o json; then
		report FAIL volume-rotation "$rbd_error"
		return 1
	fi
	generation=$(jq -r '.spec.security.cephx.keyGeneration // empty' <<<"$rbd_out" 2>/dev/null) || generation=
	if [[ ! $generation =~ ^[0-9]+$ ]]; then
		report FAIL volume-rotation "the CephClient rook-ceph/cinder on sandbox-storage has no keyGeneration"
		return 1
	fi
	if ! out=$(_hub_json -n openstack get deployment controlplane-cinder-volume-ceph1); then
		report FAIL volume-rotation "$out"
		return 1
	fi
	volume_generation=$(jq -r '.metadata.generation // empty' <<<"$out")
	# The backup service mounts the cinder key too, and runs only with cephbk.
	if ! out=$(_hub_json -n openstack get deployment controlplane-cinder-backup --ignore-not-found); then
		report FAIL volume-rotation "$out"
		return 1
	fi
	if [ -n "$out" ]; then
		backup_generation=$(jq -r '.metadata.generation // empty' <<<"$out")
		rolled+=" and controlplane-cinder-backup"
	fi
	if ! volume_secret_digest "$hub"; then
		report FAIL volume-rotation "$volume_error"
		return 1
	fi
	first=$volume_out
	if ! rbd_kubectl -n rook-ceph patch cephclient cinder --type merge \
		-p "{\"spec\":{\"security\":{\"cephx\":{\"keyGeneration\":$((generation + 1))}}}}"; then
		report FAIL volume-rotation "$rbd_error"
		return 1
	fi

	# Rook writes the new key, the PushSecret hands it to OpenBao and the
	# ExternalSecrets into openstack of both clusters, each within a minute.
	for ((i = 0; ; i++)); do
		if ! volume_secret_digest "$hub"; then
			report FAIL volume-rotation "$volume_error"
			return 1
		fi
		digest=$volume_out
		if [ "$digest" != "$first" ]; then
			if ! volume_ceph_digest; then
				report FAIL volume-rotation "$volume_error"
				return 1
			fi
			if [ "$digest" = "$volume_out" ]; then
				break
			fi
		fi
		if [ "$i" -ge 150 ]; then
			if [ "$digest" = "$first" ]; then
				report FAIL volume-rotation "the Secret openstack/ceph-client-cinder on sandbox-management holds the old key after 300 s"
			else
				report FAIL volume-rotation "the Secret openstack/ceph-client-cinder on sandbox-management holds a key Ceph does not hold for client.cinder"
			fi
			return 1
		fi
		sleep 2
	done
	for ((i = 0; ; i++)); do
		if ! volume_secret_digest "$volume_kubeconfig"; then
			report FAIL volume-rotation "$volume_error"
			return 1
		fi
		if [ "$volume_out" = "$digest" ]; then
			break
		fi
		if [ "$i" -ge 150 ]; then
			report FAIL volume-rotation "the Secret openstack/ceph-client-cinder on sandbox-compute does not hold Ceph's new key after 300 s"
			return 1
		fi
		sleep 2
	done

	if ! volume_rolled controlplane-cinder-volume-ceph1 "$volume_generation"; then
		report FAIL volume-rotation "$volume_error"
		return 1
	fi
	if [ -n "$backup_generation" ] && ! volume_rolled controlplane-cinder-backup "$backup_generation"; then
		report FAIL volume-rotation "$volume_error"
		return 1
	fi

	# ceph-secret logs the first twelve hex characters of the digest of the
	# value it sets, never the key.
	short=${digest:0:12}
	if ! volume_kubectl -n openstack get pods -l app.kubernetes.io/name=libvirt -o json; then
		report FAIL volume-rotation "$volume_error"
		return 1
	fi
	pods=$(jq -r '.items[]?.metadata.name' <<<"$volume_out")
	if [ -z "$pods" ]; then
		report FAIL volume-rotation "no libvirt pod runs on sandbox-compute"
		return 1
	fi
	for ((i = 0; ; i++)); do
		pending=
		for pod in $pods; do
			if ! volume_kubectl -n openstack logs "$pod" -c ceph-secret; then
				report FAIL volume-rotation "$volume_error"
				return 1
			fi
			if [[ $volume_out != *"(sha256 $short)"* ]]; then
				pending=$pod
				break
			fi
		done
		if [ -z "$pending" ]; then
			break
		fi
		if [ "$i" -ge 150 ]; then
			report FAIL volume-rotation "the container ceph-secret of $pending logged no value with sha256 $short within 300 s"
			return 1
		fi
		sleep 2
	done
	report ok volume-rotation "keyGeneration of rook-ceph/cinder rose from $generation to $((generation + 1)), openstack/ceph-client-cinder holds Ceph's new key on sandbox-management and sandbox-compute, $rolled rolled, and ceph-secret set it on $(paste -sd ' ' <<<"$pods")"
}

# volume_reboot: the check volume-reboot. It reboots the server hard and
# reads its status and, once it is ACTIVE, its console log, and again after
# each of up to 450 pauses of 2 s, until the log shows that the guest of a
# boot other than volume_boot read vdb.
volume_reboot() {
	local out status fault line bytes boot i
	if ! out=$(openstack server reboot --hard sandbox-verify-compute-server 2>"$errfile"); then
		report FAIL volume-reboot "$(os_error "$out")"
		return
	fi
	for ((i = 0; ; i++)); do
		if ! out=$(openstack server show sandbox-verify-compute-server -f value -c status 2>"$errfile"); then
			report FAIL volume-reboot "$(os_error "$out")"
			return
		fi
		status=$(_first_line "$out")
		if [ "$status" = ERROR ]; then
			fault=$(openstack server show sandbox-verify-compute-server -f json -c fault 2>/dev/null |
				jq -r '.fault | if type == "object" then .message // "" else . // "" end' 2>/dev/null) || fault=
			report FAIL volume-reboot "the server sandbox-verify-compute-server is 'ERROR' after the hard reboot: $(_first_line "$fault")"
			return
		fi
		line=
		if [ "$status" = ACTIVE ]; then
			if ! out=$(openstack console log show sandbox-verify-compute-server 2>"$errfile"); then
				report FAIL volume-reboot "$(os_error "$out")"
				return
			fi
			out=${out//$'\r'/}
			line=$(grep -oE 'sandbox-verify-volume [0-9a-f-]{36} read [a-z-]*' <<<"$out" |
				grep -vF -- "sandbox-verify-volume $volume_boot " | tail -n 1 || :)
		fi
		bytes=${line#* read }
		if [ -n "$line" ] && volume_complete "$bytes"; then
			break
		fi
		if [ "$i" -ge 450 ]; then
			if [ -n "$line" ]; then
				break
			fi
			report FAIL volume-reboot "the console log of sandbox-verify-compute-server shows no read of a new boot 900 s after the hard reboot"
			return
		fi
		sleep 2
	done
	boot=${line#sandbox-verify-volume }
	boot=${boot%% *}
	if [ "$bytes" != sandbox-verify-marker ]; then
		report FAIL volume-reboot "the guest read '$bytes' from vdb after the hard reboot, expected sandbox-verify-marker"
		return
	fi
	report ok volume-reboot "after the hard reboot the guest of boot $boot read sandbox-verify-marker from vdb"
}

# check_volume: the four volume checks, for the server of compute_server and
# the volume of the caller.
check_volume() {
	local attached=false marked=false rotated=false
	if volume_attach; then
		attached=true
		if volume_marker; then
			marked=true
		fi
	else
		compute_skip volume-attach volume-marker
	fi
	if volume_rotation; then
		rotated=true
	fi
	if ! $attached; then
		compute_skip volume-attach volume-reboot
	elif ! $marked; then
		compute_skip volume-marker volume-reboot
	elif ! $rotated; then
		compute_skip volume-rotation volume-reboot
	else
		volume_reboot
	fi
}
