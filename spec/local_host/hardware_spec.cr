require "../spec_helper"
require "file_utils"
require "../../src/hotdish/local_host/local_host"

private def dmi17(size : Int32, type : Int32, speed : Int32, total_width : Int32 = 72, data_width : Int32 = 64) : Bytes
  bytes = Bytes.new(0x28)
  bytes[0] = 17_u8
  bytes[1] = 0x28_u8
  bytes[0x08] = (total_width & 0xFF).to_u8
  bytes[0x0A] = (data_width & 0xFF).to_u8
  bytes[0x0C] = (size & 0xFF).to_u8
  bytes[0x0D] = ((size >> 8) & 0xFF).to_u8
  bytes[0x12] = type.to_u8
  bytes[0x15] = (speed & 0xFF).to_u8
  bytes[0x16] = ((speed >> 8) & 0xFF).to_u8
  bytes
end

private def write_tree(root : String) : Nil
  sys = File.join(root, "sys")
  proc = File.join(root, "proc")
  Dir.mkdir_p(proc)
  File.write(File.join(proc, "cpuinfo"), (0..3).map { |index| "processor\t: #{index}\nmodel name\t: AMD EPYC 7443P 24-Core Processor\nphysical id\t: #{index // 2}\ncpu cores\t: 2\nflags\t\t: fpu svm sse\n" }.join("\n"))
  File.write(File.join(proc, "meminfo"), "MemTotal:       131072000 kB\n")
  freq = File.join(sys, "devices", "system", "cpu", "cpu0", "cpufreq")
  Dir.mkdir_p(freq)
  File.write(File.join(freq, "cpuinfo_max_freq"), "4035000\n")
  dmi = File.join(sys, "class", "dmi", "id")
  Dir.mkdir_p(dmi)
  {"sys_vendor" => "Supermicro", "product_name" => "To Be Filled By O.E.M.", "board_vendor" => "Supermicro", "board_name" => "H12SSW-NTR", "bios_version" => "2.5", "bios_date" => "09/14/2022"}.each { |key, value| File.write(File.join(dmi, key), "#{value}\n") }
  entries = File.join(sys, "firmware", "dmi", "entries")
  [0, 1].each do |index|
    Dir.mkdir_p(File.join(entries, "17-#{index}"))
    File.write(File.join(entries, "17-#{index}", "raw"), dmi17(16384, 0x1A, 3200))
  end
  Dir.mkdir_p(File.join(entries, "17-2"))
  File.write(File.join(entries, "17-2", "raw"), dmi17(0, 0x02, 0))
  Dir.mkdir_p(File.join(entries, "16-0"))
  array = Bytes.new(0x17)
  array[0] = 16_u8
  array[0x06] = 0x06_u8
  File.write(File.join(entries, "16-0", "raw"), array)
  {"nvme0n1" => {"3750748848", "0", "SAMSUNG MZQL21T9"}, "sda" => {"15628053168", "1", "ST8000NM017B"}, "loop0" => {"100", "0", "x"}}.each do |name, (size, rot, model)|
    base = File.join(sys, "block", name)
    Dir.mkdir_p(File.join(base, "queue"))
    Dir.mkdir_p(File.join(base, "device"))
    File.write(File.join(base, "size"), size)
    File.write(File.join(base, "queue", "rotational"), rot)
    File.write(File.join(base, "device", "model"), "#{model}   \n")
  end
  File.write(File.join(sys, "block", "nvme0n1", "device", "serial"), "S64G123\n")
  drivers = File.join(sys, "bus", "pci", "drivers", "ixgbe")
  Dir.mkdir_p(drivers)
  eno = File.join(sys, "class", "net", "eno1")
  Dir.mkdir_p(File.join(eno, "device"))
  File.symlink(drivers, File.join(eno, "device", "driver"))
  File.write(File.join(eno, "address"), "3c:ec:ef:12:34:56\n")
  File.write(File.join(eno, "speed"), "10000\n")
  File.write(File.join(eno, "operstate"), "up\n")
  Dir.mkdir_p(File.join(sys, "class", "net", "lo"))
  gpu = File.join(sys, "bus", "pci", "devices", "0000:c4:00.0")
  Dir.mkdir_p(gpu)
  File.write(File.join(gpu, "class"), "0x030000\n")
  File.write(File.join(gpu, "vendor"), "0x1a03\n")
  File.write(File.join(gpu, "device"), "0x2000\n")
  nic = File.join(sys, "bus", "pci", "devices", "0000:01:00.0")
  Dir.mkdir_p(nic)
  File.write(File.join(nic, "class"), "0x020000\n")
  File.write(File.join(root, "kvm"), "")
