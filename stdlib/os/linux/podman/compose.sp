build = (#import "build")
vm    = (#import "vm")
str   = (#import "core:strings")

/// modloopURL/modloopHash pin the Alpine netboot kernel-module squashfs for the
/// same 3.23.2 release as podman.kernel. The initramfs carries only boot
/// modules; bridge, veth, and netfilter modules come from this image.
modloopURL  = "https://dl-cdn.alpinelinux.org/alpine/v3.23/releases/x86_64/netboot-3.23.2/modloop-virt"
modloopHash = (B256 @28c3943aa20e9bb4c6ebafecea620d896faa9e51b4eb65b8513d5f7b848b3cf3)

/// ComposeSpec is a multi-container run inside one Alpine VM guest. Services
/// share an isolated podman bridge network and resolve each other by service
/// name. Images are OCI layouts, e.g. from podman.pull or podman.buildImage.
.ComposeSpec = (#Struct {.services = (#List Service)})

/// Service is one container in a compose run.
.Service = (#Struct {
	.name        = String
	.image       = build.FS
	.entrypoint  = String
	.args        = (#List String)
	.env         = (#List String)
	.wd          = String
	.mounts      = (#List ComposeMount)
	.depends_on  = (#List Dependency)
	.healthcheck = HealthCheck
	.lifecycle   = Lifecycle
})

/// ComposeMount is one container mount: a read-only bind of a build.FS, a
/// writable ephemeral named volume, or a writable named output share.
.ComposeMount = (#TaggedUnion {
	.bind   = BindMount
	.volume = VolumeMount
	.output = OutputMount
})
.BindMount    = (#Struct {
	.src = build.FS
	.dst = String
})
.VolumeMount  = (#Struct {
	.name = String
	.dst  = String
})
.OutputMount  = (#Struct {
	.name = String
	.dst  = String
})

/// Dependency waits for a service to start, become healthy, or complete.
.Dependency = (#Struct {
	.service   = String
	.condition = Condition
})
.Condition  = (#TaggedUnion {
	.started   = Unit
	.healthy   = Unit
	.completed = Unit
})

/// HealthCheck polls args inside the container until they exit 0.
.HealthCheck = (#Struct {
	.args        = (#List String)
	.interval_ms = B32
	.timeout_s   = B32
})

/// Lifecycle is whether a service stays up for the run or runs to completion.
.Lifecycle = (#TaggedUnion {
	.daemon  = Unit
	.oneshot = Unit
})

/// ComposeResult is the outcome of a compose run.
.ComposeResult = (#Struct {
	.exit_code = B32
	.services  = (#List ServiceResult)
	.outputs   = (#List OutputResult)
	.logs      = build.FS
	.console   = String
})
.ServiceResult = (#Struct {
	.name      = String
	.started   = #Bit
	.exit_code = B32
})
.OutputResult  = (#Struct {
	.name = String
	.root = build.FS
})

modloop = \(jc: build.JobCtx) build.FS {
	(build.downloadFile jc {
		.urls        = [modloopURL]
		.hash        = modloopHash
		.algo        = build.HashAlgo.SHA256
		.compression = build.CompressionFormat.NONE
	})
}

// ---- constructors ----------------------------------------------------------

.daemon = \() Lifecycle {
	{.daemon = {}}
}

.oneshot = \() Lifecycle {
	{.oneshot = {}}
}

.bind = \(src: build.FS, dst: String) ComposeMount {
	{
		.bind = (BindMount {
			.src = src
			.dst = dst
		})
	}
}

.volume = \(name: String, dst: String) ComposeMount {
	{
		.volume = (VolumeMount {
			.name = name
			.dst  = dst
		})
	}
}

.outputMount = \(name: String, dst: String) ComposeMount {
	{
		.output = (OutputMount {
			.name = name
			.dst  = dst
		})
	}
}

.afterStarted = \(service: String) Dependency {
	{.service = service .condition = {.started = {}}}
}

.afterHealthy = \(service: String) Dependency {
	{.service = service .condition = {.healthy = {}}}
}

