module Hotdish
  class FakeHost < Host
    class Telemetry
      def initialize(@fake : State)
      end

      def host_stats : HostTypes::HostStats
        domains = @fake.mutex.synchronize { @fake.domains.values }
        load = domains.select(&.up?).sum(&.base_load) / 32.0
        cpu = (load + wobble(6.0)).clamp(1.0, 99.0).round(1)
        total_kb = 64_i64 * 1024 * 1024
        used_kb = (total_kb * (0.28 + domains.select(&.up?).sum(&.ram_mb) / 65536.0 * 0.5 + wobble(0.01))).to_i64.clamp(0_i64, total_kb)
        load1 = (cpu / 100.0 * 32.0 / 4.0 + wobble(0.2)).clamp(0.01, 64.0).round(2)
        HostTypes::HostStats.new(
          ts: Time.utc.to_unix,
          cpu_percent: cpu,
          cpu_count: 32,
          memory_total_kb: total_kb,
          memory_used_kb: used_kb,
          load1: load1,
          load5: (load1 * 0.9).round(2),
          load15: (load1 * 0.8).round(2),
          uptime_seconds: 86_400_i64 * 12 + (Time.instant - @fake.booted_at).total_seconds.to_i64,
          disks: [
            HostTypes::DiskUsage.new("/", "/dev/nvme0n1p2", 500_000_000_000_i64, 118_000_000_000_i64 + @fake.random.rand(0..500_000_000)),
            HostTypes::DiskUsage.new("/var/lib/hotdish/host", "/dev/vg0/vms", 2_000_000_000_000_i64, 640_000_000_000_i64 + @fake.random.rand(0..2_000_000_000)),
          ],
          disk_read_bps: positive(2_500_000, 2_000_000),
          disk_write_bps: positive(4_000_000, 3_000_000),
          network: [
            HostTypes::NetRate.new("eno1", positive(900_000, 700_000), positive(400_000, 300_000)),
            HostTypes::NetRate.new("br0", positive(850_000, 650_000), positive(380_000, 280_000)),
          ],
          temperatures: [
            HostTypes::Temperature.new("coretemp Package id 0", (52.0 + wobble(4.0)).round(1)),
            HostTypes::Temperature.new("nvme Composite", (41.0 + wobble(2.0)).round(1)),
          ],
          raid: [HostTypes::RaidArray.new("md0", "active", false)],
          libvirtd_up: true
        )
      end

      def domain_stats : Array(HostTypes::DomainStats)
        now = Time.utc.to_unix
        domains = @fake.mutex.synchronize { @fake.domains.values }
        domains.map do |domain|
          if domain.up?
            total_kb = domain.ram_mb * 1024
            used_kb = (total_kb * (0.35 + wobble(0.03))).to_i64.clamp(0_i64, total_kb)
            HostTypes::DomainStats.new(
              ts: now,
              name: domain.name,
              state: domain.state,
              cpu_percent: (domain.base_load + wobble(8.0)).clamp(0.5, 99.0).round(1),
              vcpus: domain.vcpus,
              memory_total_kb: total_kb,
              memory_used_kb: used_kb,
              disk_read_bps: positive(300_000, 250_000),
              disk_write_bps: positive(500_000, 400_000),
              net_rx_bps: positive(120_000, 100_000),
              net_tx_bps: positive(60_000, 50_000),
              memory_rss_kb: domain.return_memory ? (used_kb * 1.15).to_i64.clamp(0_i64, total_kb) : (total_kb * 0.9).to_i64
            )
          else
            HostTypes::DomainStats.new(now, domain.name, domain.state, 0.0, domain.vcpus, domain.ram_mb * 1024, nil, 0_i64, 0_i64, 0_i64, 0_i64)
          end
        end
      end

      def hardware : HostTypes::Hardware?
        gib = 1024_i64 * 1024 * 1024
        HostTypes::Hardware.new(
          cpu_model: "AMD EPYC 7443P 24-Core Processor",
          sockets: 1,
          cores: 24,
          threads: 48,
          base_mhz: 2850.0,
          max_mhz: 4035.0,
          virtualization: true,
          sys_vendor: "Supermicro",
          product_name: "AS -1114S-WN10RT",
          board_vendor: "Supermicro",
          board_name: "H12SSW-NTR",
          bios_version: "2.5",
          bios_date: "09/14/2022",
          memory_total_bytes: 64_i64 * gib,
          dimm_count: 4,
          memory_type: "DDR4",
          memory_speed_mts: 3200,
          ecc: true,
          disks: [
            HostTypes::HardwareDisk.new("nvme0n1", "SAMSUNG MZQL21T9HCJR-00A07", 1_920_383_410_176_i64, false, true, "S64GNE0R500123"),
            HostTypes::HardwareDisk.new("nvme1n1", "SAMSUNG MZQL21T9HCJR-00A07", 1_920_383_410_176_i64, false, true, "S64GNE0R500124"),
            HostTypes::HardwareDisk.new("sda", "ST8000NM017B-2TJ103", 8_001_563_222_016_i64, true, false, "WWZ1ABCD"),
          ],
          nics: [
            HostTypes::HardwareNic.new("eno1", "3c:ec:ef:12:34:56", 10000, "ixgbe", true),
            HostTypes::HardwareNic.new("eno2", "3c:ec:ef:12:34:57", nil, "ixgbe", false),
          ],
          gpus: [
            HostTypes::HardwareGpu.new("0000:c4:00.0", "1a03", "2000", "ASPEED Technology, Inc. ASPEED Graphics Family"),
          ]
        )
      end

      def capacity : HostTypes::Capacity
        domains = @fake.mutex.synchronize { @fake.domains.values }
        HostTypes::Capacity.new(
          storage_path: Paths.host,
          disk_total_bytes: 2_000_000_000_000_i64,
          disk_free_bytes: 1_300_000_000_000_i64,
          disk_allocated_virtual_bytes: domains.sum(0_i64) { |domain| domain.disk_gb * 1024_i64 * 1024 * 1024 + @fake.fake_data_disk_bytes(domain.name) },
          memory_total_mb: 65_536_i64,
          memory_allocated_mb: domains.sum(0_i64, &.ram_mb),
          cpu_count: 32,
          vcpus_allocated: domains.sum(0, &.vcpus),
          scratch_free_bytes: 600_000_000_000_i64,
          cpu_model: "AMD EPYC 7443P 24-Core Processor",
          os_name: "Ubuntu 24.04.1 LTS",
          kernel_running: "6.8.0-45-generic",
          kernel_installed: "6.8.0-49-generic"
        )
      end

      private def wobble(spread : Float64) : Float64
        (@fake.random.next_float - 0.5) * 2 * spread
      end

      private def positive(base : Int32, spread : Int32) : Int64
        Math.max(0, base + @fake.random.rand(-spread..spread)).to_i64
      end
    end
  end
end
