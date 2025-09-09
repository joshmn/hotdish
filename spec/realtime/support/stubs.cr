require "../../../src/hotdish/host"
require "../../../src/hotdish/realtime/sink"
require "../../../src/hotdish/realtime/backend"
require "../../../src/hotdish/realtime/terminal"

module RealtimeSpec
  class StubHost < Hotdish::Host
    getter reads = [] of Int64
    property log : String = ""
    property? fail_reads : Bool = false
    property serial : IO? = nil

    def initialize(id : Int64 = 1_i64, name : String = "stub")
      super(id, name)
    end

    def online? : Bool
      true
    end

    def console_read(name : String, offset : Int64) : {String, Int64}
      @reads << offset
      raise Hotdish::Host::Error.new("console unavailable") if fail_reads?
      bytes = @log.to_slice
      start = offset < 0 ? Math.max(0_i64, bytes.size + offset).to_i : offset.clamp(0_i64, bytes.size.to_i64).to_i
      {String.new(bytes[start, bytes.size - start]).scrub, bytes.size.to_i64}
    end

    def console_log(name : String, bytes : Int32 = 65536) : String
      @log
    end

    def open_serial(name : String) : IO
      @serial || raise Hotdish::Host::Error.new("no serial")
    end

    def open_vnc(name : String) : IO
      @serial || raise Hotdish::Host::Error.new("no vnc")
    end

    def list_domains : Array(Hotdish::HostTypes::DomainInfo)
      [] of Hotdish::HostTypes::DomainInfo
    end

    def domain(name : String) : Hotdish::HostTypes::DomainInfo?
      nil
    end

    def provision(spec : Hotdish::HostTypes::ProvisionSpec, reporter : Hotdish::Jobs::Reporter) : String
      raise "unused"
    end

    def power(name : String, action : Hotdish::HostTypes::PowerAction) : Nil
    end

    def set_resources(name : String, vcpus : Int32?, ram_mb : Int64?) : Nil
    end

    def grow_disk(name : String, disk_gb : Int64) : Nil
    end

    def remove_domain(name : String) : Nil
    end

    def set_ip_filter(name : String, mac : String, addresses : Array(String)) : Nil
    end

    def adopt_info(name : String) : Hotdish::HostTypes::DomainInfo
      raise "unused"
    end

    def agent_ping(name : String) : Bool
      true
    end

    def exec(name : String, argv : Array(String), input : String? = nil, timeout : Time::Span = 60.seconds) : Hotdish::HostTypes::ExecResult
      raise "unused"
    end

    def write_file(name : String, path : String, content : String, mode : Int32 = 0o644) : Nil
    end

    def guest_interfaces(name : String) : Array(Hotdish::HostTypes::GuestInterface)
      [] of Hotdish::HostTypes::GuestInterface
    end

    def host_stats : Hotdish::HostTypes::HostStats
      raise "unused"
    end

    def domain_stats : Array(Hotdish::HostTypes::DomainStats)
      [] of Hotdish::HostTypes::DomainStats
    end

    def capacity : Hotdish::HostTypes::Capacity
      raise "unused"
    end

    def backup(request : Hotdish::HostTypes::BackupRequest, reporter : Hotdish::Jobs::Reporter) : Hotdish::HostTypes::BackupResult
      raise "unused"
    end

    def restore(request : Hotdish::HostTypes::RestoreRequest, reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def cancel_domain_job(name : String) : Nil
    end

    def refresh_image(image : Hotdish::HostTypes::ImageSpec, source_url : String, checksum_url : String, reporter : Hotdish::Jobs::Reporter) : String
      raise "unused"
    end

    def pending_updates : Hotdish::HostTypes::PendingUpdates
      Hotdish::HostTypes::PendingUpdates.new(0, 0, false, [] of String)
    end

    def apt_upgrade(reporter : Hotdish::Jobs::Reporter) : Nil
    end

    def reboot_host : Nil
    end

    def smart : Array(Hotdish::HostTypes::SmartReport)
      [] of Hotdish::HostTypes::SmartReport
    end

    def hardening : Array(Hotdish::HostTypes::HardeningCheck)
      [] of Hotdish::HostTypes::HardeningCheck
    end

    def journal(lines : Int32 = 500) : String
      ""
    end
  end

  class FakeSink < Hotdish::Realtime::Sink
    getter texts = [] of String
    getter binaries = [] of Bytes
    getter pings = 0
    getter close_code : Int32? = nil
    getter close_reason : String? = nil

    def text(message : String) : Nil
      @texts << message unless closed?
    end

    def binary(bytes : Bytes) : Nil
      @binaries << bytes.dup unless closed?
    end

    def ping : Nil
      @pings += 1
    end

    def close(code : Int32, reason : String) : Nil
      return if closed?
      @close_code = code
      @close_reason = reason
    end

    def closed? : Bool
      !@close_code.nil?
    end

    def binary_text : String
      String.new(@binaries.reduce(IO::Memory.new) { |io, chunk| io.write(chunk); io }.to_slice)
    end

    def json(type : String) : Array(JSON::Any)
      @texts.map { |text| JSON.parse(text) }.select { |message| message["type"]?.try(&.as_s?) == type }
    end
  end

  class HungSink < Hotdish::Realtime::Sink
    getter close_code : Int32? = nil
    getter close_reason : String? = nil

    def initialize
      @stuck = Channel(Nil).new
    end

    def text(message : String) : Nil
      @stuck.receive?
    end

    def binary(bytes : Bytes) : Nil
      @stuck.receive?
    end

    def ping : Nil
      @stuck.receive?
    end

    def close(code : Int32, reason : String) : Nil
      return if closed?
      @close_code = code
      @close_reason = reason
    end

    def closed? : Bool
      !@close_code.nil?
    end

    def release : Nil
      @stuck.close
    end
  end

  class FakeBackend < Hotdish::Realtime::Backend
    getter written = IO::Memory.new
    getter sizes = [] of {Int32, Int32}
    getter? closed = false

    def initialize(@code : Int32? = nil, @reports_exit : Bool = false)
      @queue = Channel(Bytes?).new(64)
    end

    def push(text : String) : Nil
      @queue.send(text.to_slice.dup)
    end

    def finish : Nil
      @queue.send(nil)
    end

    def read(slice : Bytes) : Int32
      chunk = @queue.receive?
      return 0 unless chunk
      chunk.copy_to(slice)
      chunk.size
    end

    def write(bytes : Bytes) : Nil
      @written.write(bytes)
    end

    def resize(cols : Int32, rows : Int32) : Nil
      @sizes << {cols, rows}
    end

    def close : Nil
      return if @closed
      @closed = true
      @queue.send(nil) rescue nil
    end

    def exit_code : Int32?
      @code
    end

    def reports_exit? : Bool
      @reports_exit
    end
  end

  class FakeSpawner < Hotdish::Realtime::Terminal::Spawner
    getter ssh_calls = 0
    getter serial_calls = 0
    property ssh_backend : Hotdish::Realtime::Backend? = nil
    property serial_backend : Hotdish::Realtime::Backend? = nil
    property ssh_error : Exception? = nil
    property serial_error : Exception? = nil

    def ssh(target : Hotdish::Realtime::Target, cols : Int32, rows : Int32) : Hotdish::Realtime::Backend
      @ssh_calls += 1
      if error = @ssh_error
        raise error
      end
      @ssh_backend || raise "no ssh backend"
    end

    def serial(target : Hotdish::Realtime::Target) : Hotdish::Realtime::Backend
      @serial_calls += 1
      if error = @serial_error
        raise error
      end
      @serial_backend || raise "no serial backend"
    end
  end

  class FakeClock
    property now : Time::Span = Time::Span.zero

    def advance(span : Time::Span) : Nil
      @now += span
    end

    def clock : Hotdish::Realtime::Clock
      -> { @now }
    end
  end

  def self.eventually(timeout : Time::Span = 2.seconds, &) : Bool
    deadline = Time.monotonic + timeout
    while Time.monotonic < deadline
      return true if yield
      sleep 5.milliseconds
    end
    yield
  end
end
