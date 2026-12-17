module Hotdish
  module CLI
    class Confirmation
      def confirm_move(options : Args::VMMove) : Nil
        return if options.yes
        raise Failure.new("there's no terminal to ask on, so moving needs --yes") unless STDIN.tty?
        typed = Prompt.line("type #{options.name} to move it: ")
        raise Failure.new("that isn't the vm's name, nothing was moved") unless typed.strip == options.name
      end

      def confirm_delete(options : Args::VMPower) : Nil
        return if options.yes
        raise Failure.new("there's no terminal to ask on, so deleting needs --yes") unless STDIN.tty?
        typed = Prompt.line("type #{options.name} to delete it: ")
        raise Failure.new("that isn't the vm's name, nothing was deleted") unless typed.strip == options.name
      end

      def ask_vm_name : String
        raise Failure.new("there's no terminal to ask on. restoring in place overwrites the vm's disk, so pass --confirm <vm-name>") unless STDIN.tty?
        Prompt.line("this replaces the vm's current disk with the backup. type the vm's name to continue: ").strip
      end
    end
  end
end
