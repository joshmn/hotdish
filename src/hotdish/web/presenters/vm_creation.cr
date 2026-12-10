require "./new_vm_sections"
require "./placement_presenter"

module Hotdish
  module Web
    module Presenters
      class VMCreation
        record HostOption, host : HostRow, entry : PlacementPresenter::Entry?, blocked : Bool, chosen : Bool, info : String
        record OSTile, choice : Hotdish::VMs::Systems::Choice, title : String, detail : String

        getter password_min : Int32 = Hotdish::VMs::Password::MIN_LENGTH
        getter password_max : Int32 = Hotdish::VMs::Password::MAX_LENGTH
        getter extra_addresses_max : Int32 = Hotdish::VMs::Networking::MAX_ADDRESSES - 2
        getter available : Bool
        getter preset : String
        getter size_groups : Array({String, Array(VMPresenter::SizeChoice)})
        getter os_tiles : Array(OSTile)
        getter os_checked : Hotdish::VMs::Systems::Choice?
        getter os_label : String
        getter cache_json : String
        getter host_names_json : String
        getter image_note : String
        getter pick_entry : PlacementPresenter::Entry?
        getter host_label : String
        getter after_entry : PlacementPresenter::Entry?
        getter after_shown : Bool
        getter auto_checked : Bool
        getter host_options : Array(HostOption)
        getter host_names : Hash(Int64, String)
        getter open_sections : Set(String)
        getter summaries : Hash(String, String)
        getter address_summary : {String?, String}
        getter default_backup_text : String
        getter capacity_rows : Array({String, String, String})

        def initialize(form : Forms::CreateForm, errors : Array(String), hosts : Array(HostRow), keys : Array(SSHKeys::Key), free_addresses : Array(FreeAddress), private_choices : Array(PrivateChoice), firewalls : Array(Firewalls::Firewall), saved_scripts : Array(Hotdish::VMs::Script), placement : PlacementPresenter::Result?)
          @available = hosts.any?(&.accepts_new_vms)
          sizes = VMPresenter.size_choices
          @preset = VMPresenter.size_preset(form.vcpus, form.ram, form.disk, sizes)
          @size_groups = {"yours" => "Same as a VM you have", "standard" => "Standard sizes"}.map { |group, heading| {heading, sizes.select { |choice| choice.group == group }} }.reject { |(_, members)| members.empty? }
          choices = VMPresenter.os_choices
          @os_checked = choices.find { |choice| choice.id == form.os } || choices.first?
          @os_label = @os_checked.try(&.label) || ""
          @os_tiles = choices.map do |choice|
            title = choice.custom? ? choice.label : choice.group_label
            detail = choice.custom? ? "Your image" : (choice.label.starts_with?(choice.group_label) ? choice.label[choice.group_label.size..].strip : choice.label)
            detail = choice.label if detail.empty?
            OSTile.new(choice, title, detail)
          end
          @pick_entry = pick = placement.try(&.pick_entry)
          chosen = hosts.find { |host| host.id == form.host_id }
          @host_label = chosen.try(&.name) || (pick ? "#{pick.name}, best fit" : "Best fit")
          @after_entry = placement.try { |result| result.entry(chosen.try(&.id)) || pick || (hosts.size == 1 ? result.entry(hosts.first.id) : nil) }
          @after_shown = !@after_entry.nil? && !@after_entry.try(&.after).nil?
          cached = Hotdish::VMs::CachedImages.all
          @cache_json = cached.transform_keys(&.to_s).to_json
          @host_names_json = hosts.to_h { |host| {host.id.to_s, host.name} }.to_json
          note_host = chosen ? {chosen.id, chosen.name} : (pick ? {pick.id, pick.name} : (hosts.size == 1 ? {hosts.first.id, hosts.first.name} : nil))
          @image_note = VMPresenter.image_note(@os_label, @os_checked.try(&.id), note_host.try(&.[0]), note_host.try(&.[1]), cached)
          @auto_checked = chosen.nil? || hosts.none? { |candidate| (found = placement.try(&.entry(candidate.id))); candidate.id == form.host_id && candidate.accepts_new_vms && candidate.online? && (found.nil? || found.selectable) }
          @host_options = hosts.map do |host|
            entry = placement.try(&.entry(host.id))
            blocked = !host.accepts_new_vms || !host.online? || (!entry.nil? && !entry.selectable)
            info = if entry
                     text = entry.reason || entry.summary || ""
                     entry.note ? "#{text}. #{entry.note}" : text
                   elsif !host.accepts_new_vms
                     "Not taking new VMs"
                   elsif !host.online?
                     host.status.tr("_", " ").capitalize
                   else
                     ""
                   end
            HostOption.new(host, entry, blocked, !blocked && host.id == form.host_id, info)
          end
          @host_names = hosts.to_h { |host| {host.id, host.name} }
          @open_sections = NewVmSections::PATTERNS.keys.select { |key| NewVmSections.open?(errors, key) }.to_set
          @summaries = {
            "ssh_keys"         => NewVmSections.ssh_keys(form, keys),
            "private_networks" => NewVmSections.private_networks(form, private_choices),
            "firewall"         => NewVmSections.firewall(form, firewalls),
            "startup"          => NewVmSections.startup(form, saved_scripts),
            "password"         => NewVmSections.password(form),
            "protection"       => NewVmSections.protection(form),
          }
          @address_summary = NewVmSections.addresses(form, free_addresses.first?.try(&.address))
          @default_backup_text = VMPresenter.default_backup_text
          @capacity_rows = [{"vcpu", "vCPUs free"}, {"ram", "Memory free"}, {"disk", "Storage free"}].map do |key, label|
            text = @after_entry.try(&.left).try { |free| key == "vcpu" ? free.vcpus.to_s : (key == "ram" ? Params.size_text(free.ram_mb) : PlacementPresenter.disk_text(free.disk_gb)) } || ""
            {key, label, text}
          end
        end
      end
    end
  end
end