.afterCompleted = \(service: String) Dependency {
	{.service = service .condition = {.completed = {}}}
}

// ---- small helpers ---------------------------------------------------------

b32sub = \(a: B32, b: B32) B32 {
	(#add a (#add (#xor b (B32 4294967295)) (B32 1)))
}

// cdecStr renders a B32 as decimal for shell metadata (timeouts/intervals).
cdivmod10 = \(n: B32, q: B32) (#Product B32 B32) {
	(#match n {
		0 => {q, 0},
		1 => {q, 1},
		2 => {q, 2},
		3 => {q, 3},
		4 => {q, 4},
		5 => {q, 5},
		6 => {q, 6},
		7 => {q, 7},
		8 => {q, 8},
		9 => {q, 9},
		_ => (#apply self ((#Product B32 B32) {(b32sub n 10), (#add q 1)})),
	})
}

cdigitStr = \(d: B32) String {
	(#match d {
		0 => "0",
		1 => "1",
		2 => "2",
		3 => "3",
		4 => "4",
		5 => "5",
		6 => "6",
		7 => "7",
		8 => "8",
		9 => "9",
		_ => "?",
	})
}

cdecStrRec = \(n: B32) String {
	dm = (cdivmod10 n 0)
	q  = (dm 0)
	r  = (dm 1)
	d  = (cdigitStr r)

	(#match q {
		0 => d,
		_ => (#concat (#apply self q) d),
	})
}

cdecStr = \(n: B32) String {
	(cdecStrRec n)
}

condName = \(c: Condition) String {
	(#match c {
		{.started = _} => "started",
		{.healthy = _} => "healthy",
		{.completed = _} => "completed",
		_ => "started",
	})
}

lifecycleName = \(l: Lifecycle) String {
	(#match l {
		{.daemon = _} => "daemon",
		{.oneshot = _} => "oneshot",
		_ => "daemon",
	})
}

outputsContains = \(xs: (#List String), s: String, i: B32, n: B32) Bit {
	(#match i {
		n => 0,
		_ => (#match (#eq (xs i) s) {
			1 => 1,
			0 => (#apply self ((#Product (#List String) String B32 B32) {xs, s, (#add i 1), n})),
		}),
	})
}

outputIndexRec = \(xs: (#List String), s: String, i: B32, n: B32) B32 {
	(#match i {
		n => 255,
		_ => (#match (#eq (xs i) s) {
			1 => i,
			0 => (#apply self ((#Product (#List String) String B32 B32) {xs, s, (#add i 1), n})),
		}),
	})
}

