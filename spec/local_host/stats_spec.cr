require "../spec_helper"
require "./support/harness"

private def write_proc(root : String, stat : String, diskstats : String, net_dev : String) : Nil
  proc = File.join(root, "proc")
  Dir.mkdir_p(File.join(proc, "net"))
  File.write(File.join(proc, "stat"), stat)
  File.write(File.join(proc, "meminfo"), SpecSupport.fixture("local_host/proc_meminfo.txt"))
  File.write(File.join(proc, "loadavg"), "0.52 0.31 0.15 1/622 9371\n")
  File.write(File.join(proc, "uptime"), SpecSupport.fixture("local_host/proc_uptime.txt"))
  File.write(File.join(proc, "diskstats"), diskstats)
  File.write(File.join(proc, "net", "dev"), net_dev)
end

private def sampler(root : String) : Hotdish::LocalHost::HostSampler
  sampler = Hotdish::LocalHost::HostSampler.new
  sampler.proc_root = File.join(root, "proc")
  sampler.sys_root = File.join(root, "sys")
  sampler
end

private def stat_text(user : Int64, idle : Int64) : String
  "cpu  #{user} 0 0 #{idle} 0 0 0 0 0 0\ncpu0 #{user // 2} 0 0 #{idle // 2} 0 0 0 0 0 0\ncpu1 #{user // 2} 0 0 #{idle // 2} 0 0 0 0 0 0\n"
end

describe Hotdish::LocalHost::HostSampler do
  it "reports zero rates on the first sample" do
    root = SpecSupport.tmpdir
    write_proc(root, SpecSupport.fixture("local_host/proc_stat.txt"), SpecSupport.fixture("local_host/proc_diskstats.txt"), SpecSupport.fixture("local_host/proc_net_dev.txt"))
    runner = SpecSupport::ScriptedRunner.new
    runner.on("df", stdout: SpecSupport.fixture("local_host/df.txt"))
    Hotdish::Shell.runner = runner
    File.open(File.join(root, "proc", "meminfo"), "a") { |file| file.puts "\nHardwareCorrupted: 4 kB" }
    stats = sampler(root).sample(true)
    stats.swap_total_kb.should eq(17463224)
    stats.swap_free_kb.should eq(17463224)
    stats.hardware_corrupted_kb.should eq(4)
    legacy = JSON.parse(stats.to_json).as_h.reject("hardware_corrupted_kb", "swap_free_kb", "swap_total_kb")
    Hotdish::HostTypes::HostStats.from_json(legacy.to_json).hardware_corrupted_kb.should be_nil
    stats.cpu_percent.should eq(0.0)
    stats.disk_read_bps.should eq(0)
    stats.network.map(&.rx_bps).uniq.should eq([0])
    stats.memory_total_kb.should eq(16414656)
    stats.memory_used_kb.should eq(16414656 - 14430220)
    stats.load1.should eq(0.52)
    stats.uptime_seconds.should eq(38168)
    stats.cpu_count.should eq(4)
    stats.disks.map(&.mount).should eq(["/"])
    stats.libvirtd_up.should be_true
    stats.raid.should be_empty
    stats.temperatures.should be_empty
  end

  it "computes cpu percent and byte rates from deltas" do
    root = SpecSupport.tmpdir
    runner = SpecSupport::ScriptedRunner.new
    runner.on("df", stdout: SpecSupport.fixture("local_host/df.txt"))
    Hotdish::Shell.runner = runner
    write_proc(root, stat_text(1000, 9000), "   8       0 sda 100 0 2000 0 100 0 4000 0 0 0 0\n   8       1 sda1 100 0 2000 0 100 0 4000 0 0 0 0\n", "  eth0: 1000 10 0 0 0 0 0 0 500 5 0 0 0 0 0 0\n    lo: 99 1 0 0 0 0 0 0 99 1 0 0 0 0 0 0\n vnet1: 7 1 0 0 0 0 0 0 7 1 0 0 0 0 0 0\n")
    sampler = sampler(root)
    start = Time.instant
    sampler.sample(true, start, Time.utc(2026, 12, 1, 12, 0, 0))
    write_proc(root, stat_text(1500, 9500), "   8       0 sda 100 0 4000 0 100 0 12000 0 0 0 0\n   8       1 sda1 100 0 4000 0 100 0 12000 0 0 0 0\n", "  eth0: 21000 10 0 0 0 0 0 0 10500 5 0 0 0 0 0 0\n    lo: 99 1 0 0 0 0 0 0 99 1 0 0 0 0 0 0\n vnet1: 7 1 0 0 0 0 0 0 7 1 0 0 0 0 0 0\n")
    stats = sampler.sample(false, start + 2.seconds, Time.utc(2026, 12, 1, 12, 0, 2))
    stats.cpu_percent.should eq(50.0)
    stats.disk_read_bps.should eq((2000 * 512) / 2)
    stats.disk_write_bps.should eq((8000 * 512) / 2)
    stats.network.size.should eq(1)
    stats.network.first.interface.should eq("eth0")
    stats.network.first.rx_bps.should eq(10000)
    stats.network.first.tx_bps.should eq(5000)
    stats.libvirtd_up.should be_false
    stats.ts.should eq(Time.utc(2026, 12, 1, 12, 0, 2).to_unix)
  end

  it "does not go negative when counters reset" do
    root = SpecSupport.tmpdir
    runner = SpecSupport::ScriptedRunner.new
    Hotdish::Shell.runner = runner
    write_proc(root, stat_text(1000, 9000), "   8       0 sda 100 0 4000 0 100 0 12000 0 0 0 0\n", "  eth0: 21000 10 0 0 0 0 0 0 10500 5 0 0 0 0 0 0\n")
    sampler = sampler(root)
    start = Time.instant
    sampler.sample(true, start)
    write_proc(root, stat_text(1010, 9090), "   8       0 sda 100 0 10 0 100 0 10 0 0 0 0\n", "  eth0: 5 10 0 0 0 0 0 0 5 5 0 0 0 0 0 0\n")
    stats = sampler.sample(true, start + 1.second)
    stats.disk_read_bps.should eq(0)
    stats.network.first.rx_bps.should eq(0)
    stats.cpu_percent.should eq(10.0)
  end

  it "reads temperatures and raid state when present" do
    root = SpecSupport.tmpdir
    runner = SpecSupport::ScriptedRunner.new
    Hotdish::Shell.runner = runner
    write_proc(root, stat_text(1, 1), "", "")
    File.write(File.join(root, "proc", "mdstat"), SpecSupport.fixture("local_host/proc_mdstat.txt"))
    hwmon = File.join(root, "sys", "class", "hwmon", "hwmon0")
    Dir.mkdir_p(hwmon)
    File.write(File.join(hwmon, "name"), "nvme")
    File.write(File.join(hwmon, "temp1_input"), "38900")
    File.write(File.join(hwmon, "temp1_label"), "Composite")
    stats = sampler(root).sample(true)
    stats.raid.map(&.name).should eq(["md1", "md0", "md2"])
    stats.raid.count(&.degraded).should eq(2)
    stats.temperatures.first.label.should eq("nvme Composite")
    stats.temperatures.first.celsius.should eq(38.9)
  end
