module Hotdish
  module Web
    module Presenters
      class VMMove
        getter destination_reasons : Hash(Int64, String)
        getter problems : Array(String)
        getter downtime : String
        getter downtime_high : String
        getter disk_bytes : String
        getter rate : String
        getter copy_time : String
        getter disks : Hash(String, {String, String})
        getter shutdown_minutes : Int32

        def initialize(destinations : Array(Hotdish::VMs::Move::Destination), plan : Hotdish::VMs::Move::Plan?)
          problems = plan.try(&.problems) || [] of String
          messages = destinations.map(&.reason)
          messages.concat(problems)
          sentences = VMPresenter.sentences(messages)
          @destination_reasons = destinations.to_h { |destination| {destination.id, sentences[destination.reason]} }
          @problems = problems.map { |problem| sentences[problem] }
          @downtime = plan.try { |current| Hotdish::VMs::Move.minutes_words(current.downtime_seconds).capitalize } || ""
          @downtime_high = plan.try { |current| Hotdish::VMs::Move.minutes_words(current.downtime_high_seconds).sub("about ", "up to ") } || ""
          @disk_bytes = plan.try { |current| Hotdish::VMs::Move.human_bytes(current.disk_bytes) } || ""
          @rate = plan.try { |current| Hotdish::VMs::Move.rate_words(current.rate) } || ""
          @copy_time = plan.try { |current| Hotdish::VMs::Move.minutes_words(current.disk_bytes // {current.rate, 1_i64}.max) } || ""
          @disks = plan.try { |current| current.disks.to_h { |disk| {disk.name, {Hotdish::VMs::Move.human_bytes(disk.virtual_bytes), Hotdish::VMs::Move.human_bytes(disk.bytes)}} } } || {} of String => {String, String}
          @shutdown_minutes = Hotdish::VMs::Service.shutdown_timeout.total_minutes.to_i
        end
      end
    end
  end
end
