module Hotdish
  module Remote
    module PanelMove
      class Transfer
        def run(reporter : Jobs::Reporter, target : Target, address : String, url : String, actor : Audit::Actor, registry : SessionRegistry) : Nil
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
              PanelMove.exporter.call(bundle, passphrase)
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
            unless Answer.new.wait_for_answer(url)
              raise Error.new("the new panel on #{target.name} didn't answer at #{url} within #{PanelMove.answer_wait.total_seconds.to_i} seconds")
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
              PanelMove.handoff.call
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

        def send_bundle(reporter : Jobs::Reporter, remote : Host, upload_id : String, path : String, size : Int64) : String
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

        def size_text(bytes : Int64) : String
          return "#{bytes} bytes" if bytes < 1024 * 1024
          "#{(bytes / (1024.0 * 1024)).round(1)} MiB"
        end
      end
    end
  end
end
