-- testlib/lib/arch.lua
-- The two architectures the NVMe tests run against, their BASE machine
-- arguments, the NVMe attach point, and the seed/up/down session helpers.
--
-- A test takes the base args and appends the NVMe devices it wants (see
-- lib/nvme.lua); the helpers here only cover the parts every test shares:
-- the boot disk placeholder `{{ disk }}`, a user-mode NIC with an ssh
-- forward, and (for Q35) a few pre-created PCIe root ports to hotplug onto.
--
-- Flow, per test: build image + ensure a cached state image -> copy that
-- image into the VM's run dir -> resume the copy -> test work -> down (which
-- deletes the copy). State images are immutable between seeds; guest writes
-- never touch them. Their names include the image recipe and concrete
-- machine type, so a rebuilt base image or a QEMU machine-version bump
-- selects a new state image instead of resuming incompatible state.

local images = require("./images")
local config = require("pkgs/nvmecheck/config")

---@alias ArchName "amd64"|"s390x"

---@class Arch
---@field name ArchName
---@field qemu_bin string
---@field ssh_port integer
---@field vm_name string
---@field hostname string
---@field image_name string
---@field snap_tag string
---@field instance_id_file string
---@field machine string
---@field cpu string
---@field boot_dev string
---@field net_dev string
---@field root_ports integer
---@field iommu? string
---@field base_url string
---@field base_sha256 string
---@field build_args string[]
---@field img_size? string
---@field img_timeout_s? number
---@field img_verbose? boolean

---@class Session
---@field vm any
---@field target Target
---@field pid integer
---@field disk Disk

---@alias Disk { backing: string, path: string }

local M = {}

---@param ... table
---@return table
local function merge(...)
	local t = {}
	for _, src in ipairs({ ... }) do
		for k, v in pairs(src or {}) do t[k] = v end
	end
	return t
end

-- Per-arch constants. Ports are distinct from the e2e live_/s390_ sets
-- (2090 / 2290 / 2291).
--
-- The QEMU system binaries have no built-in default: they are the per-machine
-- `qemu.<arch>.bin` from the config file (config.user.sample.lua). M.get
-- refuses an arch whose binary is unset, so a suite cannot run on a machine
-- that was never configured for it; `makac doctor nvmecheck` reports the
-- same. A new arch automatically gains its config knob as qemu.<arch>.bin.
-- qemu-img has no config knob: it is invoked by name, resolved on PATH, same
-- as the qemu:img image builder does (and genisoimage besides).
local function qemu_bin(arch_name)
	return config.qemu_bin(arch_name)
end

local DEF = {
	amd64 = {
		name = "amd64",
		ssh_port = 2301,
		vm_name = "nvme-amd64",
		hostname = "nvme-amd64",
		image_name = "nvme-amd64-base",
		snap_tag = "nvme-amd64-base",
		instance_id_file = ".makac/vm-images/nvme-amd64_instance_id",
		machine = "q35,accel=kvm,kernel-irqchip=split",
		cpu = "host",
		boot_dev = "virtio-blk-pci,drive=bdrv.boot,bootindex=0",
		net_dev = "virtio-net-pci,netdev=net0",
		root_ports = 4, -- NVMe hotplug targets (Q35 cannot create them later)
		-- An emulated IOMMU: required for the guest to bind a device to
		-- vfio-pci (no IOMMU group otherwise; `bind` fails with EIO).
		-- kernel-irqchip=split is needed for intremap. s390x needs none.
		iommu = "intel-iommu,intremap=on,caching-mode=on",
		base_url = "https://cloud-images.ubuntu.com/noble/20260926/noble-server-cloudimg-amd64.img",
		base_sha256 = "6a81c37564db9b1ee84e141922625e1d7c5b389b99bb3c572e0243607d5bb4d2",
		build_args = {
			"-m", "2048", "-smp", "2", "-cpu", "host", "-enable-kvm",
			"-drive", "file={{ img_self }},if=virtio",
			"-cdrom", "{{ cloud_init_iso }}",
			"-boot", "order=c",
			"-device", "virtio-net-pci,netdev=net0",
			"-netdev", "user,id=net0",
		},
	},
	s390x = {
		name = "s390x",
		ssh_port = 2302,
		vm_name = "nvme-s390x",
		hostname = "nvme-s390x",
		image_name = "nvme-s390x-base",
		snap_tag = "nvme-s390x-base",
		instance_id_file = ".makac/vm-images/nvme-s390x_instance_id",
		machine = "s390-ccw-virtio",
		cpu = "max",
		boot_dev = "virtio-blk-ccw,drive=bdrv.boot,bootindex=0",
		net_dev = "virtio-net-ccw,netdev=net0",
		root_ports = 0, -- zPCI: QEMU allocates the function + address
		base_url = "https://cloud-images.ubuntu.com/noble/20260926/noble-server-cloudimg-s390x.img",
		base_sha256 = "4107f676ee7b53057a7014f7203eab3e9f6a948bd31fea7e2894b44efce3e5fb",
		build_args = {
			"-m", "2048", "-smp", "2", "-cpu", "max",
			"-drive", "id=bdrv.boot,file={{ img_self }},format=qcow2,if=none",
			"-device", "virtio-blk-ccw,drive=bdrv.boot,bootindex=0",
			"-drive", "id=bdrv.seed,file={{ cloud_init_iso }},format=raw,if=none,readonly=on",
			"-device", "virtio-blk-ccw,drive=bdrv.seed",
			"-netdev", "user,id=net0",
			"-device", "virtio-net-ccw,netdev=net0",
			"-boot", "order=c",
		},
	},
}

