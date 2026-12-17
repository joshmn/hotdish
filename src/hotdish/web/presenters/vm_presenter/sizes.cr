module Hotdish
  module Web
    module Presenters
      module VMPresenter
        class Sizes
          def size_choices : Array(SizeChoice)
            rows = Hotdish.db.reader.query_all("SELECT name, vcpus, ram_mb, disk_gb FROM vms WHERE status IN ('ready', 'provisioning') ORDER BY name", as: {String, Int32, Int64, Int64})
            groups = rows.group_by { |(_name, cpus, ram_mb, disk_gb)| {cpus, ram_mb, disk_gb} }
            yours = groups.to_a.sort_by { |(size, _members)| {size[0], size[1], size[2]} }.map_with_index do |(size, members), index|
              names = members.map(&.[0])
              SizeChoice.new("same-#{index}", "Same as #{names.first}", size[0], Params.mb_label(size[1]), Params.gb_label(size[2]), names[1..], "yours")
            end
            standard = SIZE_PRESETS.map { |(key, label, cpus, ram, disk)| SizeChoice.new(key, label, cpus, ram, disk, [] of String, "standard") }
            yours + standard
          end

          def size_preset(vcpus : String, ram : String, disk : String, choices : Array(SizeChoice) = size_choices) : String
            found = choices.find { |choice| vcpus.strip == choice.vcpus.to_s && ram.strip.upcase == choice.ram && disk.strip.upcase == choice.disk }
            found ? found.key : "custom"
          end

          def default_backup_text : String
            text = Hotdish::Backups::Schedule.default(0_i64).summary
            text.empty? ? text : text[0].upcase + text[1..]
          end
        end
      end
    end
  end
end
