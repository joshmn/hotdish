module Hotdish
  module Web
    module Presenters
      module BackupsPresenter
        class RestoreEstimates
          def host_rate(host_id : Int64) : HostRate
            rates = [] of Float64
            Hotdish.db.reader.query(
              "SELECT bytes_total, started_at, finished_at FROM jobs WHERE host_id = ? AND kind IN ('restore', 'drill') AND status = 'succeeded' AND bytes_total > 0 AND started_at IS NOT NULL AND finished_at IS NOT NULL AND finished_at >= started_at ORDER BY finished_at DESC, id DESC LIMIT ?",
              host_id, RATE_SAMPLES.to_i64
            ) do |rs|
              rs.each do
                total, started, finished = rs.read(Int64), rs.read(Int64), rs.read(Int64)
                rates << total.to_f / {finished - started, 1_i64}.max
              end
            end
            return HostRate.new(nil, 0) if rates.empty?
            HostRate.new(median(rates), rates.size)
          end

          def median(values : Array(Float64)) : Float64
            sorted = values.sort
            middle = sorted.size // 2
            sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
          end

          def estimate(bytes : Int64, rate : HostRate) : Estimate
            spread = rate.measured? ? MEASURED_SPREAD : ASSUMED_SPREAD
            per_second = rate.per_second || ::Hotdish::VMs::Move::ASSUMED_RATE.to_f
            seconds = bytes / {per_second, 1.0}.max
            Estimate.new((seconds * spread[0]).round.to_i64, (seconds * spread[1]).round.to_i64, rate.samples)
          end

          def restore_estimate(host_id : Int64, bytes : Int64) : Estimate
            estimate(bytes, host_rate(host_id))
          end

          def estimate_sentence(bytes : Int64, host_name : String, estimate : Estimate) : String
            basis = if estimate.measured?
                      "Based on the last #{estimate.samples == 1 ? "restore" : "#{estimate.samples} restores"} on it."
                    else
                      "That's a guess, since no restore has been timed on it yet."
                    end
            "Downloads #{Web.bytes(bytes)} and rebuilds the disk, #{estimate.text} on #{host_name}. #{basis}"
          end
        end
      end
    end
  end
end