---@type ArchName[]
M.names = { "amd64", "s390x" }

---@param name ArchName
---@return Arch
function M.get(name)
	local def = assert(DEF[name], ("unknown arch %q (have: %s)"):format(tostring(name),
		table.concat(M.names, ", ")))
	local a = merge(def)
	a.qemu_bin = qemu_bin(name)
	if not a.qemu_bin then
		error(("qemu.%s.bin is not set; set it in config.user.lua (see config.user.sample.lua)")
			:format(name), 0)
	end
	return a
end

-- Public helpers accept an arch NAME or a descriptor; resolve either.
---@param a Arch|ArchName
---@return Arch
local function resolve(a)
	if type(a) == "string" then return M.get(a) end
	return a
end

-- base_args(a, port?) -> the shared machine argv. Tests append NVMe devices
-- to a COPY of this (never mutate the returned table's identity expectations
-- are per-call, so just append).
---@param a Arch|ArchName
---@param port? integer
---@return string[]
function M.base_args(a, port)
	a = resolve(a)
	port = port or a.ssh_port
	local args = {
		"-machine", a.machine,
		"-cpu", a.cpu,
		"-smp", "2",
		"-m", "2048",
		"-drive", "id=bdrv.boot,file={{ disk }},format=qcow2,if=none",
		"-device", a.boot_dev,
		"-netdev", ("user,id=net0,hostfwd=tcp::%d-:22"):format(port),
		"-device", a.net_dev,
		"-display", "none",
	}
	for i = 0, (a.root_ports or 0) - 1 do
		args[#args + 1] = "-device"
		args[#args + 1] = ("pcie-root-port,id=rp%d,chassis=%d,slot=%d"):format(i, i + 1, i)
	end
	if a.iommu then
		args[#args + 1] = "-device"
		args[#args + 1] = a.iommu
	end
	return args
end

-- nvme_attach(a, index?) -> the QMP args that place the Nth NVMe controller.
-- amd64: a pre-created root port with a pinned BDF. s390x: empty (zPCI).
---@param a Arch|ArchName
---@param index? integer
---@return table<string, string>
function M.nvme_attach(a, index)
	a = resolve(a)
	if (a.root_ports or 0) > 0 then
		return { bus = ("rp%d"):format(index or 0), addr = "0.0" }
	end
	return {}
end

---@param a Arch|ArchName
---@return ImgSpec
function M.image(a)
	a = resolve(a)
	return images.cloud_init(a)
end

-- raw_spec(a, name, size?) -> a manifest-cached empty disk for namespaces.
---@param a Arch|ArchName
---@param name string
---@param size? string
---@return ImgSpec
function M.raw_spec(a, name, size)
	a = resolve(a)
	return images.raw(("nvme-%s-%s"):format(a.name, name), size)
end

---@class StateImage
---@field path string absolute path of the cached, seeded qcow2
---@field marker string last-used marker for `path` (see "Last used" below)
---@field machine string concrete machine type, e.g. pc-q35-11.2
---@field snap_tag string

-- The alias -> concrete machine mapping is structured QMP data, not parsed
-- human-readable -machine help output. This is the name QEMU records in the
-- vmstate configuration section and compares again on resume.
local machine_cache = {}

---@param a Arch
---@return string
local function resolved_machine(a)
	local requested = a.machine:match("^([^,]+)")
	local cache_key = a.qemu_bin .. "\0" .. requested
	if machine_cache[cache_key] then return machine_cache[cache_key] end
	local script = table.concat({
		'{"execute":"qmp_capabilities"}',
		'{"execute":"query-machines"}',
		'{"execute":"quit"}',
	}, "\n") .. "\n"
	local r = makac.exec({ a.qemu_bin, "-M", "none", "-nodefaults",
		"-display", "none", "-S", "-qmp", "stdio" }, { stdin = script, timeout_s = 10 })
	assert(r.code == 0 and not r.timed_out,
		("cannot resolve QEMU machine type %q with %s: %s"):format(
			requested, a.qemu_bin, (r.stderr or ""):gsub("%s+$", "")))
	for line in (r.stdout or ""):gmatch("[^\n]+") do
		local ok, reply = pcall(makac.json.loads, line)
		local machines = ok and type(reply) == "table" and reply["return"] or nil
		if type(machines) == "table" then
			local aliased = nil
			for _, m in ipairs(machines) do
				if m.name == requested then
					machine_cache[cache_key] = requested -- already concrete
					return requested
				end
				if m.alias == requested then aliased = m.name end
			end
			if aliased then
				machine_cache[cache_key] = aliased
				return aliased
			end
		end
	end
	error(("QEMU %s does not advertise machine type or alias %q"):format(
		a.qemu_bin, requested), 0)
end

-- Each image recipe has one generation directory. The provisioned image and
-- every saved state derived from it live together, so invalidation and future
-- GC operate on one obvious directory rather than metadata scattered across
-- individual state files.
local function generation_dir(a, image_key)
	assert(type(image_key) == "string" and image_key ~= "",
		"qemu:img returned no out.key; update the makac.qemu package")
	return ("%s/.makac/vm-images/%s/%s"):format(
		tostring(makac.fs.cwd()), a.image_name, image_key:sub(1, 12))
end

-- state_image(a, image_key) describes the cached state layer without touching
-- the filesystem. Port zero normalizes the ssh forwarding port: it is session
-- wiring, not guest/device state, and must not fork the baseline identity.
---@param a Arch|ArchName
---@param image_key string
---@param concrete_machine? string tests may supply this to avoid probing QEMU
---@return StateImage
function M.state_image(a, image_key, concrete_machine)
	a = resolve(a)
	local machine = concrete_machine or resolved_machine(a)
	local config = makac.sha256(table.concat(M.base_args(a, 0), "\0")):sub(1, 12)
	local dir = generation_dir(a, image_key)
	local name = ("%s--%s--%s.qcow2"):format(a.name, machine, config)
	return {
		path = ("%s/states/%s"):format(dir, name),
		marker = ("%s/last-used/%s"):format(dir, name),
		machine = machine,
		snap_tag = a.snap_tag,
	}
end

-- Last used: a state image is written once (at seed time) and only read after
-- that, so its own mtime means "seeded at" and never "used at" — and a
-- directory's mtime is bumped by adding children. An empty marker file per
-- state, touched when a session is copied from it, carries the real last-use
-- time instead. Only `gc` reads markers.

---@param state StateImage
---@return boolean
local function has_baseline(state)
	if makac.fs.stat(state.path) == nil then return false end
	-- qemu-img by name, resolved on PATH (same as the qemu:img builder)
	local r = makac.exec({ "qemu-img", "snapshot", "-l", state.path })
	return r.code == 0 and (r.stdout or ""):find(state.snap_tag, 1, true) ~= nil
end

---@param vm_name string
---@return string
local function session_path(vm_name)
	return makac.data_dir .. "/qemu/" .. vm_name .. "/disk.qcow2"
end

-- Copy via a temporary file + atomic rename, using CoW/reflink where the
-- filesystem supports it. Used both to publish a provisioned image and to
-- create a disposable session from a saved-state image.
local function copy_file(source, destination)
	makac.fs.mkdir_p(destination:match("^(.*)/[^/]*$"))
	local tmp = destination .. ".tmp"
	os.remove(tmp)
	local r = makac.exec({ "cp", "--reflink=auto", "--sparse=always", "--",
		source, tmp }, { timeout_s = 120 })
	if r.code ~= 0 then
		os.remove(tmp)
		error(("copying %s failed: %s"):format(source,
			(r.stderr or ""):gsub("%s+$", "")), 0)
	end
	assert(os.rename(tmp, destination))
end

---@param state StateImage
local function touch_marker(state)
	local dir = state.marker:match("^(.*)/[^/]*$")
	makac.fs.mkdir_p(dir)
	makac.fs.open_dir(dir):touch(state.marker:match("[^/]+$"))
end

-- marker_for(state_path): the marker belonging to a state image path.
---@param state_path string
---@return string?
local function marker_for(state_path)
	local dir, name = state_path:match("^(.*)/states/([^/]+)$")
	return dir and (dir .. "/last-used/" .. name) or nil
end

-- last_used_ns(state_path): the marker's mtime, or the state's own mtime for
-- state seeded before markers existed (which is then its seed time).
---@param state_path string
---@return integer
local function last_used_ns(state_path)
	local marker = marker_for(state_path)
	local st = marker and makac.fs.stat(marker) or nil
	if st then return st.mtime_ns end
	st = makac.fs.stat(state_path)
	return st and st.mtime_ns or 0
end

-- live_vms(): names of running VMs. `gc` refuses to run while any exists: a
-- live session reads its state image, and that image its backing file.
local function live_vms()
	local out = {}
	local qemu_dir = makac.data_dir .. "/qemu"
	for _, ent in ipairs(makac.fs.listdir(qemu_dir) or {}) do
		if ent.is_dir then
			local pid_text = makac.fs.read_file(qemu_dir .. "/" .. ent.name .. "/pid")
			local pid = pid_text and tonumber(pid_text:match("^%s*(%d+)"))
			if pid and makac.pid_alive(pid) then out[#out + 1] = ent.name end
		end
	end
	return out
end

-- A plain overlay cannot carry the parent's internal snapshot into -loadvm:
-- QEMU looks for the snapshot in the writable top device. Copy the seeded
-- image instead of making an overlay on it.
local function copy_session(state, vm_name)
	local path = session_path(vm_name)
	copy_file(state.path, path)
	touch_marker(state)
	return { backing = state.path, path = path }
end

-- vm_with(a, disk, extra?) -> the `qemu:vm`/`qemu:loadvm` with-table.
-- `disk` is { backing =, path = }; `extra` is merged last (snapshot, state,
-- ssh_port, args, wait_ssh, ...).
---@param a Arch|ArchName
---@param disk Disk
---@param extra? table<string, any>
---@return table<string, any>
function M.vm_with(a, disk, extra)
	extra = extra or {}
	local port = extra.ssh_port or a.ssh_port
	local w = {
		vm = a.vm_name,
		qemu_bin = a.qemu_bin,
		args = extra.args or M.base_args(a, port),
		disk = disk,
		ssh = {
			port = port,
			options = { StrictHostKeyChecking = "no", UserKnownHostsFile = "/dev/null" },
		},
		wait_ssh = extra.wait_ssh or { timeout_s = 600, interval_s = 3 },
	}
	for k, v in pairs(extra) do w[k] = v end
	return w
end

---@param vm StepResult
---@return Session
local function session(vm)
	assert(vm.err == nil, tostring(vm.err))
	return {
		vm = vm.out.handle,
		target = vm.out.target,
		pid = vm.out.pid,
		disk = vm.out.disk,
	}
end

---@param a Arch
---@return StepResult
local function build_image(a)
	-- image builds (download + cloud-init) can take minutes; point the user at
	-- the live output when it is not already being streamed.
	local img_state_dir = makac.data_dir .. "/qemu/img/" .. a.image_name
	if makac.fs.stat(img_state_dir .. "/image") == nil and
		not (a.img_verbose or os.getenv("MAKAC_IMG_VERBOSE")) then
		print(("[nvmecheck] building image '%s' (this can take a few minutes)"):format(a.image_name))
		print("[nvmecheck]   stream it:  MAKAC_IMG_VERBOSE=1 makac run ...")
		print(("[nvmecheck]   or follow:  tail -f %s/serial.log"):format(img_state_dir))
	end
	return step { name = "image " .. a.image_name, uses = "qemu:img", with = M.image(a) }
end

-- Publish the provisioned image under its recipe key. State images reference
-- this immutable copy, never qemu:img's working image, which later builds may
-- replace in place.
local function publish_image(a, img)
	local dir = generation_dir(a, img.out.key)
	local provisioned = dir .. "/provisioned.qcow2"
	if makac.fs.stat(provisioned) == nil then
		copy_file(img.out.path, provisioned)
	end
	local metadata = dir .. "/metadata.json"
	if makac.fs.stat(metadata) == nil then
		local version = makac.exec({ a.qemu_bin, "--version" }, { timeout_s = 10 })
		makac.fs.write_file(metadata, makac.json.dumps({
			image_name = a.image_name,
			image_key = img.out.key,
			created_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
			qemu = {
				binary = a.qemu_bin,
				version = (version.stdout or ""):match("^[^\n]+") or "unknown",
			},
		}) .. "\n", { atomic = true })
	end
	return provisioned
end

-- Seed an immutable saved-state image from the published provisioned image.
---@param a Arch
---@param provisioned string
---@param state StateImage
local function seed(a, provisioned, state)
	local p = step { name = "probe " .. a.vm_name, uses = "qemu:probe", with = { vm = a.vm_name } }
	assert(not p.out.alive, ("%s is running; run its down first"):format(a.vm_name))
	print(("[nvmecheck] seeding %s"):format(state.path))
	local disk = { backing = provisioned, path = state.path }
	local vm = step { name = "boot " .. a.vm_name .. " (seed)", uses = "qemu:vm",
		with = M.vm_with(a, disk) }
	local ok, err = pcall(step, { name = "savevm " .. a.snap_tag, uses = "qemu:savevm",
		with = { vm = vm.out.handle, tag = a.snap_tag } })
	pcall(step, { name = "stop " .. a.vm_name .. " (seeded)", uses = "qemu:vm",
		with = { vm = a.vm_name, state = "stopped", guest_shutdown = false } })
	if not ok then error(err, 0) end
end

-- seed(a): build/publish the provisioned image and ensure its matching saved
-- state exists. Returns the state descriptor, not a writable session disk.
---@param a Arch|ArchName
---@return StateImage
function M.seed(a)
	a = resolve(a)
	local img = build_image(a)
	local provisioned = publish_image(a, img)
	local state = M.state_image(a, img.out.key)
	if not has_baseline(state) then seed(a, provisioned, state) end
	return state
end

-- up(a, extra?) resumes a disposable copy of the cached state image. On an
-- already-running VM this remains a no-op. extra.vm and extra.ssh_port allow
-- another VM to share the same immutable state image safely. Set
-- extra.fresh_boot for command-line devices that cannot participate in
-- loadvm: it boots the provisioned image normally instead of restoring its
-- internal snapshot.
---@param a Arch|ArchName
---@param extra? table<string, any>
---@return Session
function M.up(a, extra)
	a = resolve(a)
	extra = extra or {}
	local vm_name = extra.vm or a.vm_name
	local p = step { name = "probe " .. vm_name, uses = "qemu:probe", with = { vm = vm_name } }
	local disk
	if p.out.alive then
		-- Do not rebuild an image underneath a running VM. Reuse the state
		-- image identity recorded in its invocation instead.
		local invocation_path = makac.data_dir .. "/qemu/" .. vm_name .. "/invocation"
		local invocation = makac.fs.read_file(invocation_path)
		local backing = invocation and invocation:match("\n# overlay backing: ([^\n]+)") or nil
		assert(backing, ("%s is running but %s records no state-image backing"):
			format(vm_name, invocation_path))
		disk = { backing = backing, path = session_path(vm_name) }
	else
		local img = build_image(a)
		local provisioned = publish_image(a, img)
		local state = M.state_image(a, img.out.key)
		if not has_baseline(state) then seed(a, provisioned, state) end
		if extra.fresh_boot then
			-- qemu:vm creates a fresh overlay over the provisioned image. There
			-- is deliberately no internal snapshot for the new command-line
			-- devices to join.
			disk = { backing = provisioned, path = session_path(vm_name) }
		else
			disk = copy_session(state, vm_name)
		end
	end
	local uses = extra.fresh_boot and "qemu:vm" or "qemu:loadvm"
	local with = M.vm_with(a, disk, merge({ snapshot = a.snap_tag, state = "started" }, extra))
	if extra.fresh_boot then with.snapshot = nil end
	with.fresh_boot = nil
	local vm = step { name = "resume " .. vm_name, uses = uses, with = with }
	return session(vm)
end

-- down(a): stop with a clean QMP quit. qemu:vm removes the run directory,
-- including this session's disposable disk copy; the cached state image is
-- outside the run directory and is not touched.
---@param a Arch|ArchName
function M.down(a)
	a = resolve(a)
	step { name = "stop " .. a.vm_name, uses = "qemu:vm",
		with = { vm = a.vm_name, state = "stopped", guest_shutdown = false } }
end

-- gc(opts): delete cached state not used within `retain_days` (default 7),
-- then any generation directory left without state. "Last used" is the marker
-- mtime written by copy_session, so this is age-since-use, not age-since-seed.
-- Nothing here builds anything: gc works offline, from markers and stat alone.
-- Refuses while any VM runs, because a session's backing chain is live state.
---@param opts? { retain_days?: integer, dry_run?: boolean, quiet?: boolean }
---@return { states: integer, generations: integer, bytes: integer }
function M.gc(opts)
	opts = opts or {}
	local days = opts.retain_days or 7
	local dry = opts.dry_run == true
	local live = live_vms()
	if #live > 0 then
		local names = {}
		for _, vm in ipairs(live) do names[#names + 1] = vm end
		error(("cannot gc while %s is running; stop it first"):format(table.concat(names, ", ")), 0)
	end

	local cutoff_ns = os.time() * 1e9 - days * 86400 * 1e9
	local root = tostring(makac.fs.cwd()) .. "/.makac/vm-images"
	local freed, states, generations = 0, 0, 0

	---@param path string
	local function remove_state(path)
		local size = (makac.fs.stat(path) or {}).size or 0
		if not opts.quiet then
			print(("%s %s (%.0f MiB)"):format(dry and "would remove" or "removed",
				path, size / 1048576))
		end
		if not dry then
			os.remove(path)
			local marker = marker_for(path)
			if marker then os.remove(marker) end
		end
		states = states + 1
		freed = freed + size
	end

	for _, image in ipairs(makac.fs.listdir(root) or {}) do
		local image_dir = root .. "/" .. image.name
		if image.is_dir then
			for _, gen in ipairs(makac.fs.listdir(image_dir) or {}) do
				local gen_dir = image_dir .. "/" .. gen.name
				local states_dir = gen_dir .. "/states"
				if gen.is_dir then
					for _, ent in ipairs(makac.fs.listdir(states_dir) or {}) do
						local path = states_dir .. "/" .. ent.name
						if not ent.is_dir and ent.name:match("%.qcow2$")
							and last_used_ns(path) < cutoff_ns then
							remove_state(path)
						end
					end

					-- Orphaned markers would otherwise accumulate forever.
					local marker_dir = gen_dir .. "/last-used"
					for _, ent in ipairs(makac.fs.listdir(marker_dir) or {}) do
						local marker = marker_dir .. "/" .. ent.name
						if not ent.is_dir and makac.fs.stat(states_dir .. "/" .. ent.name) == nil
							and ((makac.fs.stat(marker) or {}).mtime_ns or 0) < cutoff_ns then
							if not dry then os.remove(marker) end
						end
					end

					-- A generation is kept while it still holds state. Once empty, its
					-- provisioned image is dead weight unless it is itself recent.
					local remaining = 0
					for _, ent in ipairs(makac.fs.listdir(states_dir) or {}) do
						if not ent.is_dir and ent.name:match("%.qcow2$") then remaining = remaining + 1 end
					end
					local pst = makac.fs.stat(gen_dir .. "/provisioned.qcow2")
					if remaining == 0 and pst and pst.mtime_ns < cutoff_ns then
						if not opts.quiet then
							print(("%s %s (%.0f MiB, unused generation)"):format(
								dry and "would remove" or "removed", gen_dir, pst.size / 1048576))
						end
						if not dry then makac.fs.open_dir(image_dir):remove(gen.name) end
						generations = generations + 1
						freed = freed + pst.size
					end
				end
			end
		end
	end

	if not opts.quiet then
		print(("%s %d state image(s) and %d generation(s), %.1f MiB; retaining %d day(s) of use")
			:format(dry and "would reclaim" or "reclaimed", states, generations,
				freed / 1048576, days))
	end
	return { states = states, generations = generations, bytes = freed }
end

return M
