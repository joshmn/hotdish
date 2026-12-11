module WebSpec
  extend self
  include Hotdish::Web::Helpers
  include Amber::Controller::Helpers::Render

  XSS = "<script>alert(1)</script>"

  def env(path : String = "/") : HTTP::Server::Context
    context = HTTP::Server::Context.new(HTTP::Request.new("GET", path), HTTP::Server::Response.new(IO::Memory.new))
    context.current_user = Hotdish::Auth::Identity.new(1_i64, "admin", 1_i64, "csrf-token-value", true)
    context
  end

  def vm(name : String = "web01", status : String = "ready", locked : Bool = true, notes : String = "", ip : String? = "10.0.0.5", id : Int64 = 1_i64) : Hotdish::VMs::VM
    Hotdish::VMs::VM.new(id, 1_i64, name, "uuid-#{name}", "52:54:00:00:00:01", 1_i64, nil, true, locked, 2, 4096_i64, 40_i64, "running", status, "100.64.0.9", nil, notes, 1_700_000_000_i64, 1_700_000_100_i64, ip, "ubuntu")
  end

  def domain_stats(name : String = "web01", state : Hotdish::HostTypes::DomainState = Hotdish::HostTypes::DomainState::Running) : Hotdish::HostTypes::DomainStats
    Hotdish::HostTypes::DomainStats.new(1_700_000_200_i64, name, state, 12.5, 2, 4_194_304_i64, 1_048_576_i64, 100_i64, 200_i64, 300_i64, 400_i64)
  end

  def host_stats : Hotdish::HostTypes::HostStats
    Hotdish::HostTypes::HostStats.new(
      1_700_000_200_i64, 33.3, 8, 16_777_216_i64, 8_388_608_i64, 0.5, 0.4, 0.3, 86_400_i64,
      [Hotdish::HostTypes::DiskUsage.new("/", "/dev/sda1", 1_000_000_000_000_i64, 250_000_000_000_i64)],
      10_i64, 20_i64,
      [Hotdish::HostTypes::NetRate.new("lo", 5_i64, 5_i64), Hotdish::HostTypes::NetRate.new("br0", 1000_i64, 2000_i64)],
      [] of Hotdish::HostTypes::Temperature, [] of Hotdish::HostTypes::RaidArray, true
    )
  end

  def row(vm : Hotdish::VMs::VM, state : String = "running", stats : Hotdish::HostTypes::DomainStats? = nil) : Hotdish::Web::Presenters::VmRow
    Hotdish::Web::Presenters::VmRow.new(vm, "local", "ubuntu-24.04", state, stats, 1_699_990_000_i64, nil)
  end

  def host(name : String = "local", kind : String = "local", status : String = "online", stats : Hotdish::HostTypes::HostStats? = nil, id : Int64 = 1_i64) : Hotdish::Web::Presenters::HostRow
    Hotdish::Web::Presenters::HostRow.new(id, name, kind, status, 1_699_999_000_i64, stats)
  end

  def key : Hotdish::SSHKeys::Key
    Hotdish::SSHKeys::Key.new(1_i64, "laptop", "ssh-ed25519 AAAA laptop", "SHA256:abc", 1_700_000_000_i64)
  end

  def job(id : Int64 = 7_i64, status : String = "running", kind : String = "vm.create", log : String = "line one\n", error : String? = nil, vm_name : String? = "web01", percent : Float64? = 40.0) : Hotdish::Jobs::Job
    Hotdish::Jobs::Job.new(id, 1_i64, 1_i64, vm_name, kind, status, "copying disk", percent, nil, nil, nil, nil, "{}", error, log, "admin", 1_700_000_000_i64, 1_700_000_010_i64, nil)
  end

  def render_vms_index(rows : Array(Hotdish::Web::Presenters::VmRow), hosts : Array(Hotdish::Web::Presenters::HostRow) = [host], states : Array(String) = ["running"], state_filter : String = "", host_filter : Int64? = nil, filtered : Bool = false, query : String = "", view : String = "all", counts : Hash(String, Int32)? = nil, outside : Array({Hotdish::Web::Presenters::HostRow, Hotdish::HostTypes::DomainInfo}) = [] of {Hotdish::Web::Presenters::HostRow, Hotdish::HostTypes::DomainInfo}, left_alone : Array(Hotdish::VMs::Import::Ignored) = [] of Hotdish::VMs::Import::Ignored, sort : String = "name", dir : String = "asc", system_filter : String = "", backups_filter : String = "", since : Hash(Int64, Int64) = {} of Int64 => Int64, now : Int64 = Time.utc.to_unix, failed_times : Hash(Int64, Int64) = {} of Int64 => Int64, step_notes : Hash(Int64, String?) = {} of Int64 => String?) : String
    context = self.env
    host_names = hosts.to_h { |entry| {entry.id, entry.name} }
    counts ||= {"all" => rows.size, "running" => rows.count { |row| row.state == "running" }, "stopped" => rows.count { |row| row.state == "shut_off" }, "attention" => rows.count(&.needs_attention?)}
    list = Hotdish::Web::Presenters::VmList::Params.new(query, host_filter, state_filter, view, system_filter, backups_filter, sort, dir)
    os_labels = {} of Int64 => String
    systems = Hotdish::Web::Presenters::VmList.systems(rows, os_labels)
    io = IO::Memory.new
    extra_disks = Hotdish::VMs::Disks.totals
    search_filters = list.to_h.reject("q")
    host_filter_name = hosts.find { |entry| entry.id == list.host }.try(&.name)
    WebSpec.without_queries { ECR.embed "src/views/vms/index.ecr", io }
    io.to_s
  end

  def render_vms_new(form : Hotdish::Web::Forms::CreateForm, errors : Array(String) = [] of String, hosts : Array(Hotdish::Web::Presenters::HostRow) = [host], images : Array(Hotdish::VMs::Image) = Hotdish::VMs::Images.enabled, saved_scripts : Array(Hotdish::VMs::Script) = [] of Hotdish::VMs::Script, keys : Array(Hotdish::SSHKeys::Key) = [key], free_addresses : Array(Hotdish::Web::Presenters::FreeAddress) = [Hotdish::Web::Presenters::FreeAddress.new("10.0.0.20", 1_i64, "10.0.0.0/24")], ip_truncated : Bool = false, private_choices : Array(Hotdish::Web::Presenters::PrivateChoice) = [] of Hotdish::Web::Presenters::PrivateChoice, firewalls : Array(Hotdish::Firewalls::Firewall) = [] of Hotdish::Firewalls::Firewall, placement : Hotdish::Web::Presenters::PlacementPresenter::Result? = nil) : String
    context = self.env
    io = IO::Memory.new
    creation = Hotdish::Web::Presenters::VMCreation.new(form, errors, hosts, keys, free_addresses, private_choices, firewalls, saved_scripts, placement)
    WebSpec.without_queries { ECR.embed "src/views/vms/new.ecr", io }
    io.to_s
  end

  def render_vm_show(page : Hotdish::Web::Presenters::VmPage, details : Hotdish::Web::Presenters::VMDetails = Hotdish::Web::Presenters::VMDetails.new(page)) : String
    context = self.env
    io = IO::Memory.new
    chart_controls = Hotdish::Web::Presenters::ChartControls.build(page.range, page.charts, page.bandwidth)
    WebSpec.without_queries { ECR.embed "src/views/vms/show.ecr", io }
    io.to_s
  end

  def render_dashboard(hosts : Array(Hotdish::Web::Presenters::HostRow), rows : Array(Hotdish::Web::Presenters::VmRow), attention : Array(Hotdish::Web::Presenters::DashboardPresenter::Attention) = [] of Hotdish::Web::Presenters::DashboardPresenter::Attention, recent : Array(Hotdish::Jobs::Job) = [] of Hotdish::Jobs::Job, rooms : Hash(Int64, Hotdish::Web::Presenters::CapacityPresenter::HostRoom) = {} of Int64 => Hotdish::Web::Presenters::CapacityPresenter::HostRoom, entries : Array(Hotdish::Web::Presenters::DashboardPresenter::ActivityEntry)? = nil) : String
    context = self.env
    medium = Hotdish::Web::Presenters::CapacityPresenter.preset
    recent = entries || recent.map { |job| Hotdish::Web::Presenters::DashboardPresenter::ActivityEntry.new(job.created_at, job) }
    dashboard = Hotdish::Web::Presenters::DashboardPage.build(hosts, rows, attention, recent, rooms, medium)
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/dashboard/index.ecr", io }
    io.to_s
  end

  def render_jobs_index(jobs : Array(Hotdish::Jobs::Job)) : String
    context = self.env
    subject_paths = Hotdish::Web::Presenters::JobSubjects.paths_for(jobs)
    places = Hotdish::Web::Presenters::JobListing.places_for(jobs)
    filters = Hotdish::Web::Presenters::JobListing::Filters.new("all", "all", "", [] of {Int64, String})
    job_rows = Hotdish::Web::Presenters::JobRow.build_all(jobs, subject_paths, places)
    status_choices = Hotdish::Jobs::Filter::STATUS_CHOICES
    kind_choices = Hotdish::Jobs::Filter.kind_choices
    jobs_tab = "recent"
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/jobs/index.ecr", io }
    io.to_s
  end

  def render_job_show(job : Hotdish::Jobs::Job) : String
    context = self.env
    subject_paths = Hotdish::Web::Presenters::JobSubjects.paths_for([job])
    place = job.waiting? ? Hotdish::Jobs::Slots.place(job.id) : nil
    job_row = Hotdish::Web::Presenters::JobRow.build(job, subject_paths, place)
    job_log = job.log
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/jobs/show.ecr", io }
    io.to_s
  end

  def render_scripts_index(scripts : Array(Hotdish::VMs::Script)) : String
    context = self.env
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/scripts/index.ecr", io }
    io.to_s
  end

  def render_script_form(script : Hotdish::VMs::Script?, name : String, body : String, error : String? = nil) : String
    context = self.env
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/scripts/form.ecr", io }
    io.to_s
  end

  def render_network(networks : Array(Hotdish::Web::Presenters::HostNetwork), vm_names : Hash(Int64, String), form : Hotdish::Web::Forms::SubnetForm = Hotdish::Web::Forms::SubnetForm.defaults, error : String? = nil, v6_form : Hotdish::Web::Forms::Ipv6Form = Hotdish::Web::Forms::Ipv6Form.defaults, v6_error : String? = nil, addr_form : Hotdish::Web::Forms::HostIpForm = Hotdish::Web::Forms::HostIpForm.defaults, addr_error : String? = nil, picked_host : Int64? = nil) : String
    context = self.env
    hosts = networks.map(&.host)
    blocks = Hotdish::Web::Presenters::NetworkPresenter.ipv4_rows(networks)
    open_form = !error.nil?
    open_addresses = !addr_error.nil? || !picked_host.nil? || (blocks.empty? && error.nil?)
    v6_blocks = Hotdish::Web::Presenters::NetworkPresenter.ipv6_rows(networks)
    v6_show_host = true
    v6_hosts = hosts
    v6_back = "/system/network#ipv6"
    v6_vm_names = vm_names
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/network/index.ecr", io }
    io.to_s
  end

  def render_drift(drifts : Array(Hotdish::Web::Presenters::HostDrift)) : String
    context = self.env
    io = IO::Memory.new
    WebSpec.without_queries { ECR.embed "src/views/drift/index.ecr", io }
    io.to_s
  end
end
