require "./support/all"
require "../../src/hotdish/web/presenters/host_usage"

private def running(name : String, cpu : Float64, vcpus : Int32, rss_kb : Int64?, used_kb : Int64?) : Hotdish::HostTypes::DomainStats
  Hotdish::HostTypes::DomainStats.new(1_700_000_200_i64, name, Hotdish::HostTypes::DomainState::Running, cpu, vcpus, 4_194_304_i64, used_kb, 1000_i64, 2000_i64, 300_i64, 400_i64, memory_rss_kb: rss_kb)
end

private def entry(name : String, stats : Hotdish::HostTypes::DomainStats?, id : Int64) : Hotdish::Web::HostVm
  Hotdish::Web::HostVm.new(WebSpec.vm(name, id: id), stats ? "running" : "shut_off", stats)
end

describe Hotdish::Web::HostUsagePresenter do
  it "adds up running VMs and works out what the rest of the host uses" do
    vms = [
      entry("web01", running("web01", 50.0, 2, 2_097_152_i64, 1_048_576_i64), 1_i64),
      entry("web02", running("web02", 25.0, 4, 1_048_576_i64, 524_288_i64), 2_i64),
      entry("web03", nil, 3_i64),
    ]
    usage = Hotdish::Web::HostUsagePresenter.build(vms, WebSpec.host_stats, Hotdish::Web::HostDiskTotals.new(100_000_000_000_i64, 120_i64 * 1024 ** 3, nil, nil))
    usage.vms.should eq(3)
    usage.running.should eq(2)
    usage.vcpus_allocated.should eq(6)
    usage.ram_allocated_bytes.should eq(3_i64 * 4096 * 1024 * 1024)
    usage.vm_cores.should eq(2.0)
    usage.host_cores.not_nil!.should be_close(2.664, 0.001)
    usage.other_cores.not_nil!.should be_close(0.664, 0.001)
    usage.vm_memory_host_bytes.should eq(3_145_728_i64 * 1024)
    usage.vm_memory_inside_bytes.should eq(1_572_864_i64 * 1024)
    usage.other_memory_bytes.should eq((8_388_608_i64 - 3_145_728_i64) * 1024)
    usage.vm_disk_bps.should eq(6000)
    usage.other_disk_bps.should eq(0)
    usage.vm_net_rx_bps.should eq(600)
    usage.percent_of_host(usage.vm_cores, 8).should eq(25.0)
  end

  it "doesn't guess the rest of the memory when a running VM doesn't report it" do
    vms = [
      entry("web01", running("web01", 10.0, 2, 2_097_152_i64, nil), 1_i64),
      entry("web02", running("web02", 10.0, 2, nil, nil), 2_i64),
    ]
    usage = Hotdish::Web::HostUsagePresenter.build(vms, WebSpec.host_stats, nil)
    usage.memory_unreported.should eq(1)
    usage.vm_memory_host_bytes.should eq(2_097_152_i64 * 1024)
    usage.vm_memory_inside_bytes.should be_nil
    usage.other_memory_bytes.should be_nil
  end

  it "has nothing to compare against before the host reports in" do
    usage = Hotdish::Web::HostUsagePresenter.build([entry("web01", nil, 1_i64)], nil, nil)
    usage.running.should eq(0)
    usage.vm_cores.should eq(0.0)
    usage.vm_memory_host_bytes.should eq(0)
    usage.host_cores.should be_nil
    usage.other_cores.should be_nil
    usage.other_memory_bytes.should be_nil
  end
end
