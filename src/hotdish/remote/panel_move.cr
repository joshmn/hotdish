require "digest/sha256"
require "file_utils"
require "./remote"
require "./move"
require "./export"
require "./tls"
require "./pki"
require "../jobs/runner"

module Hotdish
  module Remote
    module PanelMove
      Log = ::Log.for("panel-move")

      KIND          = "panel.move"
      JOB           = "panel.move.job"
      INCOMING      = "panel.move.incoming_job"
      FORGET_LOCAL  = "panel.move.forget_local"
      TARGET        = "panel.move.host_id"
      MOVED_TO      = "panel.moved_to"
      MOVED_URL     = "panel.moved_url"
      CHUNK         = 1024 * 1024
      ANSWER_WAIT   = 90.seconds
      ANSWER_PAUSE  = 3.seconds
      HANDOFF_DELAY = 2.seconds

      alias Exporter = Proc(String, String, Nil)
      alias AnswerCheck = Proc(String, Bool)
      alias Handoff = Proc(Nil)

      class_property exporter : Exporter = ->(path : String, passphrase : String) { Export.write(path, passphrase); nil }
      class_property answer_check : AnswerCheck = ->(url : String) { answers?(url) }
      class_property handoff : Handoff = -> { hand_off_default; nil }
      class_property answer_wait : Time::Span = ANSWER_WAIT
      class_property answer_pause : Time::Span = ANSWER_PAUSE

      record Target, id : Int64, name : String, address : String

      def self.moved_to : String?
        Settings.string(MOVED_TO).presence
      end

      def self.moved_url : String?
        Settings.string(MOVED_URL).presence
      end

      def self.moving_job : Int64?
        id = Settings.string(JOB).to_i64?
        return unless id
        job = Jobs.find(id)
        job && job.status.in?("queued", "running", "waiting") ? id : nil
      end

      def self.moving? : Bool
        !moving_job.nil?
      end

      def self.target(host_id : Int64) : Target?
        Hotdish.db.reader.query_one?("SELECT id, name, COALESCE(NULLIF(address, ''), NULLIF(connected_from, ''), '') FROM hosts WHERE id = ? AND kind = 'remote'", host_id) do |rs|
          Target.new(rs.read(Int64), rs.read(String), rs.read(String))
        end
      end

      def self.default_address(target : Target) : String
        address = target.address.strip
        return "" if address.empty?
        address = URI.parse(address).hostname || address if address.includes?("://")
        host = Remote.split_address(Remote.with_port(address))[0]
        "#{Remote.host_for_url(host)}:#{Remote.listen_port}"
      end

      def self.local_vm_count : Int64
        Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE host_id IN (SELECT id FROM hosts WHERE kind = 'local') AND status != 'deleting'", as: Int64)
      end

      def self.refusal(host_id : Int64, registry : SessionRegistry = Controller.registry, running : Int32 = Jobs.running_count) : String?
        return "The panel already moved to #{moved_to}." if moved_to
        return "The panel is already moving. Wait for that to finish." if moving?
        kind = Hotdish.db.reader.query_one?("SELECT kind FROM hosts WHERE id = ?", host_id, as: String)
        return "There's no host with that id." unless kind
        return "The panel already runs on this machine." if kind == "local"
        target = target(host_id) || return "There's no host with that id."
        remote = registry.remote?(host_id)
        return "#{target.name} isn't connected. The panel can only move to a host that's online." unless remote && remote.online?
        return "#{target.name} runs an agent that's too old to take the panel. Update its agent first." unless remote.takes_panel?
        if Remote.panel_role.all? && (count = local_vm_count) > 0
          return "This machine runs #{count} #{count == 1 ? "VM" : "VMs"} itself. Move #{count == 1 ? "it" : "them"} to another host first, the panel can only leave a machine that doesn't run VMs."
        end
        return "#{running} #{running == 1 ? "job is" : "jobs are"} still running. Move the panel once #{running == 1 ? "it finishes" : "they finish"}." if running > 0
        nil
      rescue error : Host::Error
        "Couldn't ask that host whether it can take the panel: #{error.message}"
      end

      def self.start(host_id : Int64, address : String, actor : Audit::Actor, registry : SessionRegistry = Controller.registry) : Int64
        if problem = refusal(host_id, registry)
          raise Error.new(problem)
        end
        target = target(host_id).not_nil!
        text = address.strip
        raise Error.new("Type the address hosts should use to reach the panel on #{target.name}.") if text.empty?
        url = Move.url_for(text)
        Audit.record("panel.move.start", actor, target: target.name, details: {"url" => url})
        Jobs.enqueue(KIND, host_id: host_id, actor: actor, params: {"url" => url, "address" => text}, subject: Jobs::Subject.host(host_id, target.name)) do |reporter|
          run(reporter, target, text, url, actor, registry)
        end
      end

      def self.run(reporter : Jobs::Reporter, target : Target, address : String, url : String, actor : Audit::Actor, registry : SessionRegistry) : Nil
        job_id = reporter.is_a?(Jobs::DatabaseReporter) ? reporter.job_id : 0_i64
        remote = registry.remote?(target.id) || raise Error.new("#{target.name} isn't connected anymore")
        upload_id = Random::Secure.hex(16)
        work = File.join(Dir.tempdir, "hotdish-panel-move-#{Random::Secure.hex(6)}")
        sent = false
        installed = false
        old_url = Settings.get("agent.public_url")
        Dir.mkdir_p(work)
        File.chmod(work, 0o700)
        begin
          reporter.phase("Pausing the panel")
          Settings.set(JOB, job_id.to_s)
          reporter.log("new jobs and changes wait until the move is done")

          reporter.phase("Packing up the panel")
          bundle = File.join(work, "panel.bundle")
          passphrase = Random::Secure.urlsafe_base64(32)
          Remote.remember_public_name(url)
          Settings.set("agent.public_url", url)
          Settings.set(INCOMING, job_id.to_s)
          Settings.set(TARGET, target.id.to_s)
          Settings.set(FORGET_LOCAL, "1") if Remote.panel_role.all?
          begin
            exporter.call(bundle, passphrase)
          ensure
            Settings.delete(INCOMING)
            Settings.delete(TARGET)
            Settings.delete(FORGET_LOCAL)
          end
          size = File.size(bundle).to_i64
          reporter.log("packed #{size_text(size)}")

          reporter.phase("Sending it to #{target.name}")
          sha = send_bundle(reporter, remote, upload_id, bundle, size)
          sent = true
          reporter.log("sent #{size_text(size)}, sha256 #{sha}")

          reporter.phase("Starting the panel on #{target.name}")
          result = begin
            remote.install_panel(upload_id, sha, passphrase, Remote.listen_port)
          rescue error : Host::AgentUnavailable
            installed = true
            raise error
          end
          installed = true
          sent = false
          result.log.each_line { |line| reporter.log(line) unless line.strip.empty? }
          reporter.log(result.message)

          reporter.phase("Checking the new panel answers")
          unless wait_for_answer(url)
            raise Error.new("the new panel on #{target.name} didn't answer at #{url} within #{answer_wait.total_seconds.to_i} seconds")
          end
          reporter.log("the new panel answers at #{url}")

          reporter.phase("Telling your hosts")
          _, outcomes = Move.run(address, actor, registry)
          outcomes.each { |outcome| reporter.log("#{outcome.name}: #{outcome.message}") }

          reporter.phase("Handing over")
          Settings.set(MOVED_TO, target.name)
          Settings.set(MOVED_URL, url)
          Settings.delete(JOB)
          Audit.record("panel.move.done", actor, target: target.name, details: {"url" => url})
          reporter.log("this panel stops taking hosts now. open the panel on #{target.name} from here on")
          spawn(name: "panel-handoff") do
            sleep HANDOFF_DELAY
            handoff.call
          end
        rescue error
          Settings.delete(JOB)
          old_url ? Settings.set("agent.public_url", old_url) : Settings.delete("agent.public_url")
          if sent
            begin
              remote.abort_panel_bundle(upload_id)
            rescue cleanup
              reporter.log("couldn't clear the bundle off #{target.name}: #{cleanup.message}")
            end
          end
          if installed
            begin
              remote.remove_panel
              reporter.log("took the new panel back off #{target.name}")
            rescue cleanup
              reporter.log("couldn't take the new panel back off #{target.name}, stop hotdish-panel there by hand: #{cleanup.message}")
            end
          end
          reporter.log("this panel is still in charge, nothing moved")
          Audit.record("panel.move.failed", actor, target: target.name, details: {"error" => error.message.to_s})
          raise error
        ensure
          FileUtils.rm_rf(work)
        end
      end

      def self.send_bundle(reporter : Jobs::Reporter, remote : Host, upload_id : String, path : String, size : Int64) : String
        digest = Digest::SHA256.new
        offset = remote.start_panel_bundle(upload_id, size)
        raise Error.new("#{remote.name} says it already has #{offset} bytes of a fresh bundle") unless offset == 0
        started = Time.instant
        File.open(path, "rb") do |file|
          buffer = Bytes.new(CHUNK)
          while (count = file.read(buffer)) > 0
            chunk = buffer[0, count]
            digest.update(chunk)
            confirmed = remote.panel_bundle_chunk(upload_id, offset, chunk)
            raise Error.new("#{remote.name} has #{confirmed} bytes, expected #{offset + count}") unless confirmed == offset + count
            offset = confirmed
            elapsed = (Time.instant - started).total_seconds
            rate = elapsed > 0 ? (offset / elapsed).to_i64 : nil
            reporter.progress("Sending it to #{remote.name}", bytes_done: offset, bytes_total: size, rate: rate)
          end
        end
        digest.hexfinal
      end

      def self.size_text(bytes : Int64) : String
        return "#{bytes} bytes" if bytes < 1024 * 1024
        "#{(bytes / (1024.0 * 1024)).round(1)} MiB"
      end

      def self.wait_for_answer(url : String) : Bool
        deadline = Time.instant + answer_wait
        loop do
          return true if answer_check.call(url)
          return false if Time.instant + answer_pause > deadline
          sleep answer_pause
        end
      end

      def self.answers?(url : String) : Bool
        host, port = TLS.parse_url(url)
        context = TLS.pinned_client(PKI.ca_path)
        socket = TLS.socket(host, port, context, 5.seconds)
        socket.close
        true
      rescue error
        Log.info { "the new panel at #{url} didn't answer yet: #{error.message}" }
        false
      end

      def self.hand_off_default : Nil
        Log.info { "the panel moved to #{moved_to}, letting go of the hosts and restarting to show the moved page" }
        Controller.stop
        Controller.registry.sessions.values.each do |session|
          session.close rescue nil
        end
        sleep 1.second
        exit 3
      end

      def self.adopt_on_boot : Nil
        if incoming = Settings.string(INCOMING).to_i64?
          Hotdish.db.writer.exec("UPDATE jobs SET status = 'succeeded', error = NULL, finished_at = unixepoch() WHERE id = ? AND status IN ('queued', 'running', 'waiting')", incoming)
          Jobs::DatabaseReporter.new(incoming).log("the panel came up on its new machine") if Jobs.find(incoming)
          Settings.delete(INCOMING)
          Log.info { "this panel was moved here by job #{incoming}" }
        end
        Settings.delete(JOB)
        if Settings.string(FORGET_LOCAL) == "1"
          local = Hotdish.db.reader.query_all("SELECT id FROM hosts WHERE kind = 'local'", as: Int64)
          local.each do |id|
            count = Hotdish.db.reader.query_one("SELECT COUNT(*) FROM vms WHERE host_id = ? AND status != 'deleting'", id, as: Int64)
            next unless count == 0
            Hotdish.db.writer.exec("UPDATE hosts SET status = 'offline', accepts_new_vms = 0 WHERE id = ?", id)
          end
          Settings.delete(FORGET_LOCAL)
        end
      end
    end
  end
end
