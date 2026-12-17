module Hotdish
  module CLI
    class JobOutput
      def job_id(response : JSON::Any) : Int64?
        response["job_id"]?.try(&.as_i64?) || response["job"]?.try { |job| job["id"]?.try(&.as_i64?) }
      end

      def job_result(api : Client, response : JSON::Any, wait : Bool, raw : Bool, label : String) : Int32
        id = job_id(response)
        if raw && !wait
          puts response.to_pretty_json
          return 0
        end
        unless id
          puts "done: #{label}" unless raw
          puts response.to_pretty_json if raw
          return 0
        end
        puts "#{label}, job #{id}" unless raw
        return 0 unless wait
        waiter = Waiter.new(api, id, raw ? STDERR : STDOUT)
        succeeded = waiter.run
        puts (waiter.job || response).to_pretty_json if raw
        succeeded ? 0 : 1
      end
    end
  end
end
