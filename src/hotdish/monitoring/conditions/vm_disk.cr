module Hotdish
  module Monitoring
    module Conditions
      class VmDisk < Condition
        DEFAULT_VM_DISK  =    90.0
        GUEST_DISK_FRESH = 300_i64

        def call(rule : Rule, now : Int64) : Findings
          threshold = rule.threshold || DEFAULT_VM_DISK
          subjects = VMSubjects.new(now)
          findings = Findings.new(subjects.scope)
          subjects.for_disks.each do |(host_id, name)|
            disks = Monitoring.store.guest_disks(host_id, name) || next
            filesystems = disks.filesystems || next
            fresh = now - disks.at <= GUEST_DISK_FRESH
            filesystems.each { |filesystem| judge_vm_disk(findings, host_id, name, filesystem, threshold, fresh) }
          end
          findings
        end

        private def judge_vm_disk(findings : Findings, host_id : Int64, name : String, filesystem : HostTypes::GuestFilesystem, threshold : Float64, fresh : Bool) : Nil
          subject = "vm:#{name}:#{filesystem.mount}"
          findings.keep(subject) if !fresh || filesystem.percent > threshold - PERCENT_BAND
          return unless fresh && filesystem.percent > threshold
          left = Monitoring.bytes_text(filesystem.total_bytes - filesystem.used_bytes)
          findings.add(subject, "#{filesystem.mount} inside #{name} is #{Monitoring.number_text(filesystem.percent)}% full, #{left} left (limit #{Monitoring.number_text(threshold)}%)", host_id)
        end
      end
    end
  end
end
