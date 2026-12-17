module Hotdish
  module Remote
    module PanelMove
      class Answer
        def wait_for_answer(url : String) : Bool
          deadline = Time.instant + PanelMove.answer_wait
          loop do
            return true if PanelMove.answer_check.call(url)
            return false if Time.instant + PanelMove.answer_pause > deadline
            sleep PanelMove.answer_pause
          end
        end

        def answers?(url : String) : Bool
          host, port = TLS.parse_url(url)
          context = TLS.pinned_client(PKI.ca_path)
          socket = TLS.socket(host, port, context, 5.seconds)
          socket.close
          true
        rescue error
          Log.info { "the new panel at #{url} didn't answer yet: #{error.message}" }
          false
        end
      end
    end
  end
end
