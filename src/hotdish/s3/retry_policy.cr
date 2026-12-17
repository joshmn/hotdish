module Hotdish
  module S3
    struct RetryPolicy
      def wrap(& : -> T) : T forall T
        retrying { yield }
      rescue ex : Awscr::S3::Exception
        raise Error.new(describe(ex))
      rescue ex : IO::Error | Socket::Error | OpenSSL::Error | XML::Error | Client::ETagMismatch
        raise Error.new(describe(ex))
      end

      def retrying(& : -> T) : T forall T
        attempt = 0
        loop do
          begin
            return yield
          rescue ex : Awscr::S3::Exception
            raise ex if attempt >= Client::ATTEMPTS - 1 || !transient?(ex.status)
          rescue ex : IO::Error | Socket::Error | OpenSSL::Error | Client::ETagMismatch
            raise ex if attempt >= Client::ATTEMPTS - 1
          end
          attempt += 1
          nap(attempt)
        end
      end

      def transient?(status : HTTP::Status?) : Bool
        return false unless status
        status.value >= 500 || status.value == 429 || status.value == 408
      end

      def nap(attempt : Int32) : Nil
        delay = Client.backoff * (2 ** (attempt - 1))
        sleep([delay, 30.seconds].min)
      end

      def describe(ex : ::Exception) : String
        message = ex.message.presence || ex.class.name
        "the s3 request failed: #{message}"
      end
    end
  end
end
