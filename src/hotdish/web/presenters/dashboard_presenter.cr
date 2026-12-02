require "./records"
require "./vm_presenter"
require "./host_presenter"
require "./backups_presenter"
require "../routes/hosts"

module Hotdish
  module Web
    module DashboardPresenter
      record Attention, kind : String, title : String, detail : String, href : String, action : String
      record Allocated, vcpus : Int64, ram_mb : Int64

      RANK            = {"danger" => 0, "warning" => 1, "secondary" => 2}
      ERROR_LIMIT     =  160
      HIGH_USAGE      = 70.0
      FULL_USAGE      = 90.0
      RECENT_ACTIVITY =    6

      def self.alerts : Array(AlertRow)
        Monitoring::Alerts.firing.map do |alert|
          AlertRow.new(alert.id, alert.rule_key, alert.subject, alert.message, alert.started_at, alert.acknowledged?)
        end
      end

      def self.bar_class(percent : Float64?) : String
        return "progress-bar" unless percent
        return "progress-bar bg-danger" if percent >= FULL_USAGE
        return "progress-bar bg-warning" if percent >= HIGH_USAGE
        "progress-bar"
      end

      def self.allocated : Hash(Int64, Allocated)
        found = {} of Int64 => Allocated
        Hotdish.db.reader.query_each("SELECT host_id, COALESCE(SUM(vcpus), 0), COALESCE(SUM(ram_mb), 0) FROM vms GROUP BY host_id") do |rs|
          found[rs.read(Int64)] = Allocated.new(rs.read(Int64), rs.read(Int64))
        end
        found
      end

      def self.attention(hosts : Array(Routes::Hosts::Row), alerts : Array(AlertRow), vms : Array(VmRow)) : Array(Attention)
        items = [] of Attention
        alerts.each { |alert| items << alert_item(alert) }
        hosts.each { |host| items.concat(host_items(host)) }
        vms.each { |row| items.concat(vm_items(row)) }
        items.concat(backup_items(vms))
        items.concat(waiting_items)
        items << key_item unless Web.age_key_confirmed?
        items.each_with_index.to_a.sort_by { |(item, index)| {RANK[item.kind]? || 3, index} }.map(&.first)
      end

      def self.alert_item(alert : AlertRow) : Attention
        detail = "#{alert.subject}, started #{Web.time_ago(alert.started_at)}."
        detail += " Acknowledged." if alert.acknowledged
        Attention.new("danger", alert.message, detail, "/monitoring", "Open alerts")
      end

      def self.host_items(host : Routes::Hosts::Row) : Array(Attention)
        items = [] of Attention
        return items if host.local?
        path = HostPresenter.path(host.id)
        case host.status
        when "offline"
          items << Attention.new("danger", "#{host.name} is offline", "Last heard from it #{Web.time_ago(host.last_seen_at)}. Its VMs keep running. The numbers here are the last ones it sent.", path, "Open host")
        when "catching_up"
          items << Attention.new("warning", "#{host.name} is catching up", "It reconnected, so recent charts may have gaps for a few minutes.", path, "Open host")
        end
        version = host.agent_version
        if host.too_old?
          items << Attention.new("danger", "#{host.name} runs an agent that's too old to connect", "It needs #{Remote::MIN_AGENT_VERSION} or newer#{version ? ", and it has #{version}" : ""}.", HostPresenter.path(host.id, "agent"), "Open agent")
        elsif host.behind_panel?
          items << Attention.new("warning", "#{host.name} is on agent #{version}, the panel is on #{Hotdish::VERSION}", "Upgrade the agent to match the panel.", HostPresenter.path(host.id, "agent"), "Open agent")
        end
        items << Attention.new("warning", "#{host.name} isn't hardened", "Some hardening checks fail. Security, on its Maintenance tab, shows which.", HostPresenter.path(host.id, "security"), "Review") if host.needs_hardening
        items << Attention.new("warning", "#{host.name} needs an update to apply your hardening choices", "Its agent is too old to apply the hardening choices you set under Defaults.", HostPresenter.path(host.id, "security"), "Review") if host.choices_blocked
        items
      end

      def self.vm_items(row : VmRow) : Array(Attention)
        case row.state
        when "failed"
          [Attention.new("danger", "#{row.vm.name} failed to set up", "Open the VM for the details.", VMPresenter.path(row.vm.name), "Open VM")]
        when "crashed"
          [Attention.new("danger", "#{row.vm.name} crashed", "Open the VM for the details.", VMPresenter.path(row.vm.name), "Open VM")]
        else
          [] of Attention
        end
      end

      def self.backup_items(vms : Array(VmRow)) : Array(Attention)
        items = [] of Attention
        sql = <<-SQL
          SELECT b.kind, b.vm_name, b.error, COALESCE(b.finished_at, b.started_at)
          FROM backups b
          WHERE b.status = 'failed'
            AND b.id = (
              SELECT x.id FROM backups x
              WHERE x.kind = b.kind AND x.vm_name = b.vm_name AND x.status IN ('succeeded', 'failed', 'pruned')
              ORDER BY x.started_at DESC, x.id DESC LIMIT 1
            )
          ORDER BY b.started_at DESC
          SQL
        Hotdish.db.reader.query_each(sql) do |rs|
          kind = rs.read(String)
          name = rs.read(String)
          error = rs.read(String?)
          at = rs.read(Int64)
          detail = "#{Web.time_ago(at).capitalize}.#{reason(error)}"
          if kind == "database"
            items << Attention.new("danger", "The panel database failed its last backup", detail, "/backups", "Open backups")
          elsif vms.any? { |row| row.vm.name == name }
            items << Attention.new("danger", "#{name} failed its last backup", detail, "/backups/vms/#{URI.encode_path_segment(name)}", "Open backups")
          end
        end
        if !vms.empty? && !BackupsPresenter.readiness.s3
          items << Attention.new("warning", "S3 isn't set up, so nothing is being backed up", "Add a bucket and keys under Integrations.", "/system/integrations", "Set up S3")
        end
        items
      end

      def self.reason(error : String?) : String
        line = error.try(&.lines.first?.try(&.strip)) || ""
        return "" if line.empty?
        line = "#{line[0, ERROR_LIMIT].rstrip}..." if line.size > ERROR_LIMIT
        " #{VMPresenter.sentence(line)}"
      end

      def self.waiting_items : Array(Attention)
        items = [] of Attention
        limit = Hotdish::Jobs::Slots.limit
        sql = "SELECT j.host_id, h.name, COUNT(*) FROM jobs j JOIN hosts h ON h.id = j.host_id WHERE j.status = 'waiting' GROUP BY j.host_id, h.name ORDER BY j.host_id"
        Hotdish.db.reader.query_each(sql) do |rs|
          id = rs.read(Int64)
          name = rs.read(String)
          count = rs.read(Int64)
          title = "#{count} #{count == 1 ? "job is" : "jobs are"} waiting for a free slot on #{name}"
          items << Attention.new("secondary", title, "Each host runs #{limit} heavy #{limit == 1 ? "job" : "jobs"} at a time.", "/jobs?status=waiting&host=#{id}", "See jobs")
        end
        items
      end

      def self.key_item : Attention
        Attention.new("warning", "Your backup key hasn't been saved", "Without it, backups can't be restored.", "/backups/key", "Save the key")
      end
    end
  end
end
