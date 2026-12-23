require "json"
require "../src/count-min-sketch"

module BenchHarness
  record Result,
    name : String,
    iterations : Int32,
    min_ms : Float64,
    median_ms : Float64,
    p95_ms : Float64,
    ops_per_sec : Float64,
    throughput : Float64,
    unit : String

  def self.run(
    name : String,
    units_per_iter : Float64,
    unit : String,
    warmup : Int32 = 3,
    iterations : Int32 = 15,
    reps : Int32 = 1,
    &block : -> UInt64
  ) : Result
    sink = 0_u64
    warmup.times do
      reps.times { sink &+= yield }
    end

    samples = Array(Float64).new(iterations)
    iterations.times do
      t0 = Time.instant
      reps.times { sink &+= yield }
      elapsed_ms = (Time.instant - t0).total_milliseconds / reps.to_f64
      samples << elapsed_ms
    end

    raise "unreachable" if sink == 0xDEAD_BEEF_CAFE_BABE_u64 && samples.empty?

    sorted = samples.sort
    n = sorted.size
    min_ms = sorted.first
    median_ms = n.odd? ? sorted[n // 2] : (sorted[n // 2 - 1] + sorted[n // 2]) / 2.0
    p95_idx = Math.min(n - 1, ((0.95 * n).ceil.to_i - 1).clamp(0, n - 1))
    p95_ms = sorted[p95_idx]
    ops_per_sec = median_ms > 0.0 ? 1000.0 / median_ms : 0.0
    throughput = units_per_iter * ops_per_sec

    Result.new(name, iterations, min_ms, median_ms, p95_ms, ops_per_sec, throughput, unit)
  end

  private def self.round_ms(v : Float64) : Float64
    v < 0.1 ? v.round(6) : v.round(4)
  end

  def self.emit(shard : String, results : Array(Result), json_mode : Bool) : Nil
    if json_mode
      JSON.build(STDOUT) do |json|
        json.object do
          json.field "shard", shard
          json.field "benchmarks" do
            json.array do
              results.each do |r|
                json.object do
                  json.field "name", r.name
                  json.field "iterations", r.iterations
                  json.field "min_ms", round_ms(r.min_ms)
                  json.field "median_ms", round_ms(r.median_ms)
                  json.field "p95_ms", round_ms(r.p95_ms)
                  json.field "ops_per_sec", r.ops_per_sec.round(2)
                  json.field "throughput", r.throughput.round(3)
                  json.field "unit", r.unit
                end
              end
            end
          end
        end
      end
      STDOUT.puts
    else
      puts "=== #{shard} ==="
      printf "%-30s %5s %10s %10s %10s %12s %18s\n",
        "Benchmark", "Iters", "Min (ms)", "Med (ms)", "P95 (ms)", "Ops/s", "Throughput"
      puts "-" * 101
      results.each do |r|
        printf "%-30s %5d %10.4f %10.4f %10.4f %12.1f %12.2f %s\n",
          r.name, r.iterations, r.min_ms, r.median_ms, r.p95_ms, r.ops_per_sec, r.throughput, r.unit
      end
    end
  end
end

json_mode = ARGV.includes?("--json")
results = [] of BenchHarness::Result

n = 100_000
str_keys = Array(String).new(n) { |i| "event-key-#{i.to_s.rjust(8, '0')}" }

# 1. Add throughput (UInt64 and String)
cms_u64_reuse = CountMinSketch.new(2048, 4)
results << BenchHarness.run("add_u64_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  cms_u64_reuse.clear
  i = 0_u64
  while i < n
    cms_u64_reuse.add(i)
    i &+= 1
  end
  cms_u64_reuse.total
end

cms_str_reuse = CountMinSketch.new(2048, 4)
results << BenchHarness.run("add_string_100k", n.to_f64 / 1_000_000.0, "M items/s") do
  cms_str_reuse.clear
  str_keys.each { |k| cms_str_reuse.add(k) }
  cms_str_reuse.total
end

# 2. Estimate throughput (UInt64 and String)
cms_u64_built = CountMinSketch.new(2048, 4)
n.times { |i| cms_u64_built.add(i.to_u64) }

results << BenchHarness.run("estimate_u64_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  acc = 0_u64
  i = 0_u64
  while i < n
    acc &+= cms_u64_built.estimate(i)
    i &+= 1
  end
  acc
end

cms_str_built = CountMinSketch.new(2048, 4)
str_keys.each { |k| cms_str_built.add(k) }

results << BenchHarness.run("estimate_string_100k", n.to_f64 / 1_000_000.0, "M queries/s") do
  acc = 0_u64
  str_keys.each { |k| acc &+= cms_str_built.estimate(k) }
  acc
end

# 3. Merge throughput (2048x4 = 8192 counters)
cms_a = CountMinSketch.new(2048, 4)
cms_b = CountMinSketch.new(2048, 4)
50_000.times do |i|
  cms_a.add(i.to_u64)
  cms_b.add((i + 25_000).to_u64)
end

results << BenchHarness.run("merge_2048x4", 1.0 / 1_000.0, "K merges/s", reps: 2_000) do
  cms_a.merge(cms_b)
  cms_a.total
end

# 4. Binary CMS1 serialization & deserialization throughput
serialized_bytes = cms_u64_built.serialize
payload_gb = serialized_bytes.size.to_f64 / 1_000_000_000.0

results << BenchHarness.run("serialize_2048x4", payload_gb, "GB/s", reps: 500) do
  buf = cms_u64_built.serialize
  buf.size.to_u64
end

results << BenchHarness.run("deserialize_2048x4", payload_gb, "GB/s", reps: 500) do
  rt = CountMinSketch.deserialize(serialized_bytes)
  rt.total
end

BenchHarness.emit("count-min-sketch", results, json_mode)
