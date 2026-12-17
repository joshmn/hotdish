module Hotdish
  class LocalHost < Host
    class MoveReceive
      def initialize(@host : LocalHost)
      end

      def move_receive(request : HostTypes::MoveReceive, reporter : Jobs::Reporter) : HostTypes::MoveTransfer
        return MoveWire.receive(request, nil, reporter) if request.probe?
        name = request.vm_name
        MoveStaging.new.check_move_name!(name)
        raise Error.new("#{@host.name} already has a VM named #{name}") if @host.domain(name)
        Dir.mkdir_p(Paths.disks)
        final = Paths.disk(name)
        raise Error.new("#{@host.name} already has a disk at #{final}, so #{name} can't be copied there") if File.exists?(final)
        names = request.files.map(&.name)
        names.each { |file| MoveStaging.new.move_name!(name, file) }
        raise Error.new("the panel listed the same file twice for #{name}") unless names.uniq.size == names.size
        names.each do |file|
          path = File.join(Paths.disks, file)
          raise Error.new("#{@host.name} already has #{path}, so #{name} can't be copied there") if File.exists?(path)
        end
        free = MoveInfo.new.move_free_bytes
        needed = (request.files.empty? ? request.expected_bytes : request.files.sum(0_i64, &.bytes)) + MOVE_SPARE
        if free < needed
          raise Error.new("#{@host.name} has #{Backups.human_bytes(free)} free for disks, but #{name}'s #{request.files.size > 1 ? "disks need" : "disk needs"} #{Backups.human_bytes(needed)} including some spare room")
        end
        if request.files.empty?
          staged = final + MOVE_STAGED
          File.delete?(staged)
          return MoveWire.receive(request, staged, reporter)
        end
        paths = names.map { |file| File.join(Paths.disks, file) + MOVE_STAGED }
        paths.each { |path| File.delete?(path) }
        MoveWire.receive(request, nil, reporter, paths)
      end
    end
  end
end