end

describe Hotdish::LocalHost::DomainSampler do
  it "computes cpu percent against vcpus and io rates from deltas" do
    sampler = Hotdish::LocalHost::DomainSampler.new
    first = SpecSupport.fixture("local_host/domstats_two.txt")
    start = Time.instant
    initial = sampler.sample(first, start)
    initial.map(&.cpu_percent).uniq.should eq([0.0])
    initial.map(&.net_rx_bps).uniq.should eq([0])

    second = first
      .sub("cpu.time=568954977000", "cpu.time=#{568954977000_i64 + 2_000_000_000}")
      .sub("net.0.rx.bytes=12046", "net.0.rx.bytes=#{12046 + 4000}")
      .sub("net.0.tx.bytes=2022", "net.0.tx.bytes=#{2022 + 600}")
      .sub("block.0.rd.bytes=251944960", "block.0.rd.bytes=#{251944960 + 8000}")
      .sub("block.0.wr.bytes=173587968", "block.0.wr.bytes=#{173587968 + 2000}")
    stats = sampler.sample(second, start + 2.seconds, Time.utc(2026, 12, 1, 12, 0, 0))
    running = stats.find! { |entry| entry.name == "hdl-t3" }
    running.cpu_percent.should eq(50.0)
    running.vcpus.should eq(2)
    running.state.should eq(Hotdish::HostTypes::DomainState::Running)
    running.net_rx_bps.should eq(2000)
    running.net_tx_bps.should eq(300)
    running.disk_read_bps.should eq(4000)
    running.disk_write_bps.should eq(1000)
    running.memory_total_kb.should eq(2097152)
    running.memory_used_kb.should eq(2000388 - 1757280)
    off = stats.find! { |entry| entry.name == "hdl-t4" }
    off.state.should eq(Hotdish::HostTypes::DomainState::ShutOff)
    off.cpu_percent.should eq(0.0)
    off.net_rx_bps.should eq(0)
  end

  it "clamps cpu to 100 and ignores a restarted domain" do
    sampler = Hotdish::LocalHost::DomainSampler.new
    text = "Domain: 'a'\n  state.state=1\n  cpu.time=%d\n  vcpu.current=1\n  balloon.current=1024\n"
    start = Time.instant
    sampler.sample(text % 1_000_000_000, start)
    sampler.sample(text % 9_000_000_000, start + 1.second).first.cpu_percent.should eq(100.0)
    sampler.sample(text % 500_000_000, start + 2.seconds).first.cpu_percent.should eq(0.0)
  end

  it "forgets domains that disappeared" do
    sampler = Hotdish::LocalHost::DomainSampler.new
    start = Time.instant
    sampler.sample("Domain: 'a'\n  state.state=1\n  cpu.time=1000000000\n  vcpu.current=1\n", start)
    sampler.sample("Domain: 'b'\n  state.state=1\n  cpu.time=1000000000\n  vcpu.current=1\n", start + 1.second)
    stats = sampler.sample("Domain: 'a'\n  state.state=1\n  cpu.time=9000000000\n  vcpu.current=1\n", start + 2.seconds)
    stats.first.cpu_percent.should eq(0.0)
  end
end

describe "Hotdish::LocalHost stats through virsh" do
  it "asks for every stat group in one domstats call" do
    harness = SpecSupport::Harness.new
    harness.runner.on("virsh", "-c", "qemu:///system", "domstats", stdout: SpecSupport.fixture("local_host/domstats_two.txt"))
    stats = harness.host.domain_stats
    stats.map(&.name).should eq(["hdl-t3", "hdl-t4"])
    calls = harness.runner.calls.select { |call| call.args.includes?("domstats") }
    calls.size.should eq(1)
    calls.first.args.should eq(["-c", "qemu:///system", "domstats", "--raw", "--state", "--cpu-total", "--balloon", "--vcpu", "--interface", "--block"])
  end
end
