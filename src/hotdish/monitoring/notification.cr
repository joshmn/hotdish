require "./monitoring"

module Hotdish
  module Monitoring
    record Notification,
      kind : String,
      rule_key : String,
      rule_name : String,
      subject : String,
      status : String,
      message : String,
      host : String?,
      started_at : Int64,
      resolved_at : Int64?,
      alert_id : Int64? = nil do
      def headline : String
        label = subject_label
        (label.empty? ? title : "#{title}: #{label}").gsub(/[\r\n]+/, " ")
      end

      def title : String
        case kind
        when "resolved" then "[resolved] #{rule_name}"
        when "reminder" then "[still firing] #{rule_name}"
        when "test"     then "[test] #{rule_name}"
        else                 "[firing] #{rule_name}"
        end
      end

      def subject_label : String
        case subject
        when /\Avm:(.+)\z/
          host ? "VM #{$1} on #{host}" : "VM #{$1}"
        when /\Ahost:([^:]+):(.+)\z/
          "#{$2} on #{$1}"
        when /\Ahost:(.+)\z/
          "host #{$1}"
        when /\Acheck:(\d+)\z/
          "check #{$1}"
        else
          subject
        end
      end

      def text : String
        what = message.rstrip('.')
        label = subject_label
        String.build do |io|
          if kind == "resolved"
            io << title << ": cleared"
            io << " (" << label << ")" unless label.empty?
            io << ". It was: " << what
          else
            io << title << ": " << what
            io << " (" << label << ")" unless label.empty?
          end
        end
      end

      def body : String
        lines = [] of String
        case kind
        when "resolved"
          lines << "This alert has cleared."
          lines << "It was: #{message}"
        when "reminder"
          lines << "Still firing, and nobody has acknowledged it."
          lines << message
        else
          lines << message
        end
        lines << ""
        lines << "Rule: #{rule_name}"
        lines << "Affects: #{subject_label}" unless subject_label.empty?
        lines << "Host: #{host}" if host
        lines << "Started: #{Time.unix(started_at).to_rfc3339}"
        lines << "Cleared: #{Time.unix(resolved_at.not_nil!).to_rfc3339}" if resolved_at
        lines.join("\n")
      end

      def priority : String
        status == "resolved" ? "default" : "high"
      end

      def tags : String
        case kind
        when "resolved" then "white_check_mark"
        when "test"     then "test_tube"
        else                 "rotating_light"
        end
      end

      def generic_json : String
        {
          rule:        rule_key,
          subject:     subject,
          status:      status,
          message:     message,
          host:        host,
          started_at:  Time.unix(started_at).to_rfc3339,
          resolved_at: resolved_at.try { |value| Time.unix(value).to_rfc3339 },
        }.to_json
      end

      def self.sample : Notification
        new("test", "test", "Test alert", "hotdish", "firing", "This is a test alert from Hot Dish. If you can read it, this channel works.", nil, Monitoring.now_unix, nil)
      end
    end
  end
end
