#!/usr/bin/env makac
-- testlib/tests/arch_test.lua
--
-- Pure identity tests for the cached VM-state layer; no VM or QEMU involved.
--
--   makac run testlib/tests/arch_test.lua

local arch = require("pkgs/nvmecheck/arch")

local total, failed = 0, 0
local function check(ok, label)
	total = total + 1
	if not ok then
		failed = failed + 1
		print("FAIL " .. label)
	end
end

local function fixture()
	return {
		name = "amd64",
		qemu_bin = "unused-in-this-test",
		ssh_port = 2301,
		vm_name = "nvme-amd64",
		image_name = "nvme-amd64-base",
		snap_tag = "nvme-amd64-base",
		machine = "q35,accel=kvm,kernel-irqchip=split",
		cpu = "host",
		boot_dev = "virtio-blk-pci,drive=bdrv.boot,bootindex=0",
		net_dev = "virtio-net-pci,netdev=net0",
		root_ports = 4,
		iommu = "intel-iommu,intremap=on,caching-mode=on",
	}
end

local a = fixture()
local base = arch.state_image(a, "aaaa1111bbbb", "pc-q35-11.2")
local generation = base.path:match("^(.*)/states/[^/]+$")
check(generation ~= nil and generation:match("/nvme%-amd64%-base/aaaa1111bbbb$") ~= nil,
	"state lives in a per-recipe generation directory")
check(base.path:match("/states/amd64%-%-pc%-q35%-11%.2%-%-[0-9a-f]+%.qcow2$") ~= nil,
	"state filename names arch, machine and config digest")
check(base.marker == generation .. "/last-used/" .. base.path:match("[^/]+$"),
	"each state has a last-used marker beside it")
check(base.snap_tag == "nvme-amd64-base", "snapshot tag stays stable and readable")

local other_image = arch.state_image(a, "cccc2222dddd", "pc-q35-11.2")
check(other_image.path ~= base.path, "image recipe change selects another generation")
local other_machine = arch.state_image(a, "aaaa1111bbbb", "pc-q35-11.3")
check(other_machine.path ~= base.path, "machine type change selects another state")
local other_args = fixture()
other_args.root_ports = 3
check(arch.state_image(other_args, "aaaa1111bbbb", "pc-q35-11.2").path ~= base.path,
	"seed argument change selects another state")
local other_port = fixture()
other_port.ssh_port = 3333
check(arch.state_image(other_port, "aaaa1111bbbb", "pc-q35-11.2").path == base.path,
	"ssh forwarding port does not select another state")

local ok = pcall(arch.state_image, a, "", "pc-q35-11.2")
check(not ok, "an absent image key is rejected")

print(("%d passed, %d failed"):format(total - failed, failed))
if failed > 0 then error("arch identity tests failed", 0) end
