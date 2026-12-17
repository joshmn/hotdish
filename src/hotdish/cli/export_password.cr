module Hotdish
  module CLI
    class ExportPassword
      def export_passphrase(options : Args::Export) : String
        options.passphrase_stdin ? Prompt.stdin_line : (ENV["HOTDISH_PASSPHRASE"]? || Prompt.confirmed_secret("passphrase: "))
      end
    end
  end
end
