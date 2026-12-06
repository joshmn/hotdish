require "file_utils"

module BackupSpecSupport
  FAKE_AGE = <<-SH
    #!/bin/sh
    mode=enc
    recipient=""
    while [ $# -gt 0 ]; do
      case "$1" in
        -d) mode=dec ;;
        -r) shift; recipient="$1" ;;
        -i) shift; grep -q AGE-SECRET-KEY "$1" || { echo "no identity found in $1" >&2; exit 2; } ;;
      esac
      shift
    done
    if [ "$recipient" = "bad" ]; then echo "bad recipient" >&2; exit 1; fi
    LC_ALL=C exec tr 'A-Za-z' 'N-ZA-Mn-za-m'
    SH

  SLOW_AGE = <<-SH
    #!/bin/sh
    exec sleep 30
    SH

  def self.which(name : String) : String?
    ENV["PATH"].split(':').each do |dir|
      path = File.join(dir, name)
      return path if File.file?(path) && File::Info.executable?(path)
    end
    nil
  end

  def self.install_tool(directory : String, name : String, body : String) : String
    path = File.join(directory, name)
    File.write(path, body.gsub(/^    /m, "") + "\n", perm: 0o755)
    path
  end

  def self.use_fake_age : String
    dir = SpecSupport.tmpdir
    path = install_tool(dir, "age", FAKE_AGE)
    Hotdish::Backups::Tools.age = path
    path
  end

  def self.use_paths : String
    root = SpecSupport.tmpdir
    Hotdish::Paths.root = root
    FileUtils.mkdir_p(Hotdish::Paths.host_dirs)
    FileUtils.mkdir_p(Hotdish::Paths.controller_dirs)
    install_age_key
    root
  end

  def self.restore_tools : Nil
    Hotdish::Backups::Tools.age = "age"
    Hotdish::Backups::Tools.zstd = "zstd"
    Hotdish::Backups::Tools.poll_interval = 1.second
    Hotdish::Backups::Tools.ping_interval = 5.seconds
    Hotdish::Backups::Tools.thaw_retry_delay = 2.seconds
    Hotdish::Backups::Tools.agent_timeout = nil
    Hotdish::Backups::Hooks.alert = ->(rule_key : String, subject : String, message : String) { Hotdish::Monitoring::Alerts.fire(rule_key, subject, message) }
  end

  def self.write_into_qcow2(path : String) : Nil
    raw = path + ".raw"
    File.write(raw, Random::Secure.random_bytes(2_000_000))
    Process.run("qemu-img", ["convert", "-f", "raw", "-O", "qcow2", raw, path], error: Process::Redirect::Close)
    File.delete(raw)
  end
end