end

describe Hotdish::LocalHost::HardwareProbe do
  it "reads cpu, machine, memory, disks, nics and gpus from sysfs and procfs" do
    root = File.join(Dir.tempdir, "hd-hw-#{Random.new.hex(4)}")
    begin
      write_tree(root)
      probe = Hotdish::LocalHost::HardwareProbe.new
      probe.sys_root = File.join(root, "sys")
      probe.proc_root = File.join(root, "proc")
      probe.kvm_device = File.join(root, "kvm")
      probe.lspci = nil
      hw = probe.probe
      hw.cpu_model.should eq("AMD EPYC 7443P 24-Core Processor")
      hw.sockets.should eq(2)
      hw.cores.should eq(4)
      hw.threads.should eq(4)
      hw.max_mhz.should eq(4035.0)
      hw.base_mhz.should be_nil
      hw.virtualization.should be_true
      hw.sys_vendor.should eq("Supermicro")
      hw.product_name.should be_nil
      hw.board_name.should eq("H12SSW-NTR")
      hw.bios_date.should eq("09/14/2022")
      hw.memory_total_bytes.should eq(131072000_i64 * 1024)
      hw.dimm_count.should eq(2)
      hw.memory_type.should eq("DDR4")
      hw.memory_speed_mts.should eq(3200)
      hw.ecc.should be_true
      hw.disks.map(&.name).should eq(["nvme0n1", "sda"])
      hw.disks[0].nvme.should be_true
      hw.disks[0].serial.should eq("S64G123")
      hw.disks[0].model.should eq("SAMSUNG MZQL21T9")
      hw.disks[1].rotational.should be_true
      hw.disks[1].size_bytes.should eq(15628053168_i64 * 512)
      hw.nics.map(&.name).should eq(["eno1"])
      hw.nics[0].driver.should eq("ixgbe")
      hw.nics[0].speed_mbps.should eq(10000)
      hw.nics[0].up.should be_true
      hw.gpus.size.should eq(1)
      hw.gpus[0].vendor_id.should eq("1a03")
      hw.gpus[0].name.should be_nil
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "returns empty facts when nothing is readable" do
    probe = Hotdish::LocalHost::HardwareProbe.new
    probe.sys_root = "/nonexistent-hd"
    probe.proc_root = "/nonexistent-hd"
    probe.kvm_device = "/nonexistent-hd/kvm"
    probe.lspci = nil
    hw = probe.probe
    hw.cpu_model.should be_nil
    hw.threads.should be_nil
    hw.virtualization.should be_nil
    hw.dimm_count.should be_nil
    hw.ecc.should be_nil
    hw.disks.should be_empty
    hw.nics.should be_empty
    hw.gpus.should be_empty
  end

  it "names display devices from lspci -mm" do
    text = %(00:1f.0 "ISA bridge" "Intel Corporation" "C620 LPC"\nc4:00.0 "VGA compatible controller" "ASPEED Technology, Inc." "ASPEED Graphics Family" -r41 "Super Micro Computer Inc" "Device 1b0e"\n)
    Hotdish::LocalHost::HardwareProbe.parse_lspci(text).should eq({"c4:00.0" => "ASPEED Technology, Inc. ASPEED Graphics Family"})
  end

  it "reads ecc from the module widths when there is no memory array entry" do
    Hotdish::LocalHost::HardwareProbe.parse_type17(dmi17(16384, 0x22, 4800, 64, 64)).should eq({size_mb: 16384_i64, type: "DDR5", speed: 4800, ecc_width: false})
    Hotdish::LocalHost::HardwareProbe.parse_type17(dmi17(0x8000 | 512, 0x1A, 0)).try(&.[:size_mb]).should eq(0_i64)
  end
end
