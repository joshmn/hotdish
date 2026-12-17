module Hotdish
  module Firewalls
    class FirewallName
      def validate_name(name : String) : String
        clean = name.strip
        raise ValidationError.new("give the firewall a name") if clean.empty?
        raise ValidationError.new("firewall names are limited to #{MAX_NAME} characters") if clean.size > MAX_NAME
        clean
      end

      def ensure_unique(name : String, except_id : Int64?) : Nil
        taken = Repo.find_by_name?(name)
        raise ValidationError.new("a firewall named #{name} already exists") if taken && taken.id != except_id
      end
    end
  end
end
