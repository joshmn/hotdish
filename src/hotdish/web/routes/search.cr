require "kemal"
require "json"
require "uri"
require "../helpers"
require "../presenters/api"
require "../presenters/job_text"
require "../presenters/vm_presenter"

module Hotdish
  module Web
    module Routes
      module Search
        extend Helpers

        LIMIT      =   6
        RELATED    =   8
        MIN_LENGTH =   2
        MAX_LENGTH = 100
        ESCAPE     = %q(ESCAPE '\')

        record Link, label : String, url : String do
          include JSON::Serializable
        end

        record Row, title : String, detail : String, url : String do
          include JSON::Serializable
        end

        record Related, heading : String, rows : Array(Row) do
          include JSON::Serializable
        end

        record Result, title : String, detail : String, url : String, actions : Array(Link), related : Array(Related) do
          include JSON::Serializable
        end

        record Group, key : String, label : String, results : Array(Result) do
          include JSON::Serializable
        end

        def self.draw : Nil
          get "/api/v1/search" do |env|
            Api.call(env) do
              term = normalize(env.params.query["q"]? || "")
              {query: term, groups: groups(term)}.to_json
            end
          end
        end

        def self.normalize(raw : String) : String
          raw.strip.gsub(/\s+/, " ")[0, MAX_LENGTH]
        end

        def self.searchable?(term : String) : Bool
          term.size >= MIN_LENGTH || digits?(term)
        end

        def self.digits?(term : String) : Bool
          !term.empty? && term.each_char.all?(&.ascii_number?)
        end

        def self.groups(term : String) : Array(Group)
          return [] of Group unless searchable?(term)
          words = term.split(' ')
          if term.size < MIN_LENGTH
            return [Group.new("jobs", "Jobs", jobs(term, words))].reject(&.results.empty?)
          end
          [
            Group.new("vms", "VMs", vms(term, words)),
            Group.new("hosts", "Hosts", hosts(term, words)),
            Group.new("ips", "IP addresses", ips(term, words)),
            Group.new("jobs", "Jobs", jobs(term, words)),
            Group.new("ssh_keys", "SSH keys", ssh_keys(term, words)),
          ].reject(&.results.empty?)
        end

        def self.like(value : String) : String
          value.gsub('\\', "\\\\").gsub('%', "\\%").gsub('_', "\\_")
        end

        def self.contains(value : String) : String
          "%#{like(value)}%"
        end

        def self.prefix(value : String) : String
          "#{like(value)}%"
        end

        def self.matcher(words : Array(String), checks : Array(String), prefix_checks : Array(String) = [] of String) : {String, Array(DB::Any)}
          args = [] of DB::Any
          clauses = words.map do |word|
            checks.size.times { args << contains(word) }
            prefix_checks.size.times { args << prefix(word) }
            "(#{(checks + prefix_checks).join(" OR ")})"
          end
          {clauses.join(" AND "), args}
        end

        def self.vm_path(name : String) : String
          VMPresenter.path(name)
        end

        def self.host_path(id : Int64, tab : String? = nil) : String
          tab ? "/hosts/#{id}?tab=#{tab}" : "/hosts/#{id}"
        end

        def self.vm_actions(name : String) : Array(Link)
          [
            Link.new("Open", vm_path(name)),
            Link.new("Terminal", "#{vm_path(name)}/terminal"),
            Link.new("VNC console", "#{vm_path(name)}/vnc"),
            Link.new("Backups", "#{vm_path(name)}?tab=protect"),
          ]
        end

        def self.host_actions(id : Int64) : Array(Link)
          [
            Link.new("Open", host_path(id)),
            Link.new("IP addresses", host_path(id, "ips")),
            Link.new("Updates", host_path(id, "updates")),
          ]
        end

        def self.host_row(id : Int64, name : String) : Row
          Row.new(name, "Host", host_path(id))
        end

        def self.vm_row(name : String, status : String) : Row
          Row.new(name, status == "ready" ? "VM" : "VM, #{status}", vm_path(name))
        end

        def self.vms(term : String, words : Array(String)) : Array(Result)
          where, args = matcher(words, [
            "v.name LIKE ? #{ESCAPE}",
            "v.tailscale_ip LIKE ? #{ESCAPE}",
            "EXISTS (SELECT 1 FROM ips i WHERE i.vm_id = v.id AND i.address LIKE ? #{ESCAPE})",
            "EXISTS (SELECT 1 FROM private_network_members m WHERE m.vm_id = v.id AND m.address LIKE ? #{ESCAPE})",
          ])
          args.concat([term, term, prefix(term), LIMIT] of DB::Any)
          Hotdish.db.reader.query_all(<<-SQL, args: args) do |row|
            SELECT v.name, v.status, v.tailscale_ip, h.id, h.name,
              (SELECT i.address FROM ips i WHERE i.vm_id = v.id ORDER BY i.is_primary DESC, i.id LIMIT 1)
            FROM vms v JOIN hosts h ON h.id = v.host_id
            WHERE #{where}
            ORDER BY CASE WHEN v.name = ? COLLATE NOCASE OR v.tailscale_ip = ? THEN 0 WHEN v.name LIKE ? #{ESCAPE} THEN 1 ELSE 2 END, v.name
            LIMIT ?
            SQL
            name = row.read(String)
            status = row.read(String)
            tailscale = row.read(String?)
            host_id = row.read(Int64)
            host_name = row.read(String)
            address = row.read(String?)
            details = [address, tailscale.try { |ip| "Tailscale #{ip}" }, "on #{host_name}"].compact
            details << status unless status == "ready"
            Result.new(name, details.join(", "), vm_path(name), vm_actions(name), [Related.new("Runs on", [host_row(host_id, host_name)])])
          end
        end

        def self.hosts(term : String, words : Array(String)) : Array(Result)
          where, args = matcher(words, ["h.name LIKE ? #{ESCAPE}", "h.address LIKE ? #{ESCAPE}"])
          args.concat([term, term, prefix(term), LIMIT] of DB::Any)
          found = Hotdish.db.reader.query_all(<<-SQL, args: args) do |row|
            SELECT h.id, h.name, h.kind, h.status, h.address
            FROM hosts h
            WHERE #{where}
            ORDER BY CASE WHEN h.name = ? COLLATE NOCASE OR h.address = ? THEN 0 WHEN h.name LIKE ? #{ESCAPE} THEN 1 ELSE 2 END, h.name
            LIMIT ?
            SQL
            {row.read(Int64), row.read(String), row.read(String), row.read(String), row.read(String?)}
          end
          found.map do |(id, name, kind, status, address)|
            details = [kind == "local" ? "The panel's machine" : address, status.tr("_", " ")].compact
            machines = Hotdish.db.reader.query_all("SELECT name, status FROM vms WHERE host_id = ? ORDER BY name LIMIT ?", id, RELATED) do |row|
              vm_row(row.read(String), row.read(String))
            end
            related = machines.empty? ? [] of Related : [Related.new("VMs on this host", machines)]
            Result.new(name, details.join(", "), host_path(id), host_actions(id), related)
          end
        end

        def self.ips(term : String, words : Array(String)) : Array(Result)
          pool_where, pool_args = matcher(words, ["i.address LIKE ? #{ESCAPE}"])
          private_where, private_args = matcher(words, ["m.address LIKE ? #{ESCAPE}"])
          server_where, server_args = matcher(words, ["h.address LIKE ? #{ESCAPE}"])
          args = pool_args + private_args + server_args
          args.concat([term, prefix(term), LIMIT] of DB::Any)
          Hotdish.db.reader.query_all(<<-SQL, args: args) do |row|
            SELECT address, state, host_id, host_name, vm_name, vm_status FROM (
              SELECT i.address AS address, CASE WHEN i.address = s.gateway THEN 'gateway' ELSE i.state END AS state, h.id AS host_id, h.name AS host_name, v.name AS vm_name, v.status AS vm_status
              FROM ips i JOIN subnets s ON s.id = i.subnet_id JOIN hosts h ON h.id = s.host_id LEFT JOIN vms v ON v.id = i.vm_id
              WHERE #{pool_where}
              UNION ALL
              SELECT m.address, 'private', h.id, h.name, v.name, v.status
              FROM private_network_members m JOIN private_networks n ON n.id = m.network_id JOIN hosts h ON h.id = n.host_id JOIN vms v ON v.id = m.vm_id
              WHERE #{private_where}
              UNION ALL
              SELECT h.address, 'server', h.id, h.name, NULL, NULL
              FROM hosts h
              WHERE h.address IS NOT NULL AND #{server_where}
            )
            ORDER BY CASE WHEN address = ? THEN 0 WHEN address LIKE ? #{ESCAPE} THEN 1 ELSE 2 END, vm_name IS NULL, length(address), address
            LIMIT ?
            SQL
            ip_result(row.read(String), row.read(String), row.read(Int64), row.read(String), row.read(String?), row.read(String?))
          end
        end

        def self.ip_result(address : String, state : String, host_id : Int64, host_name : String, vm_name : String?, vm_status : String?) : Result
          host = host_row(host_id, host_name)
          if state == "server"
            return Result.new(address, "Address of host #{host_name}", host_path(host_id), host_actions(host_id), [Related.new("Belongs to", [host])])
          end
          if vm_name
            detail = state == "private" ? "Private network address of #{vm_name}" : "In use by #{vm_name}"
            actions = [Link.new("Open VM", vm_path(vm_name))]
            actions << Link.new("Host IP addresses", host_path(host_id, "ips")) unless state == "private"
            return Result.new(address, detail, vm_path(vm_name), actions, [Related.new("Belongs to", [vm_row(vm_name, vm_status || "ready"), host])])
          end
          detail = case state
                   when "free"     then "Free on #{host_name}"
                   when "gateway"  then "Gateway on #{host_name}"
                   when "excluded" then "Kept out of VM use on #{host_name}"
                   else                 "#{state.capitalize} on #{host_name}"
                   end
          Result.new(address, detail, host_path(host_id, "ips"), [Link.new("Host IP addresses", host_path(host_id, "ips"))], [Related.new("Belongs to", [host])])
        end

        def self.job_kinds(word : String) : Array(String)
          needle = word.downcase
          JobText::LABELS.select { |_kind, label| label.downcase.includes?(needle) }.keys
        end

        def self.jobs(term : String, words : Array(String)) : Array(Result)
          args = [] of DB::Any
          clauses = words.map do |word|
            checks = ["j.kind LIKE ? #{ESCAPE}", "j.vm_name LIKE ? #{ESCAPE}", "j.subject_label LIKE ? #{ESCAPE}"]
            args << contains(word) << contains(word) << contains(word)
            kinds = job_kinds(word)
            unless kinds.empty?
              checks << "j.kind IN (#{Array.new(kinds.size, "?").join(", ")})"
              kinds.each { |kind| args << kind }
            end
            "(#{checks.join(" OR ")})"
          end
          where = clauses.join(" AND ")
          id = digits?(term) ? term.to_i64? : nil
          if id
            where = "(j.id = ? OR #{where})"
            args.unshift(id)
          end
          args.concat([id, LIMIT] of DB::Any)
          Hotdish.db.reader.query_all(<<-SQL, args: args) do |row|
            SELECT j.id, j.kind, j.status, j.vm_name, j.vm_id, j.subject_label
            FROM jobs j
            WHERE #{where}
            ORDER BY CASE WHEN j.id = ? THEN 0 ELSE 1 END, j.id DESC
            LIMIT ?
            SQL
            job_id = row.read(Int64)
            kind = row.read(String)
            status = row.read(String)
            vm_name = row.read(String?)
            vm_id = row.read(Int64?)
            subject_label = row.read(String?)
            title = [JobText.label(kind), vm_name || subject_label].compact.join(" ")
            path = "/jobs/#{job_id}"
            actions = [Link.new("Open", path)]
            related = [] of Related
            if vm_name && vm_id
              actions << Link.new("Open VM", vm_path(vm_name))
              related << Related.new("For", [Row.new(vm_name, "VM", vm_path(vm_name))])
            end
            Result.new(title, "Job #{job_id}, #{status}", path, actions, related)
          end
        end

        def self.ssh_keys(term : String, words : Array(String)) : Array(Result)
          where, args = matcher(words, ["k.name LIKE ? #{ESCAPE}"], ["k.fingerprint LIKE ? #{ESCAPE}", "k.fingerprint LIKE 'SHA256:' || ? #{ESCAPE}"])
          args.concat([term, prefix(term), LIMIT] of DB::Any)
          Hotdish.db.reader.query_all(<<-SQL, args: args) do |row|
            SELECT k.name, k.fingerprint
            FROM ssh_keys k
            WHERE #{where}
            ORDER BY CASE WHEN k.name = ? COLLATE NOCASE THEN 0 WHEN k.name LIKE ? #{ESCAPE} THEN 1 ELSE 2 END, k.name
            LIMIT ?
            SQL
            name = row.read(String)
            fingerprint = row.read(String)
            Result.new(name, fingerprint, "/system/ssh-keys", [] of Link, [] of Related)
          end
        end
      end
    end
  end
end
