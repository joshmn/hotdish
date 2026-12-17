module Hotdish
  module Isos
    module Folder
      def self.default_folder : String
        Settings.string(FOLDER_SETTING).strip.presence || IsoRules::DEFAULT_FOLDER
      end

      def self.host_folder(host_id : Int64) : String?
        Hotdish.db.reader.query_one?("SELECT iso_folder FROM hosts WHERE id = ?", host_id, as: String?).try(&.presence)
      end

      def self.folder_for(host_id : Int64) : String
        host_folder(host_id) || default_folder
      end

      def self.check_folder!(folder : String) : String
        IsoRules.check_folder!(folder)
      rescue error : IsoRules::Refused
        raise Error.new(error.message.to_s)
      end

      def self.save(host_id : Int64, folder : String?) : Nil
        Hotdish.db.writer.exec("UPDATE hosts SET iso_folder = ? WHERE id = ?", folder, host_id)
      end

      def self.default_folder_problem(raw : String) : String?
        wanted = raw.strip.presence.try { |value| IsoRules.check_folder!(value) } || IsoRules::DEFAULT_FOLDER
        refuse_busy_default!(wanted)
        nil
      rescue IsoRules::Refused
        nil
      rescue error : Error
        error.message
      end

      def self.refuse_busy_default!(wanted : String) : Nil
        previous = default_folder
        return if wanted == previous
        following = Hotdish.db.reader.query_all("SELECT id, name FROM hosts WHERE iso_folder IS NULL OR iso_folder = '' ORDER BY name", as: {Int64, String})
        following.each { |(id, name)| refuse_busy_folder!(id, previous, " on #{name}") }
      end

      def self.refuse_busy_folder!(host_id : Int64, previous : String, where : String) : Nil
        busy = Repo.mounted(host_id)
        unless busy.empty?
          raise Error.new("#{busy.join(", ")} still #{busy.size == 1 ? "has an ISO" : "have ISOs"} in the CD drive from #{previous}#{where}. Eject #{busy.size == 1 ? "it" : "them"} before moving the ISO folder")
        end
        arriving = Repo.arriving(host_id)
        return if arriving.empty?
        raise Error.new("#{arriving.join(", ")} #{arriving.size == 1 ? "is" : "are"} still on the way into #{previous}#{where}. Let #{arriving.size == 1 ? "it" : "them"} finish or cancel #{arriving.size == 1 ? "it" : "them"} before moving the ISO folder")
      end
    end
  end
end
