require "json"
require "../../jobs/runner"
require "../../firewalls"
require "../../tailscale/tailscale"
require "./vm_presenter"

module Hotdish
  module Web
    module Presenters
      module SetupSteps
        Log = ::Log.for("web.setup_steps")

        BASELINE = "Guest baseline"
        UNKNOWN  = "Stopped here."
        BASE_ROW = "list-group-item d-flex align-items-baseline gap-3 px-3"

        @@warned = Set(String).new
        @@mutex = Mutex.new

        enum Status
          Done
          Running
          Waiting
          Failed
          Skipped

          def key : String
            to_s.downcase
          end

          def row_class : String
            case self
            in .running?            then "bg-warning-subtle fw-medium"
            in .failed?             then "bg-danger-subtle fw-medium"
            in .waiting?, .skipped? then "text-body-secondary"
            in .done?               then ""
            end
          end

          def icon_class : String
            case self
            in .done?               then "text-success"
            in .running?            then "text-warning-emphasis"
            in .failed?             then "text-danger"
            in .waiting?, .skipped? then "text-secondary"
            end
          end

          def svg : String
            shape = case self
                    in .done?    then %(<path d="M2 7.5l3 3 7-7" fill="none" stroke="currentColor" stroke-width="2"/>)
                    in .running? then %(<circle cx="7" cy="7" r="5" fill="none" stroke="currentColor" stroke-width="2" stroke-dasharray="20 12"/>)
                    in .waiting? then %(<circle cx="7" cy="7" r="5" fill="none" stroke="currentColor" stroke-width="1.5"/>)
                    in .failed?  then %(<path d="M3 3l8 8M11 3l-8 8" fill="none" stroke="currentColor" stroke-width="2"/>)
                    in .skipped? then %(<path d="M3 7h8" fill="none" stroke="currentColor" stroke-width="2"/>)
                    end
            %(<svg width="14" height="14" viewBox="0 0 14 14" aria-hidden="true" focusable="false">#{shape}</svg>)
          end
        end

        record Step, key : String, label : String, optional : Bool = false

        record Rule, prefix : String, key : String, early : Bool = false, say : String? = nil, pattern : Regex? = nil do
          def matches?(phase : String) : Bool
            if found = pattern
              found.matches?(phase)
            else
              phase.starts_with?(prefix)
            end
          end
        end

        record Facts, ip : String?, disk_gb : Int64, image_name : String, script_names : Array(String), baseline : Bool, firewall_names : Array(String), tailscale : Bool

        record Row, step : Step, status : Status, detail : String, idle : String, seconds : Int64?, shown : Bool, seen : Bool

        record View, kind : String, rows : Array(Row), config : String, error : String?, failed : Bool, high : Int32 do
          def shown : Array(Row)
            rows.select(&.shown)
          end

          def current : Row?
            rows.find { |row| row.shown && (row.status.running? || row.status.failed?) }
          end
        end

        record Placed, idx : Int32, early : Bool, rule : Rule?, mark : Jobs::PhaseMark

        CREATE_STEPS = [
          Step.new("download", "Download the image", true),
          Step.new("disk", "Prepare the disk"),
          Step.new("cloud_init", "Write the cloud-init settings"),
          Step.new("create", "Create the VM"),
          Step.new("boot", "Wait for the first boot"),
          Step.new("scripts", "Run startup scripts", true),
          Step.new("tailscale", "Join your tailnet", true),
          Step.new("finish", "Finish up"),
        ]

        RESTORE_STEPS = [
          Step.new("download", "Download the backup"),
          Step.new("apply", "Apply changes", true),
          Step.new("check", "Check the disk"),
          Step.new("identity", "Reset identity"),
          Step.new("create", "Create and start the VM"),
          Step.new("finish", "Finish up"),
        ]

        CREATE_RULES = [
          Rule.new("setting up vlan ", "create", early: true),
          Rule.new("routing ipv6 to the vm", "create", early: true),
          Rule.new("downloading", "download"),
          Rule.new("fetching checksums", "download"),
          Rule.new("checking the link", "download"),
          Rule.new("swapping in ", "download"),
          Rule.new("removing the old disk", "disk"),
          Rule.new("deleting snapshots", "disk"),
          Rule.new("preparing disk", "disk"),
          Rule.new("creating an empty ", "disk"),
          Rule.new("writing the cloud-init settings", "cloud_init"),
          Rule.new("creating the vm on ", "create"),
          Rule.new("setting speed limits", "create"),
          Rule.new("applying the firewall", "create"),
          Rule.new("locking the vm to its address", "create"),
          Rule.new("waiting for guest agent", "boot", say: "Waiting for the guest agent to answer"),
          Rule.new("waiting for cloud-init", "boot", say: "Guest agent answered, cloud-init is running"),
          Rule.new("running startup script ", "scripts"),
          Rule.new("installing tailscale", "tailscale"),
          Rule.new("joining your tailnet", "tailscale"),
          Rule.new("letting the extra addresses", "finish"),
          Rule.new("writing the extra addresses", "finish"),
          Rule.new("adding the extra addresses back", "finish"),
          Rule.new("putting ", "finish"),
          Rule.new("applying the network config", "finish"),
          Rule.new("reading the vm's network info", "finish"),
          Rule.new("checking the firewall", "finish"),
        ]

        RESTORE_RULES = [
          Rule.new("", "download", pattern: /\(1 of \d+\)$/),
          Rule.new("", "apply", pattern: /\((?:[2-9]|[1-9]\d+) of \d+\)$/),
          Rule.new("setting up vlan ", "download"),
          Rule.new("routing ipv6 to the vm", "download"),
          Rule.new("checking backup", "download"),
          Rule.new("download", "download"),
          Rule.new("decrypting", "download"),
          Rule.new("unpacking disk", "download"),
          Rule.new("checking the image", "check"),
          Rule.new("checking the rebuilt disk", "check"),
          Rule.new("applying changes", "apply"),
          Rule.new("resetting identity", "identity"),
          Rule.new("creating the vm", "create"),
          Rule.new("stopping vm", "create"),
          Rule.new("starting ", "create"),
          Rule.new("waiting for guest agent", "create"),
          Rule.new("locking the vm to its addresses", "finish"),
          Rule.new("letting the extra addresses", "finish"),
          Rule.new("writing the extra addresses", "finish"),
          Rule.new("reading the vm's network info", "finish"),
          Rule.new("checking the firewall", "finish"),
        ]

        def self.kind_for(job_kind : String) : String
          job_kind == "restore" ? "restore" : "create"
        end

        def self.steps_for(kind : String) : Array(Step)
          kind == "restore" ? RESTORE_STEPS : CREATE_STEPS
        end

        def self.rules_for(kind : String) : Array(Rule)
          kind == "restore" ? RESTORE_RULES : CREATE_RULES
        end

        def self.rule_for(job_kind : String, phase : String) : Rule?
          text = phase.strip.downcase
          rules_for(kind_for(job_kind)).find(&.matches?(text))
        end

        def self.step_for(job_kind : String, phase : String) : Step?
          rule = rule_for(job_kind, phase) || return
          steps_for(kind_for(job_kind)).find { |step| step.key == rule.key }
        end

        def self.for_page(page : VmPage, job : Jobs::Job) : View
          vm = page.vm
          names = page.script_names.reject(&.== BASELINE)
          names = [BASELINE] + names if vm.baseline?
          facts = Facts.new(vm.ip_address, vm.disk_gb, page.image_name, names, vm.baseline?, Firewalls::Repo.for_vm(vm.id).map(&.name), tailscale?)
          build(job, facts, Jobs.phases(job.id))
        end

        SETUP_KINDS = ["vm.create", "vm.reinstall", "restore"]

        def self.facts_for(vm : Hotdish::VMs::VM, image_name : String) : Facts
          names = Hotdish::VMs::Scripts.for_vm(vm.id).map(&.name).reject(&.== BASELINE)
          names = [BASELINE] + names if vm.baseline?
          Facts.new(vm.ip_address, vm.disk_gb, image_name, names, vm.baseline?, Firewalls::Repo.for_vm(vm.id).map(&.name), tailscale?)
        end

        def self.step_text(view : View) : String?
          shown = view.shown
          return if shown.empty?
          index = shown.index { |row| row.status.running? || row.status.failed? } || shown.count(&.status.done?)
          "step #{{index + 1, shown.size}.min} of #{shown.size}"
        end

        def self.progress_for(vm : Hotdish::VMs::VM, image_name : String) : String?
          job = Hotdish::Jobs.recent(5, vm.id).find { |found| !found.finished? && SETUP_KINDS.includes?(found.kind) } || return
          step_text(build(job, facts_for(vm, image_name), Jobs.phases(job.id)))
        end

        def self.tailscale? : Bool
          return true if Tailscale.client?
          !Hotdish::Settings.secret("tailscale.auth_key").to_s.empty?
        end

        def self.build(job : Jobs::Job, facts : Facts, marks : Array(Jobs::PhaseMark), now : Int64 = Time.utc.to_unix) : View
          kind = kind_for(job.kind)
          steps = steps_for(kind)
          placed = place(job.kind, steps, marks)
          chain = kind == "restore" && (job.log.includes?("this backup builds on") || placed.any? { |item| item.rule.try(&.key) == "apply" })
          seen = placed.reject(&.early).map(&.idx).to_set
          current = placed.last?.try(&.idx)
          high = placed.reject(&.early).max_of?(&.idx) || -1
          failed = {"failed", "cancelled"}.includes?(job.status)
          done = job.status == "succeeded"
          seconds = durations(placed, job, now)
          live = live_text(placed, current)
          shown = steps.map_with_index { |step, index| visible?(step, index, facts, seen, chain) }
          rows = steps.map_with_index do |step, index|
            status = status_for(index, shown[index], step.optional, current, high, seen.includes?(index), failed, done)
            idle = static_detail(kind, step, facts)
            detail = if status.failed?
                       failed_text(job.error)
                     elsif status.running? && (text = live)
                       text
                     else
                       idle
                     end
            Row.new(step, status, detail, idle, seconds[index]?, shown[index], seen.includes?(index))
          end
          error = failed ? failed_text(job.error) : nil
          View.new(kind, rows, config_json(kind), error, failed, high)
        end

        private def self.place(job_kind : String, steps : Array(Step), marks : Array(Jobs::PhaseMark)) : Array(Placed)
          placed = [] of Placed
          high = -1
          marks.each do |mark|
            rule = rule_for(job_kind, mark.phase)
            unless rule
              warn_once(job_kind, mark.phase)
              previous = placed.last?
              placed << Placed.new(previous ? previous.idx : 0, previous ? previous.early : false, nil, mark)
              next
            end
            index = steps.index { |step| step.key == rule.key } || 0
            if rule.early && high < 0
              placed << Placed.new(index, true, rule, mark)
            else
              high = {high, index}.max
              placed << Placed.new(high, false, rule, mark)
            end
          end
          placed
        end

        private def self.warn_once(job_kind : String, phase : String) : Nil
          key = "#{job_kind}:#{phase}"
          fresh = @@mutex.synchronize { @@warned.size < 500 && @@warned.add?(key) }
          Log.warn { "no setup step for #{job_kind} phase #{phase.inspect}, keeping it on the current step" } if fresh
        end

        private def self.durations(placed : Array(Placed), job : Jobs::Job, now : Int64) : Hash(Int32, Int64)
          totals = {} of Int32 => Int64
          ending = job.finished_at || now
          placed.each_with_index do |item, index|
            stop = placed[index + 1]?.try(&.mark.at) || ending
            totals[item.idx] = (totals[item.idx]? || 0_i64) + {stop - item.mark.at, 0_i64}.max
          end
          totals
        end

        private def self.live_text(placed : Array(Placed), current : Int32?) : String?
          return unless current
          text = nil
          last = ""
          placed.each do |item|
            next unless item.idx == current
            raw = item.mark.phase.strip.downcase
            next if !last.empty? && last.starts_with?(raw)
            last = raw
            text = item.rule.try(&.say) || sentence_case(item.mark.phase)
          end
          text
        end

        private def self.visible?(step : Step, index : Int32, facts : Facts, seen : Set(Int32), chain : Bool) : Bool
          return true unless step.optional
          return true if seen.includes?(index)
          case step.key
          when "scripts"   then facts.baseline || !facts.script_names.empty?
          when "tailscale" then facts.tailscale
          when "apply"     then chain
          else                  false
          end
        end

        private def self.status_for(index : Int32, shown : Bool, optional : Bool, current : Int32?, high : Int32, seen : Bool, failed : Bool, done : Bool) : Status
          return Status::Skipped unless shown
          passed = seen || !optional ? Status::Done : Status::Skipped
          return passed if done
          return Status::Waiting unless current
          if index == current
            failed ? Status::Failed : Status::Running
          elsif index < current && high >= 0
            passed
          else
            Status::Waiting
          end
        end

        private def self.static_detail(kind : String, step : Step, facts : Facts) : String
          if kind == "restore"
            return step.key == "identity" ? "New MAC address, machine ID and SSH host keys" : ""
          end
          case step.key
          when "disk"    then "#{facts.disk_gb} GB from #{facts.image_name}"
          when "create"  then create_detail(facts)
          when "scripts" then facts.script_names.join(", ")
          else                ""
          end
        end

        private def self.create_detail(facts : Facts) : String
          parts = [] of String
          names = facts.firewall_names.join(", ")
          parts << "Firewall #{names}" unless names.empty?
          facts.ip.try { |ip| parts << (parts.empty? ? "Locked to #{ip}" : "locked to #{ip}") }
          parts.join(", ")
        end

        def self.sentence_case(text : String) : String
          clean = text.strip
          clean.empty? ? clean : clean[0].upcase + clean[1..]
        end

        def self.failed_text(error : String?) : String
          text = error.to_s.strip
          return UNKNOWN if text.empty?
          text = sentence_case(text)
          text.ends_with?('.') || text.ends_with?('?') ? text : "#{text}."
        end

        def self.config_json(kind : String) : String
          JSON.build do |json|
            json.object do
              json.field "kind", kind
              json.field "base", BASE_ROW
              json.field "steps" do
                json.array do
                  steps_for(kind).each do |step|
                    json.object do
                      json.field "k", step.key
                      json.field "optional", step.optional
                    end
                  end
                end
              end
              json.field "rules" do
                json.array do
                  rules_for(kind).each do |rule|
                    json.object do
                      json.field "p", rule.prefix
                      json.field "k", rule.key
                      json.field "e", rule.early
                      rule.say.try { |text| json.field "s", text }
                      rule.pattern.try { |found| json.field "r", found.source }
                    end
                  end
                end
              end
              json.field "statuses" do
                json.object do
                  Status.each do |status|
                    json.field status.key do
                      json.object do
                        json.field "text", status.to_s
                        json.field "row", status.row_class
                        json.field "icon", status.icon_class
                        json.field "svg", status.svg
                      end
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
  end
end