outputIndex = \(xs: (#List String), s: String) B32 {
	(outputIndexRec xs s 0 (#listlen xs))
}

collectMountOutputs = \(ms: (#List ComposeMount), i: B32, n: B32, acc: (#List String)) (#List String) {
	(#match i {
		n => acc,
		_ => {
			m    = (ms i)
			next = (#match (#which m) {
				2 => {
					o = (m 2)

					(#match (outputsContains acc o.name 0 (#listlen acc)) {
						1 => acc,
						0 => (#concat acc (#list [o.name])),
					})
				},
				_ => acc,
			})

			(#apply self ((#Product (#List ComposeMount) B32 B32 (#List String)) {ms, (#add i 1), n, next}))
		},
	})
}

collectServiceOutputs = \(ss: (#List Service), i: B32, n: B32, acc: (#List String)) (#List String) {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			next = (collectMountOutputs s.mounts 0 (#listlen s.mounts) acc)

			(#apply self ((#Product (#List Service) B32 B32 (#List String)) {ss, (#add i 1), n, next}))
		},
	})
}

collectOutputs = \(ss: (#List Service)) (#List String) {
	(collectServiceOutputs ss 0 (#listlen ss) [])
}

// ---- share paths and host mounts ------------------------------------------

inPath = \(si: B32, mi: B32) String {
	(#concat "/want/in-" (#concat (numStr si) (numStr mi)))
}

imagePath = \(i: B32) String {
	(#concat "/images/" (numStr i))
}

outPath = \(i: B32) String {
	(#concat "/want/out-" (numStr i))
}

bindMountsInService = \(ms: (#List ComposeMount), si: B32, mi: B32, mn: B32, acc: (#List vm.FSMount)) (#List vm.FSMount) {
	(#match mi {
		mn => acc,
		_  => {
			m    = (ms mi)
			next = (#match (#which m) {
				0 => {
					b = (m 0)

					(#concat acc [(vm.mount (inPath si mi) (vm.snapshot b.src))])
				},
				_ => acc,
			})

			(#apply self ((#Product (#List ComposeMount) B32 B32 B32 (#List vm.FSMount)) {ms, si, (#add mi 1), mn, next}))
		},
	})
}

bindMounts = \(ss: (#List Service), si: B32, sn: B32, acc: (#List vm.FSMount)) (#List vm.FSMount) {
	(#match si {
		sn => acc,
		_  => {
			s    = (ss si)
			next = (bindMountsInService s.mounts si 0 (#listlen s.mounts) acc)

			(#apply self ((#Product (#List Service) B32 B32 (#List vm.FSMount)) {ss, (#add si 1), sn, next}))
		},
	})
}

imageMounts = \(ss: (#List Service), si: B32, sn: B32, acc: (#List vm.FSMount)) (#List vm.FSMount) {
	(#match si {
		sn => acc,
		_  => {
			s    = (ss si)
			next = (#concat acc [(vm.mount (imagePath si) (vm.snapshot s.image))])

			(#apply self ((#Product (#List Service) B32 B32 (#List vm.FSMount)) {ss, (#add si 1), sn, next}))
		},
	})
}

outputMounts = \(names: (#List String), i: B32, n: B32, acc: (#List vm.FSMount)) (#List vm.FSMount) {
	(#match i {
		n => acc,
		_ => {
			next = (#concat acc [(vm.mount (outPath i) (vm.output (vm.none) (B64 2147483648)))])

			(#apply self ((#Product (#List String) B32 B32 (#List vm.FSMount)) {names, (#add i 1), n, next}))
		},
	})
}

// ---- run-script generation ------------------------------------------------

bindFlag = \(b: BindMount, si: B32, mi: B32) String {
	(#flatten (#list [
		" -v ",
		(shellQuote (#concat (inPath si mi) (#concat ":" (#concat b.dst ":ro")))),
	]))
}

volumeFlag = \(v: VolumeMount) String {
	(#flatten (#list [
		" -v ",
		(shellQuote (#concat "want-vol-" (#concat v.name (#concat ":" v.dst)))),
	]))
}

outputFlag = \(names: (#List String), o: OutputMount) String {
	oi = (outputIndex names o.name)

	(#flatten (#list [
		" -v ",
		(shellQuote (#concat (outPath oi) (#concat ":" o.dst))),
	]))
}

mountFlags = \(ms: (#List ComposeMount), si: B32, mi: B32, mn: B32, names: (#List String), acc: String) String {
	(#match mi {
		mn => acc,
		_  => {
			m    = (ms mi)
			flag = (#match m {
				{.bind = 'b} => (bindFlag b si mi),
				{.volume = 'v} => (volumeFlag v),
				{.output = 'o} => (outputFlag names o),
				_ => "",
			})
			next = (#concat acc flag)

			(#apply self ((#Product (#List ComposeMount) B32 B32 B32 (#List String) String) {ms, si, (#add mi 1), mn, names, next}))
		},
	})
}

envFlags = \(env: (#List String)) String {
	(#flatten (#map env \(e: String) String {
		(#flatten (#list [" -e ", (shellQuote e)]))
	}))
}

argWords = \(args: (#List String)) String {
	(#flatten (#map args \(a: String) String {
		(#flatten (#list [" ", (shellQuote a)]))
	}))
}

entrypointFlag = \(e: String) String {
	(#match (#eq e "") {
		1 => "",
		_ => (#flatten (#list [" --entrypoint ", (shellQuote e)])),
	})
}

wdFlag = \(w: String) String {
	(#match (#eq w "") {
		1 => "",
		_ => (#flatten (#list [" -w ", (shellQuote w)])),
	})
}

depsString = \(s: Service) String {
	(#flatten (#map s.depends_on \(d: Dependency) String {
		(#flatten (#list [d.service, ":", (condName d.condition), " "]))
	}))
}

indicesStr = \(i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			next = (#concat acc (#concat " " (numStr i)))

			(#apply self ((#Product B32 B32 String) {(#add i 1), n, next}))
		},
	})
}

nameArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote s.name),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

lifecycleArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote (lifecycleName s.lifecycle)),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

depsArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote (depsString s)),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

timeoutArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote (cdecStr s.healthcheck.timeout_s)),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

intervalArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote (cdecStr s.healthcheck.interval_ms)),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

hasHealthArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			h    = (#match (#eq (#listlen s.healthcheck.args) 0) {1 => "0", _ => "1"})
			arm  = (#flatten (#list [
				"\t\t",
				(numStr i),
				") printf '%s' ",
				(shellQuote h),
				" ;;\n",
			]))
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

healthNoCheckArm = \(i: B32) String {
	(#flatten (#list [
		"\t\t",
		(numStr i),
		") return 0 ;;\n",
	]))
}

healthCheckArm = \(s: Service, i: B32) String {
	ctr = (#concat "want-" s.name)

	(#flatten (#list [
		"\t\t",
		(numStr i),
		") $P exec ",
		(shellQuote ctr),
		(argWords s.healthcheck.args),
		" >/dev/null 2>&1 ;;\n",
	]))
}

healthArms = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			arm  = (#match (#eq (#listlen s.healthcheck.args) 0) {
				1 => (healthNoCheckArm i),
				_ => (healthCheckArm s i),
			})
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

commonRunFlags = \(s: Service, si: B32, names: (#List String)) String {
	ctr = (#concat "want-" s.name)
	mf  = (mountFlags s.mounts si 0 (#listlen s.mounts) names "")

	(#flatten (#list [
		" --name ",
		(shellQuote ctr),
		" --network=wantnet --network-alias ",
		(shellQuote s.name),
		" --cgroups=disabled --tmpfs /dev/pts",
		(wdFlag s.wd),
		(entrypointFlag s.entrypoint),
		(envFlags s.env),
		mf,
	]))
}

startDaemonArm = \(s: Service, i: B32, names: (#List String)) String {
	img = (#concat "localhost/" (#concat s.name ":latest"))

	(#flatten (#list [
		"\t\t",
		(numStr i),
		") $P run -d",
		(commonRunFlags s i names),
		" ",
		(shellQuote img),
		(argWords s.args),
		" >/dev/null ;;\n",
	]))
}

startDisableArm = \(i: B32) String {
	(#flatten (#list [
		"\t\t",
		(numStr i),
		") return 1 ;;\n",
	]))
}

startArms = \(ss: (#List Service), i: B32, n: B32, names: (#List String), acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			lc   = (lifecycleName s.lifecycle)
			arm  = (#match (#eq lc "daemon") {
				1 => (startDaemonArm s i names),
				_ => (startDisableArm i),
			})
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 (#List String) String) {ss, (#add i 1), n, names, next}))
		},
	})
}

runDisableArm = \(i: B32) String {
	(#flatten (#list [
		"\t\t",
		(numStr i),
		") return 1 ;;\n",
	]))
}

runOneshotArm = \(s: Service, i: B32, names: (#List String)) String {
	img = (#concat "localhost/" (#concat s.name ":latest"))

	(#flatten (#list [
		"\t\t",
		(numStr i),
		") $P run",
		(commonRunFlags s i names),
		" ",
		(shellQuote img),
		(argWords s.args),
		" ;;\n",
	]))
}

runArms = \(ss: (#List Service), i: B32, n: B32, names: (#List String), acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			lc   = (lifecycleName s.lifecycle)
			arm  = (#match (#eq lc "daemon") {
				1 => (runDisableArm i),
				_ => (runOneshotArm s i names),
			})
			next = (#concat acc arm)

			(#apply self ((#Product (#List Service) B32 B32 (#List String) String) {ss, (#add i 1), n, names, next}))
		},
	})
}

loadImageCalls = \(ss: (#List Service), i: B32, n: B32, acc: String) String {
	(#match i {
		n => acc,
		_ => {
			s    = (ss i)
			call = (#flatten (#list [
				"if ! load_one ",
				(shellQuote (imagePath i)),
				" ",
				(shellQuote s.name),
				"; then failed=1; fi\n",
			]))
			next = (#concat acc call)

			(#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, next}))
		},
	})
}

composeScript = \(spec: ComposeSpec) String {
	ss    = spec.services
	n     = (#listlen ss)
	names = (collectOutputs ss)
	idxs  = (indicesStr 0 n "")
	loads = (loadImageCalls ss 0 n "")
	head  = (#flatten (#list [
		"#!/bin/sh\n",
		"exec >/dev/console 2>&1\n",
		"mkdir -p /etc/containers\n",
		"printf '[network]\\nfirewall_driver = \"none\"\\n' > /etc/containers/containers.conf\n",
		"export CONTAINERS_CONF=/etc/containers/containers.conf\n",
		"P='podman --root=/var/lib/containers/storage --runroot=/run/containers/storage --storage-driver=overlay --events-backend=file --cgroup-manager=cgroupfs'\n",
	]))
	setup = (#flatten (#list [
		"export PATH=/usr/sbin:/usr/bin:/sbin:/bin\n",
		"mkdir -p /var/lib/containers/storage /run/containers/storage /want/logs /tmp/state /modloop /lib/modules\n",
		"mount -t squashfs -o loop,ro /modloop-virt /modloop 2>/dev/null || echo 'WANT-COMPOSE: modloop mount failed' > /dev/console\n",
		"if [ -d /modloop/modules ]; then mount --bind /modloop/modules /lib/modules; else mount --bind /modloop /lib/modules; fi\n",
		"for m in bridge veth br_netfilter nf_tables nf_conntrack nf_nat ip_tables iptable_filter iptable_nat loop dm_mod; do modprobe $m 2>/dev/null || true; done\n",
		"svc_count=",
		(cdecStr n),
		"\n",
		"svc_indices='",
		idxs,
		"'\n",
		"failed=0\n",
		"svc_name() {\n\tcase \"$1\" in\n",
		(nameArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_lifecycle() {\n\tcase \"$1\" in\n",
		(lifecycleArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_deps() {\n\tcase \"$1\" in\n",
		(depsArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_timeout() {\n\tcase \"$1\" in\n",
		(timeoutArms ss 0 n ""),
		"\tesac\n}\n",
	]))
	mid   = (#flatten (#list [
		"svc_interval() {\n\tcase \"$1\" in\n",
		(intervalArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_has_health() {\n\tcase \"$1\" in\n",
		(hasHealthArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_health() {\n\tcase \"$1\" in\n",
		(healthArms ss 0 n ""),
		"\tesac\n}\n",
		"svc_start() {\n\tcase \"$1\" in\n",
		(startArms ss 0 n names ""),
		"\tesac\n}\n",
		"svc_run() {\n\tcase \"$1\" in\n",
		(runArms ss 0 n names ""),
		"\tesac\n}\n",
		schedulerScript,
	]))
	tail  = (#flatten (#list [
		loads,
		"if [ \"$failed\" = \"0\" ]; then\n",
		"  if ! $P network create wantnet; then\n",
		"    echo 'WANT-COMPOSE: network create failed' > /dev/console\n",
		"    failed=1\n",
		"  fi\n",
		"fi\n",
		runServicesScript,
		teardownScript,
	]))

	(#concat (#concat (#concat head setup) (#concat mid tail)) "")
}

schedulerScript = (String `load_one() {
	imgdir=$1
	svcname=$2
	tar -C "$imgdir" -cf /tmp/image.tar . || return 1
	loadout=$($P load -i /tmp/image.tar 2>&1)
	loadstatus=$?
	r=$(printf '%s\n' "$loadout" | sed -n 's/^Loaded image: //p' | tail -1)
	if [ "$loadstatus" -ne 0 ] || [ -z "$r" ]; then
		echo "PODMAN-LOAD-FAILED[$svcname]: $loadout" > /dev/console
		rm -f /tmp/image.tar
		return 1
	fi
	if ! $P tag "$r" "localhost/$svcname:latest"; then
		rm -f /tmp/image.tar
		return 1
	fi
	rm -f /tmp/image.tar
}
find_svc() {
	want=$1
	for i in $svc_indices; do
		if [ "$(svc_name "$i")" = "$want" ]; then
			printf '%s' "$i"
			return 0
		fi
	done
	return 1
}
wait_running() {
	i=$1
	$P inspect -f '{{.State.Running}}' "want-$(svc_name "$i")" 2>/dev/null | grep -q true
}
wait_healthy() {
	i=$1
	if [ -f "/tmp/state/healthy_$i" ]; then
		return 0
	fi
	name=$(svc_name "$i")
	timeout=$(svc_timeout "$i")
	interval=$(svc_interval "$i")
	start=$(date +%s)
	while :; do
		if svc_health "$i"; then
			touch "/tmp/state/healthy_$i"
			return 0
		fi
		if ! wait_running "$i"; then
			echo "WANT-COMPOSE: service $name exited before becoming healthy" > /dev/console
			return 1
		fi
		now=$(date +%s)
		if [ $((now - start)) -ge "$timeout" ]; then
			echo "WANT-COMPOSE: service $name health check timed out after ${timeout}s" > /dev/console
			return 1
		fi
		if [ "$interval" -lt 1000 ]; then
			sleep 1
		else
			sleep $(( (interval + 999) / 1000 ))
		fi
	done
}
deps_satisfied() {
	for pair in $(svc_deps "$1"); do
		depname=${pair%:*}
		cond=${pair#*:}
		if ! didx=$(find_svc "$depname"); then
			echo "WANT-COMPOSE: unknown dependency $depname" > /dev/console
			return 2
		fi
		case "$cond" in
		started)
			[ -f "/tmp/state/started_$didx" ] || return 1
			;;
		completed)
			if [ -f "/tmp/state/done_$didx" ]; then
				rc=$(cat "/tmp/state/done_$didx")
				if [ "$rc" != "0" ]; then
					echo "WANT-COMPOSE: dependency $depname exited $rc" > /dev/console
					return 2
				fi
			else
				return 1
			fi
			;;
		healthy)
			if [ -f "/tmp/state/healthy_$didx" ]; then
				:
			elif [ -f "/tmp/state/started_$didx" ]; then
				wait_healthy "$didx" || return 2
			else
				return 1
			fi
			;;
		*)
			echo "WANT-COMPOSE: unknown condition $cond" > /dev/console
			return 2
			;;
		esac
	done
	return 0
}
collect_logs() {
	for i in $svc_indices; do
		if [ -f "/tmp/state/started_$i" ]; then
			name=$(svc_name "$i")
			$P logs "want-$name" > "/want/logs/$name.log" 2>&1 || true
		fi
	done
}
cleanup() {
	st=${final_status:-1}
	for i in $svc_indices; do
		if [ "$(svc_lifecycle "$i")" = "daemon" ] && [ -f "/tmp/state/started_$i" ]; then
			name=$(svc_name "$i")
			$P stop -t 5 "want-$name" >/dev/null 2>&1 || true
		fi
	done
	collect_logs
	for i in $svc_indices; do
		if [ -f "/tmp/state/started_$i" ]; then
			name=$(svc_name "$i")
			printf 'WANT-SVC:%s:STARTED\n' "$i" > /dev/console
			if [ -f "/tmp/state/done_$i" ]; then
				rc=$(cat "/tmp/state/done_$i")
			else
				rc=0
			fi
			printf 'WANT-SVC:%s:EXIT:%s\n' "$i" "$rc" > /dev/console
			$P rm -f "want-$name" >/dev/null 2>&1 || true
		fi
	done
	$P network rm wantnet >/dev/null 2>&1 || true
	sync
	echo "WANT-COMPOSE: done status=$st" > /dev/console
	printf 'WANT-EXIT:%s\n' "$st" > /dev/console
	sync
	poweroff -f
}
trap cleanup EXIT
`)

runServicesScript = (String `if [ "$failed" = "0" ]; then
	while :; do
		complete=1
		for i in $svc_indices; do
			lc=$(svc_lifecycle "$i")
			if [ "$lc" = "daemon" ]; then
				if [ -f "/tmp/state/started_$i" ]; then continue; fi
			else
				if [ -f "/tmp/state/done_$i" ]; then continue; fi
			fi
			complete=0
		done
		if [ "$complete" = "1" ]; then break; fi
		progress=0
		for i in $svc_indices; do
			lc=$(svc_lifecycle "$i")
			if [ "$lc" = "daemon" ]; then
				if [ -f "/tmp/state/started_$i" ]; then continue; fi
			else
				if [ -f "/tmp/state/done_$i" ]; then continue; fi
			fi
			deps_satisfied "$i"
			dr=$?
			if [ "$dr" = "2" ]; then failed=1; break; fi
			if [ "$dr" != "0" ]; then continue; fi
			name=$(svc_name "$i")
			if [ "$lc" = "daemon" ]; then
				if svc_start "$i"; then
					touch "/tmp/state/started_$i"
					progress=1
				else
					echo "WANT-COMPOSE: failed to start $name" > /dev/console
					failed=1
					break
				fi
			else
				touch "/tmp/state/started_$i"
				svc_run "$i"
				rc=$?
				printf '%s' "$rc" > "/tmp/state/done_$i"
				progress=1
				if [ "$rc" != "0" ]; then
					echo "WANT-COMPOSE: oneshot $name exited $rc" > /dev/console
					failed=1
					break
				fi
			fi
		done
		if [ "$failed" = "1" ]; then break; fi
		if [ "$progress" = "0" ]; then
			echo "WANT-COMPOSE: dependency deadlock or cycle" > /dev/console
			failed=1
			break
		fi
	done
fi
if [ "$failed" = "0" ]; then
	for i in $svc_indices; do
		if [ "$(svc_lifecycle "$i")" = "daemon" ]; then
			if [ "$(svc_has_health "$i")" = "1" ]; then
				if ! wait_healthy "$i"; then
					failed=1
					break
				fi
			else
				if ! wait_running "$i"; then
					echo "WANT-COMPOSE: service $(svc_name "$i") is not running" > /dev/console
					failed=1
					break
				fi
			fi
		fi
	done
fi
`)

teardownScript = (String `if [ "$failed" = "0" ]; then
	final_status=0
else
	final_status=1
fi
exit 0
`)

// ---- result parsing --------------------------------------------------------

parseSvcStarted = \(console: String, i: B32) Bit {
	marker = (#flatten (#list ["WANT-SVC:", (numStr i), ":STARTED"]))
	idx    = (str.index console marker)

	(#match (#which idx) {
		1 => 1,
		_ => 0,
	})
}

parseSvcExit = \(console: String, i: B32) B32 {
	marker = (#flatten (#list ["WANT-SVC:", (numStr i), ":EXIT:"]))
	idx    = (str.index console marker)

	(#match (#which idx) {
		1 => {
			start = (#add (idx 1) (str.len marker))

			(parseDigits console start (str.len console) 0)
		},
		_ => 0,
	})
}

serviceResults = \(ss: (#List Service), i: B32, n: B32, console: String) (#List ServiceResult) {
	(#match i {
		n => ((#List ServiceResult) []),
		_ => {
			s       = (ss i)
			started = (parseSvcStarted console i)
			code    = (parseSvcExit console i)
			one     = (ServiceResult {
				.name      = s.name
				.started   = started
				.exit_code = code
			})
			rest    = (#apply self ((#Product (#List Service) B32 B32 String) {ss, (#add i 1), n, console}))

			(#concat (#list [one]) rest)
		},
	})
}

outputResults = \(names: (#List String), i: B32, n: B32, vres: vm.VmResult) (#List OutputResult) {
	(#match i {
		n => ((#List OutputResult) []),
		_ => {
			one  = (OutputResult {
				.name = (names i)
				.root = (vm.outputTree vres i)
			})
			rest = (#apply self ((#Product (#List String) B32 B32 vm.VmResult) {names, (#add i 1), n, vres}))

			(#concat (#list [one]) rest)
		},
	})
}

composeResultFrom = \(spec: ComposeSpec, vres: vm.VmResult, console: String) ComposeResult {
	names    = (collectOutputs spec.services)
	outCount = (#listlen names)
	logsIdx  = outCount
	outputs  = (outputResults names 0 outCount vres)
	logs     = (vm.outputTree vres logsIdx)
	code     = (parseExit console)
	svcs     = (serviceResults spec.services 0 (#listlen spec.services) console)

	(ComposeResult {
		.exit_code = code
		.services  = svcs
		.outputs   = outputs
		.logs      = logs
		.console   = console
	})
}

// ---- VM task ---------------------------------------------------------------

composeTask = \(jc: build.JobCtx, spec: ComposeSpec) vm.AMD64Task {
	rootfs    = (toolchain jc)
	script    = (build.fsAssemble jc [
		(build.ent "want-podman.sh" (build.file jc (composeScript spec) 0o100755)),
		(build.ent "modloop-virt" (modloop jc)),
	])
	root      = (build.merge jc [rootfs, script])
	initrdFs  = (initrd jc (build.fsAssemble jc [(build.ent "init" (build.file jc guestInit 0o100755))]))
	names     = (collectOutputs spec.services)
	imgs      = (imageMounts spec.services 0 (#listlen spec.services) [])
	binds     = (bindMounts spec.services 0 (#listlen spec.services) [])
	outs      = (outputMounts names 0 (#listlen names) [])
	logs      = [(vm.mount "/want/logs" (vm.output (vm.none) (B64 268435456)))]
	fsMounts  = (#concat
		(#concat
		(#concat
		(#concat [(vm.mount "/" (vm.overlayFS (vm.snapshotFS root) (vm.scratchFS (B64 4294967296))))] imgs)
		binds)
		outs)
		logs)
	devices   = (vm.fsDevice fsMounts)
	imgCount  = (#listlen spec.services)
	bindCount = (#listlen binds)
	outStart  = (#add (#add imgCount bindCount) (B32 1))
	outputs   = (outputDevices outStart 0 (#listlen names)
		[(vm.Output {.index = (#add outStart (#listlen names))})])

	{.kernel = (kernel jc) .kargs = [] .initrd = (vm.some initrdFs) .devices = devices .qemu_stdout = {.log = "vmm"} .qemu_stderr = {.log = "vmm"} .outputs = outputs}
}

outputDevices = \(start: B32, i: B32, n: B32, acc: (#List vm.Output)) (#List vm.Output) {
	(#match i {
		n => acc,
		_ => {
			next = (#concat acc [(vm.Output {.index = (#add start i)})])

			(#apply self ((#Product B32 B32 B32 (#List vm.Output)) {start, (#add i 1), n, next}))
		},
	})
}

// ---- public entry points ---------------------------------------------------

/// compose runs the multi-service spec in one VM guest. The result carries the
/// aggregate exit code, per-service status, named outputs, logs, and console.
.compose = \(jc: build.JobCtx, spec: ComposeSpec) ComposeResult {
	(composeWith jc (build.budget jc) spec)
}

/// composeWith is compose under an explicit VM job budget.
.composeWith = \(jc: build.JobCtx, budget: build.Cost, spec: ComposeSpec) ComposeResult {
	(waitCompose jc spec (build.spawn jc budget (build.SmallString "vm.amd64") (#anyValue (composeTask jc spec))))
}

waitCompose = \(jc: build.JobCtx, spec: ComposeSpec, id: build.JobID) ComposeResult {
	(finishCompose jc spec id (#unwrap vm.VmResult (build.await jc id)))
}

finishCompose = \(jc: build.JobCtx, spec: ComposeSpec, id: build.JobID, vres: vm.VmResult) ComposeResult {
	(composeResultFrom spec vres (build.collectJobLogs jc id (build.SmallString "console")))
}
