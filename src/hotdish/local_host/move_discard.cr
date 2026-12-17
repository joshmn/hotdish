module Hotdish
  class LocalHost < Host
    class MoveDiscard
      def initialize(@host : LocalHost)
      end

      def move_discard(name : String, domain : Bool, files : Array(String)? = nil) : Nil
        MoveStaging.new.check_move_name!(name)
        MoveWire.abort(name)
        File.delete?(Paths.disk(name) + MOVE_STAGED)
        listed = files || [] of String
        listed.each { |file| MoveStaging.new.move_name!(name, file) }
        listed.each { |file| File.delete?(File.join(Paths.disks, file) + MOVE_STAGED) }
        return unless domain
        @host.remove_domain(name)
        listed.each do |file|
          path = File.join(Paths.disks, file)
          File.delete?(path)
          @host.disk_inventory.invalidate(path)
        end
      end
    end
  end
end
