require "spec"
require "file_utils"
require "../src/hotdish"

module SpecSupport
  class FakeRunner < Hotdish::Shell::Runner
    record Call, command : String, args : Array(String), input : String?

    getter calls = [] of Call
    @responses = [] of {Proc(String, Array(String), Bool), Hotdish::Shell::Result}

    def on(command : String, args_prefix : Array(String) = [] of String, stdout : String = "", stderr : String = "", exit_code : Int32 = 0) : Nil
      matcher = ->(cmd : String, args : Array(String)) { cmd == command && args[0, args_prefix.size]? == args_prefix }
      @responses << {matcher, Hotdish::Shell::Result.new(command, args_prefix, stdout, stderr, exit_code, 0.seconds)}
    end

    def run(command : String, args : Array(String), input : String?, env : Hash(String, String)?) : Hotdish::Shell::Result
      @calls << Call.new(command, args, input)
      match = @responses.reverse.find { |(matcher, _)| matcher.call(command, args) }
      if match
        result = match[1]
        Hotdish::Shell::Result.new(command, args, result.stdout, result.stderr, result.exit_code, 0.seconds)
      else
        Hotdish::Shell::Result.new(command, args, "", "no fake response for #{command} #{args.join(" ")}", 127, 0.seconds)
      end
    end

    def ran?(command : String, *args : String) : Bool
      calls.any? { |call| call.command == command && call.args[0, args.size]? == args.to_a }
    end
  end

  class FakeTailscale < Hotdish::Tailscale::Client
    property devices : Array(Hotdish::Tailscale::Device)
    getter deleted = [] of String
    getter minted = [] of String

    def initialize(@devices = [] of Hotdish::Tailscale::Device)
      super("fake-client", "fake-secret")
    end

    def delete_device(id : String) : Nil
      @deleted << id
    end

    def mint_auth_key(tags : Array(String), description : String) : String
      @minted << description
      "tskey-auth-spec"
    end

    def self.install(devices = [] of Hotdish::Tailscale::Device) : FakeTailscale
      client = new(devices)
      Hotdish::Tailscale.client_override = client
      client
    end

    def self.device(id : String, hostname : String, addresses : Array(String) = [] of String, online : Bool = true) : Hotdish::Tailscale::Device
      Hotdish::Tailscale::Device.new(id, hostname, addresses, online, nil, ["tag:hotdish"])
    end
  end

  class_getter notifications = [] of Hotdish::Monitoring::Notification

  class_getter scratch = [] of String

  def self.tmpdir : String
    path = File.join(Dir.tempdir, "hotdish-spec-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(path)
    scratch << path
    path
  end

  def self.clean_scratch : Nil
    scratch.each { |path| FileUtils.rm_rf(path) }
    scratch.clear
  end

  class_getter template_database : String do
    dir = File.join(Dir.tempdir, "hotdish-spec-template-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    at_exit { FileUtils.rm_rf(dir) }
    path = File.join(dir, "template.db")
    db = Hotdish::Database.new(path)
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    db.writer.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    db.close
    path
  end

  def self.fresh_database : Hotdish::Database
    path = File.join(tmpdir, "test.db")
    File.copy(template_database, path)
    db = Hotdish::Database.new(path)
    db.migrate!(Hotdish::CONTROLLER_MIGRATIONS)
    Hotdish.db = db
    db
  end

  def self.fresh_secret_box : Hotdish::SecretBox
    Hotdish.secret_box = Hotdish::SecretBox.new(Random::Secure.random_bytes(32))
  end

  def self.hold_slots(host_id : Int64, count : Int32 = Hotdish::Jobs::Slots.limit) : Array(Int64)
    Array.new(count) do
      id = Hotdish.db.writer.exec("INSERT INTO jobs (host_id, kind, status, actor, started_at) VALUES (?, 'spec.hold', 'running', 'spec', unixepoch())", host_id).last_insert_id
      Hotdish.db.writer.exec("INSERT INTO job_slots (job_id, host_id) VALUES (?, ?)", id, host_id)
      id
    end
  end

  def self.free_slots(ids : Array(Int64)) : Nil
    ids.each { |id| Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded', finished_at = unixepoch() WHERE id = ?", id) }
  end

  def self.fixture(name : String) : String
    File.read(File.join(__DIR__, "fixtures", name))
  end
end

Hotdish.setup_logging(Log::Severity::Error, IO::Memory.new)
Hotdish::Web::App.draw_routes
Hotdish::Web::App.draw_error_pages

REAL_ROLLUP_HOUR    = Hotdish::Remote::Hooks.rollup_hour
REAL_RECONCILE_HOST = Hotdish::Remote::Hooks.reconcile_host
REAL_S3_TEST        = Hotdish::Web::Forms::IntegrationForm.s3_test
REAL_SMTP_TEST      = Hotdish::Web::Forms::IntegrationForm.smtp_test

Spec.before_each do
  root = SpecSupport.tmpdir
  Hotdish::Paths.root = root
  Hotdish::Paths.etc = File.join(root, "etc")
  Hotdish::Remote::Hooks.rollup_hour = REAL_ROLLUP_HOUR
  Hotdish::Remote::Hooks.reconcile_host = REAL_RECONCILE_HOST
  Hotdish::Web::Forms::IntegrationForm.s3_test = REAL_S3_TEST
  Hotdish::Web::Forms::IntegrationForm.smtp_test = REAL_SMTP_TEST
  SpecSupport.fresh_database
  SpecSupport.fresh_secret_box
  Hotdish::Shell.runner = SpecSupport::FakeRunner.new
  Hotdish::Checkins.reset!
  Hotdish::Tailscale.client_override = nil
  Hotdish::Monitoring.reset!
  Hotdish::VMs::Drift.clear_reports
  SpecSupport.notifications.clear
  Hotdish::Monitoring::Notifier.sink = ->(notification : Hotdish::Monitoring::Notification) { SpecSupport.notifications << notification; nil }
  Hotdish::Jobs::Slots.poll = 10.milliseconds
  Hotdish::Jobs.idle_poll = 10.milliseconds
end

Spec.after_each do
  Hotdish::Jobs.cancel_all
  deadline = Time.instant + 3.seconds
  while Hotdish::Jobs.running_count > 0 && Time.instant < deadline
    sleep 5.milliseconds
  end
  Hotdish.db.close
  SpecSupport.clean_scratch
end
