module Hotdish
  module CLI
    class Reset
      def reset_two_factor(username : String, actor : Audit::Actor) : Int32
        user = Auth.find_user(username) || raise Failure.new("hotdish: no user named #{username}")
        Auth::TwoFactor.reset(user.id)
        Audit.record("user.totp_reset", actor, target: user.username)
        puts "reset two factor for #{user.username}, their recovery codes are gone and their sessions are signed out"
        puts "they'll set up a new authenticator at their next sign-in"
        0
      end

      def reset_backup_key(yes : Bool, actor : Audit::Actor) : Int32
        unless yes
          STDERR.puts "this makes a new backup key. after that the panel can't restore backups made with the current key, and the next backup of every vm is a full copy."
          STDERR.puts "the current key is kept next to the new one, not deleted, so you can put it back."
          raise Failure.new("nothing was changed") unless Prompt.line("type reset to continue: ").strip == "reset"
        end
        retired = Keys.reset_age_key
        Settings.set("backup.age_key_confirmed", "false")
        vm_ids = Hotdish.db.reader.query_all("SELECT id FROM vms", as: Int64)
        vm_ids.each { |id| Backups::Chain.reset(id, "the backup key was reset") }
        Audit.record("backup.key_reset", actor, target: "backup-key")
        puts "made a new backup key, its public key is #{Keys.age_recipient}"
        if retired
          puts "the old key is at #{retired}. keep it for as long as you need to read the old backups, and delete it if it leaked"
        end
        puts "the next backup of #{vm_ids.size} #{vm_ids.size == 1 ? "vm" : "vms"} will be a full copy"
        puts "next, open Backups, then Backup key, download the new private key and make a new recovery kit. old recovery kits still hold the old key"
        0
      end
    end
  end
end
