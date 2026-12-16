module Hotdish
  module Firewalls
    module Queries
      class Assignment
        def resolve(ids : Array(Int64)) : Array(Firewall)
          ids.uniq.map { |id| Repo.find?(id) || raise ValidationError.new("firewall #{id} doesn't exist") }
        end

        def status(vm_id : Int64) : {Status, String?}
          desired = Repo.desired(vm_id)
          state = Repo.state(vm_id)
          if error = state.try(&.error)
            return {Status::Failed, error}
          end
          if desired.nil?
            return {Status::Off, nil} if state.nil? || state.applied.nil?
            return {Status::Pending, nil}
          end
          state.try(&.applied) == desired.to_json ? {Status::Applied, nil} : {Status::Pending, nil}
        end
      end
    end
  end
end
