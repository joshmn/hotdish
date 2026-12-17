module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Activity
          def details_summary(raw : String) : String
            parsed = JSON.parse(raw).as_h?
            return "" unless parsed
            text = parsed.map { |key, value| "#{key}: #{value.as_s? || value.to_s}" }.join(", ")
            text.size > 200 ? "#{text[0, 200]}..." : text
          rescue JSON::ParseException
            ""
          end

          def history(vm_name : String, since : Int64) : Array(HistoryRow)
            Hotdish.db.reader.query_all(
              "SELECT ts, actor, action, details, result, source_ip FROM audit_log WHERE (target = ? OR target = ?) AND ts >= ? ORDER BY id DESC LIMIT 100",
              vm_name, "vm:#{vm_name}", since
            ) do |rs|
              HistoryRow.new(rs.read(Int64), rs.read(String), rs.read(String), details_summary(rs.read(String)), rs.read(String), rs.read(String?))
            end
          end

          def audit_label(action : String) : String
            parts = action.split('.')
            parts.shift if parts.size > 1 && parts.first == "vm"
            text = parts.join(" ").tr("_", " ")
            text.empty? ? action : text[0].upcase + text[1..]
          end

          def activity(history : Array(HistoryRow), jobs : Array(Hotdish::Jobs::Job)) : Array(ActivityRow)
            facts = ActivityText.backup_facts(jobs.select(&.kind.==("backup")).map(&.id))
            rows = jobs.map do |job|
              ActivityRow.new(job.started_at || job.created_at, ActivityText.job_text(job, facts[job.id]?), "", "/jobs/#{job.id}", job.status, job.actor, job.source_ip)
            end
            history.each do |entry|
              next if JOB_AUDITED.includes?(entry.action)
              label = audit_label(entry.action)
              rows << ActivityRow.new(entry.ts, entry.result == "failed" ? "#{label} failed" : label, entry.summary, nil, entry.result, entry.actor, entry.source_ip)
            end
            rows.sort_by { |row| -row.ts }.first(ACTIVITY_LIMIT)
          end

          def console_text(vm : Hotdish::VMs::VM) : String
            host = Hotdish::Hosts.get?(vm.host_id)
            return "" unless host
            host.console_log(vm.name, 16384)
          rescue Hotdish::Host::Error
            ""
          end

          def run_summary(result : HostTypes::ExecResult) : String
            output = (result.stdout + result.stderr).strip
            output = "#{output[0, OUTPUT_SNIPPET]}..." if output.size > OUTPUT_SNIPPET
            head = result.timed_out ? "Timed out (exit code #{result.exit_code})." : "Exit code #{result.exit_code}."
            output.empty? ? head : "#{head} #{output}"
          end
        end
      end
    end
  end
end
